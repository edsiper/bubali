//! Reduce a dense array, integer view or string through a chain of word
//! operations. Preserve a final full-width sum when the next iteration
//! starts by narrowing it. Plain multiplication requires an exact product
//! and exact subsequent additions in binary64.
const std = @import("std");
const bc = @import("bytecode.zig");
const loop = @import("jit_loop.zig");
const Math = @import("math_ops.zig").Operation;
const invalid = 255;
const Plan = @This();
pub const max_steps = 8;
pub const max_constants = 4;

counter: u8,
total: u8,
kind: bc.Indexed,
unsigned: bool,
exact_item: bool = false,
// The vector path must preserve the scalar loop's pinned inputs.
live_slots: u8 = 0,
items: u8 = 0,
len: u8 = 0,
steps: [max_steps]Step = undefined,
wide: ?Wide = null,

const Wide = struct { state_unsigned: bool, input_unsigned: bool };

// Steps execute in expression order. An immediate modifies the accumulator
// itself. The other form combines it with one optionally converted element.
pub const Step = struct {
    op: bc.Op,
    constant: ?u32 = null,
    plain_product: bool = false,
    filter: ?Transform = null,

    fn narrows(s: Step) bool {
        return s.op != .add and s.op != .sub and !s.plain_product;
    }

    // Identity operations still determine signedness and exactness.
    // Only the machine instruction and its constant can be skipped.
    pub fn immediate(s: Step) ?u32 {
        if (s.constant) |bits| {
            if (s.op == .mul) return if (bits == 1) null else bits;
            if (s.op == .add or s.op == .sub) return if (bits == 0) null else bits;
            const m = Transform{ .op = s.op, .bits = bits };
            return if (m.identity()) null else bits;
        }
        if (s.filter) |m| return if (m.identity()) null else m.bits;
        return null;
    }
};

pub const Transform = struct {
    op: bc.Op,
    bits: u32,

    // At this point the input is already in a 32-bit register.
    fn identity(t: Transform) bool {
        return switch (t.op) {
            .shl, .shr, .ushr => t.bits & 31 == 0,
            .bor, .bxor => t.bits == 0,
            .band => t.bits == 0xffffffff,
            else => unreachable,
        };
    }
};

