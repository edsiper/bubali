//! Promise capabilities, reactions and FIFO jobs. Pending promises keep
//! each reaction's fulfillment and rejection handlers, child capability and
//! registration context together in traced slots.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const mem = @import("heap.zig");
const Object = mem.Object;
const Name = mem.Name;
const V = @import("value.zig").Value;
const eq = @import("text.zig").eq;
const ops = @import("operations.zig");
const iterator = @import("iterator.zig");
const b = @import("builtins.zig");
const arg = b.arg;
const hooks = @import("async_hooks.zig");

pub fn install(vm: *VM) Error!void {
    if (vm.options.expose_async_hooks) try hooks.install(vm);
    const ctor = try vm.get(vm.realm.global, "Promise");
    vm.realm.promise_ctor = ctor;
    try b.methods(vm, ctor, .promise_static, &.{
        .{ "resolve", 1 }, .{ "reject", 1 }, .{ "all", 1 }, .{ "allSettled", 1 }, .{ "race", 1 }, .{ "any", 1 }, .{ "withResolvers", 0 }, .{ "try", 1 },
    });
    if (!vm.options.dialect.d8) try b.methods(vm, ctor, .promise_static, &.{ .{ "allKeyed", 1 }, .{ "allSettledKeyed", 1 } });
    const species = vm.sym(.species);
    try Object.from(ctor).put(vm.a, species.bytes(), .{
        .accessor = true,
        .enumerable = false,
        .writable = false,
        .symbol = species,
        .get = try b.native(vm, .array_static, "get [Symbol.species]", 0, V.undef),
    });
    const proto = vm.proto(.promise);
    try b.tagObject(vm, proto, "Promise");
    try b.methods(vm, proto, .promise, &.{ .{ "then", 2 }, .{ "catch", 1 }, .{ "finally", 1 } });
    vm.setProto(.async_iterator, try vm.object(.object, .ordinary));
    vm.setProto(.async_generator, try vm.object(.async_iterator, .ordinary));
    for ([_]Name{ "next", "return", "throw" }) |op| {
        try vm.builtin(vm.proto(.async_generator), op, try b.native(vm, .generator, op, 1, V.yes));
    }
    try b.symbolMethod(vm, vm.proto(.async_iterator), .asyncIterator, try b.native(vm, .iterator, "[Symbol.asyncIterator]", 0, V.undef));
    try b.tagObject(vm, vm.proto(.async_generator), "AsyncGenerator");
    try b.tagObject(vm, vm.proto(.generator), "Generator");
}

pub fn pending(vm: *VM) Error!V {
    return pendingFrom(vm, 0);
}

fn pendingFrom(vm: *VM, parent: u64) Error!V {
    const result = try vm.object(.promise, .{ .promise = .{} });
    if (vm.options.expose_async_hooks) try hooks.init(vm, result, parent);
    return result;
}

pub fn isPromise(v: V) bool {
    return v.isObject() and Object.from(v).data == .promise;
}

fn enqueue(vm: *VM, p: mem.Promise, on_value: V, on_error: V, result: V, context: V, intrinsic: bool) Error!void {
    const reject = p.state == .rejected;
    try vm.jobs.pushBack(vm.heap.payloadAllocator(), .{
        .context = context,
        .callback = if (reject) on_error else on_value,
        .argument = p.result,
        .result = result,
        .reject = reject,
        .action = if (intrinsic) .intrinsic else .invoke,
    });
}

pub fn then(vm: *VM, input: V, on_value: V, on_error: V, result: V) Error!void {
    if (!isPromise(input)) return vm.typeError("Expected a Promise receiver");
    const obj = Object.from(input);
    const p = obj.data.promise.*;
    if (p.state == .pending) {
        obj.remember();
        try obj.itemList().appendSlice(vm.heap.payloadAllocator(), &.{ on_value, on_error, result, vm.continuation_data });
    } else {
        try enqueue(vm, p, on_value, on_error, result, vm.continuation_data, false);
        if (p.state == .rejected and vm.options.track_rejections) _ = vm.unhandled.remove(input);
    }
}

pub fn takeException(vm: *VM) V {
    const reason = vm.exception;
    vm.exception = V.undef;
    vm.diagnostic = .{};
    return reason;
}

