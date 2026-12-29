//! Array methods that move a range of indexed data. An access that can
//! execute JavaScript or reject a write must use the ordinary algorithm
//! from its first step. Never fall back after modifying the receiver.
const std = @import("std");
const rt = @import("vm.zig");
const mem = @import("heap.zig");
const bc = @import("bytecode.zig");
const copy = @import("array_copy.zig");
const ops = @import("operations.zig");
const VM = rt.Engine;
const Object = mem.Object;
const V = bc.Value;
const Kind = bc.Intrinsic;
const arg = @import("builtins.zig").arg;

/// Non-reentrant array operations on the evaluated arguments of an
/// inlined call. A miss returns before invoking JS or changing an input.
pub const Inline = struct {
    const recovery = @import("jit_resume.zig");
    kind: Kind,
    receiver: recovery.Source,
    arguments: recovery.Inputs,
    count: u8,

    fn invoke(plan: *const Inline, f: *rt.Frame, spills: [*]const V) rt.Error!?V {
        const recv = plan.receiver.read(f, spills);
        var scratch: [recovery.max_regs]V = undefined;
        const args = plan.arguments.read(f, spills, scratch[0..plan.count]);
        switch (plan.kind) {
            inline .array_slice, .array_concat, .array_from => |kind| return copy.apply(kind, f, recv, args),
            .array_with, .array_toReversed, .array_toSpliced, .array_shift, .array_unshift, .array_splice, .array_reverse, .array_fill, .array_copyWithin => {},
            else => unreachable,
        }
        if (f.vm.needsSafepoint()) return null;
        const value = (try apply(f.vm, plan.kind, recv, args)) orelse return null;
        f.needs_poll = true;
        if (f.vm.options.inline_counters) f.vm.stats.array_moves += 1;
        return value;
    }

    pub fn commit(f: *rt.Frame, plan: *const Inline, spills: [*]const V) callconv(.c) u64 {
        const value = plan.invoke(f, spills) catch |err| {
            f.failure = err;
            return V.empty.bits;
        };
        return (value orelse V.empty).bits;
    }
};

pub fn classify(name: []const u8) ?Kind {
    inline for ([_]Kind{
        .array_shift,      .array_unshift, .array_reverse,    .array_fill,
        .array_copyWithin, .array_with,    .array_toReversed, .array_splice,
        .array_toSpliced,
    }) |kind| {
        if (@import("text.zig").eq(name, @tagName(kind)["array_".len..])) return kind;
    }
    return null;
}

fn item(v: V) V {
    return if (v.is(V.empty)) V.undef else v;
}

fn dense(dest: []V, src: []const V) void {
    for (dest, src) |*out, in| out.* = item(in);
}

fn fresh(vm: *VM, size: usize) rt.Error!*Object {
    const out = Object.from(try vm.arrayWithCapacity(&.{}, size));
    out.itemList().items.len = size;
    out.data.array.length = @intCast(size);
    return out;
}

// Replace one interval. The unmaterialized suffix after items.len is all
// holes. Moving the front of a sparse array never has to allocate them.
fn replace(vm: *VM, a: *Object, start: usize, count: usize, insert: []const V) rt.Error!void {
    const old = a.itemSlice().len;
    const end = @min(old, start + count);
    const used = start + insert.len + (old - end);
    try a.writableElements(&vm.heap, used);
    const data = a.itemList().allocatedSlice();
    @memmove(data[start + insert.len .. used], data[end..old]);
    @memcpy(data[start..][0..insert.len], insert);
    if (vm.options.dialect.native_syntax) for (insert) |v| a.observeElement(v);
    a.itemList().items.len = used;
    a.data.array.length = @intCast(a.indexedLength() - count + insert.len);
}

