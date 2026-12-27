//! Split a loop by the low bit of a unit-stride induction variable. Each
//! half has a constant predicate, so conditional receivers and their stores
//! reduce to ordinary scalar data flow. Keep the original order of all
//! floating point operations, including loop-carried reductions.
const loop = @import("jit_loop.zig");
const invalid = 255;

fn parity(src: *const loop.Plan, id: u8, index: u8) bool {
    const node = src.nodes[id];
    if (node.left != index or node.right == invalid) return false;
    const mask = src.nodes[node.right];
    if (mask.op != .constant) return false;
    return switch (node.op) {
        .band => mask.value.asNum() == 1,
        .mod => src.counter_mod and @abs(mask.value.asNum()) == 2,
        else => false,
    };
}

fn choose(src: *const loop.Plan, pred: loop.Node, index: u8, odd: bool) ?bool {
    const x: f64 = if (odd) 1 else 0;
    const a = src.nodes[pred.left];
    const b = src.nodes[pred.right];
    const left = if (a.op == .constant) a.value.asNum() else if (parity(src, pred.left, index)) x else return null;
    const right = if (b.op == .constant) b.value.asNum() else if (parity(src, pred.right, index)) x else return null;
    return switch (pred.op) {
        .not => left != 0, // A truth test, the arms already encode any inversion.
        .eq, .strict_eq => left == right,
        .ne, .strict_ne => left != right,
        .lt => left < right,
        .le => left <= right,
        .gt => left > right,
        .ge => left >= right,
        else => null,
    };
}

// Recalculate live ranges. A selected operand can outlive its original
// merge, so reusing the old temporary allocation would clobber values.
fn specialize(dst: *loop.Plan, src: *const loop.Plan, index: u8, odd: bool) bool {
    var alias: [loop.max_nodes]u8 = undefined;
    dst.len = src.len;
    for (src.nodes[0..src.len], 0..) |n, i| {
        alias[i] = @intCast(i);
        const d = &dst.nodes[i];
        d.* = n;
        d.last = 0;
        d.slot = invalid;
        if (n.left != invalid) d.left = alias[n.left];
        if (n.right != invalid) d.right = alias[n.right];
        if (n.op == .if_true and !n.projected and n.last != 0) {
            const yes = choose(src, src.nodes[n.reg], index, odd) orelse return false;
            alias[i] = if (yes) d.left else d.right;
        }
    }
    for (dst.nodes[0..dst.len], 0..) |*d, i| {
        if (d.next == invalid) continue;
        d.next = alias[d.next];
        if (d.next == i) {
            d.next = invalid;
            continue;
        }
        dst.nodes[d.next].last = dst.len;
    }
    var i = dst.len;
    while (i > 0) {
        i -= 1;
        const d = dst.nodes[i];
        if (d.last == 0 or d.pinned()) continue;
        switch (d.op) {
            .add, .sub, .mul, .div, .neg => {},
            else => return false,
        }
        dst.nodes[d.left].last = @max(dst.nodes[d.left].last, i);
        dst.nodes[d.right].last = @max(dst.nodes[d.right].last, i);
    }
    // The inputs still occupy the original slots, in the same order.
    return dst.allocate();
}

fn body(lane: *const loop.Plan, backend: anytype) !void {
    for (lane.nodes[0..lane.len]) |n| {
        if (n.last == 0 or n.pinned()) continue;
        try backend.scalar(n, lane.nodes[n.left], lane.nodes[n.right]);
    }
    try lane.carry(backend);
}

pub fn emit(src: *const loop.Plan, backend: anytype, stats: u32) !void {
    if (!src.counted or src.num_regions != 0 or src.num_calls != 0 or src.spilled or
        src.comparison == invalid or src.has_members or src.output != null) return;
    const index = src.nodes[src.comparison].left;
    for (src.nodes[0..src.len]) |n| {
        if (n.op == .if_true and !n.projected and n.last != 0) break;
    } else return;

    var even: loop.Plan = .{};
    var odd: loop.Plan = .{};
    if (!specialize(&even, src, index, false) or !specialize(&odd, src, index, true)) return;

    // The first iteration can be odd on entry from the baseline JIT.
    // Range failures fall through to the original scalar loop. On success
    // its first test exits immediately and commits locals and fields.
    var skip: [5]u32 = undefined;
    const enter_odd = try backend.unrollStart(src, &skip);
    const head = backend.position();
    try body(&even, backend);
    const done = try backend.unrollStep(null);
    backend.recursivePatch(enter_odd, backend.position());
    try body(&odd, backend);
    _ = try backend.unrollStep(head);
    backend.recursivePatch(done, backend.position());
    try backend.unrollStats(stats, src.field_accesses);
    for (skip[if (src.counter()) @as(usize, 4) else 0..]) |at| backend.recursivePatch(at, backend.position());
}