fn settle(vm: *VM, dest: V, value: V, reject: bool) Error!void {
    if (dest.is(V.undef)) return;
    const obj = Object.from(dest);
    const p = obj.data.promise;
    if (p.state != .pending) return;
    obj.remember();
    p.state = if (reject) .rejected else .fulfilled;
    p.result = value;
    if (reject and vm.options.track_rejections and obj.itemSlice().len == 0)
        try vm.unhandled.put(vm.heap.payloadAllocator(), dest, {});
    var i: usize = 0;
    while (i + 3 < obj.itemSlice().len) : (i += 4) {
        const slots = obj.itemSlice()[i..];
        const result = slots[2];
        if (result.isObject() and Object.from(result).data == .capability) {
            const cap = Object.from(result).data.capability;
            if (cap.on_value.is(V.undef) and cap.on_error.is(V.undef) and isPromise(cap.promise)) {
                try enqueue(vm, p.*, slots[0], slots[1], cap.promise, slots[3], true);
                continue;
            }
        }
        try enqueue(vm, p.*, slots[0], slots[1], result, slots[3], false);
    }
    obj.itemList().clearRetainingCapacity();
}

pub fn resolve(vm: *VM, dest: V, value: V, reject: bool) Error!void {
    if (dest.is(V.undef)) return;
    if (Object.from(dest).data == .capability) {
        const cap = Object.from(dest).data.capability;
        _ = try vm.call(if (reject) cap.on_error else cap.on_value, V.undef, &.{value});
        return;
    }
    if (Object.from(dest).data.promise.state != .pending) return;
    // The initial resolve is observable even before reading a then
    // accessor. A cycle or throwing getter starts a second rejection.
    if (vm.options.expose_async_hooks) try hooks.resolving(vm, dest);
    if (reject or !value.isObject()) return settle(vm, dest, value, reject);
    if (dest.is(value)) {
        const err = vm.typeError("A promise cannot resolve to itself");
        if (err != error.Exception) return err;
        return resolve(vm, dest, takeException(vm), true);
    }
    const then_method = vm.get(value, "then") catch |err| {
        if (err != error.Exception) return err;
        return resolve(vm, dest, takeException(vm), true);
    };
    if (ops.callable(then_method)) {
        try vm.jobs.pushBack(vm.heap.payloadAllocator(), .{ .context = vm.continuation_data, .callback = then_method, .argument = value, .result = dest, .action = .thenable });
    } else try settle(vm, dest, value, false);
}

// Promise.resolve, Promise.prototype.then and await can share one
// description of the intrinsic protocol per image. Observe the live
// constructor slot on each promise receiver, since replacing a data
// property need not change the prototype's layout.
fn standardProtocol(f: *rt.Frame) bool {
    if (f.vm.options.expose_async_hooks or !f.optimized or !f.inline_allowed) return false;
    const img = f.code.optimized orelse return false;
    const vm = f.vm;
    if (img.promise_guard) |w| return w.link != null and w.realm == vm.realm;
    const ctor = Object.from(vm.realm.promise_ctor);
    const proto = Object.from(vm.proto(.promise));
    const base = Object.from(vm.proto(.object));
    if (!proto.proto.is(vm.proto(.object)) or !base.proto.is(V.nil) or base.props.contains("then")) return false;
    const desc = ctor.props.get(vm.sym(.species).bytes()) orelse return false;
    if (!desc.accessor or !desc.get.isObject()) return false;
    const getter = Object.from(desc.get);
    if (getter.data != .native or getter.data.native.family != .array_static or
        !eq(getter.data.native.name, "get [Symbol.species]")) return false;
    img.promise_guard = @import("jit_watch.zig").install(vm, f.code, &.{ ctor, proto, base, getter }) orelse return false;
    return true;
}

fn intrinsicPromise(vm: *VM, value: V) bool {
    if (!isPromise(value)) return false;
    const obj = Object.from(value);
    if (obj.realm != vm.realm or !obj.proto.is(vm.proto(.promise)) or obj.props.count() != 0) return false;
    if (vm.protectors.promise_species) return true;
    const desc = Object.from(obj.proto).props.get("constructor") orelse return false;
    return !desc.accessor and desc.value.is(vm.realm.promise_ctor);
}

// Only call under standardProtocol. An own accessor or any other
// prototype needs the observable Get(value, "then").
fn immediate(vm: *VM, value: V) bool {
    if (!value.isObject()) return true;
    const obj = Object.from(value);
    return obj.data == .ordinary and obj.realm == vm.realm and
        (obj.proto.is(vm.proto(.object)) or obj.proto.is(V.nil)) and !obj.props.contains("then");
}

