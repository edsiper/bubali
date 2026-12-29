//! Explicit resource management. Slot 0 holds a pending thrown completion
//! (V.empty means none, including when 'throw undefined' is possible).
//! The remaining slots are triples: receiver/value, method, call convention.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const mem = @import("heap.zig");
const Name = mem.Name;
const Object = mem.Object;
const V = @import("value.zig").Value;
const eq = @import("text.zig").eq;
const ops = @import("operations.zig");
const b = @import("builtins.zig");
const promises = @import("promises.zig");
const arg = b.arg;
const Kind = enum(u8) { sync, asynchronous, fallback, adopt, deferred, placeholder };

pub fn install(vm: *VM) Error!void {
    for ([_]bool{ false, true }) |async_stack| {
        const proto = vm.proto(if (async_stack) .async_disposable else .disposable);
        const data = V.boolean(async_stack);
        try b.tagObject(vm, proto, if (async_stack) "AsyncDisposableStack" else "DisposableStack");
        try Object.from(proto).put(vm.a, "disposed", .{
            .accessor = true,
            .enumerable = false,
            .writable = false,
            .get = try b.native(vm, .resource, "get disposed", 0, data),
        });
        for ([_]struct { Name, u32 }{ .{ "use", 1 }, .{ "adopt", 2 }, .{ "defer", 1 }, .{ "move", 0 } }) |item| {
            try vm.builtin(proto, item[0], try b.native(vm, .resource, item[0], item[1], data));
        }
        const name = if (async_stack) "disposeAsync" else "dispose";
        const dispose = try b.native(vm, .resource, name, 0, data);
        try vm.builtin(proto, name, dispose);
        try b.symbolMethod(vm, proto, if (async_stack) .asyncDispose else .dispose, dispose);
    }
    try b.symbolMethod(vm, vm.proto(.async_iterator), .asyncDispose, try b.native(vm, .resource, "[Symbol.asyncDispose]", 0, V.undef));
}

pub fn create(vm: *VM, async_stack: bool) Error!V {
    const stack = try vm.object(if (async_stack) .async_disposable else .disposable, .{ .resources = .{ .async_stack = async_stack } });
    try Object.from(stack).itemList().append(vm.heap.payloadAllocator(), V.empty);
    return stack;
}

fn push(vm: *VM, stack: V, item: V, method: V, kind: Kind) Error!void {
    try Object.from(stack).itemList().appendSlice(vm.heap.payloadAllocator(), &.{ item, method, V.int(@backingInt(kind)) });
}

pub fn use(vm: *VM, stack: V, item: V, async_hint: bool) Error!void {
    if (item.nullish()) {
        if (async_hint) try push(vm, stack, V.undef, V.undef, .placeholder);
        return;
    }
    if (!item.isObject()) return vm.typeError("Expected a disposable object");
    var kind: Kind = .sync;
    var method = V.undef;
    if (async_hint) {
        method = try vm.get(item, vm.sym(.asyncDispose).bytes());
        kind = if (method.nullish()) .fallback else .asynchronous;
    }
    if (method.nullish()) method = try vm.get(item, vm.sym(.dispose).bytes());
    if (!ops.callable(method)) return vm.typeError("Missing or invalid disposal method");
    try push(vm, stack, item, method, kind);
}

pub fn suppress(vm: *VM, stack: V, reason: V) Error!void {
    const slot = &Object.from(stack).itemSlice()[0];
    if (slot.is(V.empty)) {
        slot.* = reason;
    } else {
        const result = try @import("error_stack.zig").create(vm, vm.proto(.suppressed_error));
        try @import("error_stack.zig").capture(vm, result, "SuppressedError");
        try vm.builtin(result, "error", reason);
        try vm.builtin(result, "suppressed", slot.*);
        slot.* = result;
    }
}

fn call(vm: *VM, item: V, method: V, kind: Kind) Error!V {
    return switch (kind) {
        .adopt => vm.call(method, V.undef, &.{item}),
        .deferred => vm.call(method, V.undef, &.{}),
        else => vm.call(method, item, &.{}),
    };
}

