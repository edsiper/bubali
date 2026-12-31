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

// For consecutive membership tests on growing lists of strings, the next
// slice may be the current one with the query appended. A prediction is
// only a negative filter. Verify every tagged word and never dereference
// saved addresses. The engine drops the prediction before reclamation.
pub const SearchHint = struct {
    const capacity = 96;
    const Mask = std.StaticBitSet(1024);
    saved: [capacity]u64 = undefined,
    present: Mask = undefined,
    count: usize = 0,

    pub fn clear(h: *SearchHint) void {
        h.count = 0;
    }

    pub fn absent(vm: *rt.Engine, items: []const V, needle: V) bool {
        if (items.len < 8 or items.len >= capacity or !needle.isString()) return false;
        const target = needle.ptr(String);
        if (target.data.len < 4 or target.data.len > 8192 or
            (target.header.kind != .string and target.header.kind != .substring)) return false;
        if (items[items.len - 1].is(needle)) return false;
        const h = vm.search_hint orelse init(vm) orelse return false;
        const hash = target.hash();
        const n = items.len;

        if (n == h.count and h.identical(items)) {
            // The saved words match. A false positive still takes
            // the normal ordered search, including all byte checks.
            const maybe = h.present.isSet(hash & 1023) and h.present.isSet((hash >> 14) & 1023);
            h.append(n, needle, hash);
            return !maybe;
        }
        return h.record(items, needle, hash);
    }

    fn identical(h: *const SearchHint, items: []const V) bool {
        const stored = h.saved[0..items.len];
        const actual: []const u64 = @ptrCast(items);
        const lane_count = 8;
        const Word = @Vector(lane_count, u64);
        const last = stored.len - lane_count;
        var offset: usize = 0;
        var diff: Word = @splat(0);
        while (offset + lane_count < last) : (offset += lane_count * 2) {
            const left: Word = stored[offset..][0..lane_count].*;
            const current: Word = actual[offset..][0..lane_count].*;
            const right: Word = stored[offset + lane_count ..][0..lane_count].*;
            const next: Word = actual[offset + lane_count ..][0..lane_count].*;
            diff |= (left ^ current) | (right ^ next);
        }
        while (offset < last) : (offset += lane_count) {
            const a: Word = stored[offset..][0..lane_count].*;
            const b: Word = actual[offset..][0..lane_count].*;
            diff |= a ^ b;
        }
        const tail: Word = stored[last..][0..lane_count].*;
        const end: Word = actual[last..][0..lane_count].*;
        const zero: Word = @splat(0);
        return @reduce(.And, (diff | (tail ^ end)) == zero);
    }

    inline fn append(h: *SearchHint, n: usize, needle: V, hash: u32) void {
        h.saved[n] = needle.bits;
        h.present.set(hash & 1023);
        h.present.set((hash >> 14) & 1023);
        h.count = n + 1;
    }

    noinline fn record(h: *SearchHint, items: []const V, needle: V, hash: u32) bool {
        h.count = 0;
        h.present = .empty;
        var possible = false;
        for (items, 0..) |item, i| {
            h.saved[i] = item.bits;
            if (!item.isString()) continue;
            const str = item.ptr(String);
            if ((str.header.kind != .string and str.header.kind != .substring) or str.data.len > 8192) return false;
            const key = str.hash();
            h.present.set((key >> 14) & 1023);
            h.present.set(key & 1023);
            possible = possible or key == hash;
        }
        h.append(items.len, needle, hash);
        return !possible;
    }

    noinline fn init(vm: *rt.Engine) ?*SearchHint {
        if (vm.heap.budget != null) return null;
        const h = vm.a.create(SearchHint) catch return null;
        h.* = .{};
        vm.search_hint = h;
        return h;
    }
};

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

test "search hints check every tagged word and forget weak addresses at collection" {
    const expect = std.testing.expect;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    var base = String{ .header = .{ .kind = .string }, .data = "seed" };
    var query = String{ .header = .{ .kind = .string }, .data = "query" };
    var last = String{ .header = .{ .kind = .substring }, .data = "last" };
    var other = String{ .header = .{ .kind = .string }, .data = "other" };
    var copy = String{ .header = .{ .kind = .string }, .data = query.data };
    const needle = V.ref(.string, &query);
    var items_buffer: [SearchHint.capacity]V = @splat(V.ref(.string, &base));
    for (8..items_buffer.len - 1) |n| {
        const items = items_buffer[0 .. n + 1];
        try expect(SearchHint.absent(&vm, items[0..n], V.ref(.string, &last)));
        items[n] = V.ref(.string, &last);
        const saved = vm.search_hint.?;
        try expect(saved.identical(items));
        for (items) |*item| {
            const previous = item.*;
            item.* = V.ref(.string, &copy);
            try expect(!saved.identical(items));
            item.* = previous;
        }
        items[n / 2] = V.ref(.string, &copy);
        try expect(!SearchHint.absent(&vm, items, needle));
        try std.testing.expectEqual(n / 2, strictRead(items, needle, true).?);
        items[n / 2] = V.ref(.string, &base);
        items[n] = V.ref(.string, &base);
    }
    other.header.revision = query.hash();
    items_buffer[4] = V.ref(.string, &other);
    try expect(!SearchHint.absent(&vm, items_buffer[0..20], needle));
    try expect(strictRead(items_buffer[0..20], needle, false) == null);
    try expect(vm.search_hint.?.count != 0);
    try vm.collect();
    try expect(vm.search_hint.?.count == 0);
}