pub fn inlineResolve(f: *rt.Frame, ctor: V, input: V) Error!?V {
    const vm = f.vm;
    if (!ctor.is(vm.realm.promise_ctor) or !standardProtocol(f)) return null;
    if (intrinsicPromise(vm, input)) {
        vm.stats.promise_resolves += 1;
        return input;
    }
    if (vm.options.max_call_depth -| vm.call_depth < 2 or !immediate(vm, input)) return null;
    // A newly fulfilled promise has no subscribers. It must still have
    // a unique identity, even when the fulfillment value is a primitive.
    f.needs_poll = true;
    const result = try vm.object(.promise, .{ .promise = .{ .state = .fulfilled, .result = input } });
    vm.stats.promise_resolves += 1;
    return result;
}

pub fn inlineThen(f: *rt.Frame, input: V, on_value: V, on_error: V) Error!?V {
    const vm = f.vm;
    if (vm.options.max_call_depth -| vm.call_depth < 2 or !standardProtocol(f) or !intrinsicPromise(vm, input)) return null;
    f.needs_poll = true;
    const child = try subscribe(vm, input, on_value, on_error, vm.realm.promise_ctor);
    vm.stats.promise_thens += 1;
    return child;
}

pub fn prepareAwait(f: *rt.Frame, input: V) Error!V {
    const vm = f.vm;
    if (standardProtocol(f)) {
        if (immediate(vm, input)) {
            f.await_immediate = true;
            return input;
        }
        if (intrinsicPromise(vm, input)) {
            const p = Object.from(input).data.promise.*;
            // Rejected promises still need rejection bookkeeping, and a
            // pending one must retain both handlers and its async parent.
            if (p.state != .fulfilled) return input;
            f.await_immediate = true;
            return p.result;
        }
    }
    if (vm.options.expose_async_hooks) {
        if (isPromise(input) and (try vm.get(input, "constructor")).is(vm.realm.promise_ctor)) return input;
        const wrapper = try pendingFrom(vm, vm.async_hooks.await_parent);
        try resolve(vm, wrapper, input, false);
        return wrapper;
    }
    return wrap(vm, input, false);
}

pub fn resumeLater(vm: *VM, task: V, input: V, ready: bool) Error!void {
    const direct = ready and Object.from(task).realm == vm.realm;
    const on_value = if (direct) task else try b.native(vm, .async_resume, "fulfill", 1, task);
    if (ready) {
        // Preserve the job boundary, context, async stack and ordering.
        // A foreign suspension still needs the registering realm's adapter.
        try vm.jobs.pushBack(vm.heap.payloadAllocator(), .{
            .context = vm.continuation_data,
            .callback = on_value,
            .argument = input,
            .action = if (direct) .resume_task else .invoke,
        });
        vm.stats.immediate_awaits += 1;
        return;
    }
    const on_error = try b.native(vm, .async_resume, "reject", 1, task);
    const result = if (vm.options.expose_async_hooks) try pendingFrom(vm, Object.from(input).data.promise.context.id) else V.undef;
    try then(vm, input, on_value, on_error, result);
}

pub fn wrap(vm: *VM, value: V, reject: bool) Error!V {
    if (!reject and isPromise(value) and (try vm.get(value, "constructor")).is(vm.realm.promise_ctor)) return value;
    const result = try pending(vm);
    try resolve(vm, result, value, reject);
    return result;
}

const Pair = struct { resolve_fn: V, reject_fn: V };
fn resolvers(vm: *VM, promise: V) Error!Pair {
    // The two resolver functions share a one-shot capability.
    const slot = try vm.array(&.{promise});
    const resolve_fn = try b.native(vm, .promise_resolver, "", 1, slot);
    const reject_fn = try b.native(vm, .promise_resolver, "", 1, slot);
    try Object.from(reject_fn).itemList().append(vm.heap.payloadAllocator(), V.yes);
    return .{ .resolve_fn = resolve_fn, .reject_fn = reject_fn };
}

pub fn resolver(vm: *VM, fun: V, slot: V, value: V) Error!V {
    const ptr = &Object.from(slot).itemSlice()[0];
    if (ptr.is(V.undef)) return V.undef;
    const promise = ptr.*;
    ptr.* = V.undef;
    try resolve(vm, promise, value, Object.from(fun).itemSlice().len != 0);
    return V.undef;
}

