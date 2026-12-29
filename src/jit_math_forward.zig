//! Inline a helper whose entire body forwards its own arguments to a
//! numeric native. The inner call has no ordinary call feedback (its
//! argument list is virtual or spread). Its payload can hold a short
//! description of the original reads, with no additional GC edges.
const bc = @import("bytecode.zig");
const mem = @import("heap.zig");
const rt = @import("vm.zig");
const execution = @import("execution.zig");
const math = @import("jit_math_call.zig");
const eq = @import("text.zig").eq;
const V = bc.Value;
const Object = mem.Object;
const Index = bc.Index;
const Kind = enum(u8) { apply, reflect, spread };

pub const Plan = extern struct {
    // Revision of the observed numeric native. Zero still permits
    // the original descriptor-by-descriptor fast path.
    revision: u32 = 0,
    op: @import("math_ops.zig").Operation,
    // PCs of the final load in each expression. Zero means absent.
    target: u8,
    apply: u8 = 0,
    receiver: u8 = 0,

    // The spread form has no explicit receiver. Only Reflect.apply
    // loads an independent apply binding. Deriving the form keeps this
    // record within the instruction's existing eight-byte payload.
    fn kind(p: Plan) Kind {
        if (p.receiver == 0) return .spread;
        return if (p.apply == 0) .apply else .reflect;
    }

    pub fn protocol(p: Plan) ?Guard {
        if (p.revision == 0) return null;
        return switch (p.kind()) {
            .apply => .function_apply,
            .spread => .array_iterator,
            .reflect => null,
        };
    }
};

const Guard = @import("protectors.zig").Guard;

fn base(ins: bc.Inst) bool {
    return ins.op == .read_global or ins.op == .read_up or ins.op == .constant;
}

// Recognize either a simple binding, or a single ordinary named read.
// Every instruction from the first load to the return must be consumed.
fn source(body: []const bc.Inst, first: usize, end: usize, output: Index) ?u8 {
    if (first >= end or !base(body[first]) or body[end - 1].a != output) return null;
    if (end == first + 1) return @intCast(first);
    if (end != first + 3) return null;
    const key = body[first + 1];
    const get = body[first + 2];
    if (key.op != .constant or get.op != .get or get.e == 0 or get.e - 1 != key.b or
        get.b != body[first].a or get.c != key.a or get.d != bc.none) return null;
    return @intCast(first + 2);
}

fn analyze(f: *rt.Frame, site: *const bc.Inst) ?Plan {
    const code = f.code;
    const body = code.insts;
    const pc = f.pc;
    if (code.kind != .function or code.length != 0 or !code.simple_parameters or code.async_fn or
        code.generator or code.eval_mode or pc < 7 or pc > 12 or pc + 1 >= body.len or
        body[pc + 1].op != .ret or body[pc + 1].a != site.a or body[0].op != .declare_local or
        body[0].a != 3 or body[0].b != 1 or code.isBoxed(3)) return null;
    for (body[0 .. pc + 1]) |ins| if (ins.handler != bc.none) return null;
    const regs = f.registers;
    if (site.e == bc.none) {
        if (body[1].op != .arguments or body[2].op != .init_local or body[2].b != body[1].a or body[2].a != 3) return null;
        const array = body[pc - 3];
        const read = body[pc - 2];
        const spread = body[pc - 1];
        if (array.op != .array or array.c != 0 or array.d != 1 or read.op != .read_local or read.b != 3 or
            spread.op != .spread or spread.b != read.a or spread.a != array.a or site.d != array.a) return null;
        const target = source(body, 3, pc - 3, site.b) orelse return null;
        const op = math.classify(f.vm, regs[site.b], f.args.len) orelse return null;
        return .{ .op = op, .target = target, .revision = f.vm.heap.revision(Object.from(regs[site.b])) orelse 0 };
    }
    if (pc != code.forward_pc or code.forward_slot != 3 or (site.e != 2 and site.e != 3)) return null;
    for (body[1..3]) |ins| if (ins.op != .move or ins.a != 0 or ins.b != 0) return null;
    const read = body[pc - 1];
    const receiver = body[pc - 2];
    if (read.op != .read_local or read.b != 3 or read.a != site.d + site.e - 1 or
        !base(receiver) or receiver.a != read.a - 1) return null;
    const kind: Kind = if (site.e == 2) .apply else .reflect;
    if (!isApply(f.vm, regs[site.b], kind)) return null;
    const target: Index = if (kind == .apply) site.c else site.d;
    if (target == bc.none) return null;
    const op = math.classify(f.vm, regs[target], f.args.len) orelse return null;
    var plan = Plan{ .op = op, .receiver = @intCast(pc - 2), .target = undefined };
    if (kind == .apply) {
        const get = body[pc - 3];
        const key = body[pc - 4];
        if (get.op != .get or get.a != site.b or get.b != site.c or get.d != bc.none or
            get.e == 0 or key.op != .constant or key.b != get.e - 1 or get.c != key.a or
            !eq(code.constants[key.b].bytes(), "apply")) return null;
        plan.target = source(body, 3, pc - 4, target) orelse return null;
        // A getter or own alias can return the original apply function.
        // Require the native's actual inheritance path for projection.
        // Own-property and prototype edits retire this object's revision.
        const obj = Object.from(regs[target]);
        if (obj.proto.is(f.vm.proto(.function)) and !obj.props.contains("apply"))
            plan.revision = f.vm.heap.revision(obj) orelse 0;
    } else {
        // Reflect.apply can itself be an extracted binding.
        const split: usize = if (base(body[3]) and body[3].a == site.b) 4 else 6;
        plan.apply = source(body, 3, split, site.b) orelse return null;
        // A property expression in an argument position can finish in
        // a temporary. appendOperand moves it into the argument range.
        const last = body[pc - 3];
        plan.target = if (last.op == .move and last.a == target)
            source(body, split, pc - 3, last.b) orelse return null
        else
            source(body, split, pc - 2, target) orelse return null;
    }
    return plan;
}

