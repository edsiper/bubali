//! Direct numeric calls through Function.prototype.call or a bound
//! function. The original expression still evaluates the callee and all
//! arguments, including bind's observable length and name lookups.
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const mem = @import("heap.zig");
const execution = @import("execution.zig");
const eq = @import("text.zig").eq;
const Math = @import("math_ops.zig").Operation;
const V = bc.Value;
const Object = mem.Object;

pub fn native(vm: *rt.Engine, value: V) ?*const mem.Native {
    if (!value.isObject()) return null;
    const object = Object.from(value);
    if (object.data != .native or object.realm != vm.realm or object.data.native.family != .math) return null;
    return object.data.native;
}

pub fn classify(vm: *rt.Engine, value: V, count: usize) ?Math {
    if (count == 0 or count > 2) return null;
    const method = native(vm, value) orelse return null;
    const op = Math.lookup(method.name) orelse return null;
    return if (op.arity() == count) op else null;
}

pub fn observeBound(f: *rt.Frame, site: *bc.Inst, callee: *Object) void {
    const target = callee.data.bound.target;
    const op = classify(f.vm, target, callee.itemSlice().len + site.e) orelse return;
    // The stub can accept fresh wrappers around this target. An SSA
    // caller can additionally guard the exact wrapper before directly
    // loading the private prefix. Neither revision keeps an object alive.
    const id = f.vm.heap.revision(Object.from(target)) orelse return;
    site.record(.builtin, .{ .intrinsic = .math_bound, .math_op = op, .revision = id });
    if (f.code.owner) |unit| unit.rememberPartner(f.vm, site, f.vm.heap.revision(callee) orelse 0);
    if (f.optimized) f.code.tiering.invalidated = true;
}

pub fn compute(op: Math, prefix: []const V, args: []const V) ?V {
    if (prefix.len + args.len != op.arity()) return null;
    const x = if (prefix.len != 0) prefix[0] else args[0];
    if (!x.isNumber()) return null;
    const y = if (op.arity() == 1) V.zero else if (prefix.len == 2) prefix[1] else args[1 - prefix.len];
    if (!y.isNumber()) return null;
    return V.num(op.compute(x.asNum(), y.asNum()));
}

fn invoke(f: *rt.Frame, site: bc.Inst) ?V {
    const info = site.builtinCall();
    const callee = f.registers[site.b];
    if (!callee.isObject() or Object.from(callee).realm != f.vm.realm) return null;
    const obj = Object.from(callee);
    const args = f.registers[site.d..][0..site.e];
    if (info.intrinsic == .math_bound) {
        if (obj.data != .bound) return null;
        const target = obj.data.bound.target;
        if (!target.isObject() or Object.from(target).header.revision != info.revision) return null;
        return compute(info.math_op, obj.itemSlice(), args);
    }
    if (obj.header.revision != info.revision) return null;
    const method = native(f.vm, f.registers[site.c]) orelse return null;
    if (!eq(method.name, @tagName(info.math_op))) return null;
    // Fixed Math operations ignore the receiver passed to call().
    return compute(info.math_op, &.{}, args[1..]);
}

pub fn run(ptr: *anyopaque, pc: bc.Index) callconv(.c) bc.Status {
    const f: *rt.Frame = @ptrCast(@alignCast(ptr));
    const vm = f.vm;
    const site = f.code.insts[pc];
    if (!f.inline_allowed or vm.options.fuel != 0 or vm.options.interrupt != null or vm.options.profile or
        vm.options.max_call_depth -| vm.call_depth < 2 or !vm.nativeRoom(2) or
        vm.realm.profiler.recording != null or site.feedback == .generic)
        return execution.callFallback(ptr, pc);
    f.pc = pc;
    f.needs_poll = true;
    if (vm.needsSafepoint()) vm.safepoint() catch |err| {
        f.failure = err;
        return .failed;
    };
    const result = invoke(f, site) orelse return execution.deoptStub(ptr, pc);
    if (vm.options.inline_counters) {
        vm.stats.math_invocations += 1;
        vm.stats.inline_hits += 1;
    }
    return execution.finishFastCall(f, site.a, result);
}