fn directExecutor(vm: *VM, target: V, executor: V) bool {
    if (!vm.canRootCallback(executor)) return false;
    const frame = vm.frame orelse return false;
    if (frame.pc >= frame.code.insts.len) return false;
    const ins = frame.code.insts[frame.pc];
    const none = @import("bytecode.zig").none;
    return ins.op == .construct and ins.e != none and ins.e != 0 and ins.d != none and
        frame.registers[ins.b].is(target) and frame.registers[ins.d].is(executor);
}

fn runExecutor(vm: *VM, promise: V, executor: V, receiver: V, target: V) Error!void {
    const pair = try resolvers(vm, promise);
    // The executor can tail-call another function before rejecting.
    const args = [_]V{ pair.resolve_fn, pair.reject_fn };
    var roots = rt.NativeRoots{ .values = &.{promise}, .args = &args };
    roots.link(vm);
    defer roots.unlink(vm);
    const result = if (!target.is(V.undef) and directExecutor(vm, target, executor))
        vm.callRooted(promise, executor, receiver, &args, target)
    else
        vm.call(executor, receiver, &args);
    _ = result catch |err| {
        if (err != error.Exception) return err;
        _ = try vm.call(pair.reject_fn, V.undef, &.{takeException(vm)});
        return;
    };
}

pub fn constructor(vm: *VM, target: V, executor: V) Error!V {
    if (target.is(V.undef) or !ops.callable(executor)) {
        if (!vm.options.dialect.d8) return vm.typeError("Promise requires new and a callable executor");
        if (target.is(V.undef)) return vm.typeError("Promise constructor cannot be invoked without 'new'");
        const diag = @import("diagnostics.zig");
        return diag.typeError(vm, &.{ "Promise resolver ", try diag.valueText(vm, executor), " is not a function" });
    }
    const result = try vm.object(.promise, .{ .promise = .{} });
    Object.from(result).replacePrototype(try vm.prototypeFrom(target, .promise));
    if (vm.options.expose_async_hooks) try hooks.init(vm, result, 0);
    try runExecutor(vm, result, executor, V.undef, target);
    return result;
}

fn aggregateError(vm: *VM, errors: V) Error!V {
    const err = try @import("error_stack.zig").create(vm, vm.proto(.aggregate_error));
    try vm.builtin(err, "message", try vm.str("All promises were rejected"));
    try @import("error_stack.zig").capture(vm, err, "AggregateError");
    try vm.builtin(err, "errors", errors);
    return err;
}

// NewPromiseCapability permits arbitrary constructors, including ones that
// provide callbacks unrelated to this engine's internal Promise representation.
pub fn capabilityExecutor(vm: *VM, holder: V, args: []const V) Error!V {
    const cap = Object.from(holder).data.capability;
    if (!cap.on_value.is(V.undef) or !cap.on_error.is(V.undef)) return vm.typeError("Promise executor already called");
    cap.on_value = arg(args, 0);
    cap.on_error = arg(args, 1);
    return V.undef;
}

fn capability(vm: *VM, ctor: V) Error!V {
    return childCapability(vm, ctor, 0);
}

// The intrinsic constructor exposes only the child, never its resolvers.
// A pending input keeps a capability with both callbacks unset so settle
// can distinguish it from other internal reactions targeting a promise.
fn subscribe(vm: *VM, input: V, on_value: V, on_error: V, ctor: V) Error!V {
    const p = Object.from(input).data.promise.*;
    if (!ctor.is(vm.realm.promise_ctor) or vm.options.expose_async_hooks) {
        const holder = try childCapability(vm, ctor, p.context.id);
        try then(vm, input, on_value, on_error, holder);
        return Object.from(holder).data.capability.promise;
    }
    const child = try pending(vm);
    if (p.state == .pending) {
        const holder = try vm.heap.object(V.nil, .{ .capability = .{ .promise = child } });
        try then(vm, input, on_value, on_error, holder);
    } else {
        try enqueue(vm, p, on_value, on_error, child, vm.continuation_data, true);
        if (p.state == .rejected and vm.options.track_rejections) _ = vm.unhandled.remove(input);
    }
    return child;
}