pub noinline fn observe(f: *rt.Frame, site: *bc.Inst) void {
    if (analyze(f, site)) |p| site.record(.forward, p) else site.record(.observed, 0);
}

pub fn candidate(site: bc.Inst) ?Plan {
    if (site.op != .call or site.extra_targets != 0 or site.feedback == .generic or site.e == 0 or site.e > 2) return null;
    const code = site.callTarget() orelse return null;
    if (code.tiering.request != .normal or code.length != 0) return null;
    var pc = code.forward_pc;
    if (pc == bc.none) {
        // A spread can have a bare callee or a single property read.
        if (code.insts.len <= 7 or code.insts[1].op != .arguments) return null;
        pc = if (code.insts[7].op == .call) 7 else 9;
        if (pc >= code.insts.len) return null;
    }
    const inner = code.insts[pc];
    if (inner.slot != .forward or inner.payload.forward.op.arity() != site.e) return null;
    return inner.payload.forward;
}

fn isApply(vm: *rt.Engine, v: V, kind: Kind) bool {
    if (!v.isObject()) return false;
    const obj = Object.from(v);
    if (obj.realm != vm.realm or obj.data != .native) return false;
    const n = obj.data.native;
    return (if (kind == .apply) n.family == .function else n.family == .reflect) and eq(n.name, "apply");
}

fn readSource(vm: *rt.Engine, helper: *Object, pc: u8) ?V {
    const func = helper.data.function;
    const code = func.code;
    const ins = code.insts[pc];
    const load = if (ins.op == .get) code.insts[pc - 2] else ins;
    const value = switch (load.op) {
        .constant => code.constants[load.b],
        .read_up => func.context.captures[load.b].ptr(@import("value.zig").Cell).value,
        .read_global => blk: {
            if (load.b >= code.globals.len) return null;
            const slot = code.globals[load.b];
            if (slot.realm != @intFromPtr(vm.realm) or slot.epoch != vm.realm.global_epoch or slot.address == 0) return null;
            const address: *const V = @ptrFromInt(slot.address);
            break :blk address.*;
        },
        else => return null,
    };
    if (value.is(V.empty)) return null;
    if (ins.op != .get) return value;
    if (!value.isObject() or value.is(vm.realm.global) or value.is(vm.realm.bindings())) return null;
    const obj = Object.from(value);
    if (obj.realm != vm.realm or obj.data != .ordinary) return null;
    const property = obj.props.get(code.constants[ins.e - 1].bytes()) orelse return null;
    return if (property.accessor) null else property.value;
}

