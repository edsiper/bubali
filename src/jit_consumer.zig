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

// The intermediate result can live in an unboxed local across
// additional calls. Only follow a bounded sequence that leaves exactly
// one result live, so a failed guard can still run the original call.
pub fn throughLocals(code: *const bc.Code, start: Index, locals: @import("jit_locals.zig"), slots: live.Slots, limit: usize) ?Index {
    if (start == 0 or start >= code.insts.len or code.insts[start].op != .write_local or code.insts[start].b != code.insts[start - 1].a) return null;
    if (code.eval_mode or code.async_fn or code.generator) return null;
    var dependent = live.bit(code.insts[start - 1].a);
    var changed = dependent;
    var used = false;
    var best: ?Index = null;
    const end = @min(code.insts.len - 1, start + limit);
    for (code.insts[start..end], start..) |ins, i| {
        if (ins.handler != bc.none) break;
        const a = live.bit(ins.a);
        var from: live.Mask = 0;
        switch (ins.op) {
            .constant => if (code.constants[ins.b].is(bc.Value.empty)) break,
            .read_global => if (ins.c != bc.none or code.globals[ins.b].epoch == 0) break,
            .move => from = live.bit(ins.b),
            .write_local, .read_local => {
                const reg = if (ins.op == .read_local) ins.b else ins.a;
                if (code.isBoxed(reg) or !locals.ready(i, reg)) break;
                if (ins.op == .write_local and reg < 3) break;
                from = live.bit(ins.b);
                if (ins.op == .read_local and from & dependent != 0) used = true;
            },
            .get => {
                if (ins.e == 0 or ins.d != bc.none or ins.cache() == null) break;
                const previous = code.insts[i - 1];
                if (previous.op != .constant or previous.c != 1 or previous.a != ins.c or previous.b + 1 != ins.e) break;
                from = live.bit(ins.b);
            },
            .call => {
                if (ins.tail or ins.callTarget() == null or ins.evalScope() != null or ins.extra_targets != 0 or ins.d == bc.none or ins.e > @import("jit_resume.zig").max_regs) break;
                from = live.bit(ins.b) | live.bit(ins.c);
                for (ins.d..ins.d + ins.e) |r| from |= live.bit(r);
                if (used and from & dependent != 0 and changed & ~a & slots.get(@intCast(i + 1)) == 0) best = @intCast(i);
            },
            else => break,
        }
        dependent = (dependent & ~a) | if (from & dependent != 0) a else 0;
        changed |= a;
        if (dependent == 0) break;
    }
    return best;
}
