//! Intl.Segmenter. Each Segments object builds an index lazily. Independent
//! iterators and containing() share the index without sharing their cursors.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("value.zig").Value;
const Object = @import("heap.zig").Object;
const Name = []const u8;
const eq = @import("text.zig").eq;
const opt = @import("intl_options.zig");
const State = opt.State;
const iter = @import("iterator.zig");
const seg = @import("segmentation.zig");
const ops = @import("operations.zig");

pub fn init(vm: *VM, s: *State, o: V) Error!void {
    try s.put(vm, "granularity", try opt.string(vm, o, "granularity", &.{ "grapheme", "word", "sentence" }, "grapheme"));
}
fn offset(obj: *Object, i: usize, slot: usize) usize {
    return if (i == 0) 0 else @intFromFloat(obj.itemSlice()[(i - 1) * 3 + slot].asNum());
}
fn modeOf(obj: *Object) seg.Mode {
    return std.meta.stringToEnum(seg.Mode, obj.data.intl.str("granularity")).?;
}
fn extend(vm: *VM, obj: *Object) Error!bool {
    const input = obj.data.intl.input.bytes();
    const count = obj.itemSlice().len / 3;
    const start = offset(obj, count, 0);
    if (start == input.len) return false;
    const span = seg.nextIntl(input, start, modeOf(obj));
    const base = offset(obj, count, 1);
    if (span.dictionary and span.units > 1) {
        var breaks: std.ArrayList(seg.words.Boundary) = .empty;
        defer breaks.deinit(vm.a);
        try seg.words.interior(vm.a, input[start..span.end], true, vm.options.dialect.d8, &breaks);
        try obj.itemList().ensureUnusedCapacity(vm.heap.payloadAllocator(), 3 * (breaks.items.len + 1));
        for (breaks.items) |b| obj.itemList().appendSliceAssumeCapacity(&.{ V.int(start + b.end), V.int(base + b.units), V.boolean(span.word_like) });
    }
    try obj.itemList().appendSlice(vm.heap.payloadAllocator(), &.{ V.int(span.end), V.int(base + span.units), V.boolean(span.word_like) });
    return true;
}
fn find(vm: *VM, obj: *Object, index: usize) Error!V {
    while (offset(obj, obj.itemSlice().len / 3, 1) <= index) {
        if (!try extend(vm, obj)) return V.undef;
    }
    var lo: usize = 0;
    var hi = obj.itemSlice().len / 3;
    while (lo + 1 < hi) {
        const mid = (lo + hi) / 2;
        if (offset(obj, mid, 1) <= index) lo = mid else hi = mid;
    }
    return record(vm, obj, lo);
}
fn record(vm: *VM, obj: *Object, i: usize) Error!V {
    const input = obj.data.intl.input;
    const result = try vm.object(.object, .ordinary);
    try vm.put(result, "segment", try vm.str(input.bytes()[offset(obj, i, 0)..offset(obj, i + 1, 0)]));
    try vm.put(result, "index", V.int(offset(obj, i, 1)));
    try vm.put(result, "input", input);
    if (modeOf(obj) == .word) try vm.put(result, "isWordLike", obj.itemSlice()[3 * i + 2]);
    return result;
}
pub fn invoke(vm: *VM, this: V, s: *State, name: Name, input: V) Error!V {
    if (s.kind == .Segmenter) {
        const value = if (input.isString()) input else try vm.str(try vm.string(input));
        return vm.object(.segments, .{ .intl = .{ .kind = .Segments, .input = value, .config = s.config } });
    }
    if (s.kind == .Segments) {
        if (eq(name, "[Symbol.iterator]")) return vm.object(.segment_iterator, .{ .intl = .{ .kind = .SegmentIterator, .input = this } });
        const n = ops.integer(try vm.number(input));
        if (n < 0 or n >= @as(f64, @floatFromInt(s.input.bytes().len))) return V.undef;
        return find(vm, Object.from(this), @intFromFloat(n));
    }
    const obj = Object.from(s.input);
    if (s.cursor == obj.itemSlice().len / 3 and !try extend(vm, obj)) return iter.result(vm, .{});
    const value = try record(vm, obj, s.cursor);
    s.cursor += 1;
    return iter.result(vm, .{ .done = false, .value = value });
}
