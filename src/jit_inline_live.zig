//! Backward liveness for small inline candidates. A resume point must
//! retain every register that baseline execution can still read, including
//! a parent's callee and arguments. Unknown instructions and handlers keep
//! all slots. The first three frame slots also serve stack inspection.
const std = @import("std");
const bc = @import("bytecode.zig");
const Index = bc.Index;

pub const Mask = u256;

pub const Slots = union(enum) {
    narrow: []const u64,
    wide: []const Mask,

    pub fn get(slots: Slots, pc: Index) Mask {
        return switch (slots) {
            .narrow => |v| v[pc],
            .wide => |v| v[pc],
        };
    }
};

pub const Analysis = struct {
    slots: Slots,
    tail: Index = bc.none,
    second_tail: Index = bc.none,

    pub fn nested(a: Analysis, code: *const bc.Code) bool {
        return a.second_tail != bc.none and code.insts[a.tail].a > code.insts[a.second_tail].a;
    }
};

/// Test reads at this instruction alone. Branch destinations have
/// no live inputs for this query. Unknown effects still read all slots.
pub fn reads(ins: bc.Inst, r: Index) bool {
    if (ins.handler != bc.none or r >= @bitSizeOf(Mask)) return true;
    return switch (ins.op) {
        .loop, .jump => false,
        .if_true, .if_false, .if_nullish, .if_not_nullish, .if_defined => ins.a == r,
        else => Flow(Mask).before(ins, &.{}, 0, 0) & bit(r) != 0,
    };
}

pub fn bit(r: usize) Mask {
    return Flow(Mask).mark(r);
}

pub fn analyze(a: std.mem.Allocator, code: *const bc.Code, reflect: bool) !Analysis {
    if (code.regs <= @bitSizeOf(u64)) return Flow(u64).scan(a, code, reflect);
    return Flow(Mask).scan(a, code, reflect);
}

// A straight-line expression can end just before any branch or
// backedge. Bound the cost even for functions with many nested loops.
// If the sets have not converged, keep every register on all exits.
pub fn expressions(a: std.mem.Allocator, code: *const bc.Code) ![]const u64 {
    std.debug.assert(code.regs <= 64);
    const live = try a.alloc(u64, code.insts.len);
    @memset(live, 0);
    const visible = Flow(u64).visibleSlots(code, true);
    for (0..8) |_| {
        var changed = false;
        var next: u64 = std.math.maxInt(u64);
        var i = code.insts.len;
        while (i > 0) {
            i -= 1;
            next = Flow(u64).before(code.insts[i], live, next, 0) | visible;
            if (next != live[i]) {
                changed = true;
                live[i] = next;
            }
        }
        if (!changed) return live;
    }
    @memset(live, std.math.maxInt(u64));
    return live;
}

