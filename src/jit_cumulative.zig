//! Prefix sums of integer views. The recurrence must explicitly narrow
//! both sums to 32 bits on every iteration. Input words and intermediate
//! addition results are then exact JS Numbers, including on wraparound.
const std = @import("std");
const bc = @import("bytecode.zig");
const loop = @import("jit_loop.zig");
const vm = @import("vm.zig");
const Object = @import("heap.zig").Object;
const V = bc.Value;
const invalid = 255;

pub const Hook = *const fn (*anyopaque, u64) callconv(.c) bc.Status;
const Update = struct {
    local: u8,
    add: u8,
    other: u8,
    result: u8,
    unsigned: bool,

    fn read(p: *const loop.Plan, id: u8) ?Update {
        const local = p.nodes[id];
        if (local.next == invalid or local.reg > 255) return null;
        const cast = p.nodes[local.next];
        switch (cast.op) {
            .bor, .bxor, .shl, .shr, .ushr => {},
            else => return null,
        }
        const zero = p.nodes[cast.right];
        if (zero.op != .constant or !zero.value.is(V.zero)) return null;
        const add = p.nodes[cast.left];
        if (add.op != .add or (add.left != id and add.right != id)) return null;
        return .{
            .local = @intCast(local.reg),
            .add = cast.left,
            .other = if (add.left == id) add.right else add.left,
            .result = local.next,
            .unsigned = cast.op == .ushr,
        };
    }
};

/// Register numbers are small in the loop compiler. Carry the complete
/// descriptor in one immediate, without an extra heap allocation.
pub const Program = packed struct(u64) {
    data: u8,
    index: u8,
    limit: u27,
    total: u8,
    prefix: u8,
    unsigned_total: bool,
    unsigned_prefix: bool,
    bound: Bound,
    inclusive: bool,
    const Bound = enum(u2) { countdown, local, constant, length };

    pub fn analyze(p: *const loop.Plan) ?Program {
        if (!p.counted or p.num_regions != 1 or p.num_fields != 0 or
            p.num_calls != 0 or p.has_members or p.exit_test != invalid or p.output != null or
            p.iterator_index != 0 or p.accesses != 1) return null;
        const src = p.regions[0];
        if (src.reg > 255 or src.write or src.dynamic or src.flags.offset != 0 or src.flags.shift != .none) return null;
        const cursor = p.nodes[src.index];
        if (cursor.op != .read_local or cursor.next == invalid or cursor.reg > 255) return null;
        const advance = p.nodes[cursor.next];
        if (advance.op != .add or advance.left != src.index or p.nodes[advance.right].op != .constant or
            !p.nodes[advance.right].value.is(V.int(1))) return null;
        const cmp = p.nodes[p.comparison];
        const step = p.nodes[cmp.left].next;
        var bound: Bound = .countdown;
        var limit: u27 = 0;
        if (p.countdown != bc.none) {
            limit = @intCast(p.countdown);
        } else {
            if (src.index != cmp.left or (cmp.op != .lt and cmp.op != .le)) return null;
            const end = p.nodes[cmp.right];
            switch (end.op) {
                .read_local => {
                    if (end.next != invalid or end.reg > 255) return null;
                    bound = .local;
                    limit = @intCast(end.reg);
                },
                .constant => {
                    const n = end.value.asNum();
                    if (!(n >= 0 and n <= std.math.maxInt(u27) and @trunc(n) == n)) return null;
                    bound = .constant;
                    limit = @intFromFloat(n);
                },
                .index_key => {
                    if (cmp.right != p.length or end.reg != src.reg or cmp.op != .lt) return null;
                    bound = .length;
                },
                else => return null,
            }
        }
        var remaining: u8 = invalid;
        var get: u8 = invalid;
        var updates: [2]Update = undefined;
        var count: usize = 0;
        for (p.nodes[0..p.len], 0..) |node, i| {
            if (node.projected) return null;
            switch (node.op) {
                .array => if (node.reg != src.reg) return null,
                .get => {
                    if (node.left != src.index or node.reg != 0 or get != invalid) return null;
                    get = @intCast(i);
                },
                .read_local => {
                    if (i == cmp.left or i == cmp.right or i == src.index) continue;
                    if (node.reg == p.countdown) {
                        if (remaining != invalid or node.next == invalid) return null;
                        remaining = node.next;
                        continue;
                    }
                    if (count == updates.len) return null;
                    updates[count] = Update.read(p, @intCast(i)) orelse return null;
                    count += 1;
                },
                .constant => if (!node.value.isNumber()) return null,
                .to_key => if (bound != .length or !node.value.isString() or !std.mem.eql(u8, node.value.bytes(), "length")) return null,
                .index_key => if (i != p.length or i != cmp.right) return null,
                .lt, .le => if (i != p.comparison) return null,
                .add, .sub, .bor, .bxor, .shl, .shr, .ushr => {},
                else => return null,
            }
        }
        if ((bound == .countdown and remaining == invalid) or get == invalid or count != 2) return null;
        if (updates[0].other != get) std.mem.swap(Update, &updates[0], &updates[1]);
        const a = updates[0];
        const b = updates[1];
        if (a.other != get or b.other != a.result) return null;
        // Reject additional calculations even when the result is dead.
        // An observable operand conversion could still be required.
        for (p.nodes[0..p.len], 0..) |node, i| {
            switch (node.op) {
                .add, .sub, .bor, .bxor, .shl, .shr, .ushr => {
                    if (i != remaining and i != step and i != cursor.next and i != a.result and i != a.add and i != b.result and i != b.add) return null;
                },
                else => {},
            }
        }
        return .{
            .data = @intCast(src.reg),
            .index = @intCast(cursor.reg),
            .limit = limit,
            .bound = bound,
            .inclusive = cmp.op == .le,
            .total = a.local,
            .prefix = b.local,
            .unsigned_total = a.unsigned,
            .unsigned_prefix = b.unsigned,
        };
    }
};

