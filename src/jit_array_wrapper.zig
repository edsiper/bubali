//! Inline a small method that forwards a value to an array's push or
//! returns its pop. Both the receiver and the backing array may differ on
//! every call. All checks end before the first change to array storage.
const bc = @import("bytecode.zig");
const mem = @import("heap.zig");
const arrays = @import("arrays.zig");
const rt = @import("vm.zig");
const execution = @import("execution.zig");
const jit = @import("jit.zig");
const eq = @import("text.zig").eq;
const V = bc.Value;
const Index = bc.Index;
const Object = mem.Object;
const receiver = 15;

// Reuse the argument-count word of the known-call stub. The caller
// already verified that each source is present in its argument range.
const Plan = packed struct(u16) {
    pc: u6,
    object: u4,
    value: u3,
    field: bool,
    push: bool,
    returns: bool,
};

fn parameter(site: bc.Inst, code: *const bc.Code, read: bc.Inst) ?u4 {
    if (read.op != .read_local or read.b < 3 or read.b - 3 >= code.length or read.b - 3 >= site.e) return null;
    return @intCast(read.b - 3);
}

fn property(code: *const bc.Code, i: Index, base: Index) ?bc.Inst {
    const body = code.insts;
    if (i + 1 >= body.len) return null;
    const key = body[i];
    const get = body[i + 1];
    if (key.op != .constant or get.op != .get or get.e == 0 or get.e - 1 != key.b or get.d != bc.none or
        get.b != base or get.c != key.a or !code.constants[key.b].isString()) return null;
    return get;
}

pub fn analyze(site: bc.Inst) ?Plan {
    if (site.op != .call or site.extra_targets != 0 or site.feedback == .generic or
        site.e == bc.none or site.d == bc.none or site.a > 65535) return null;
    const code = site.callTarget() orelse return null;
    const body = code.insts;
    if (!code.activated or code.length > 8 or code.tiering.request != .normal or body.len > 48) return null;
    const params = @import("jit_parameters.zig").analyze(code, &@as([48]bool, @splat(false))) orelse return null;
    var pc = params.end;
    const source = body[pc];
    const object = if (source.op == .read_local and source.b == 1 and code.kind != .arrow and site.c != bc.none)
        receiver
    else
        parameter(site, code, source) orelse return null;
    var target = source.a;
    pc += 1;
    const first = property(code, pc, target) orelse return null;
    pc += 2;
    const field = pc < body.len and body[pc].op == .constant;
    const get = if (field) blk: {
        target = first.a;
        const second = property(code, pc, target) orelse return null;
        pc += 2;
        break :blk second;
    } else first;
    const key = code.constants[get.e - 1].bytes();
    const push = eq(key, "push");
    if ((!push and !eq(key, "pop")) or pc + @as(usize, @intFromBool(push)) + 1 >= body.len) return null;
    var value: u3 = 0;
    if (push) {
        value = @intCast(parameter(site, code, body[pc]) orelse return null);
        pc += 1;
    }
    const call = body[pc];
    const info = call.builtinCall();
    if (call.op != .call or call.b != get.a or call.c != target or call.e != @as(Index, @intFromBool(push)) or
        (push and call.d != body[pc - 1].a) or info.revision == 0 or
        (if (push) info.intrinsic != .push else info.intrinsic != .pop)) return null;
    for (body[0 .. pc + 1]) |ins| if (ins.handler != bc.none) return null;
    const after = body[pc + 1];
    const returns = after.op == .ret and after.a == call.a;
    if (!returns) {
        if (pc + 2 >= body.len or after.op != .constant or !code.constants[after.b].is(V.undef)) return null;
        const ret = body[pc + 2];
        if (ret.op != .ret or ret.a != after.a) return null;
    }
    return .{ .pc = @intCast(pc), .object = object, .value = value, .field = field, .push = push, .returns = returns };
}

