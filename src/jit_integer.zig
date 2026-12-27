//! Lower integer recurrences without repeated Number conversions. The pass
//! requires a bounded unit-step loop, checked integer inputs, and an explicit
//! 32-bit operation on each carried result. Bounds on intermediate magnitudes
//! prove the original additions and products are exact in binary64. Their
//! low 32 bits may then be computed directly in a general-purpose register.
const std = @import("std");
const bc = @import("bytecode.zig");
const loop = @import("jit_loop.zig");
const invalid = 255;
const max_word = std.math.maxInt(u32);
const max_exact = 1 << 53;
const temp_slots = 4;
pub const index_slot = temp_slots;
pub const limit_slot = temp_slots + 1;
pub const Operand = union(enum) { slot: u8, imm: u32 };

fn wordResult(op: bc.Op) bool {
    return switch (op) {
        .band, .bor, .bxor, .bnot, .shl, .shr, .ushr => true,
        else => false,
    };
}

pub const Plan = struct {
    source: *const loop.Plan,
    slots: [loop.max_nodes]u8 = @splat(invalid),
    unsigned: [loop.max_nodes]bool = @splat(false),
    step: u8,
    inclusive: bool,
    limit: u8,

    pub fn analyze(p: *const loop.Plan) ?Plan {
        if (!p.counted or p.num_fields != 0 or p.num_calls != 0 or p.num_regions != 0) return null;
        const test_node = p.nodes[p.comparison];
        const count = test_node.left;
        const bound = test_node.right;
        const step = p.nodes[count].next;
        var result = Plan{ .source = p, .step = step, .limit = bound, .inclusive = test_node.op == .le };
        var use_step = false;
        var useful = false;
        var ranges: [loop.max_nodes]u64 = undefined;
        var free: [temp_slots]u8 = @splat(0);
        result.slots[count] = index_slot;
        result.slots[bound] = limit_slot;
        for (p.nodes[0..p.len], 0..) |n, i| {
            if (n.left == step or n.right == step) use_step = true;
            if (i == p.comparison) continue;
            if (n.op == .read_local) {
                if (i == count or i == bound) result.unsigned[i] = true else {
                    if (n.next != invalid) {
                        const op = p.nodes[n.next].op;
                        if (!wordResult(op)) return null;
                        result.unsigned[i] = op == .ushr;
                    }
                    const slot = std.mem.findScalar(u8, &free, 0) orelse return null;
                    free[slot] = invalid;
                    result.slots[i] = @intCast(slot);
                }
                ranges[i] = if (result.unsigned[i]) max_word else 1 << 31;
                continue;
            }
            if (n.op == .constant) {
                const x = n.value.asNum();
                if (!(@abs(x) <= max_word and @trunc(x) == x)) return null;
                if (i == bound and (x < 0 or (result.inclusive and x == max_word))) return null;
                ranges[i] = @intFromFloat(@abs(x));
                continue;
            }
            if (n.left == invalid or n.right == invalid) return null;
            const x = ranges[n.left];
            const y = ranges[n.right];
            ranges[i] = switch (n.op) {
                .add, .sub => x + y,
                .neg => x,
                .mul => x *| y,
                else => blk: {
                    if (!wordResult(n.op)) return null;
                    useful = true;
                    break :blk if (n.op == .ushr) max_word else 1 << 31;
                },
            };
            if (ranges[i] > max_exact) return null;
        }
        if (!useful) return null;
        for (p.nodes[0..p.len], 0..) |n, i| {
            if (i == p.comparison or n.left == invalid or n.last == 0 or (i == step and !use_step)) continue;
            const lhs = result.slots[n.left];
            if (lhs < temp_slots and free[lhs] == i) {
                result.slots[i] = lhs;
            } else {
                for (free, 0..) |end, j| {
                    if (end <= i and result.slots[n.right] != j) {
                        result.slots[i] = @intCast(j);
                        break;
                    }
                } else return null;
            }
            free[result.slots[i]] = n.last;
        }
        return result;
    }

    fn operand(p: *const Plan, i: u8) Operand {
        const n = p.source.nodes[i];
        if (n.op == .constant) return .{ .imm = @import("text.zig").toUint32(n.value.asNum()) };
        return .{ .slot = p.slots[i] };
    }

    pub fn emit(p: *const Plan, backend: anytype) !void {
        const src = p.source;
        var guards: std.ArrayList(u32) = .empty;
        try backend.integerStart(&guards);
        for (src.nodes[0..src.len], 0..) |n, i| {
            if (n.op == .read_local) {
                try backend.integerInput(p.slots[i], n.reg, p.unsigned[i], &guards);
            } else if (i == p.limit) try backend.integerMove(limit_slot, p.operand(p.limit));
        }
        // An empty loop must preserve the exact initial bit pattern (-0).
        try backend.integerCheck(p.inclusive, src.tail + 1, &guards);
        const head = backend.position();
        for (src.nodes[0..src.len], 0..) |n, i| {
            if (n.left == invalid or p.slots[i] == invalid) continue;
            try backend.integerInstruction(n.op, p.slots[i], p.operand(n.left), p.operand(n.right));
        }
        for (src.nodes[0..src.len], 0..) |n, i| {
            if (n.next == invalid or n.next == p.step) continue;
            // Every feedback edge consumes a bitwise result in a temporary
            // slot, so none of these moves can destroy a later source.
            try backend.integerMove(p.slots[i], p.operand(n.next));
        }
        try backend.integerBackedge(p.inclusive, head);
        for (src.nodes[0..src.len], 0..) |n, i| {
            if (n.next != invalid) try backend.integerSpill(p.slots[i], n.reg, p.unsigned[i]);
        }
        try backend.jumpTo(src.tail + 1);
        for (guards.items) |at| backend.recursivePatch(at, backend.position());
    }
};