fn childCapability(vm: *VM, ctor: V, trigger: u64) Error!V {
    const holder = try vm.heap.object(V.nil, .{ .capability = .{} });
    const cap = Object.from(holder).data.capability;
    if (ctor.is(vm.realm.promise_ctor)) {
        cap.promise = try pendingFrom(vm, trigger);
        const pair = try resolvers(vm, cap.promise);
        cap.on_value = pair.resolve_fn;
        cap.on_error = pair.reject_fn;
    } else {
        if (!ops.constructor(ctor)) return vm.typeError("Promise constructor expected");
        const init = try b.native(vm, .promise_executor, "", 2, holder);
        cap.promise = try vm.construct(ctor, &.{init}, ctor);
        if (!ops.callable(cap.on_value) or !ops.callable(cap.on_error)) return vm.typeError("Invalid promise capability");
    }
    return holder;
}

fn promiseResolve(vm: *VM, ctor: V, value: V) Error!V {
    if (!ctor.isObject()) return vm.typeError("Promise constructor expected");
    if (isPromise(value) and (try vm.get(value, "constructor")).is(ctor)) return value;
    const holder = try capability(vm, ctor);
    try resolve(vm, holder, value, false);
    return Object.from(holder).data.capability.promise;
}

fn speciesConstructor(vm: *VM, obj: V) Error!V {
    if (vm.protectors.promise_species and intrinsicPromise(vm, obj) and vm.canSkipBuiltin()) return vm.realm.promise_ctor;
    const ctor = try vm.get(obj, "constructor");
    if (ctor.is(V.undef)) return vm.realm.promise_ctor;
    if (!ctor.isObject()) return vm.typeError("Invalid Promise constructor");
    const value = try vm.get(ctor, vm.sym(.species).bytes());
    if (value.nullish()) return vm.realm.promise_ctor;
    if (!ops.constructor(value)) return vm.typeError("Invalid Promise species");
    return value;
}

fn reaction(vm: *VM, op: Name, arity: u32, data: V) Error!V {
    const callback = try b.native(vm, .promise_handler, "", arity, data);
    Object.from(callback).data.native.name = op;
    return callback;
}

fn element(vm: *VM, receiver: V, fn_resolve: V, state_value: V, key: V, value: V) Error!void {
    const state = Object.from(state_value).itemSlice();
    const cap = Object.from(state[0]).data.capability;
    const name = state[3].bytes();
    const race = eq(name, "race");
    const values = state[1];
    if (!race) {
        if (key.isNumber()) try Object.from(values).append(&vm.heap, V.undef) else try vm.put(values, key.bytes(), V.undef);
    }
    const item = try vm.call(fn_resolve, receiver, &.{value});
    var on_value = cap.on_value;
    var on_error = cap.on_error;
    if (!race) {
        const data = try vm.array(&.{ state_value, key, V.no });
        if (!eq(name, "any")) on_value = try reaction(vm, "fulfillElement", 1, data);
        if (!eq(name, "all") and !eq(name, "allKeyed")) on_error = try reaction(vm, "rejectElement", 1, data);
        state[2] = V.num(state[2].asNum() + 1);
    }
    _ = try vm.call(try vm.get(item, "then"), item, &.{ on_value, on_error });
}

fn decrement(vm: *VM, state: []V) Error!V {
    state[2] = V.num(state[2].asNum() - 1);
    if (state[2].asNum() != 0) return V.undef;
    const any = eq(state[3].bytes(), "any");
    const value = if (any) try aggregateError(vm, state[1]) else state[1];
    const cap = Object.from(state[0]).data.capability;
    return vm.call(if (any) cap.on_error else cap.on_value, V.undef, &.{value});
}