// Pay for a wide live set only for functions whose virtual registers
// extend past the first machine word.
fn Flow(comptime Bits: type) type {
    return struct {
        const all = std.math.maxInt(Bits);

        fn mark(r: usize) Bits {
            return if (r < @bitSizeOf(Bits)) @as(Bits, 1) << @intCast(r) else 0;
        }

        fn before(ins: bc.Inst, at: []const Bits, next: Bits, initialized: Bits) Bits {
            if (ins.handler != bc.none) return all;
            const a = mark(ins.a);
            const b = mark(ins.b);
            const c = mark(ins.c);
            const rest = next & ~a;
            return switch (ins.op) {
                .ret, .throw => a,
                .loop, .jump => at[ins.a],
                .if_true, .if_false, .if_nullish, .if_not_nullish, .if_defined => next | at[ins.b] | a,
                .constant, .declare_local, .argument, .callee, .read_up => rest,
                .clone_local => next,
                .require_object => next | a,
                .iterator => if (ins.c == 1) rest | b else all,
                .next => (rest & ~c) | b,
                .copy_props => next | a | b,
                .read_global => if (ins.c == bc.none) rest else all,
                .move, .read_local, .init_local, .neg, .pos, .to_numeric, .to_string, .type_is, .typeof, .not, .bnot, .inc, .dec => rest | b,
                .write_local => rest | (a & ~initialized) | b,
                .write_up => next | b,
                .write_global => if (ins.d == 0) next | b | c else all,
                .argument_get => rest | b | if (ins.e == 0) c else 0,
                .get => rest | b | c | mark(ins.d),
                .set => next | a | b | c | mark(ins.d),
                .index_key, .add, .sub, .mul, .div, .mod, .pow, .band, .bor, .bxor, .shr, .ushr, .shl, .eq, .ne, .strict_eq, .strict_ne, .lt, .le, .gt, .ge => rest | b | c,
                .object, .array => blk: {
                    const count = @import("jit_literal.zig").inputCount(ins);
                    var live = rest;
                    for (ins.b..ins.b + count) |i| live |= mark(i);
                    break :blk live;
                },
                .call, .construct => blk: {
                    if (ins.evalScope() != null or ins.e > @bitSizeOf(Bits) or ins.d == bc.none) return all;
                    var live = rest | b | c;
                    for (ins.d..ins.d + ins.e) |i| live |= mark(i);
                    break :blk live;
                },
                else => all,
            };
        }

        fn visibleSlots(code: *const bc.Code, reflect: bool) Bits {
            var visible: Bits = 7;
            if (reflect and !code.strict and code.kind == .function) {
                const pairs = code.reflectedParameters();
                var i: usize = 1;
                while (i < pairs.len) : (i += 2) visible |= mark(pairs[i].a);
            }
            return visible;
        }

        /// Discover up to two disjoint loops in the first reverse pass.
        /// A later loop can keep inputs live across the earlier loop, so
        /// both backedges must converge. Straight-line code still takes
        /// just one pass.
        fn scan(a: std.mem.Allocator, code: *const bc.Code, reflect: bool) !Analysis {
            std.debug.assert(code.regs <= @bitSizeOf(Bits));
            const visible = visibleSlots(code, reflect);
            // A write to a var binding reads its previous value only
            // to reject a TDZ marker. Such bindings start as undefined.
            // A lexical declaration reusing the same register invalidates
            // the proof for the entire function. Reflected parameters
            // and handlers still use the ordinary visible masks.
            var initialized: Bits = 0;
            var lexical: Bits = 0;
            for (code.insts) |inst| {
                if (inst.op != .declare_local) continue;
                if (inst.b == 1) initialized |= mark(inst.a) else lexical |= mark(inst.a);
            }
            initialized &= ~lexical;
            const live = try a.alloc(Bits, code.insts.len);
            errdefer a.free(live);
            @memset(live, 0);
            var tail: Index = bc.none;
            var second_tail: Index = bc.none;
            var discover = true;
            var backward_jump = false;
            var changed = true;
            while (changed) {
                changed = false;
                var i = code.insts.len;
                var next: Bits = all;
                while (i > 0) {
                    i -= 1;
                    const ins = code.insts[i];
                    if (discover and ins.op == .loop) {
                        if (ins.a >= i or second_tail != bc.none) return error.Unsupported;
                        if (tail != bc.none) {
                            // Allow strict nesting for paths that exit before
                            // either latch. Reject shared or crossing headers.
                            if (i >= code.insts[tail].a and ins.a <= code.insts[tail].a) return error.Unsupported;
                            second_tail = tail;
                        }
                        tail = @intCast(i);
                    } else if (ins.op == .jump and ins.a <= i) backward_jump = true;
                    next = before(ins, live, next, initialized) | visible;
                    if (next == live[i]) continue;
                    live[i] = next;
                    changed = true;
                }
                discover = false;
                if (!backward_jump and (tail == bc.none or live[code.insts[tail].a] == live[tail]) and
                    (second_tail == bc.none or live[code.insts[second_tail].a] == live[second_tail])) break;
            }
            return .{ .slots = if (Bits == u64) .{ .narrow = live } else .{ .wide = live }, .tail = tail, .second_tail = second_tail };
        }
    };
}

test "SSA liveness includes call operands, TDZ checks, handlers and loop-carried values" {
    const a = std.testing.allocator;
    var insts = [_]bc.Inst{
        .{ .op = .if_false, .a = 4, .b = 4 },
        .{ .op = .move, .a = 6, .b = 5 },
        .{ .op = .write_local, .a = 5, .b = 4 },
        .{ .op = .loop, .a = 0 },
        .{ .op = .call, .a = 11, .b = 8, .c = bc.none, .d = 9, .e = 2 },
        .{ .op = .ret, .a = 11 },
    };
    var code: bc.Code = undefined;
    code.insts = &insts;
    code.regs = 12;
    const facts = try analyze(a, &code, false);
    const slots = facts.slots.narrow;
    defer a.free(slots);
    try std.testing.expectEqual(3, facts.tail);
    const operands = bit(8) | bit(9) | bit(10);
    try std.testing.expectEqual(7 | operands, slots[4]);
    try std.testing.expectEqual(7 | operands | bit(4) | bit(5), slots[3]);
    try std.testing.expectEqual(7 | operands | bit(4) | bit(5), slots[2]);
    insts[4].handler = 5;
    try std.testing.expectEqual(Flow(u64).all, Flow(u64).before(insts[4], slots, 0, 0));
    // A global name indexes the key table. Its index cannot kill
    // the same numbered local or hide either assignment operand.
    const write = bc.Inst{ .op = .write_global, .a = 6, .b = 4, .c = 5 };
    try std.testing.expectEqual(bit(4) | bit(5) | bit(6), Flow(u64).before(write, slots, @intCast(bit(6)), 0));
}

