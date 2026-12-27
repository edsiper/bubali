//! Leave unobserved polymorphic operations in the baseline compiler.
//! A cold site in a trained function needs one side exit instead of
//! speculative arithmetic and its fallback. The evaluated values already
//! reside in the frame. Baseline execution records what the site needs.
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");

pub fn unobserved(code: *const bc.Code, ins: bc.Inst, numbers: []const bool) bool {
    if (code.baseline == null or code.heat <= 1 or ins.feedback != .cold) return false;
    switch (code.kind) {
        .function, .method, .arrow => {},
        else => return false,
    }
    return switch (ins.op) {
        .call, .construct => ins.slot == .empty and ins.e != bc.none,
        .add, .sub, .mul, .div, .mod, .pow, .band, .bor, .bxor, .shl, .shr, .ushr => !numbers[ins.b] or !numbers[ins.c],
        else => false,
    };
}

pub fn collect(ptr: *anyopaque, pc: bc.Index) callconv(.c) bc.Status {
    const f: *rt.Frame = @ptrCast(@alignCast(ptr));
    f.pc = pc;
    f.code.tiering.invalidated = true;
    f.vm.stats.cold_exits += 1;
    return .deopt;
}

/// An unentered, straight-line exception handler needs just one exit.
/// Unlike an ordinary branch, the VM enters catch_value through the
/// image's entry table with the exception still rooted in the engine.
/// Stop at every possible join and exclude calls, loop transfers and
/// suspension points. The removed instructions cannot be resume targets.
pub fn handlerEnd(code: *const bc.Code, joins: []const bool, pc: bc.Index) bc.Index {
    if (code.baseline == null or code.heat <= 1 or code.generator or code.async_fn or
        code.insts[pc].feedback != .cold or pc == 0 or !joins[pc]) return pc;
    switch (code.kind) {
        .function, .method, .arrow, .constructor, .derived => {},
        else => return pc,
    }
    switch (code.insts[pc - 1].op) {
        .jump, .ret, .throw => {},
        else => return pc,
    }
    var end = pc + 1;
    while (end < code.insts.len and !joins[end]) : (end += 1) {
        switch (code.insts[end].op) {
            .move, .constant, .declare_local, .read_local, .write_local, .init_local => {},
            .ret, .throw, .jump => return end + 1,
            else => return pc,
        }
    }
    return if (end > pc + 1) end else pc;
}

pub fn handler(ptr: *anyopaque, pc: bc.Index) callconv(.c) bc.Status {
    const f: *rt.Frame = @ptrCast(@alignCast(ptr));
    f.code.insts[pc].feedback = .generic;
    f.vm.stats.handler_exits += 1;
    return collect(ptr, pc);
}