fn invoke(f: *rt.Frame, site: bc.Inst) ?V {
    const vm = f.vm;
    const plan = candidate(site) orelse return null;
    const value = f.registers[site.b];
    if (!value.isObject()) return null;
    const helper = Object.from(value);
    if (helper.realm != vm.realm or helper.functionCode() != site.callTarget()) return null;
    const target = readSource(vm, helper, plan.target) orelse return null;
    const n = math.native(vm, target) orelse return null;
    if (!eq(n.name, @tagName(plan.op))) return null;
    switch (plan.kind()) {
        .apply => {
            const obj = Object.from(target);
            if (!obj.proto.is(vm.proto(.function)) or obj.props.contains("apply")) return null;
            const desc = Object.from(obj.proto).props.get("apply") orelse return null;
            if (desc.accessor or !isApply(vm, desc.value, .apply)) return null;
        },
        .reflect => if (!isApply(vm, readSource(vm, helper, plan.apply) orelse return null, .reflect)) return null,
        // A fresh arguments object always owns the realm's original values
        // function. Its iterator still reads the live prototype's next.
        .spread => if (!@import("jit_fusion.zig").originalNext(vm)) return null,
    }
    if (plan.receiver != 0) _ = readSource(vm, helper, plan.receiver) orelse return null;
    return math.compute(plan.op, &.{}, f.registers[site.d..][0..site.e]);
}

pub fn run(ptr: *anyopaque, pc: Index) callconv(.c) bc.Status {
    const f: *rt.Frame = @ptrCast(@alignCast(ptr));
    const vm = f.vm;
    const site = f.code.insts[pc];
    if (!f.inline_allowed or vm.options.fuel != 0 or vm.options.interrupt != null or vm.options.profile or
        vm.options.max_call_depth -| vm.call_depth < 3 or !vm.nativeRoom(3) or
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
        vm.stats.math_forwards += 1;
        vm.stats.inline_hits += 1;
    }
    return execution.finishFastCall(f, site.a, result);
}

test "math projection records fit in feedback and distinguish the live apply and iterator protocols" {
    const std = @import("std");
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(Plan));
    for ([_][]const u8{
        "Function.prototype.apply = function(){}",
        "delete Function.prototype.apply",
        "Object.defineProperty(Function.prototype,'apply',{get(){return null}})",
        "Reflect.set(Function.prototype,'apply',null)",
    }) |change| {
        var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
        defer vm.deinit();
        const closure = try vm.eval(
            \\const mul=Math.imul;
            \\function forward(){return mul.apply(null,arguments)}
            \\function spread(){return mul(...arguments)}
            \\function call(x,y){return forward(x,y)+spread(x,y)}
            \\call(2,3);call
        , "forward-protocol.js");
        const code = Object.from(closure).functionCode().?;
        var seen: u8 = 0;
        for (code.insts) |site| if (candidate(site)) |p| {
            const proof = p.protocol() orelse return error.MissingProof;
            try std.testing.expect(proof.intact(vm.protectors));
            try std.testing.expectEqual(@as(u8, 1), @as([*]const u8, @ptrCast(vm.protectors))[proof.offset()]);
            seen |= if (proof == .function_apply) @as(u8, 1) else 2;
        };
        try std.testing.expectEqual(@as(u8, 3), seen);
        _ = try vm.eval(change, "forward-change.js");
        try std.testing.expect(!Guard.function_apply.intact(vm.protectors));
        try std.testing.expect(Guard.array_iterator.intact(vm.protectors));
    }
}

test "math projection rejects a shadowed apply even if it returns the native" {
    const std = @import("std");
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline });
    defer vm.deinit();
    const closure = try vm.eval(
        \\const mul=Math.imul;
        \\Object.defineProperty(mul,"apply",{get(){return Function.prototype.apply}});
        \\function forward(){return mul.apply(null,arguments)}
        \\function call(x,y){return forward(x,y)}
        \\call(2,3);call
    , "forward-own.js");
    const code = Object.from(closure).functionCode().?;
    for (code.insts) |site| if (candidate(site)) |p| {
        try std.testing.expect(p.protocol() == null);
        return;
    };
    return error.MissingCandidate;
}