const Sums = struct { total: u32, prefix: u32 };

/// In a block of W words each element contributes to the final prefix
/// W, W-1, ... 1 times. Each earlier block contributes W times per later
/// block. Accumulate by column and reduce horizontally only once.
fn accumulate(comptime T: type, bytes: []const u8, start: Sums) Sums {
    const words = std.mem.bytesAsSlice(T, bytes);
    const width = 8;
    const Lanes = @Vector(width, u32);
    const signed = @typeInfo(T).int.signedness == .signed;
    var result = start;
    var i: usize = 0;
    if (words.len >= width) {
        var totals: Lanes = @splat(0);
        var preceding: Lanes = @splat(0);
        while (i + width <= words.len) : (i += width) {
            const block: @Vector(width, T) = words[i..][0..width].*;
            const values: Lanes = if (signed) @bitCast(@as(@Vector(width, i32), block)) else block;
            preceding +%= totals;
            totals +%= values;
        }
        const weights: Lanes = .{ 8, 7, 6, 5, 4, 3, 2, 1 };
        result.prefix +%= start.total *% @as(u32, @intCast(i)) +% @reduce(.Add, preceding) *% width +% @reduce(.Add, totals *% weights);
        result.total +%= @reduce(.Add, totals);
    }
    for (words[i..]) |item| {
        result.total +%= if (signed) @bitCast(@as(i32, item)) else item;
        result.prefix +%= result.total;
    }
    return result;
}

fn word(value: V) ?u32 {
    if (!value.isNumber()) return null;
    const n = value.asNum();
    if (!(n >= std.math.minInt(i32) and n <= std.math.maxInt(u32) and n == @trunc(n))) return null;
    return @truncate(@as(u64, @bitCast(@as(i64, @intFromFloat(n)))));
}

