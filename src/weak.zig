//! Weak references and finalization registries. Only the callback and held
//! values of a registry are traced. Cleanup always runs outside the collector.
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const mem = @import("heap.zig");
const Object = mem.Object;
const V = @import("value.zig").Value;
const eq = @import("text.zig").eq;
const ops = @import("operations.zig");
const weakKey = @import("collections.zig").weakKey;
const b = @import("builtins.zig");

pub fn install(vm: *VM) Error!void {
    try b.methods(vm, vm.proto(.weak_ref), .weak, &.{.{ "deref", 0 }});
    try b.methods(vm, vm.proto(.finalization_registry), .weak, &.{ .{ "register", 2 }, .{ "unregister", 1 } });
    try b.tagObject(vm, vm.proto(.weak_ref), "WeakRef");
    try b.tagObject(vm, vm.proto(.finalization_registry), "FinalizationRegistry");
}

pub fn construct(vm: *VM, is_ref: bool, target: V, arg: V) Error!V {
    if (target.is(V.undef)) return vm.typeError(if (is_ref) "Constructor WeakRef requires 'new'" else "Constructor FinalizationRegistry requires 'new'");
    if (is_ref) {
        if (!weakKey(vm, arg)) return vm.typeError("WeakRef: invalid target");
        const proto = try vm.prototypeFrom(target, .weak_ref);
        try vm.kept_alive.put(vm.heap.payloadAllocator(), arg, {});
        return vm.heap.object(proto, .{ .weak_ref = arg });
    }
    if (!ops.callable(arg)) return vm.typeError("FinalizationRegistry: cleanup must be callable");
    return vm.heap.object(try vm.prototypeFrom(target, .finalization_registry), .{ .registry = .{ .callback = arg } });
}

pub fn invoke(vm: *VM, name: mem.Name, this: V, args: []const V) Error!V {
    if (!this.isObject()) return vm.typeError("Invalid weak reference receiver");
    const obj = Object.from(this);
    if (eq(name, "deref")) {
        if (obj.data != .weak_ref) return vm.typeError("Expected WeakRef");
        const target = obj.data.weak_ref;
        if (!target.is(V.undef)) try vm.kept_alive.put(vm.heap.payloadAllocator(), target, {});
        return target;
    }
    if (obj.data != .registry) return vm.typeError("Expected FinalizationRegistry");
    const key = b.arg(args, 0);
    if (!weakKey(vm, key)) return vm.typeError(if (eq(name, "register")) "FinalizationRegistry.prototype.register: invalid target" else "Invalid unregister token");
    if (eq(name, "register")) {
        const held = b.arg(args, 1);
        if (key.is(held)) return vm.typeError("FinalizationRegistry.prototype.register: target and holdings must not be same");
        const token = b.arg(args, 2);
        if (!token.is(V.undef) and !weakKey(vm, token)) return vm.typeError("Invalid unregister token");
        try obj.itemList().appendSlice(vm.heap.payloadAllocator(), &.{ key, held, token });
        return V.undef;
    }
    var out: usize = 0;
    const cells = obj.itemSlice();
    var i: usize = 0;
    while (i < cells.len) : (i += 3) {
        if (cells[i + 2].is(key)) continue;
        if (i != out) @memcpy(cells[out..][0..3], cells[i..][0..3]);
        out += 3;
    }
    obj.itemList().shrinkRetainingCapacity(out);
    return V.boolean(out != cells.len);
}

pub fn cleanup(vm: *VM, registry: V) Error!void {
    const obj = Object.from(registry);
    // Remove each record before calling the callback. It can unregister
    // other cells, append new ones or re-enter the VM.
    var i: usize = 0;
    while (i < obj.itemSlice().len) {
        const cells = obj.itemSlice();
        if (!cells[i].is(V.empty)) {
            i += 3;
            continue;
        }
        const held = cells[i + 1];
        const end = cells.len - 3;
        if (i != end) @memcpy(cells[i..][0..3], cells[end..][0..3]);
        obj.itemList().shrinkRetainingCapacity(end);
        _ = try vm.call(obj.data.registry.callback, V.undef, &.{held});
        i = 0;
    }
}

/// Disposing a realm cancels cleanups already posted by that realm.
/// Live registrations can still have a different target lifetime.
pub fn discardCleared(registry: V) void {
    const obj = Object.from(registry);
    obj.data.registry.queued = false;
    const cells = obj.itemSlice();
    var out: usize = 0;
    var i: usize = 0;
    while (i < cells.len) : (i += 3) {
        if (cells[i].is(V.empty)) continue;
        if (out != i) @memcpy(cells[out..][0..3], cells[i..][0..3]);
        out += 3;
    }
    obj.itemList().shrinkRetainingCapacity(out);
}
