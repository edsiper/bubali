//! A second allocation pass for numeric loops with more live values
//! than FP registers. Counters and recurrences stay in registers. Spill
//! only computed values to the native stack. Constants and invariants can
//! always be rematerialized because this path never calls JavaScript.
//!
//! A write-only local gets its new value at the backedge after all guards
//! have succeeded. On a side exit its frame slot therefore still holds
//! the result of the previous complete iteration.
const std = @import("std");
const loop = @import("jit_loop.zig");
const Plan = loop.Plan;
const Node = loop.Node;
const none = 255;
const permanent = 11; // slots 11..14 are work registers; 15 is for moves

pub fn allocate(p: *Plan) bool {
    if (p.num_regions == 0 or p.has_members or p.bigint_only or p.num_calls != 0 or !p.counted or p.accesses > 127) return false;
    for (p.fields[0..p.num_fields]) |f| if (f.write) return false;
    const test_node = p.nodes[p.comparison];
    var free: [permanent]u8 = @splat(0);
    var weights: [loop.max_nodes]u8 = @splat(0);
    var pinned: usize = 0;
    for (p.nodes[0..p.len], 0..) |*n, i| {
        n.slot = none;
        switch (n.op) {
            .mod => if (p.divisor(i) == null) return false,
            .call, .pow, .bigint, .argument => return false,
            else => {},
        }
        if (n.left != none) weights[n.left] +|= 1;
        if (n.right != none) weights[n.right] +|= 1;
        if (n.next != none) weights[n.next] +|= 1;
        if (i == test_node.left or i == test_node.right or (n.next != none and n.last != 0)) {
            if (pinned == permanent or !n.pinned()) return false;
            n.slot = @intCast(pinned);
            free[pinned] = none;
            pinned += 1;
        }
    }
    // Keep several registers for short-lived results. Prefer a frequently
    // used constant or a captured scalar over a local used just once.
    while (pinned < permanent - 6) {
        var best: ?usize = null;
        var score: usize = 0;
        for (p.nodes[0..p.len], 0..) |n, i| {
            if (n.slot != none or n.next != none or !n.pinned()) continue;
            const cost: usize = if (n.op == .read_local) 1 else 2;
            const benefit = cost * weights[i];
            if (benefit > score) {
                best = i;
                score = benefit;
            }
        }
        const index = best orelse break;
        p.nodes[index].slot = @intCast(pinned);
        free[pinned] = none;
        pinned += 1;
    }
    // Linear scan with eviction of the value used farthest in the
    // future. The completed allocation is used to generate all loads and
    // stores, so an eviction applies from the value's definition.
    var owner: [permanent]u8 = undefined;
    for (p.nodes[0..p.len], 0..) |*n, i| {
        if (n.left == none or i == p.comparison or n.last == 0) continue;
        const x = p.nodes[n.left].slot;
        const y = p.nodes[n.right].slot;
        var chosen: ?usize = null;
        if (x != none and free[x] == i) chosen = x else {
            var latest = n.last;
            for (free[pinned..], pinned..) |end, j| {
                if (j == y) continue;
                if (end <= i) {
                    chosen = j;
                    break;
                }
                if (end > latest) {
                    latest = end;
                    chosen = j;
                }
            }
        }
        if (chosen) |slot| {
            if (free[slot] > i) p.nodes[owner[slot]].slot = none;
            n.slot = @intCast(slot);
            owner[slot] = @intCast(i);
            free[slot] = n.last;
        }
    }
    p.spilled = true;
    return true;
}

pub fn bytes(p: *const Plan) u32 {
    if (!p.spilled) return 0;
    var size: u32 = 0;
    for (p.nodes[0..p.len], 0..) |n, i| {
        if (n.slot == none and n.left != none and n.last != 0) size = @intCast((i + 1) * 8);
    }
    return std.mem.alignForward(u32, size, 16);
}

pub fn load(p: *const Plan, as: anytype, id: u8, scratch: u8) !u8 {
    const src = p.nodes[id];
    if (!p.spilled or src.slot != none) return src.slot;
    try as.spillLoad(id, src, scratch);
    return scratch;
}

pub const Op = struct {
    node: Node,
    left: Node,
    right: Node,

    pub fn prepare(p: *const Plan, as: anytype, i: usize) !Op {
        const n = p.nodes[i];
        var op = Op{ .node = n, .left = p.nodes[n.left], .right = p.nodes[n.right] };
        if (p.spilled) {
            if (n.op == .get or n.op == .set) {
                if (p.regions[n.reg].dynamic) op.left.slot = try load(p, as, n.left, 11);
                if (n.op == .set) op.right.slot = try load(p, as, n.right, 12);
            } else if (n.last != 0 or i == p.comparison) {
                op.left.slot = try load(p, as, n.left, 11);
                op.right.slot = try load(p, as, n.right, 12);
            }
            if (n.slot == none) op.node.slot = 11;
        }
        return op;
    }

    /// Test the invariant independently of the carried sum. Only bypass
    /// multiplication by exactly +1. Preserve operand order for every
    /// other factor and use the normal spill path for either result.
    pub fn scalar(op: *const Op, p: *const Plan, as: anytype) !void {
        if (op.node.op == .mul and p.num_regions != 0 and p.comparison != none) {
            const left = op.left.op == .read_local;
            const factor = if (left) op.left else op.right;
            if (factor.op == .read_local and factor.next == none and
                p.runningSum(if (left) op.node.right else op.node.left))
            {
                const multiply = try as.nonUnit(factor.slot);
                try as.moveFloat(op.node.slot, if (left) op.right.slot else op.left.slot);
                const done = try as.decisionJump();
                as.resolveCall(multiply);
                try as.scalar(op.node, op.left, op.right);
                as.resolveCall(done);
                return;
            }
        }
        try as.scalar(op.node, op.left, op.right);
    }

    pub fn save(op: *const Op, p: *const Plan, as: anytype, i: usize) !void {
        if (p.spilled and p.nodes[i].slot == none and op.node.last != 0)
            try as.spillSave(@intCast(i), op.node.slot);
    }
};

pub fn carry(p: *const Plan, as: anytype) !void {
    if (p.spilled) {
        for (p.nodes[0..p.len]) |n| {
            if (n.next == none or n.slot != none) continue;
            std.debug.assert(n.op == .read_local and n.last == 0);
            try as.spillPublish(n.reg, try load(p, as, n.next, 11));
        }
    }
    try p.carry(as);
    if (p.spilled) {
        // Do this last. A register with a spilled successor may itself
        // be the source of another parallel move.
        for (p.nodes[0..p.len]) |n| {
            if (n.next == none or n.slot == none or p.nodes[n.next].slot != none) continue;
            try as.spillLoad(n.next, p.nodes[n.next], n.slot);
        }
    }
}