fn aggregate(vm: *VM, callee: V, receiver: V, name: Name, source: V, holder: V) Error!void {
    const fn_resolve = try vm.get(receiver, "resolve");
    if (!ops.callable(fn_resolve)) return vm.typeError("Promise.resolve must be a function");
    const keyed = std.mem.endsWith(u8, name, "Keyed");
    const values = if (keyed) try vm.heap.object(V.nil, .ordinary) else try vm.array(&.{});
    // Keep one outstanding count until iteration finishes. A custom then
    // method can call either handler synchronously, possibly more than once.
    const state = try vm.array(&.{ holder, values, V.int(1), try vm.str(name), callee, receiver });
    if (keyed) {
        const objects = @import("objects.zig");
        if (!source.isObject()) return vm.typeError("Expected object of promises");
        for (try objects.keys(vm, source, false, .all)) |key| {
            const d = (try objects.own(vm, source, key.bytes())) orelse continue;
            if (!d.enumerable) continue;
            try element(vm, receiver, fn_resolve, state, key, try vm.get(source, key.bytes()));
        }
    } else {
        const it = try iterator.from(vm, source, false);
        var count: usize = 0;
        while (true) : (count += 1) {
            try vm.tick();
            const step = try iterator.next(vm, it);
            if (step.done) break;
            errdefer {
                const reason = vm.exception;
                iterator.close(vm, it) catch {};
                vm.exception = reason;
            }
            try element(vm, receiver, fn_resolve, state, V.int(count), step.value);
        }
    }
    if (!eq(name, "race")) _ = try decrement(vm, Object.from(state).itemSlice());
}

pub fn handler(vm: *VM, n: mem.Native, value: V) Error!V {
    if (eq(n.name, "rejectIterator")) {
        iterator.close(vm, n.data) catch {};
        vm.exception = value;
        return error.Exception;
    }
    if (eq(n.name, "missingThrow")) return vm.typeError("Delegate iterator has no throw method");
    if (eq(n.name, "iteratorResult")) return iterator.result(vm, .{ .value = value, .done = n.data.is(V.yes) });
    const data = Object.from(n.data).itemSlice();
    if (eq(n.name, "finallyFulfill") or eq(n.name, "finallyReject")) {
        const next = try promiseResolve(vm, data[1], try vm.call(data[0], V.undef, &.{}));
        const restore = try reaction(vm, "restore", 0, try vm.array(&.{ value, V.boolean(eq(n.name, "finallyReject")) }));
        return vm.call(try vm.get(next, "then"), next, &.{restore});
    }
    if (eq(n.name, "restore")) {
        if (data[1].is(V.yes)) {
            vm.exception = data[0];
            return error.Exception;
        }
        return data[0];
    }
    if (data[2].is(V.yes)) return V.undef;
    data[2] = V.yes;
    const state = Object.from(data[0]).itemSlice();
    const values = state[1];
    const name = state[3].bytes();
    const rejected = eq(n.name, "rejectElement");
    const item = if (std.mem.startsWith(u8, name, "allSettled")) blk: {
        const entry = try vm.object(.object, .ordinary);
        try vm.put(entry, "status", try vm.str(if (rejected) "rejected" else "fulfilled"));
        try vm.put(entry, if (rejected) "reason" else "value", value);
        break :blk entry;
    } else value;
    const key = data[1];
    if (key.isNumber()) {
        Object.from(values).remember();
        Object.from(values).itemSlice()[@intFromFloat(key.asNum())] = item;
    } else try vm.put(values, key.bytes(), item);
    return decrement(vm, state);
}

pub fn static(vm: *VM, name: Name, callee: V, this: V, args: []const V) Error!V {
    const value = arg(args, 0);
    if (eq(name, "resolve")) return promiseResolve(vm, this, value);
    if (eq(name, "try")) {
        if (!ops.constructor(this)) return vm.typeError("Promise constructor expected");
        const result = vm.call(value, V.undef, args[@min(args.len, 1)..]) catch |err| {
            if (err != error.Exception) return err;
            const reason = takeException(vm);
            const rejected = try capability(vm, this);
            try resolve(vm, rejected, reason, true);
            return Object.from(rejected).data.capability.promise;
        };
        return promiseResolve(vm, this, result);
    }
    const holder = try capability(vm, this);
    const cap = Object.from(holder).data.capability;
    if (eq(name, "withResolvers")) {
        const result = try vm.object(.object, .ordinary);
        try vm.put(result, "promise", cap.promise);
        try vm.put(result, "resolve", cap.on_value);
        try vm.put(result, "reject", cap.on_error);
        return result;
    }
    if (eq(name, "reject")) {
        try resolve(vm, holder, value, true);
    } else aggregate(vm, callee, this, name, value, holder) catch |err| {
        if (err != error.Exception) return err;
        try resolve(vm, holder, takeException(vm), true);
    };
    return cap.promise;
}