test "SSA liveness drops overwritten var inputs but retains lexical and exception state" {
    var insts = [_]bc.Inst{
        .{ .op = .declare_local, .a = 4, .b = 1 },
        .{ .op = .declare_local, .a = 5, .b = 0 },
        .{ .op = .write_local, .a = 4, .b = 7 },
        .{ .op = .write_local, .a = 5, .b = 7 },
        .{ .op = .ret, .a = 4 },
    };
    var code: bc.Code = undefined;
    code.insts = &insts;
    const a = std.testing.allocator;
    inline for (.{ 12, 96 }) |regs| {
        code.regs = regs;
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const facts = try analyze(arena.allocator(), &code, false);
        try std.testing.expectEqual(7 | bit(5) | bit(7), facts.slots.get(2));
        try std.testing.expectEqual(7 | bit(4) | bit(5) | bit(7), facts.slots.get(3));
        // A different scope can give the same register a TDZ marker.
        insts[1].a = 4;
        const reused = try analyze(arena.allocator(), &code, false);
        try std.testing.expect(reused.slots.get(2) & bit(4) != 0);
        insts[1].a = 5;
        insts[2].handler = 4;
        const caught = try analyze(arena.allocator(), &code, false);
        try std.testing.expect(caught.slots.get(2) & bit(4) != 0);
        insts[2].handler = bc.none;
    }
}

test "SSA liveness finds straight lines and propagates backward jumps and rejects intersecting loops" {
    const a = std.testing.allocator;
    var insts = [_]bc.Inst{
        .{ .op = .if_false, .a = 3, .b = 3 },
        .{ .op = .move, .a = 5, .b = 4 },
        .{ .op = .jump, .a = 0 },
        .{ .op = .ret, .a = 5 },
    };
    var code: bc.Code = undefined;
    code.insts = &insts;
    code.regs = 6;
    const jump = try analyze(a, &code, false);
    defer a.free(jump.slots.narrow);
    try std.testing.expectEqual(bc.none, jump.tail);
    try std.testing.expectEqual(jump.slots.narrow[0], jump.slots.narrow[2]);
    try std.testing.expect(jump.slots.narrow[2] & bit(5) != 0);
    insts[2] = .{ .op = .move, .a = 5, .b = 3 };
    const straight = try analyze(a, &code, false);
    defer a.free(straight.slots.narrow);
    try std.testing.expectEqual(bc.none, straight.tail);
    try std.testing.expectEqual(7 | bit(3), straight.slots.narrow[2]);
    insts[1] = .{ .op = .loop, .a = 0 };
    insts[2] = .{ .op = .loop, .a = 1 };
    try std.testing.expectError(error.Unsupported, analyze(a, &code, false));
}

test "SSA liveness carries second-loop inputs across the first loop in wide frames" {
    const a = std.testing.allocator;
    var insts = [_]bc.Inst{
        .{ .op = .if_false, .a = 4, .b = 3 },
        .{ .op = .move, .a = 251, .b = 50 },
        .{ .op = .loop, .a = 0 },
        .{ .op = .if_false, .a = 129, .b = 6 },
        .{ .op = .add, .a = 200, .b = 251, .c = 255 },
        .{ .op = .loop, .a = 3 },
        .{ .op = .ret, .a = 200 },
        .{ .op = .loop, .a = 6 },
    };
    var code: bc.Code = undefined;
    code.insts = insts[0..7];
    code.regs = @bitSizeOf(Mask);
    const facts = try analyze(a, &code, false);
    defer a.free(facts.slots.wide);
    try std.testing.expectEqual(2, facts.tail);
    try std.testing.expectEqual(5, facts.second_tail);
    const inner = 7 | bit(129) | bit(200) | bit(251) | bit(255);
    try std.testing.expectEqual(inner, facts.slots.get(5));
    try std.testing.expectEqual(inner | bit(4) | bit(50), facts.slots.get(2));
    try std.testing.expectEqual(facts.slots.get(2), facts.slots.get(0));
    try std.testing.expectEqual(facts.slots.get(5), facts.slots.get(3));

    code.insts = &insts;
    try std.testing.expectError(error.Unsupported, analyze(a, &code, false));
    code.insts = insts[0..7];
    insts[5].a = 0;
    try std.testing.expectError(error.Unsupported, analyze(a, &code, false));
}

test "SSA liveness tracks the last register and call operands across machine words" {
    const a = std.testing.allocator;
    var insts = [_]bc.Inst{
        .{ .op = .if_false, .a = 129, .b = 3 },
        .{ .op = .call, .a = 255, .b = 64, .c = 192, .d = 126, .e = 4 },
        .{ .op = .loop, .a = 0 },
        .{ .op = .ret, .a = 255 },
    };
    var code: bc.Code = undefined;
    code.insts = &insts;
    code.regs = @bitSizeOf(Mask);
    const facts = try analyze(a, &code, false);
    defer a.free(facts.slots.wide);
    const call = 7 | bit(64) | bit(192) | bit(126) | bit(127) | bit(128) | bit(129);
    try std.testing.expectEqual(2, facts.tail);
    try std.testing.expectEqual(call | bit(255), facts.slots.get(0));
    try std.testing.expectEqual(call, facts.slots.get(1));
    try std.testing.expectEqual(call | bit(255), facts.slots.get(2));
    try std.testing.expectEqual(7 | bit(255), facts.slots.get(3));
    try std.testing.expectEqual(0, bit(bc.none));
}