/// Returns a promise only when an asynchronous disposal needs suspension.
/// The compiler resumes this operation after each await, with no extra jobs.
pub fn next(vm: *VM, stack: V) Error!V {
    const obj = Object.from(stack);
    const state = &obj.data.resources;
    while (obj.itemSlice().len > 1) {
        const index = obj.itemSlice().len - 3;
        const slots = obj.itemSlice()[index..];
        const kind: Kind = @fromBackingInt(@as(u8, @intFromFloat(slots[2].asNum())));
        const sync = kind == .sync or ((kind == .adopt or kind == .deferred) and !state.async_stack);
        if (sync and state.needs_await and !state.has_awaited) {
            state.needs_await = false;
            return promises.wrap(vm, V.undef, false);
        }
        const item = slots[0];
        const method = slots[1];
        obj.itemList().shrinkRetainingCapacity(index);
        if (kind == .placeholder) {
            state.needs_await = true;
            continue;
        }
        const result = call(vm, item, method, kind) catch |err| {
            if (err != error.Exception) return err;
            const reason = promises.takeException(vm);
            if (kind == .fallback) {
                state.has_awaited = true;
                return promises.wrap(vm, reason, true);
            }
            try suppress(vm, stack, reason);
            continue;
        };
        if (!sync) {
            state.has_awaited = true;
            return promises.wrap(vm, if (kind == .fallback) V.undef else result, false);
        }
    }
    if (state.needs_await and !state.has_awaited) {
        state.needs_await = false;
        return promises.wrap(vm, V.undef, false);
    }
    const reason = obj.itemSlice()[0];
    obj.itemSlice()[0] = V.empty;
    if (!reason.is(V.empty)) {
        vm.exception = reason;
        return error.Exception;
    }
    return V.undef;
}

fn runAsync(vm: *VM, stack: V, dest: V) Error!void {
    const waiting = next(vm, stack) catch |err| {
        if (err != error.Exception) return err;
        return promises.resolve(vm, dest, promises.takeException(vm), true);
    };
    if (waiting.is(V.undef)) return promises.resolve(vm, dest, V.undef, false);
    const pair = try vm.array(&.{ stack, dest });
    const yes = try b.native(vm, .resource, "next", 1, pair);
    const no = try b.native(vm, .resource, "throw", 1, pair);
    try promises.then(vm, waiting, yes, no, V.undef);
}

fn asyncDisposeIterator(vm: *VM, receiver: V) Error!V {
    const method = try vm.get(receiver, "return");
    const dest = try promises.pending(vm);
    if (method.nullish()) {
        try promises.resolve(vm, dest, V.undef, false);
    } else {
        const promise = try promises.wrap(vm, try vm.call(method, receiver, &.{}), false);
        try promises.then(vm, promise, try b.native(vm, .resource, "done", 0, V.undef), V.undef, dest);
    }
    return dest;
}

fn checked(vm: *VM, n: mem.Native, receiver: V, args: []const V) Error!V {
    const name = n.name;
    if (eq(name, "[Symbol.asyncDispose]")) return asyncDisposeIterator(vm, receiver);
    const async_stack = n.data.is(V.yes);
    if (!receiver.isObject() or Object.from(receiver).data != .resources or Object.from(receiver).data.resources.async_stack != async_stack) return vm.typeError("Invalid disposable stack receiver");
    const obj = Object.from(receiver);
    const state = &obj.data.resources;
    if (eq(name, "get disposed")) return V.boolean(state.disposed);
    if (eq(name, "dispose") or eq(name, "disposeAsync")) {
        if (state.disposed) return if (async_stack) promises.wrap(vm, V.undef, false) else V.undef;
        state.disposed = true;
        if (async_stack) {
            const result = try promises.pending(vm);
            try runAsync(vm, receiver, result);
            return result;
        }
        return next(vm, receiver);
    }
    if (state.disposed) return vm.referenceError("Stack is already disposed");
    if (eq(name, "move")) {
        const result = try create(vm, async_stack);
        std.mem.swap(std.ArrayList(V), obj.itemList(), Object.from(result).itemList());
        state.disposed = true;
        return result;
    }
    const first = arg(args, 0);
    if (eq(name, "use")) {
        try use(vm, receiver, first, async_stack);
        return first;
    }
    const adopt = eq(name, "adopt");
    const method = if (adopt) arg(args, 1) else first;
    if (!ops.callable(method)) return vm.typeError("Expected a disposal callback");
    try push(vm, receiver, if (adopt) first else V.undef, method, if (adopt) .adopt else .deferred);
    return if (adopt) first else V.undef;
}

pub fn invoke(vm: *VM, n: mem.Native, this: V, args: []const V) Error!V {
    if (eq(n.name, "done")) return V.undef;
    if (eq(n.name, "next") or eq(n.name, "throw")) {
        const data = Object.from(n.data).itemSlice();
        if (eq(n.name, "throw")) try suppress(vm, data[0], arg(args, 0));
        try runAsync(vm, data[0], data[1]);
        return V.undef;
    }
    return checked(vm, n, this, args) catch |err| {
        if (err != error.Exception or !(eq(n.name, "disposeAsync") or eq(n.name, "[Symbol.asyncDispose]"))) return err;
        return promises.wrap(vm, promises.takeException(vm), true);
    };
}
