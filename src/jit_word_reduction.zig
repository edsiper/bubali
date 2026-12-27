//! Reduce an integer view or UTF-16 string into a 32-bit accumulator.
//! A carried result must have an explicit word conversion every iteration.
//! Math.imul performs its own narrowing. Plain multiplication also needs
//! a proof that its product and the following sum are exact in binary64.
const bc = @import("bytecode.zig");
const loop = @import("jit_loop.zig");
const Math = @import("math_ops.zig").Operation;
const invalid = 255;
const Plan = @This();

counter: u8,
total: u8,
kind: bc.Indexed,
op: bc.Op,
unsigned: bool,
scale: u32 = 1,
scale_after: bool = false,

fn imul(n: loop.Node) bool {
    return n.op == .call and n.reg == @backingInt(Math.imul);
}

fn integral(value: loop.Node, limit: f64) ?u32 {
    if (value.op != .constant or !value.value.isNumber()) return null;
    const x = value.value.asNum();
    if (!(@abs(x) <= limit and @trunc(x) == x)) return null;
    return @import("text.zig").toUint32(x);
}

fn coefficient(src: *const loop.Plan, id: u8, limit: f64) ?u32 {
    const n = src.nodes[id];
    if (n.op == .neg and n.left != invalid) return 0 -% (integral(src.nodes[n.left], limit) orelse return null);
    return integral(n, limit);
}

pub fn analyze(src: *const loop.Plan) ?Plan {
    if (src.exit_test != invalid or !src.counted or src.num_regions != 1 or src.num_fields != 0 or
        src.iterator_index != 0 or src.spilled or src.has_members or src.comparison == invalid or
        src.output != null or src.countdown != bc.none) return null;
    const index = src.nodes[src.comparison].left;
    const step = src.nodes[index].next;
    const region = src.regions[0];
    if (region.write or region.dynamic or region.index != index or region.flags.counter != 0 or region.precheck != .none) return null;
    switch (region.kind) {
        .uint8, .int8, .uint16, .int16, .uint32, .int32 => if (region.kinds != 0 and region.kinds != region.kind.mask()) return null,
        .char_unit, .char_point => {},
        else => return null,
    }
    for (src.calls[0..src.num_calls]) |call| {
        if (call.math) |op| {
            if (op != .imul) return null;
        } else if (!region.kind.isCharacter() or call.method != region.kind) return null;
    }

    var total: u8 = invalid;
    var item: u8 = invalid;
    for (src.nodes[0..src.len], 0..) |n, i| {
        if (n.projected) return null;
        if (n.op == .get) {
            if (n.left != index or item != invalid) return null;
            item = @intCast(i);
        }
        if (n.next == invalid or i == index) continue;
        if (total != invalid or n.op != .read_local or n.slot == invalid) return null;
        total = @intCast(i);
    }
    if (total == invalid or item == invalid) return null;
    const update = src.nodes[total].next;
    const end = src.nodes[update];
    if (end.left == invalid or end.right == invalid) return null;
    var p = Plan{
        .counter = src.nodes[index].slot,
        .total = src.nodes[total].slot,
        .kind = region.kind,
        .op = undefined,
        .unsigned = end.op == .ushr,
    };
    var fold = update;
    const narrow = switch (end.op) {
        .ushr, .shr, .shl, .bor, .bxor => (integral(src.nodes[end.right], 0) orelse 1) == 0,
        else => false,
    };
    if (narrow) fold = end.left;
    var scale: u8 = invalid;
    var factor: u8 = invalid;
    const last = src.nodes[fold];
    if (imul(last) and last.left != item and last.right != item) {
        scale = fold;
        p.scale_after = true;
        const reverse = coefficient(src, last.left, 4294967295) != null;
        factor = if (reverse) last.left else last.right;
        p.scale = coefficient(src, factor, 4294967295) orelse return null;
        fold = if (reverse) last.right else last.left;
    }
    const combine = src.nodes[fold];
    if (combine.left == invalid or combine.right == invalid) return null;
    p.op = switch (combine.op) {
        .band, .bor, .bxor => combine.op,
        .add, .sub => if (narrow or p.scale_after) combine.op else return null,
        .call => if (imul(combine)) .mul else return null,
        else => return null,
    };
    const reverse = combine.left == item;
    if (reverse and p.op == .sub) return null;
    if (!reverse and combine.right != item) return null;
    const state = if (reverse) combine.right else combine.left;
    if (state != total) {
        if (p.scale_after) return null;
        scale = state;
        const mul = src.nodes[state];
        if (!imul(mul) and mul.op != .mul) return null;
        factor = if (mul.left == total) mul.right else if (mul.right == total) mul.left else return null;
        // The input fits in 32 bits. Even for unsigned values the
        // product plus one element stays below 2^53 at this bound.
        p.scale = coefficient(src, factor, if (imul(mul)) 4294967295 else 1048576) orelse return null;
    }
    // No unaccounted operation may throw, read another element or
    // produce another live value when the scalar body is bypassed.
    for (src.nodes[0..src.len], 0..) |n, i| {
        if (i == src.comparison or i == step or i == update or i == item or i == fold or i == scale or i == factor) continue;
        switch (n.op) {
            .read_local, .constant, .array, .index_key => {},
            .to_key => if (n.last != 0) return null,
            else => return null,
        }
    }
    return p;
}

pub fn emit(p: Plan, backend: anytype, stats: u32) !void {
    if (!p.kind.isCharacter()) return backend.reduceWords(p, p.kind, stats);
    const wide = try backend.wideCharacters();
    try backend.reduceWords(p, .ascii, stats);
    const done = try backend.decisionJump();
    backend.resolveCall(wide);
    try backend.reduceWords(p, .uint32, stats);
    backend.resolveCall(done);
}
