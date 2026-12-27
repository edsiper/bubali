//! Search an ordinary array up to a match or the first observable read.
//! A hole reads as undefined for includes and is skipped by indexOf.
//! Both rules require the absence of inherited indexed properties.
const std = @import("std");
const rt = @import("vm.zig");
const V = @import("value.zig").Value;
const Object = @import("heap.zig").Object;
const ops = @import("operations.zig");
const bc = @import("bytecode.zig");

pub const Mode = enum {
    includes,
    index_of,
    last_index_of,

    fn absent(mode: Mode) V {
        return if (mode == .includes) V.no else V.int(-1);
    }
};

pub fn eligible(vm: *rt.Engine, array: *const Object) bool {
    return array.data == .array and vm.options.fuel == 0 and vm.options.interrupt == null and
        @import("property_cache.zig").prototypesClear(vm, array);
}

const width = std.simd.suggestVectorLength(u64) orelse 2;
const Words = @Vector(width, u64);

fn words(comptime reverse: bool, comptime pair: bool, items: []const V, needle: u64, alternate: u64) ?usize {
    const primary: Words = @splat(needle);
    const secondary: Words = @splat(alternate);
    var lo: usize = 0;
    var hi = items.len;
    while (hi - lo >= width) {
        const i = if (reverse) hi - width else lo;
        const lanes: Words = @as(*const [width]u64, @ptrCast(items[i..][0..width])).*;
        const hit = if (pair)
            @select(bool, lanes == primary, @as(@Vector(width, bool), @splat(true)), lanes == secondary)
        else
            lanes == primary;
        if (if (reverse) std.simd.lastTrue(hit) else std.simd.firstTrue(hit)) |lane| return i + lane;
        if (reverse) hi -= width else lo += width;
    }
    while (lo != hi) {
        const i = if (reverse) hi - 1 else lo;
        const bits = items[i].bits;
        if (bits == needle or (pair and bits == alternate)) return i;
        if (reverse) hi -= 1 else lo += 1;
    }
    return null;
}

// A tagged reference also compares unordered as an f64. Accept NaNs
// only below the first reserved tag and above infinity in magnitude.
fn nanIndex(items: []const V) ?usize {
    const mask: Words = @splat(0x7fff_ffff_ffff_ffff);
    const infinity: Words = @splat(0x7ff0_0000_0000_0000);
    const tags: Words = @splat(V.boundary);
    var i: usize = 0;
    while (i + width <= items.len) : (i += width) {
        const lanes: Words = @as(*const [width]u64, @ptrCast(items[i..][0..width])).*;
        const unordered = (lanes & mask) > infinity;
        const numbers = @select(bool, lanes < tags, unordered, @as(@Vector(width, bool), @splat(false)));
        if (std.simd.firstTrue(numbers)) |lane| return i + lane;
    }
    for (items[i..], i..) |v, j| if (v.isNumber() and std.math.isNan(v.asNum())) return j;
    return null;
}

fn sameText(item: V, needle: V, bytes: []const u8) bool {
    if (item.is(needle)) return true;
    if (!item.isString()) return false;
    const s = item.bytes();
    if (s.len != bytes.len) return false;
    // Compare a prefix and suffix without going past either string.
    // For short keys these two loads cover the entire value.
    if (bytes.len >= 8) {
        const end = bytes.len - 8;
        if (std.mem.readInt(u64, s[0..8], .little) != std.mem.readInt(u64, bytes[0..8], .little) or
            std.mem.readInt(u64, s[end..][0..8], .little) != std.mem.readInt(u64, bytes[end..][0..8], .little)) return false;
        return end <= 8 or std.mem.eql(u8, s[8..end], bytes[8..end]);
    }
    return std.mem.eql(u8, s, bytes);
}

fn find(comptime reverse: bool, items: []const V, needle: V, includes: bool) ?usize {
    // Only signed zeros, NaNs, strings and BigInts require treatment
    // beyond a bit comparison of two tagged JavaScript values.
    switch (needle.tag()) {
        .number => {
            const n = needle.asNum();
            if (n == 0) return words(reverse, true, items, 0, 1 << 63);
            if (std.math.isNan(n)) {
                return if (includes) nanIndex(items) else null;
            }
        },
        .string => {
            const bytes = needle.bytes();
            for (0..items.len) |k| {
                const i = if (reverse) items.len - 1 - k else k;
                if (sameText(items[i], needle, bytes)) return i;
            }
            return null;
        },
        .bigint => {
            for (0..items.len) |k| {
                const i = if (reverse) items.len - 1 - k else k;
                if (ops.strictEqual(needle, items[i])) return i;
            }
            return null;
        },
        .primitive => if (includes and needle.is(V.undef)) return words(reverse, true, items, V.undef.bits, V.empty.bits),
        else => {},
    }
    return words(reverse, false, items, needle.bits, 0);
}

/// A direct indexed read observes a hole as undefined. The loop's ===
/// comparison still rejects NaN, unlike Array.prototype.includes.
pub fn strictRead(items: []const V, needle: V, reverse: bool) ?usize {
    const holes = needle.is(V.undef);
    return if (reverse) find(true, items, needle, holes) else find(false, items, needle, holes);
}

pub fn scan(items: []const V, mode: Mode, needle: V, start: usize, count: usize) V {
    if (count == 0) return mode.absent();
    if (mode == .last_index_of) {
        const i = find(true, items[0..count], needle, false) orelse return mode.absent();
        return V.int(i);
    }
    const i = find(false, items[start..][0..count], needle, mode == .includes) orelse return mode.absent();
    return if (mode == .includes) V.yes else V.int(start + i);
}

