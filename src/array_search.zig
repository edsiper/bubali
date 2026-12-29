//! Search an ordinary array up to a match or the first observable read.
//! A hole reads as undefined for includes and is skipped by indexOf.
//! Both rules require the absence of inherited indexed properties.
const std = @import("std");
const rt = @import("vm.zig");
const text = @import("text.zig");
const String = @import("value.zig").String;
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
    return array.data == .array and !vm.metered() and vm.options.parent_interrupt == null and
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

// Keep long scans of equal-sized string keys from repeatedly traversing
// the same bytes. Share Map's cached hash without allocating an index.
// Small arrays, short keys and very large strings favor direct comparison.
// In particular, bound the cost of hashing a needle for an early hit.
fn searchText(comptime reverse: bool, items: []const V, needle: V) ?usize {
    const target = needle.ptr(String);
    const bytes = target.data;
    if (items.len >= 16 and bytes.len >= 8 and bytes.len <= 8192) {
        const first = if (reverse) items.len - 1 else 0;
        if (items[first].is(needle)) return first;
        const key = target.hash();
        for (0..items.len) |k| {
            const i = if (reverse) items.len - 1 - k else k;
            const v = items[i];
            if (!v.isString()) continue;
            const other = v.ptr(String);
            const cached = other.header.revision;
            if (cached != 0 and cached != key) continue;
            if (other.data.len != bytes.len) continue;
            if (cached == 0 and other.hash() != key) continue;
            if (v.is(needle) or text.equalBytes(other.data, bytes)) return i;
        }
        return null;
    }

    // Dispatch on the width once per scan. Two overlapping words cover
    // every byte of keys two to seven bytes long, at any alignment.
    if (bytes.len >= 4 and bytes.len < 8) return searchShort(u32, reverse, items, bytes);
    if (bytes.len >= 2 and bytes.len < 4) return searchShort(u16, reverse, items, bytes);
    for (0..items.len) |k| {
        const i = if (reverse) items.len - 1 - k else k;
        const v = items[i];
        if (v.is(needle)) return i;
        if (v.isString() and text.eq(v.bytes(), bytes)) return i;
    }
    return null;
}

fn searchShort(comptime T: type, comptime reverse: bool, items: []const V, bytes: []const u8) ?usize {
    const width_bytes = @sizeOf(T);
    const last = bytes.len - width_bytes;
    const head = std.mem.readInt(T, bytes[0..width_bytes], .little);
    const tail = std.mem.readInt(T, bytes[last..][0..width_bytes], .little);
    for (0..items.len) |k| {
        const i = if (reverse) items.len - 1 - k else k;
        const v = items[i];
        if (!v.isString()) continue;
        const span = v.bytes();
        if (span.len != bytes.len) continue;
        const front = std.mem.readInt(T, span[0..width_bytes], .little) ^ head;
        const back = std.mem.readInt(T, span[last..][0..width_bytes], .little) ^ tail;
        if (front | back == 0) return i;
    }
    return null;
}

