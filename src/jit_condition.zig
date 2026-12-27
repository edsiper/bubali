//! Keep the intermediates of a numeric condition in native registers.
//! Typed reads can fail on detachment, changing receiver type or index
//! conversion. Delay all observable local writes until the last guard.
//! A miss falls through to the ordinary lowering of the entire expression.
const std = @import("std");
const bc = @import("bytecode.zig");
const loop = @import("jit_loop.zig");
const Index = bc.Index;
const invalid = 255;
const max_regs = 256;
const first_slot = 2; // Slots zero and one are scratch for indexed reads.
const capacity = loop.max_slots - first_slot;
const Store = struct { reg: Index, value: u8 };

pub const Plan = struct {
    nodes: [capacity]loop.Node = undefined,
    kinds: [capacity]bc.Indexed = @splat(.dense),
    count: u8 = 0,
    stores: [4]Store = undefined,
    writes: u8 = 0,
    reads: u8 = 0,
    op: bc.Op = undefined,
    left: u8 = invalid,
    right: u8 = invalid,
    branch: Index,
    target: Index,
    on_true: bool,

    fn add(p: *Plan, item: loop.Node) ?u8 {
        if (p.count == capacity) return null;
        const id = p.count;
        p.nodes[id] = item;
        p.nodes[id].slot = first_slot + id;
        p.count += 1;
        return id;
    }

    fn number(p: *Plan, id: u8) ?u8 {
        if (id == invalid or p.kinds[id] != .dense and p.nodes[id].op == .read_local) return null;
        p.nodes[id].must_be_number = true;
        return id;
    }

    pub fn analyze(code: *const bc.Code, pc: Index) ?Plan {
        const branch = code.insts[pc];
        if (branch.op != .if_true and branch.op != .if_false) return null;
        if (branch.c != 1 or branch.d == 0 or branch.e < 3 or code.regs > max_regs) return null;
        const start = branch.d - 1;
        const scratch = branch.e;
        if (pc < start + 5 or pc - start > 40 or pc + 1 >= code.insts.len) return null;
        const cmp = code.insts[pc - 1];
        if (cmp.a != branch.a or cmp.a < scratch) return null;
        switch (cmp.op) {
            .lt, .le, .gt, .ge, .eq, .ne, .strict_eq, .strict_ne => {},
            else => return null,
        }
        var typed = false;
        for (code.insts[start .. pc - 1]) |ins| {
            if (ins.op == .get and ins.indexed != .dense) typed = true;
        }
        if (!typed) return null;
        var p = Plan{ .branch = pc, .target = branch.b, .on_true = branch.op == .if_true, .op = cmp.op };
        var values: [max_regs]u8 = @splat(invalid);
        var i = start;
        while (i < pc - 1) : (i += 1) {
            const ins = code.insts[i];
            const dst = ins.a;
            if (dst >= code.regs or (dst < scratch and ins.op != .write_local)) return null;
            values[dst] = switch (ins.op) {
                .read_local => blk: {
                    const src = ins.b;
                    if (src >= scratch or code.isBoxed(src)) return null;
                    if (values[src] == invalid) values[src] = p.add(.{ .op = .read_local, .reg = src }) orelse return null;
                    break :blk values[src];
                },
                .constant => blk: {
                    const value = code.constants[ins.b];
                    if (!value.isNumber()) return null;
                    break :blk p.add(.{ .op = .constant, .value = value }) orelse return null;
                },
                .move => if (values[ins.b] != invalid) values[ins.b] else return null,
                .to_numeric, .pos => p.number(values[ins.b]) orelse return null,
                .add, .sub, .mul, .div, .band, .bor, .bxor, .shl, .shr, .ushr => p.add(.{
                    .op = ins.op,
                    .left = p.number(values[ins.b]) orelse return null,
                    .right = p.number(values[ins.c]) orelse return null,
                }) orelse return null,
                .inc, .dec, .neg, .bnot => p.add(.{
                    .op = ins.op,
                    .left = p.number(values[ins.b]) orelse return null,
                }) orelse return null,
                .write_local => blk: {
                    // Both operands must already be numeric. Guarding the
                    // old value also rules out a binding still in its TDZ.
                    // A later guard may fail, so publish only at the end.
                    if (dst < 3 or dst >= scratch or code.isBoxed(dst) or p.writes == p.stores.len) return null;
                    const id = p.number(values[ins.b]) orelse return null;
                    _ = p.number(values[dst]) orelse return null;
                    p.stores[p.writes] = .{ .reg = dst, .value = id };
                    p.writes += 1;
                    break :blk id;
                },
                .index_key => {
                    i += 1;
                    const get = code.insts[i];
                    if (get.op != .get or get.e != 0 or get.d != bc.none or get.indexed == .dense or
                        get.b != ins.c or get.c != dst or get.b == dst or get.a < scratch) return null;
                    const receiver = values[get.b];
                    const key = p.number(values[ins.b]) orelse return null;
                    if (receiver == invalid or p.nodes[receiver].op != .read_local or p.nodes[receiver].must_be_number) return null;
                    p.kinds[receiver] = get.indexed;
                    const id = p.add(.{ .op = .get, .left = key, .reg = p.nodes[receiver].reg }) orelse return null;
                    p.kinds[id] = get.indexed;
                    p.reads += 1;
                    values[dst] = invalid;
                    values[get.a] = id;
                    continue;
                },
                else => return null,
            };
        }
        p.left = p.number(values[cmp.b]) orelse return null;
        p.right = p.number(values[cmp.c]) orelse return null;
        return p;
    }

    pub fn emit(p: *const Plan, as: anytype) !void {
        var guards: std.ArrayList(u32) = .empty;
        // The two integer registers holding a validated view and its
        // byte base stay live through floating-point operations. An
        // integer conversion may use them as scratch on either backend.
        var view: Index = bc.none;
        var kind: bc.Indexed = .dense;
        for (p.nodes[0..p.count], 0..) |node, i| {
            switch (node.op) {
                .band, .bor, .bxor, .bnot, .shl, .shr, .ushr => view = bc.none,
                else => {},
            }
            switch (node.op) {
                .read_local => {
                    if (p.kinds[i] != .dense) continue;
                    try guards.append(as.allocator, try as.guard(node.reg));
                    try as.spillLoad(0, node, node.slot);
                },
                .constant => try as.recursiveConstant(node.slot, node.value),
                .get => {
                    const same_view = view == node.reg and kind == p.kinds[i];
                    try as.typedConditionRead(node.reg, p.kinds[i], p.nodes[node.left].slot, node.slot, same_view, &guards);
                    view = node.reg;
                    kind = p.kinds[i];
                },
                .band, .bor, .bxor, .shl, .shr, .ushr => try as.scalar(node, p.nodes[node.left], p.nodes[node.right]),
                else => try as.recursiveOp(node.op, node.slot, p.nodes[node.left].slot, if (node.right == invalid) 15 else p.nodes[node.right].slot),
            }
        }
        for (p.stores[0..p.writes]) |store| try as.spillPublish(store.reg, p.nodes[store.value].slot);
        try as.typedConditionHit(p.reads);
        const taken = try as.recursiveBranch(p.op, p.nodes[p.left].slot, p.nodes[p.right].slot, p.on_true);
        try as.jumpTo(p.branch + 1);
        as.resolveCall(taken);
        try as.jumpTo(p.target);
        for (guards.items) |at| as.resolveCall(at);
    }
};