pub fn method(vm: *VM, name: Name, this: V, args: []const V) Error!V {
    const callback = arg(args, 0);
    if (eq(name, "catch")) return vm.call(try vm.get(this, "then"), this, &.{ V.undef, callback });
    if (eq(name, "finally")) {
        if (!this.isObject()) return vm.typeError("Invalid finally receiver");
        const ctor = try speciesConstructor(vm, this);
        var fulfilled = callback;
        var rejected = callback;
        if (ops.callable(callback)) {
            const data = try vm.array(&.{ callback, ctor });
            fulfilled = try reaction(vm, "finallyFulfill", 1, data);
            rejected = try reaction(vm, "finallyReject", 1, data);
        }
        return vm.call(try vm.get(this, "then"), this, &.{ fulfilled, rejected });
    }
    if (!isPromise(this)) return vm.typeError("Invalid Promise receiver");
    return subscribe(vm, this, callback, arg(args, 1), try speciesConstructor(vm, this));
}

pub fn drain(vm: *VM) Error!void {
    return drainImpl(vm, !vm.defer_wakeups);
}

/// Explicit microtask checkpoints do not run event-loop tasks.
pub fn checkpoint(vm: *VM) Error!void {
    return drainImpl(vm, false);
}

// A reaction result can have a user supplied resolve/reject pair. In
// the d8 dialect, failure of resolve enters reject, and a throw from that
// path can still be caught by an enclosing handler invocation.
fn fulfillReaction(vm: *VM, dest: V, value: V) Error!void {
    resolve(vm, dest, value, false) catch |err| {
        if (err != error.Exception or !vm.options.dialect.d8 or !dest.isObject() or Object.from(dest).data != .capability)
            return err;
        try resolve(vm, dest, takeException(vm), true);
    };
}

fn deliver(vm: *VM, job: rt.Job, value: V, reject: bool) Error!void {
    const child = job.result;
    if (job.action != .intrinsic)
        return if (reject) resolve(vm, child, value, true) else fulfillReaction(vm, child, value);
    if (!vm.options.expose_async_hooks and (reject or !value.isObject())) {
        // This job runs once. Preserve the elided native call's limits.
        try vm.tick();
        if (vm.callLimitReached()) return vm.rangeError("Maximum call stack size exceeded");
        return settle(vm, child, value, reject);
    }
    // Looking up "then" can run arbitrary JS and expose the resolver's
    // stack. Use a real native call in the original constructor's realm.
    const realm = Object.from(child).realm.?;
    // d8 reports a cycle in an intrinsic reaction in the handler's
    // realm. An explicit capability still uses its supplied resolver.
    const cycle = vm.options.dialect.d8 and value.is(child) and ops.callable(job.callback);
    const saved = vm.enterRealm(if (cycle) vm.callbackRealm(job.callback) orelse realm else realm);
    defer _ = vm.enterRealm(saved);
    const pair = try resolvers(vm, child);
    _ = try vm.call(if (reject) pair.reject_fn else pair.resolve_fn, V.undef, &.{value});
}

fn runJob(vm: *VM, job: rt.Job) Error!void {
    if (job.empty_args) {
        _ = try @import("execution.zig").jobCallback(vm, job.callback, &.{});
    } else if (job.action == .resume_task) {
        // Same entry accounting and realm as the internal async_resume
        // adapter. The queue roots the suspension until this step returns.
        try vm.tick();
        if (vm.callLimitReached()) return vm.rangeError("Maximum call stack size exceeded");
        vm.call_depth += 1;
        defer vm.call_depth -= 1;
        const saved = vm.enterRealm(Object.from(job.callback).realm.?);
        defer _ = vm.enterRealm(saved);
        _ = @import("execution.zig").resumeAsync(vm, job.callback, job.argument, false) catch |err| return vm.allocationError(err);
    } else if (job.action == .thenable) {
        try runExecutor(vm, job.result, job.callback, job.argument, V.undef);
    } else if (!ops.callable(job.callback)) {
        try deliver(vm, job, job.argument, job.reject);
    } else {
        const value = @import("execution.zig").jobCallback(vm, job.callback, &.{job.argument}) catch |err| {
            if (err != error.Exception or job.result.is(V.undef)) return err;
            return deliver(vm, job, takeException(vm), true);
        };
        deliver(vm, job, value, false) catch |err| {
            if (err != error.Exception or !vm.options.dialect.d8 or job.result.is(V.undef)) return err;
            try deliver(vm, job, takeException(vm), true);
        };
    }
}