fn operation(src: *const loop.Plan, node: loop.Node) ?Transform {
    switch (node.op) {
        .shl, .shr, .ushr, .bor, .bxor, .band => {},
        else => return null,
    }
    if (node.left == invalid or node.right == invalid) return null;
    const bits = integral(src.nodes[node.right], 4294967295) orelse return null;
    return .{ .op = node.op, .bits = bits };
}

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
        src.spilled or src.has_members or src.comparison == invalid or
        src.output != null or src.countdown != bc.none) return null;
    const index = src.nodes[src.comparison].left;
    const step = src.nodes[index].next;
    const region = src.regions[0];
    if (region.write or region.dynamic or region.index != index or region.flags.counter != 0 or region.precheck != .none) return null;
    switch (region.kind) {
        .dense, .uint8, .int8, .uint16, .int16, .uint32, .int32 => if (region.kinds != 0 and region.kinds != region.kind.mask()) return null,
        .char_unit, .char_point => {},
        else => return null,
    }
    for (src.calls[0..src.num_calls]) |call| {
        if (call.math) |op| {
            if (op != .imul) return null;
        } else if (!region.kind.isCharacter() or call.method != region.kind) return null;
    }

    var total: u8 = invalid;
    var count: u8 = 0;
    var live_slots: u8 = 0;
    for (src.nodes[0..src.len], 0..) |n, i| {
        if (n.projected) return null;
        if (n.pinned() and n.slot != invalid) live_slots = @max(live_slots, n.slot + 1);
        if (n.op == .get) {
            // Multiple reads may be shared only after proving these are
            // plain dense slots. In particular, typed views can be shared.
            if (n.left != index or n.reg != 0 or (count > 0 and region.kind != .dense)) return null;
            count += 1;
        }
        if (n.next == invalid or i == index) continue;
        if (total != invalid or n.op != .read_local or n.slot == invalid) return null;
        total = @intCast(i);
    }
    if (total == invalid or count == 0) return null;
    const update = src.nodes[total].next;
    var p = Plan{
        .counter = src.nodes[index].slot,
        .total = src.nodes[total].slot,
        .kind = region.kind,
        .unsigned = src.nodes[update].op == .ushr,
        .live_slots = live_slots,
    };
    var used = std.StaticBitSet(loop.max_nodes).empty;
    used.set(src.comparison);
    used.set(step);

    // Follow the single use of the carried state backwards, rejecting
    // branches or extra inputs. Every element load uses the same address.
    var id = update;
    while (id != total) {
        if (p.len == p.steps.len or used.isSet(id)) return null;
        used.set(id);
        const n = src.nodes[id];
        if (n.left == invalid or n.right == invalid) return null;
        const dest = &p.steps[p.len];
        p.len += 1;
        if (operation(src, n)) |m| {
            dest.* = .{ .op = m.op, .constant = m.bits };
            id = n.left;
            continue;
        }
        if (n.op == .add or n.op == .sub) {
            const swapped = n.op == .add and coefficient(src, n.left, 4294967295) != null;
            const immediate = if (swapped) n.left else n.right;
            if (coefficient(src, immediate, 4294967295)) |bits| {
                dest.* = .{ .op = n.op, .constant = bits };
                used.set(immediate);
                id = if (swapped) n.right else n.left;
                continue;
            }
        }
        const multiply = imul(n);
        if (n.op == .mul or multiply) {
            const limit: f64 = if (multiply) 4294967295 else 1048576;
            const reverse = coefficient(src, n.left, limit) != null;
            const factor = if (reverse) n.left else n.right;
            if (coefficient(src, factor, limit)) |bits| {
                dest.* = .{ .op = .mul, .constant = bits, .plain_product = !multiply };
                used.set(factor);
                id = if (reverse) n.right else n.left;
                continue;
            }
            if (!multiply) return null;
        } else switch (n.op) {
            .add, .sub, .bxor, .band, .bor => {},
            else => return null,
        }
        dest.* = .{ .op = if (multiply) .mul else n.op };
        const left = src.nodes[n.left];
        const reverse = left.op == .get or (operation(src, left) != null and src.nodes[left.left].op == .get);
        if (reverse and n.op == .sub) return null;
        const input = if (reverse) n.left else n.right;
        used.set(input);
        const term = src.nodes[input];
        if (term.op != .get) {
            dest.filter = operation(src, term) orelse return null;
            if (src.nodes[term.left].op != .get) return null;
            used.set(term.left);
        } else if (region.kind == .dense and (n.op == .add or n.op == .sub)) p.exact_item = true;
        p.items += 1;
        id = if (reverse) n.right else n.left;
    }
    if (p.items == 0) return null;
    const steps = p.steps[0..p.len];
    std.mem.reverse(Step, steps);
    var constants: u8 = 0;
    for (steps, 0..) |s, i| {
        if (s.immediate() != null) constants += 1;
        // A product of one word by at most 2^20 is below 2^52.
        // Even eight further word additions stay exact. A second
        // multiplication requires another explicit word conversion.
        if (s.plain_product and i != 0 and !steps[i - 1].narrows()) return null;
    }
    if (constants > max_constants) return null;
    const last = steps[p.len - 1];
    if (!last.narrows()) {
        // A final sum can need more than 32 bits. Preserve it in full
        // when the next iteration starts with a word conversion.
        if (last.constant != null or p.len < 2 or !steps[0].narrows() or !steps[p.len - 2].narrows() or last.plain_product) return null;
        p.wide = .{ .state_unsigned = steps[p.len - 2].op == .ushr, .input_unsigned = if (last.filter) |m| m.op == .ushr else p.kind == .uint32 };
    }
    for (src.nodes[0..src.len], 0..) |n, i| {
        if (used.isSet(i)) continue;
        switch (n.op) {
            .read_local, .constant, .array, .index_key => {},
            .to_key => if (n.last != 0) return null,
            else => return null,
        }
    }
    return p;
}

/// Return m for a checked update of the form (state * m + byte) | 0.
/// An unsigned conversion works too. Earlier analysis proved the
/// product exact or explicitly truncated. Reordering is valid modulo
/// 2^32 only when the final step actually narrows without changing bits.
pub fn byteMultiplier(p: *const Plan, kind: bc.Indexed) ?u32 {
    if ((kind != .ascii and kind != .uint8) or p.wide != null or p.len != 3) return null;
    const product = p.steps[0];
    const sum = p.steps[1];
    const cast = p.steps[2];
    if (product.op != .mul or sum.op != .add or sum.constant != null or sum.immediate() != null or
        cast.constant == null or cast.immediate() != null) return null;
    return product.constant;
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