inline fn array(comptime push: bool, comptime field: bool, vm: *rt.Engine, plan: Plan, code: *bc.Code, input: V) ?*Object {
    if (!input.isObject()) return null;
    var obj = Object.from(input);
    const method_pc = plan.pc - 1 - @as(u6, @intFromBool(push));
    if (field) {
        const load = code.insts[method_pc - 2];
        const entry = (load.cache() orelse return null).entries[0];
        if (entry.shape <= @import("shapes.zig").array or entry.shape != obj.shape or
            obj.realm != vm.realm or obj.data != .ordinary or entry.key != code.constants[load.e - 1].bits) return null;
        const content = obj.props.storage.slots[entry.offset / @sizeOf(V)];
        if (!content.isObject()) return null;
        obj = Object.from(content);
    }
    if (obj.data != .array or obj.realm != vm.realm or !obj.proto.is(vm.proto(.array))) return null;
    // The method cache proves absence of a shadowing property on the
    // receiver. Check the live holder before following its weak address.
    const get = code.insts[method_pc];
    const method = (get.cache() orelse return null).readPrototype().*;
    if (method.layout == 0 or @intFromPtr(obj.props.layout) != method.layout or
        method.key != code.constants[get.e - 1].bits or method.revision == 0 or
        Object.from(obj.proto).header.revision != method.revision) return null;
    const slot: *const V = @ptrFromInt(method.address);
    const actual = slot.*;
    // Clearing the helper's feedback can change the observed builtin
    // while an older optimized caller is still live.
    const info = code.insts[plan.pc].builtinCall();
    if (info.revision == 0 or !actual.isObject() or Object.from(actual).header.revision != info.revision or
        (if (push) info.intrinsic != .push else info.intrinsic != .pop)) return null;
    return obj;
}

pub fn stub(plan: Plan) jit.CallSite.StubFn {
    return if (plan.push)
        (if (plan.field) specialize(true, true) else specialize(true, false))
    else
        (if (plan.field) specialize(false, true) else specialize(false, false));
}

fn specialize(comptime push: bool, comptime field: bool) jit.CallSite.StubFn {
    return struct {
        fn run(ptr: *anyopaque, bits: u64, code: *bc.Code, actual: u64, this: u64, args: [*]const V) callconv(.c) bc.Status {
            const site: jit.CallSite = @bitCast(bits);
            const plan: Plan = @bitCast(site.count);
            const f: *rt.Frame = @ptrCast(@alignCast(ptr));
            const vm = f.vm;
            if (!f.inline_allowed or vm.options.fuel != 0 or vm.options.interrupt != null or vm.options.profile or
                vm.options.max_call_depth -| vm.call_depth < 2 or !vm.nativeRoom(2) or
                code.tiering.request != .normal or vm.realm.profiler.recording != null or vm.needsSafepoint())
                return execution.callFallback(ptr, site.pc);
            f.pc = site.pc;
            f.needs_poll = true;
            const callee = V{ .bits = actual };
            if (!callee.isObject() or Object.from(callee).realm != vm.realm or Object.from(callee).functionCode() != code)
                return execution.deoptStub(ptr, site.pc);
            const input = if (plan.object == receiver) V{ .bits = this } else args[plan.object];
            const arr = array(push, field, vm, plan, code, input) orelse return execution.deoptStub(ptr, site.pc);
            const result = if (push) blk: {
                if (!arrays.pushable(arr, 1) or !@import("jit_indexed.zig").clear(f, arr))
                    return execution.deoptStub(ptr, site.pc);
                break :blk arrays.push(vm, arr, args[plan.value..][0..1]) catch |err| {
                    f.failure = err;
                    return .failed;
                };
            } else arrays.popPacked(arr) orelse return execution.deoptStub(ptr, site.pc);
            if (vm.options.inline_counters) {
                vm.stats.inline_hits += 1;
                vm.stats.array_wrappers += 1;
                vm.stats.tail_calls += @intFromBool(f.code.insts[site.pc].tail);
            }
            return execution.finishFastCall(f, site.result, if (plan.returns) result else V.undef);
        }
    }.run;
}