fn drainImpl(vm: *VM, wakeups: bool) Error!void {
    if (vm.draining_jobs) return;
    vm.draining_jobs = true;
    defer vm.draining_jobs = false;
    // Jobs may replace the current context and trigger collection. Keep
    // the event loop's context rooted until all reactions finish.
    const previous = vm.continuation_data;
    var roots = rt.NativeRoots{ .values = &.{previous} };
    if (!previous.is(V.undef)) roots.link(vm);
    defer {
        vm.continuation_data = previous;
        if (!previous.is(V.undef)) roots.unlink(vm);
    }
    defer vm.clearKeptObjects();
    var poll: u8 = 0;
    while (true) : (poll +%= 1) {
        // Drain the entire chain of reactions before processing host work.
        while (vm.jobs.len == 0) {
            if (!wakeups or vm.waiters.items.len == 0 or !try @import("shared.zig").poll(vm, null)) return;
        }
        if (poll == 0) try vm.safepoint();
        try vm.tick();

        // The front remains a root and the async stack origin while the
        // callback runs. An enqueue may move the buffer. Consume only the
        // job we started, even when the embedder handles its exception.
        const job = vm.jobs.front().?;
        vm.active_job = true;
        defer {
            vm.active_job = false;
            _ = vm.jobs.popFront();
        }
        vm.continuation_data = job.context;
        const task = if (vm.options.expose_async_hooks) hooks.run(vm, job, runJob) else runJob(vm, job);
        task catch |err| {
            if (err != error.Exception) return err;
            const report = vm.report_microtask_error orelse return err;
            // The callback's realm handles the failure even if a different
            // realm queued the job. For an absent handler, use the realm
            // of the capability's reject function where available.
            const fallback = if (job.result.isObject() and Object.from(job.result).data == .capability)
                Object.from(job.result).data.capability.on_error
            else
                V.undef;
            const owner = if (ops.callable(job.callback)) job.callback else fallback;
            const realm = vm.callbackRealm(owner) orelse vm.realm;
            const previous_realm = vm.enterRealm(realm);
            defer _ = vm.enterRealm(previous_realm);
            try report(vm);
        };
    }
}

/// Recover the asynchronous callers from the actual pending reactions.
/// The active job stays at the front even when its callback enqueues more.
pub fn traceStart(vm: *VM) V {
    if (!vm.active_job) return V.undef;
    const job = vm.jobs.front().?;
    if (job.action == .resume_task) return Object.from(job.callback).data.generator.promise;
    if (job.callback.isObject()) {
        const data = Object.from(job.callback).data;
        if (data == .native and data.native.family == .async_resume)
            return Object.from(data.native.data).data.generator.promise;
    }
    return childPromise(job.result);
}

fn childPromise(value: V) V {
    if (value.isObject() and Object.from(value).data == .capability)
        return Object.from(value).data.capability.promise;
    return value;
}

pub const TraceParent = struct {
    promise: V,
    suspension: ?*mem.Suspension = null,
    combinator: V = V.undef,
    receiver: V = V.undef,
    index: V = V.undef,
};

pub fn traceParent(promise: V) ?TraceParent {
    if (!isPromise(promise)) return null;
    const p = Object.from(promise);
    // With multiple subscribers there is no unique caller.
    if (p.data.promise.state != .pending or p.itemSlice().len != 4) return null;
    const reactions = p.itemSlice();
    for (reactions[0..2]) |callback| {
        if (!callback.isObject()) continue;
        const obj = Object.from(callback);
        if (obj.data != .native) continue;
        const n = obj.data.native;
        if (n.family == .async_resume) {
            const g = Object.from(n.data).data.generator;
            if (g.state != .suspended or g.pc == 0) return null;
            return .{ .promise = g.promise, .suspension = g };
        }
        if (n.family == .promise_handler and (eq(n.name, "fulfillElement") or eq(n.name, "rejectElement"))) {
            const data = Object.from(n.data).itemSlice();
            if (!data[1].isNumber()) continue;
            const state = Object.from(data[0]).itemSlice();
            return .{
                .promise = childPromise(state[0]),
                .combinator = state[4],
                .receiver = state[5],
                .index = data[1],
            };
        }
    }
    if (reactions[0].isObject()) {
        const on_value = Object.from(reactions[0]).data;
        if (on_value == .native and on_value.native.family == .promise_resolver)
            return .{ .promise = Object.from(on_value.native.data).itemSlice()[0] };
    }
    return .{ .promise = childPromise(reactions[2]) };
}
