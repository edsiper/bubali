//! Definite initialization of unboxed locals. Intersect the sets at
//! control-flow joins. Exception handlers and resumptions start with no
//! assumptions. This analysis only removes checks, never initializes a
//! JavaScript binding or changes the register used on a side exit.
const std = @import("std");
const bc = @import("bytecode.zig");
const Mask = u128;
const LocalFacts = @This();

incoming: []Mask = &.{},

fn bit(reg: bc.Index) Mask {
    return if (reg < @bitSizeOf(Mask)) @as(Mask, 1) << @intCast(reg) else 0;
}
pub fn ready(facts: LocalFacts, pc: usize, reg: bc.Index) bool {
    return facts.incoming.len != 0 and facts.incoming[pc] & bit(reg) != 0;
}

fn transfer(c: *const bc.Code, inst: bc.Inst, state: Mask) Mask {
    const a = bit(inst.a);
    const b = bit(inst.b);
    return switch (inst.op) {
        .declare_local => if (inst.b == 1 and !c.isBoxed(inst.a)) state | a else state & ~a,
        .constant => if (c.constants[inst.b].is(bc.Value.empty)) state & ~a else state | a,
        .move => if (state & b == 0) state & ~a else state | a,
        .init_local, .write_local => if (c.isBoxed(inst.a) or state & b == 0) state & ~a else state | a,
        // A failed TDZ check leaves via the handler or unwinds the frame.
        .read_local => if (c.isBoxed(inst.b)) state | a else state | a | b,
        .argument,
        .arguments,
        .argument_get,
        .callee,
        .closure,
        .array,
        .object,
        .get,
        .index_key,
        .call,
        .construct,
        .read_up,
        .read_global,
        .add,
        .sub,
        .mul,
        .div,
        .mod,
        .pow,
        .band,
        .bor,
        .bxor,
        .shl,
        .shr,
        .ushr,
        .bnot,
        .inc,
        .dec,
        .pos,
        .neg,
        .not,
        .eq,
        .ne,
        .strict_eq,
        .strict_ne,
        .lt,
        .le,
        .gt,
        .ge,
        .type_is,
        .typeof,
        .to_numeric,
        => state | a,
        .jump,
        .loop,
        .if_true,
        .if_false,
        .if_defined,
        .if_nullish,
        .if_not_nullish,
        .set,
        .define,
        .write_up,
        .write_global,
        .resolve_global,
        .push,
        .clone_local,
        .require_object,
        => state,
        else => 0,
    };
}

fn intersect(at: *Mask, state: Mask) bool {
    const prior = at.*;
    at.* &= state;
    return prior != at.*;
}

pub fn analyze(a: std.mem.Allocator, c: *const bc.Code) !LocalFacts {
    if (c.insts.len == 0 or c.insts.len > 65536) return .{};
    const incoming = try a.alloc(Mask, c.insts.len);
    @memset(incoming, std.math.maxInt(Mask));
    // Arrows, eval and derived constructors can all see an uninitialized
    // this. Ordinary JS calls and base constructors have a real receiver.
    incoming[0] = if (!c.eval_mode and c.kind != .arrow and c.kind != .derived) bit(1) else 0;
    for (c.insts) |ins| if (ins.handler < incoming.len) {
        incoming[ins.handler] = 0;
    };
    // Acyclic graphs converge after one forward pass. Limit compilation
    // cost on complicated backedges and keep the original guards if needed.
    for (0..6) |_| {
        var repeat = false;
        for (c.insts, 0..) |ins, pc| {
            const state = transfer(c, ins, incoming[pc]);
            const target = switch (ins.op) {
                .jump, .loop => ins.a,
                .if_true, .if_false, .if_defined, .if_nullish, .if_not_nullish => ins.b,
                else => bc.none,
            };
            if (target < incoming.len and intersect(&incoming[target], state) and target <= pc) repeat = true;
            if (pc + 1 < incoming.len) switch (ins.op) {
                .jump, .loop, .ret, .throw => {},
                else => incoming[pc + 1] &= state,
            };
        }
        if (!repeat) return .{ .incoming = incoming };
    }
    return .{};
}