pub const Step = union(enum) { result: V, accessor: usize };

fn earlier(reverse: bool, i: usize, other: usize) bool {
    return if (reverse) i > other else i < other;
}

fn storedIndex(array: *const Object, name: []const u8, lo: usize, hi: usize) ?usize {
    const i = @import("objects.zig").arrayIndex(name) orelse return null;
    if (i < lo or i >= hi) return null;
    // Use the same precedence as the ordinary own-property lookup.
    if (i < array.items.items.len and !array.items.items[i].is(V.empty)) return null;
    return i;
}

/// The input interval uses the length captured before fromIndex coercion.
/// No object access below can execute JS. If we reach a getter, the caller
/// must discard every observation and resume after that index with fresh
/// guards. In particular a getter can insert an earlier match than one
/// already seen in the dictionary or change the prototype chain.
pub fn search(array: *const Object, mode: Mode, needle: V, start: usize, count: usize) Step {
    if (count == 0) return .{ .result = mode.absent() };
    const reverse = mode == .last_index_of;
    const items = array.items.items;
    const lo = if (reverse) 0 else start;
    const hi = lo + count;
    if (!array.array_flags.sparse_indices and hi <= items.len)
        return .{ .result = scan(items, mode, needle, start, count) };

    // Descriptors can be inserted out of order. Only a matching value
    // or a getter can end this read-only segment of the search.
    var candidate: ?usize = null;
    var accessor = false;
    if (array.array_flags.sparse_indices) {
        for (array.props.keys(), 0..) |key, slot| {
            const i = storedIndex(array, key, lo, hi) orelse continue;
            if (candidate) |prev| if (!earlier(reverse, i, prev)) continue;
            const d = array.props.at(slot);
            if (!d.accessor and !(if (mode == .includes) ops.sameValueZero(needle, d.value) else ops.strictEqual(needle, d.value))) continue;
            candidate = i;
            accessor = d.accessor;
        }
    }

    const begin = if (reverse and candidate != null) candidate.? + 1 else lo;
    const end = if (reverse) hi else candidate orelse hi;
    const prefix = items[@min(items.len, begin)..@min(items.len, end)];
    if (mode == .includes and needle.is(V.undef)) {
        // A hole in the contiguous prefix can be filled by an indexed
        // descriptor. Count the union of the two disjoint sets of slots
        // so only true holes read as undefined.
        var covered: usize = 0;
        for (prefix) |v| {
            if (v.is(V.undef)) return .{ .result = V.yes };
            if (!v.is(V.empty)) covered += 1;
        }
        if (array.array_flags.sparse_indices) {
            for (array.props.keys()) |key| {
                if (storedIndex(array, key, begin, end) != null) covered += 1;
            }
        }
        if (covered < end - begin) return .{ .result = V.yes };
    } else {
        const index = if (reverse) find(true, prefix, needle, false) else find(false, prefix, needle, mode == .includes);
        if (index) |i| return .{ .result = if (mode == .includes) V.yes else V.int(begin + i) };
    }
    const i = candidate orelse return .{ .result = mode.absent() };
    if (accessor) return .{ .accessor = i };
    return .{ .result = if (mode == .includes) V.yes else V.int(i) };
}

// The native call uses signed 32-bit offsets. Large offsets and implicit
// conversions retry through the full ToIntegerOrInfinity operation.
pub fn stub(comptime mode: Mode) @import("jit.zig").Stub {
    return struct {
        fn run(ptr: *anyopaque, pc: bc.Index) callconv(.c) bc.Status {
            const f: *rt.Frame = @ptrCast(@alignCast(ptr));
            const ins = &f.code.insts[pc];
            const regs = f.registers;
            const method = regs[ins.b];
            const receiver = regs[ins.c];
            if (!f.inline_allowed or !method.isObject() or !receiver.isObject() or
                Object.from(method).header.revision != ins.builtinCall().revision or Object.from(method).realm != f.vm.realm)
                return @import("execution.zig").callFallback(ptr, pc);
            const arr = Object.from(receiver);
            const len: usize = arr.length;
            if (!eligible(f.vm, arr)) return @import("execution.zig").callFallback(ptr, pc);
            var result = mode.absent();
            if (len != 0) {
                const needle = if (ins.e > 0) regs[ins.d] else V.undef;
                const arg = if (ins.e > 1) regs[ins.d + 1] else V.undef;
                var start: usize = if (mode == .last_index_of and ins.e < 2) len - 1 else 0;
                var before = false;
                if (!arg.is(V.undef)) {
                    if (!arg.isNumber()) return @import("execution.zig").callFallback(ptr, pc);
                    const n = ops.integer(arg.asNum());
                    if (!(n >= std.math.minInt(i32) and n <= std.math.maxInt(i32))) {
                        ins.feedback = .generic;
                        f.pc = pc;
                        f.code.tiering.invalidated = true;
                        return .deopt;
                    }
                    const offset: i32 = @intFromFloat(n);
                    if (offset < 0) {
                        before = @abs(offset) > len;
                        start = len -| @abs(offset);
                    } else start = @min(len, @as(usize, @intCast(offset)));
                }
                const count = switch (mode) {
                    .last_index_of => if (before) 0 else @min(len - 1, start) + 1,
                    else => len - start,
                };
                result = switch (search(arr, mode, needle, start, count)) {
                    .result => |answer| answer,
                    .accessor => return @import("execution.zig").callFallback(ptr, pc),
                };
            }
            regs[ins.a] = result;
            f.vm.stats.inline_hits += 1;
            return .done;
        }
    }.run;
}
