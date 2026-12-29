//! Promise observation for the optional d8 async_hooks API. A promise
//! stores two numbers, never a strong reference to its parent. Only
//! enabled observers are rooted by the engine.
const std = @import("std");
const rt = @import("vm.zig");
const mem = @import("heap.zig");
const b = @import("builtins.zig");
const ops = @import("operations.zig");
const eq = @import("text.zig").eq;
const V = @import("value.zig").Value;
const Object = mem.Object;
const VM = rt.Engine;
const Error = rt.Error;

pub const Context = struct { id: u64 = 0, trigger: u64 = 0 };
pub const State = struct {
    current: Context = .{ .id = 1 },
    await_parent: u64 = 0,
    next_id: u64 = 2,
    next_hook: u64 = 0,
    enabled: std.ArrayList(V) = .empty,
};
const Event = enum { init, before, after, promiseResolve };

pub fn install(vm: *VM) Error!void {
    const api = try vm.object(.object, .ordinary);
    const proto = try vm.object(.object, .ordinary);
    const ctor = try b.native(vm, .async_hooks, "AsyncHook", 0, proto);
    const obj = Object.from(ctor);
    obj.data.native.constructible = true;
    try obj.put(vm.a, "prototype", .{ .value = proto, .enumerable = false, .configurable = false });
    try vm.builtin(proto, "constructor", ctor);
    for ([_]mem.Name{ "enable", "disable" }) |name|
        try obj.itemList().append(vm.heap.payloadAllocator(), try b.native(vm, .async_hooks, name, 0, V.undef));
    for ([_]mem.Name{ "createHook", "executionAsyncId", "triggerAsyncId" }) |name|
        try vm.put(api, name, try b.native(vm, .async_hooks, name, 0, ctor));
    try vm.put(vm.realm.global, "async_hooks", api);
}

fn create(vm: *VM, ctor: V, handlers: V) Error!V {
    const constructor = Object.from(ctor);
    const hook = try vm.heap.object(constructor.data.native.data, .{ .async_hook = .{ .order = vm.async_hooks.next_hook } });
    vm.async_hooks.next_hook += 1;
    try vm.put(hook, "enable", constructor.itemSlice()[0]);
    try vm.put(hook, "disable", constructor.itemSlice()[1]);
    // Read the observer once, in callback order, and keep the captured
    // functions in private traced slots independent of later mutations.
    inline for (@typeInfo(Event).@"enum".field_names) |name| {
        const fn_value = if (handlers.isObject()) try vm.get(handlers, name) else V.undef;
        try Object.from(hook).itemList().append(vm.heap.payloadAllocator(), if (ops.callable(fn_value)) fn_value else V.undef);
    }
    return hook;
}

pub fn invoke(vm: *VM, n: mem.Native, callee: V, this: V, args: []const V) Error!V {
    const state = &vm.async_hooks;
    if (eq(n.name, "executionAsyncId")) return V.int(state.current.id);
    if (eq(n.name, "triggerAsyncId")) return V.int(state.current.trigger);
    if (eq(n.name, "createHook")) {
        if (args.len != 1 or !args[0].isObject()) return vm.fail(.err, "Invalid arguments passed to createHook");
        return create(vm, n.data, args[0]);
    }
    if (eq(n.name, "AsyncHook")) return create(vm, callee, V.undef);
    if (!this.isObject() or Object.from(this).data != .async_hook)
        return vm.fail(.err, "Invalid 'this' passed instead of AsyncHooks instance");
    const hook = &Object.from(this).data.async_hook;
    const enable = eq(n.name, "enable");
    if (enable == hook.active) return V.undef;
    // Hook order follows creation even after disable/enable pairs.
    var index: usize = 0;
    while (index < state.enabled.items.len and Object.from(state.enabled.items[index]).data.async_hook.order < hook.order) index += 1;
    if (enable) try state.enabled.insert(vm.heap.payloadAllocator(), index, this) else {
        std.debug.assert(state.enabled.items[index].is(this));
        _ = state.enabled.orderedRemove(index);
    }
    hook.active = enable;
    return V.undef;
}

fn notify(vm: *VM, event: Event, args: []const V) Error!void {
    // Arbitrary user code may change the list or create more promises.
    // Never retain its backing slice across a call. Bound this delivery
    // to hooks which existed on entry and honor immediate disables.
    const state = &vm.async_hooks;
    const limit = state.next_hook;
    var start: u64 = 0;
    var index: usize = 0;
    vm.gc_block += 1;
    defer vm.gc_block -= 1;
    while (index < state.enabled.items.len) {
        const obj = Object.from(state.enabled.items[index]);
        const order = obj.data.async_hook.order;
        if (order >= limit) break;
        if (order < start) {
            index += 1;
            continue;
        }
        start = order + 1;
        const callback = obj.itemSlice()[@backingInt(event)];
        if (callback.is(V.undef)) {
            index += 1;
            continue;
        }
        _ = try vm.call(callback, V.undef, args);
        // A callback can remove itself or other preceding observers.
        while (index > 0 and (index > state.enabled.items.len or Object.from(state.enabled.items[index - 1]).data.async_hook.order >= start)) index -= 1;
    }
}

pub fn init(vm: *VM, promise: V, trigger: u64) Error!void {
    const state = &vm.async_hooks;
    const id = state.next_id;
    state.next_id += 1;
    Object.from(promise).data.promise.context = .{ .id = id, .trigger = trigger };
    if (state.enabled.items.len != 0) try notify(vm, .init, &.{ V.int(id), try vm.str("PROMISE"), V.int(trigger), promise });
}

pub fn resolving(vm: *VM, promise: V) Error!void {
    if (vm.async_hooks.enabled.items.len == 0) return;
    const context = Object.from(promise).data.promise.context;
    try notify(vm, .promiseResolve, &.{V.int(context.id)});
}

pub fn run(vm: *VM, job: rt.Job, comptime execute: fn (*VM, rt.Job) Error!void) Error!void {
    if (!job.result.isObject()) return execute(vm, job);
    const data = &Object.from(job.result).data;
    const promise = if (data.* == .capability) data.capability.promise else job.result;
    if (!@import("promises.zig").isPromise(promise)) return execute(vm, job);
    const context = Object.from(promise).data.promise.context;
    const old = vm.async_hooks.current;
    {
        vm.async_hooks.current = context;
        defer vm.async_hooks.current = old;
        try notify(vm, .before, &.{V.int(context.id)});
        try execute(vm, job);
    }
    try notify(vm, .after, &.{V.int(context.id)});
}