fn index(value: V) ?u32 {
    if (!value.isNumber() or value.asNum() < 0) return null;
    return word(value);
}

fn number(n: u32, unsigned: bool) V {
    return if (unsigned) V.int(n) else V.int(@as(i32, @bitCast(n)));
}

pub fn run(ptr: *anyopaque, bits: u64) callconv(.c) bc.Status {
    const f: *vm.Frame = @ptrCast(@alignCast(ptr));
    if (f.fuel_limited or f.vm.options.profile or f.vm.needsSafepoint()) return .deopt;
    const plan: Program = @bitCast(bits);
    const regs = f.registers;
    const value = regs[plan.data];
    if (!value.isObject()) return .deopt;
    const obj = Object.from(value);
    const kind = obj.directKind();
    switch (kind) {
        .int8, .uint8, .int16, .uint16, .int32, .uint32 => {},
        else => return .deopt,
    }
    const first: usize = index(regs[plan.index]) orelse return .deopt;
    const view = obj.data.view;
    if (view.direct_buffer.detached or first >= view.direct_len) return .deopt;
    const n: usize = if (plan.bound == .countdown) index(regs[plan.limit]) orelse return .deopt else blk: {
        const limit: usize = switch (plan.bound) {
            .length => if (@import("execution.zig").directTypedLength(f, obj)) view.direct_len else return .deopt,
            .local => index(regs[plan.limit]) orelse return .deopt,
            .constant => plan.limit,
            .countdown => unreachable,
        };
        const end = limit + @as(usize, @intFromBool(plan.inclusive));
        if (end <= first) return .deopt;
        break :blk end - first;
    };
    if (n == 0 or n > 1 << 22 or n > view.direct_len - first) return .deopt;
    const initial = Sums{ .total = word(regs[plan.total]) orelse return .deopt, .prefix = word(regs[plan.prefix]) orelse return .deopt };
    const shift: u6 = @intCast(kind.scale());
    const raw = view.direct_buffer.bytes[view.offset + (first << shift) ..][0 .. n << shift];
    const result = switch (kind) {
        .uint8 => accumulate(u8, raw, initial),
        .int8 => accumulate(i8, raw, initial),
        .uint16 => accumulate(u16, raw, initial),
        .int16 => accumulate(i16, raw, initial),
        .uint32 => accumulate(u32, raw, initial),
        .int32 => accumulate(i32, raw, initial),
        else => unreachable,
    };
    regs[plan.total] = number(result.total, plan.unsigned_total);
    regs[plan.prefix] = number(result.prefix, plan.unsigned_prefix);
    regs[plan.index] = V.int(first + n);
    if (plan.bound == .countdown) regs[plan.limit] = V.zero;
    f.vm.stats.register_loop_entries += 1;
    f.vm.stats.cumulative_loops += 1;
    f.vm.stats.cumulative_elements += n;
    if (f.vm.options.inline_counters) {
        if (plan.bound == .countdown) f.vm.stats.countdown_entries += 1;
        f.vm.stats.typed_hits += n;
    }
    return .done;
}

test "cumulative sums preserve all signed widths, overflow, offsets and scalar tails" {
    var data: [412]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = @truncate(i * 137 + 117);
    inline for (.{ u8, i8, u16, i16, u32, i32 }) |T| {
        for (1..4) |offset| {
            const xs = data[offset..];
            var reference = Sums{ .total = 0xfff01234, .prefix = 0x74000037 };
            const initial = reference;
            for (0..100) |n| {
                const next = std.mem.readInt(T, xs[n * @sizeOf(T) ..][0..@sizeOf(T)], @import("builtin").cpu.arch.endian());
                reference.total +%= @truncate(@as(u64, @bitCast(@as(i64, next))));
                reference.prefix +%= reference.total;
                try std.testing.expectEqual(reference, accumulate(T, xs[0 .. (n + 1) * @sizeOf(T)], initial));
            }
        }
    }
}
