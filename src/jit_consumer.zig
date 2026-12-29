//! Find the next consumer of a temporary call result. A nested JS call
//! evaluates the outer callee first. Its arguments can therefore use the
//! caller's original registers and one forwarded value from the inner call.
//! Also recognize a method load followed by a call on the same result.
const bc = @import("bytecode.zig");
const live = @import("jit_inline_live.zig");
const Index = bc.Index;
const Consumer = @This();

pc: Index,
method: ?bc.Inst,
forwarded: live.Mask,
written: live.Mask,
load: ?Local = null,

// A read after the inner call can use the original unboxed input
// only when it is definitely initialized and no skipped instruction
// overwrites it. Keep the destination in the liveness check too.
const Local = struct { dest: Index, source: Index };

pub fn after(code: *const bc.Code, pc: Index, prior: live.Mask, locals: @import("jit_locals.zig")) ?Consumer {
    const result = code.insts[pc].a;
    var i = pc + 1;
    if (i >= code.insts.len) return null;
    var forwarded = live.bit(result);
    var written = prior | forwarded;
    var method: ?bc.Inst = null;
    const first = code.insts[i];
    if (first.op == .move and first.b == result) {
        forwarded |= live.bit(first.a);
        written |= forwarded;
        i += 1;
    } else if (first.op == .constant and first.c == 1 and i + 1 < code.insts.len) {
        const read = code.insts[i + 1];
        if (read.op != .get or read.b != result or read.c != first.a or read.d != bc.none or
            read.e != first.b + 1 or first.a == result or read.a == result) return null;
        method = read;
        written |= live.bit(read.a) | live.bit(first.a);
        i += 2;
    }
    var load: ?Local = null;
    if (method == null and i + 2 < code.insts.len and code.insts[i].op == .read_local and code.insts[i + 1].op == .call) {
        const read = code.insts[i];
        if (code.isBoxed(read.b) or !locals.ready(i, read.b)) return null;
        if (written & (live.bit(read.b) | live.bit(read.a)) != 0) return null;
        load = .{ .dest = read.a, .source = read.b };
        written |= live.bit(read.a);
        i += 1;
    }
    if (i + 1 >= code.insts.len) return null;
    const call = code.insts[i];
    if (call.op != .call or call.tail or call.d == bc.none or call.e > @import("jit_resume.zig").max_regs or
        call.extra_targets != 0 or call.callTarget() == null or call.evalScope() != null) return null;
    if (method) |read| {
        if (call.b != read.a or call.c != result or call.e != 0) return null;
    } else {
        if (written & live.bit(call.b) != 0) return null;
        var inputs = live.bit(call.c);
        for (call.d..call.d + call.e) |reg| inputs |= live.bit(reg);
        const extra = if (load) |arg| live.bit(arg.dest) else 0;
        if (inputs & extra != extra or inputs & forwarded == 0 or inputs & (written & ~(forwarded | extra)) != 0) return null;
    }
    return .{ .pc = i, .load = load, .method = method, .forwarded = forwarded, .written = written };
}
