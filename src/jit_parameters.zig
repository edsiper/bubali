//! Coalesce the effect-free prefix of a simple parameter list. Each fresh
//! frame starts with undefined in all but the receiver and new.target. The
//! ordinary bytecode remains in place for boxed parameters, defaults, rest,
//! aliasing through arguments, and any entry into the middle of the prefix.
const std = @import("std");
const bc = @import("bytecode.zig");
const Index = bc.Index;
const Plan = @This();

count: Index,
first: Index,
temporary: Index,
end: Index,

pub fn analyze(code: *const bc.Code, joins: []const bool) ?Plan {
    if (!code.simple_parameters or code.generator or code.async_fn or code.eval_mode or code.length > 16) return null;
    switch (code.kind) {
        .function, .method, .arrow => {},
        else => return null,
    }
    const n = code.length;
    const ins = code.insts;
    if (ins.len <= 3 * n) return null;
    var pc: Index = 0;
    while (pc < n) : (pc += 1) {
        const decl = ins[pc];
        if (decl.op != .declare_local or decl.b != 0 or decl.a != pc + 3 or code.isBoxed(decl.a)) return null;
    }
    // Slots reserved for an unused arguments binding and placeholder
    // moves may separate declaration from parameter initialization.
    while (pc < ins.len) : (pc += 1) {
        const next = ins[pc];
        if (next.op == .move and next.a == 0 and next.b == 0) continue;
        if (next.op != .declare_local or next.b != 1 or next.a < n + 3 or code.isBoxed(next.a)) break;
    }
    if (pc + 2 * n >= ins.len) return null;
    const first = pc;
    const tmp = if (n != 0) ins[first].a else n + 3;
    if (tmp < n + 3 or tmp > code.regs or tmp + n > code.regs) return null;
    var i: Index = 0;
    while (i < n) : (i += 1) {
        const arg = ins[pc];
        const init = ins[pc + 1];
        if (arg.op != .argument or arg.a != tmp + i or arg.b != i or
            init.op != .init_local or init.a != 3 + i or init.b != arg.a) return null;
        pc += 2;
    }
    // The following var slots are still undefined in a fresh activation.
    while (pc < ins.len) : (pc += 1) {
        const decl = ins[pc];
        if (decl.op != .declare_local or decl.b != 1 or decl.a < tmp + n or code.isBoxed(decl.a)) break;
    }
    if (pc == 0 or pc >= ins.len or std.mem.findScalar(bool, joins[0..pc], true) != null) return null;
    return .{ .count = n, .first = first, .temporary = tmp, .end = pc };
}

pub fn emit(plan: Plan, as: anytype) !void {
    if (plan.count == 0) return;
    const missing = try as.copyParameters(plan.count, plan.temporary);
    if (plan.count == 1) {
        as.resolveCall(missing);
    } else try as.cold.add(as, &.{missing}, .argument, plan.first, .{ .builtin = partial });
}

// With fewer actual arguments copy only the supplied prefix. Preserve
// the temporary registers too, just like argument + init_local.
fn partial(ptr: *anyopaque, first: Index) callconv(.c) bc.Status {
    const frame: *@import("vm.zig").Frame = @ptrCast(@alignCast(ptr));
    const args = frame.args;
    std.debug.assert(args.len < frame.code.length);
    const tmp = frame.code.insts[first].a;
    @memcpy(frame.registers[3..][0..args.len], args);
    @memcpy(frame.registers[tmp..][0..args.len], args);
    return .done;
}
