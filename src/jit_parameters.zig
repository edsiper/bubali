//! Coalesce the effect-free prefix of a simple parameter list. Each fresh
//! frame starts with undefined in all but the receiver and new.target. The
//! ordinary bytecode remains in place for other captures, defaults, rest,
//! aliasing through arguments, and any entry into the middle of the prefix.
const std = @import("std");
const bc = @import("bytecode.zig");
const Index = bc.Index;
const Plan = @This();

count: Index,
first: Index,
end: Index,

pub fn analyze(code: *const bc.Code, joins: []const bool) ?Plan {
    return prefix(code, joins, false);
}

/// A single captured first parameter needs one cell in the declaration
/// prefix. Only the native prologue can allocate it. Other users of the
/// simple-parameter proof must continue to see unboxed locals.
pub fn captured(code: *const bc.Code, joins: []const bool) ?Plan {
    if (code.length == 0 or code.regs <= 3 or !code.isBoxed(3)) return null;
    if (code.children.len != 1) return null;
    const plan = prefix(code, joins, true) orelse return null;
    for (code.insts[0..plan.end]) |op| if (op.handler != bc.none) return null;
    return plan;
}

fn prefix(code: *const bc.Code, joins: []const bool, comptime boxed: bool) ?Plan {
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
        if (decl.op != .declare_local or decl.b != 0 or decl.a != pc + 3 or code.isBoxed(decl.a) != (boxed and pc == 0)) return null;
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
    if (tmp < n + 3 or (n != 0 and tmp >= code.regs)) return null;
    var i: Index = 0;
    while (i < n) : (i += 1) {
        const arg = ins[pc];
        const init = ins[pc + 1];
        if (arg.op != .argument or arg.a != tmp or arg.b != i or
            init.op != .init_local or init.a != 3 + i or init.b != arg.a) return null;
        pc += 2;
    }
    // Every load targets the same scratch slot. Its last use is the
    // matching init_local, so the native copy skips it entirely. Even
    // a following var at that slot is still undefined in a fresh frame.
    while (pc < ins.len) : (pc += 1) {
        const decl = ins[pc];
        if (decl.op != .declare_local or decl.b != 1 or decl.a < tmp or code.isBoxed(decl.a)) break;
    }
    if (pc == 0 or pc >= ins.len or std.mem.findScalar(bool, joins[0..pc], true) != null) return null;
    return .{ .count = n, .first = first, .end = pc };
}

pub fn emit(plan: Plan, as: anytype) !void {
    if (plan.count == 0) return;
    const missing = try as.copyParameters(plan.count);
    if (plan.count == 1) {
        as.resolveCall(missing);
    } else try as.cold.add(as, &.{missing}, .argument, plan.first, .{ .builtin = partial });
}

// With fewer actual arguments only the supplied prefix needs copying.
fn partial(ptr: *anyopaque, _: Index) callconv(.c) bc.Status {
    const frame: *@import("vm.zig").Frame = @ptrCast(@alignCast(ptr));
    const args = frame.args;
    std.debug.assert(args.len < frame.code.length);
    @memcpy(frame.registers[3..][0..args.len], args);
    return .done;
}

const runtime = @import("vm.zig");
const Value = bc.Value;

pub fn initialize(f: *runtime.Frame, slot: *@import("jit_array_reuse.zig").Callback) bc.Status {
    f.pc = 0;
    f.needs_poll = true;
    const args = f.args;
    const count = @min(args.len, f.code.length);
    const value = if (count == 0) Value.undef else args[0];
    const binding = slot.borrow(f, value) orelse f.vm.heap.cell(value) catch |err| {
        f.failure = err;
        return .failed;
    };
    f.registers[3] = binding;
    if (f.deopt_requested) {
        // Only the first declaration has completed. Reconstruct
        // its uninitialized binding for the next bytecode instruction.
        binding.ptr(@import("value.zig").Cell).value = Value.empty;
        return @import("execution.zig").deoptAfter(f);
    }
    switch (count) {
        0, 1 => {},
        inline 2...4 => |width| @memcpy(f.registers[4..][0 .. width - 1], args[1..width]),
        else => @memcpy(f.registers[4..][0 .. count - 1], args[1..count]),
    }
    return .done;
}