fn splice(vm: *VM, a: *Object, args: []const V, by_copy: bool) rt.Error!?V {
    if (!by_copy and !vm.protectors.array_species) return null;
    const len = a.itemSlice().len;
    const start = copy.index(arg(args, 0), len, 0) orelse return null;
    const count = if (args.len == 0) 0 else if (args.len == 1) len - start else blk: {
        if (args[1].is(V.undef)) break :blk @as(usize, 0);
        if (!args[1].isNumber()) return null;
        const n = ops.integer(args[1].asNum());
        break :blk @as(usize, @intFromFloat(@min(@max(n, 0), @as(f64, @floatFromInt(len - start)))));
    };
    const insert = args[@min(2, args.len)..];
    if (insert.len > std.math.maxInt(u32) - (len - count)) return null;
    const data = a.itemSlice();
    if (by_copy) {
        const out = try fresh(vm, len - count + insert.len);
        const result = out.itemSlice();
        dense(result[0..start], data[0..start]);
        @memcpy(result[start..][0..insert.len], insert);
        dense(result[start + insert.len ..], data[start + count ..]);
        if (vm.options.dialect.native_syntax and result.len != 0) {
            if (a.array_flags.had_holes) {
                out.observeLiteral(result);
            } else {
                out.array_flags.profile = a.elementProfile();
                for (insert) |v| out.array_flags.profile = if (v.is(V.undef)) .object else out.array_flags.profile.include(v);
            }
        }
        return out.valueOf();
    }
    const removed = try vm.array(data[start..][0..count]);
    // In native-syntax mode the representation of both arrays is
    // observable even when splice deletes the last double or object.
    // Keep the normal JS path proportional to the moved interval.
    if (vm.options.dialect.native_syntax) {
        const profile = a.elementProfile().observe(insert);
        a.array_flags.profile = profile;
        Object.from(removed).array_flags.profile = profile;
        Object.from(removed).array_flags.had_holes = a.array_flags.had_holes;
    }
    try replace(vm, a, start, count, insert);
    return removed;
}

fn overlap(a: []const V, b: []const V) bool {
    const x = @intFromPtr(a.ptr);
    const y = @intFromPtr(b.ptr);
    return x < y + b.len * @sizeOf(V) and y < x + a.len * @sizeOf(V);
}

pub fn apply(vm: *VM, kind: Kind, value: V, args: []const V) rt.Error!?V {
    if (!vm.canSkipBuiltin()) return null;
    const a = copy.direct(vm, value) orelse return null;
    const len: usize = a.indexedLength();
    const by_copy = kind == .array_with or kind == .array_toReversed or kind == .array_toSpliced;
    if (!by_copy and (!a.flags.extensible or !a.array_flags.length_writable or a.array_flags.sealed or a.array_flags.frozen)) return null;

    // Arguments normally come from the register stack. The embedding
    // can also supply the receiver's own element storage as an argument list.
    if (!by_copy and args.len != 0 and a.itemSlice().len != 0 and
        overlap(args, a.itemSlice())) return null;
    if (kind == .array_shift) {
        if (len == 0) return V.undef;
        const first = if (a.itemSlice().len == 0) V.undef else item(a.itemSlice()[0]);
        try replace(vm, a, 0, 1, &.{});
        return first;
    }
    if (kind == .array_unshift) {
        if (args.len > std.math.maxInt(u32) - len) return null;
        if (args.len != 0) try replace(vm, a, 0, 0, args);
        return V.int(a.indexedLength());
    }
    if (a.itemSlice().len != len) return null;
    switch (kind) {
        .array_splice, .array_toSpliced => return splice(vm, a, args, by_copy),
        .array_toReversed => {
            const out = try fresh(vm, len);
            for (a.itemSlice(), 0..) |v, i| out.itemSlice()[len - 1 - i] = item(v);
            if (vm.options.dialect.native_syntax and len != 0) out.array_flags.profile = if (a.array_flags.had_holes) .object else a.elementProfile();
            return out.valueOf();
        },
        .array_with => {
            const pos = arg(args, 0);
            var i = if (pos.is(V.undef)) @as(f64, 0) else if (pos.isNumber()) ops.integer(pos.asNum()) else return null;
            const n: f64 = @floatFromInt(len);
            if (i < 0) i += n;
            if (i < 0 or i >= n) return null;
            const out = try fresh(vm, len);
            dense(out.itemSlice(), a.itemSlice());
            out.itemSlice()[@intFromFloat(i)] = arg(args, 1);
            if (vm.options.dialect.native_syntax) {
                if (!a.array_flags.had_holes) out.array_flags.profile = a.elementProfile();
                out.observeLiteral(out.itemSlice());
            }
            return out.valueOf();
        },
        .array_reverse => {
            try a.writableElements(&vm.heap, len);
            std.mem.reverse(V, a.itemSlice());
        },
        .array_fill, .array_copyWithin => {
            const start = copy.index(arg(args, 1), len, 0) orelse return null;
            const end = copy.index(arg(args, 2), len, len) orelse return null;
            if (kind == .array_fill) {
                if (end <= start) return value;
                try a.writableElements(&vm.heap, len);
                @memset(a.itemSlice()[start..end], arg(args, 0));
                if (vm.options.dialect.native_syntax) a.observeElement(arg(args, 0));
            } else {
                const target = copy.index(arg(args, 0), len, 0) orelse return null;
                const n = @min(end -| start, len - target);
                if (n == 0) return value;
                try a.writableElements(&vm.heap, len);
                const data = a.itemSlice();
                @memmove(data[target..][0..n], data[start..][0..n]);
            }
        },
        else => unreachable,
    }
    return value;
}