test "array search verifies bytes after a hash collision and preserves literals" {
    var target: String = .{ .header = .{ .kind = .string }, .data = "search key" };
    var mismatch: String = .{ .header = .{ .kind = .substring }, .data = "search KEY" };
    var literal: String = .{ .header = .{ .kind = .literal }, .data = "search key" };
    mismatch.header.revision = target.hash();
    try std.testing.expect(mismatch.header.revision != 0);
    const needle = V.ref(.string, &target);
    var items: [20]V = @splat(V.ref(.string, &mismatch));
    try std.testing.expect(searchText(false, &items, needle) == null);
    items[7] = V.ref(.string, &literal);
    items[12] = items[7];
    try std.testing.expectEqual(7, searchText(false, &items, needle).?);
    try std.testing.expectEqual(12, searchText(true, &items, needle).?);
    try std.testing.expectEqual(0, literal.header.revision);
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
        .string => return searchText(reverse, items, needle),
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
    if (i < array.itemSlice().len and !array.itemSlice()[i].is(V.empty)) return null;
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
    const items = array.itemSlice();
    const lo = if (reverse) 0 else start;
    const hi = lo + count;
    if (!array.array_flags.sparse_indices and hi <= items.len)
        return .{ .result = scan(items, mode, needle, start, count) };

    // Descriptors can be inserted out of order. Only a matching value
    // or a getter can end this read-only segment of the search.
    var candidate: ?usize = null;
    var accessor = false;
    // Shared layouts only contain plain data. Test the value before
    // parsing a name as an array index. A getter in dictionary storage
    // must stay in index order even when its value is still unknown.
    if (array.array_flags.sparse_indices and array.props.layout != null) {
        const match_nan = mode == .includes and needle.isNumber() and std.math.isNan(needle.asNum());
        for (array.props.keys(), 0..) |key, slot| {
            const value = array.props.storage.slots[slot];
            if (needle.isNumber()) {
                if (!value.isNumber()) continue;
                if (needle.asNum() != value.asNum() and !(match_nan and std.math.isNan(value.asNum()))) continue;
            } else if (!ops.strictEqual(needle, value)) continue;
            const i = storedIndex(array, key, lo, hi) orelse continue;
            if (candidate == null or earlier(reverse, i, candidate.?)) candidate = i;
        }
    } else if (array.array_flags.sparse_indices) {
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

const Answer = union(enum) { result: V, wide, fallback };

// An omitted fromIndex uses V.empty. Passing undefined explicitly
// starts lastIndexOf at zero, even when the array has several elements.
// Until we have a result, no reads below can run JavaScript.
inline fn runSearch(comptime mode: Mode, arr: *const Object, needle: V, arg: V) Answer {
    const len: usize = arr.indexedLength();
    if (len == 0) return .{ .result = mode.absent() };
    var start: usize = if (mode == .last_index_of and arg.is(V.empty)) len - 1 else 0;
    var before = false;
    if (!arg.is(V.undef) and !arg.is(V.empty)) {
        if (!arg.isNumber()) return .fallback;
        const n = ops.integer(arg.asNum());
        if (!(n >= std.math.minInt(i32) and n <= std.math.maxInt(i32))) return .wide;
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
    if (!arr.array_flags.sparse_indices) {
        const items = arr.itemSlice();
        if (count == 0) return .{ .result = mode.absent() };
        if (mode != .last_index_of and start >= items.len)
            return .{ .result = if (mode == .includes and needle.is(V.undef)) V.yes else mode.absent() };
        if (len <= items.len) {
            // Avoid SIMD setup for short numeric ranges. Compare as
            // doubles so either sign of zero can match.
            if (needle.isNumber() and !std.math.isNan(needle.asNum()) and count <= 16) {
                for (0..count) |step| {
                    const i = if (mode == .last_index_of) count - 1 - step else start + step;
                    if (items[i].isNumber() and items[i].asNum() == needle.asNum())
                        return .{ .result = if (mode == .includes) V.yes else V.int(i) };
                }
                return .{ .result = mode.absent() };
            }
            return .{ .result = scan(items, mode, needle, start, count) };
        }
    }
    return switch (search(arr, mode, needle, start, count)) {
        .result => |value| .{ .result = value },
        .accessor => .fallback,
    };
}

pub inline fn read(vm: *rt.Engine, comptime mode: Mode, receiver: V, needle: V, from: V) V {
    if (!receiver.isObject() or !vm.canSkipBuiltin()) return V.empty;
    const arr = Object.from(receiver);
    if (!eligible(vm, arr)) return V.empty;
    return switch (runSearch(mode, arr, needle, from)) {
        .result => |value| value,
        .wide, .fallback => V.empty,
    };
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
            if (!eligible(f.vm, arr)) return @import("execution.zig").callFallback(ptr, pc);
            const needle = if (ins.e > 0) regs[ins.d] else V.undef;
            const arg = if (ins.e > 1) regs[ins.d + 1] else V.empty;
            regs[ins.a] = switch (runSearch(mode, arr, needle, arg)) {
                .result => |value| value,
                .fallback => return @import("execution.zig").callFallback(ptr, pc),
                .wide => {
                    ins.feedback = .generic;
                    f.pc = pc;
                    f.code.tiering.invalidated = true;
                    return .deopt;
                },
            };
            f.vm.stats.inline_hits += 1;
            return .done;
        }
    }.run;
}
