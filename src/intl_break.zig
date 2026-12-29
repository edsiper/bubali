//! Compatibility with the shell's legacy Intl.v8BreakIterator. Methods are
//! cached bound functions, so extracted methods retain the original iterator.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("value.zig").Value;
const mem = @import("heap.zig");
const Object = mem.Object;
const Name = mem.Name;
const text = @import("text.zig");
const eq = text.eq;
const b = @import("builtins.zig");
const opt = @import("intl_options.zig");
const State = opt.State;
const seg = @import("segmentation.zig");
pub const keys = [_]Name{ "adoptText", "first", "next", "current", "breakType" };

pub fn init(vm: *VM, s: *State, o: V) Error!void {
    try s.put(vm, "type", try opt.stringFor(vm, o, "type", &.{ "word", "sentence", "line", "character" }, "word", "Intl.v8BreakIterator"));
    s.input = try vm.str("");
    reset(s);
}

pub fn bound(vm: *VM, receiver: V, name: Name) Error!V {
    const obj = Object.from(receiver);
    if (obj.itemSlice().len == 0) try obj.itemList().appendNTimes(vm.heap.payloadAllocator(), V.undef, keys.len);
    for (keys, 0..) |key, i| if (eq(key, name)) {
        const slot = &obj.itemSlice()[i];
        if (slot.is(V.undef)) slot.* = try b.native(vm, .intl_bound, "", @intFromBool(i == 0), receiver);
        return slot.*;
    };
    unreachable;
}

fn reset(s: *State) void {
    s.cursor = 0;
    s.extra = V.zero;
    s.bound = V.int(@backingInt(seg.Status.none));
}

fn adopt(vm: *VM, obj: *Object, input: V) Error!V {
    const value = if (input.isString()) input else try vm.str(try vm.string(input));
    const s = obj.data.intl;
    // Cache the result of each dictionary pass. The sign flags a hard
    // line break. Word positions are paired with the enclosing rule status.
    const is_word = eq(s.str("type"), "word");
    if (is_word or eq(s.str("type"), "line")) {
        var it = seg.LineIterator{ .intl = true };
        var boundaries: std.ArrayList(V) = .empty;
        defer boundaries.deinit(vm.a);
        var breaks: std.ArrayList(seg.words.Boundary) = .empty;
        defer breaks.deinit(vm.a);
        var base: usize = 0;
        var start: usize = 0;
        const str = value.bytes();
        while (start < str.len) {
            breaks.clearRetainingCapacity();
            if (is_word) {
                const span = seg.nextIntl(str, start, .word);
                const part = str[start..span.end];
                const status = V.int(@backingInt(span.rule));
                if (span.dictionary and span.units > 1) try seg.words.interior(vm.a, part, true, vm.options.dialect.d8, &breaks);
                for (breaks.items) |br| try boundaries.appendSlice(vm.a, &.{ V.int(base + br.units), status });
                base += span.units;
                try boundaries.appendSlice(vm.a, &.{ V.int(base), status });
                start = span.end;
            } else {
                const entry = it.next(str) orelse break;
                if (entry.units > base + 1) try seg.words.interior(vm.a, str[start..entry.end], false, vm.options.dialect.d8, &breaks);
                for (breaks.items) |br| try boundaries.append(vm.a, V.int(base + br.units));
                const pos: i64 = @intCast(entry.units);
                try boundaries.append(vm.a, V.int(if (entry.hard) -pos else pos));
                base = entry.units;
                start = entry.end;
            }
        }
        try obj.itemList().ensureTotalCapacity(vm.heap.payloadAllocator(), keys.len + boundaries.items.len);
        obj.itemList().shrinkRetainingCapacity(keys.len);
        obj.itemList().appendSliceAssumeCapacity(boundaries.items);
    }
    s.input = value;
    reset(s);
    return V.undef;
}

fn advance(obj: *Object) V {
    const s = obj.data.intl;
    const kind = s.str("type");
    const input = s.input.bytes();
    var status: seg.Status = .none;
    if (eq(kind, "word")) {
        const i = keys.len + 2 * s.cursor;
        if (i >= obj.itemSlice().len) return V.int(-1);
        s.extra = obj.itemSlice()[i];
        s.bound = obj.itemSlice()[i + 1];
        s.cursor += 1;
        return s.extra;
    } else if (eq(kind, "line")) {
        if (s.cursor + keys.len >= obj.itemSlice().len) return V.int(-1);
        const pos = obj.itemSlice()[s.cursor + keys.len].asNum();
        if (pos < 0) status = .number;
        s.cursor += 1;
        s.extra = V.num(@abs(pos));
    } else {
        if (s.cursor >= input.len) return V.int(-1);
        const mode: seg.Mode = if (eq(kind, "character")) .grapheme else .sentence;
        const span = seg.nextIntl(input, s.cursor, mode);
        status = span.rule;
        s.cursor = span.end;
        s.extra = V.num(s.extra.asNum() + @as(f64, @floatFromInt(span.units)));
    }
    s.bound = V.int(@backingInt(status));
    return s.extra;
}

pub fn invoke(vm: *VM, obj: *Object, callee: V, input: V) Error!V {
    const s = obj.data.intl;
    const methods = obj.itemSlice();
    if (callee.is(methods[0])) return adopt(vm, obj, input);
    if (callee.is(methods[1])) {
        reset(s);
        return V.zero;
    }
    if (callee.is(methods[2])) return advance(obj);
    if (callee.is(methods[3])) return s.extra;
    const status: seg.Status = @fromBackingInt(@intFromFloat(s.bound.asNum()));
    return vm.str(@tagName(status));
}
