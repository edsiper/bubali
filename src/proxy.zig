//! Proxy internal methods. Each trap observes its original receiver and
//! property key. Invariants use the target's state *after* the trap returns.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("value.zig").Value;
const mem = @import("heap.zig");
const Name = mem.Name;
const Object = mem.Object;
const Descriptor = mem.Descriptor;
const Partial = @import("descriptor.zig").Partial;
const compatible = @import("descriptor.zig").compatible;
const objects = @import("objects.zig");
const ops = @import("operations.zig");
const reject = objects.reject;
const Proxy = @FieldType(mem.Data, "proxy");

// Forwarding to a target can re-enter another internal method without
// creating a JS call frame (e.g. a cycle through a prototype and proxy).
fn enter(vm: *VM) Error!void {
    if (vm.proxy_depth >= 256) return vm.rangeError("Maximum call stack size exceeded");
    vm.proxy_depth += 1;
}

pub fn revoked(vm: *VM, comptime operation: Name) Error {
    return vm.typeError("Cannot perform '" ++ operation ++ "' on a proxy that has been revoked");
}

pub fn method(vm: *VM, p: Proxy, comptime name: Name) Error!?V {
    if (p.handler.is(V.nil)) return revoked(vm, name);
    const trap = try vm.get(p.handler, name);
    if (trap.nullish()) return null;
    if (!ops.callable(trap)) return vm.typeError("Proxy trap must be a function");
    return trap;
}

fn invariant(vm: *VM) Error {
    return vm.typeError("Proxy trap violated a target invariant");
}

pub fn getPrototype(vm: *VM, p: Proxy) Error!V {
    try enter(vm);
    defer vm.proxy_depth -= 1;
    const trap = try method(vm, p, "getPrototypeOf") orelse return objects.getPrototype(vm, p.target);
    const result = try vm.call(trap, p.handler, &.{p.target});
    if (!result.isObject() and !result.is(V.nil)) return invariant(vm);
    if (!try objects.extensible(vm, p.target) and !result.is(try objects.getPrototype(vm, p.target))) return invariant(vm);
    return result;
}

pub fn setPrototype(vm: *VM, p: Proxy, proto: V, strict: bool) Error!bool {
    try enter(vm);
    defer vm.proxy_depth -= 1;
    const trap = try method(vm, p, "setPrototypeOf") orelse return objects.setPrototype(vm, p.target, proto, strict);
    const ok = ops.truthy(try vm.call(trap, p.handler, &.{ p.target, proto }));
    if (!ok) return reject(vm, strict, "Proxy refused to set prototype");
    if (!try objects.extensible(vm, p.target) and !proto.is(try objects.getPrototype(vm, p.target))) return invariant(vm);
    return true;
}

pub fn extensible(vm: *VM, p: Proxy) Error!bool {
    try enter(vm);
    defer vm.proxy_depth -= 1;
    const trap = try method(vm, p, "isExtensible") orelse return objects.extensible(vm, p.target);
    const result = ops.truthy(try vm.call(trap, p.handler, &.{p.target}));
    if (result != try objects.extensible(vm, p.target)) return invariant(vm);
    return result;
}

pub fn prevent(vm: *VM, p: Proxy) Error!bool {
    try enter(vm);
    defer vm.proxy_depth -= 1;
    const trap = try method(vm, p, "preventExtensions") orelse return objects.prevent(vm, p.target);
    const ok = ops.truthy(try vm.call(trap, p.handler, &.{p.target}));
    if (ok and try objects.extensible(vm, p.target)) return invariant(vm);
    return ok;
}

pub fn get(access: objects.Access, vm: *VM, p: Proxy, key: Name, receiver: V) Error!V {
    try enter(vm);
    defer vm.proxy_depth -= 1;
    // A host read may have no JS caller. Both method lookup and the
    // target's descriptor check can re-enter JS and collect.
    var live = [_]V{ p.target, p.handler, receiver, V.undef, V.undef };
    var roots = rt.NativeRoots{ .values = &live };
    roots.link(vm);
    defer roots.unlink(vm);
    const trap = try method(vm, p, "get") orelse return objects.getFrom(access, vm, p.target, key, receiver);
    // A computed key may come from a temporary conversion. Its original
    // byte slice need not survive the trap.
    live[4] = try vm.keyValue(key);
    const result = try access.invoke(vm, p.target, trap, p.handler, &.{ p.target, live[4], receiver });
    live[3] = result;
    if (try objects.own(vm, p.target, live[4].bytes())) |d| {
        if (!d.configurable) {
            if (d.accessor and d.get.is(V.undef) and !result.is(V.undef)) return invariant(vm);
            if (!d.accessor and !d.writable and !ops.sameValue(result, d.value)) {
                const name = try vm.describe(live[4]);
                return vm.typeError(try std.mem.concat(vm.temp(), u8, &.{
                    "'get' on proxy: property '",                                                                                                        name,
                    "' is a read-only and non-configurable data property on the proxy target but the proxy did not return its actual value (expected '", try vm.describe(d.value),
                    "' but got '",                                                                                                                       try vm.describe(result),
                    "')",
                }));
            }
        }
    }
    return result;
}

pub fn set(vm: *VM, p: Proxy, key: Name, value: V, receiver: V, strict: bool, symbol: V) Error!bool {
    try enter(vm);
    defer vm.proxy_depth -= 1;
    const trap = try method(vm, p, "set") orelse return objects.set(vm, p.target, key, value, receiver, strict, symbol);
    const ok = ops.truthy(try vm.call(trap, p.handler, &.{ p.target, try vm.keyValue(key), value, receiver }));
    if (!ok) return reject(vm, strict, "Proxy set trap returned false");
    if (try objects.own(vm, p.target, key)) |d| {
        if (!d.configurable) {
            if (d.accessor and d.set.is(V.undef)) return invariant(vm);
            if (!d.accessor and !d.writable and !ops.sameValue(value, d.value)) return invariant(vm);
        }
    }
    return true;
}

pub fn has(vm: *VM, p: Proxy, key: Name) Error!bool {
    try enter(vm);
    defer vm.proxy_depth -= 1;
    const trap = try method(vm, p, "has") orelse return objects.has(vm, p.target, key);
    const result = ops.truthy(try vm.call(trap, p.handler, &.{ p.target, try vm.keyValue(key) }));
    if (!result) {
        if (try objects.own(vm, p.target, key)) |old| {
            if (!old.configurable or !try objects.extensible(vm, p.target)) return invariant(vm);
        }
    }
    return result;
}

pub fn remove(vm: *VM, p: Proxy, key: Name, strict: bool) Error!bool {
    try enter(vm);
    defer vm.proxy_depth -= 1;
    const trap = try method(vm, p, "deleteProperty") orelse return objects.remove(vm, p.target, key, strict);
    const ok = ops.truthy(try vm.call(trap, p.handler, &.{ p.target, try vm.keyValue(key) }));
    if (!ok) return reject(vm, strict, "Proxy refused to delete property");
    if (try objects.own(vm, p.target, key)) |d| {
        if (!d.configurable or !try objects.extensible(vm, p.target)) return invariant(vm);
    }
    return true;
}

pub fn own(vm: *VM, p: Proxy, key: Name) Error!?Descriptor {
    try enter(vm);
    defer vm.proxy_depth -= 1;
    const trap = try method(vm, p, "getOwnPropertyDescriptor") orelse return objects.own(vm, p.target, key);
    const k = try vm.keyValue(key);
    const result = try vm.call(trap, p.handler, &.{ p.target, k });
    if (!result.isObject() and !result.is(V.undef)) return invariant(vm);
    const old = try objects.own(vm, p.target, key);
    if (result.is(V.undef)) {
        const d = old orelse return null;
        if (!d.configurable or !try objects.extensible(vm, p.target)) return invariant(vm);
        return null;
    }
    const can_add = try objects.extensible(vm, p.target);
    const d = (try Partial.parse(vm, result)).complete(null, objects.keySymbol(k));
    if (old) |current| {
        if (!compatible(current, d) or (!d.configurable and (current.configurable or (!d.accessor and !d.writable and current.writable)))) return invariant(vm);
    } else if (!can_add or !d.configurable) return invariant(vm);
    return d;
}

pub fn define(vm: *VM, p: Proxy, key: Name, desc: Partial, symbol: V, strict: bool) Error!bool {
    try enter(vm);
    defer vm.proxy_depth -= 1;
    const trap = try method(vm, p, "defineProperty") orelse return objects.definePartial(vm, p.target, key, desc, symbol, strict);
    const ok = ops.truthy(try vm.call(trap, p.handler, &.{ p.target, try vm.keyValue(key), try desc.object(vm) }));
    if (!ok) return reject(vm, strict, "Proxy refused to define property");
    const old = try objects.own(vm, p.target, key);
    const can_add = try objects.extensible(vm, p.target);
    const fixed = desc.configurable == false;
    if (old) |d| {
        if (!compatible(d, desc.complete(d, symbol)) or (fixed and d.configurable) or
            (!d.configurable and !d.accessor and d.writable and desc.writable == false)) return invariant(vm);
    } else if (!can_add or fixed) return invariant(vm);
    return true;
}

pub fn keys(vm: *VM, obj: V, enumerable_only: bool, mode: objects.KeyMode) Error![]const V {
    try enter(vm);
    defer vm.proxy_depth -= 1;
    const p = Object.from(obj).data.proxy;
    const trap = try method(vm, p, "ownKeys") orelse return objects.keys(vm, p.target, enumerable_only, mode);
    const result = try vm.call(trap, p.handler, &.{p.target});
    if (!result.isObject()) return invariant(vm);
    const len = try ops.length(vm, try vm.get(result, "length"));
    if (len > std.math.maxInt(u32)) return vm.rangeError("Invalid array length");
    var all: std.ArrayList(V) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (0..len) |i| {
        try vm.tick();
        const value = try vm.getIndex(result, i);
        if (!value.isString() and value.tag() != .symbol) return invariant(vm);
        try all.append(vm.temp(), value);
    }
    for (all.items) |key| {
        if ((try seen.getOrPut(vm.temp(), key.bytes())).found_existing) return invariant(vm);
    }
    const can_add = try objects.extensible(vm, p.target);
    const target_keys = try objects.keys(vm, p.target, false, .all);
    var missing = false;
    for (target_keys) |key| {
        const d = try objects.own(vm, p.target, key.bytes());
        if (!seen.contains(key.bytes()) and (!can_add or (d != null and !d.?.configurable))) missing = true;
    }
    if (missing or (!can_add and target_keys.len != all.items.len)) return invariant(vm);
    var filtered: std.ArrayList(V) = .empty;
    for (all.items) |key| {
        if ((mode == .strings and !key.isString()) or (mode == .symbols and key.isString())) continue;
        if (enumerable_only) {
            const d = try own(vm, p, key.bytes()) orelse continue;
            if (!d.enumerable) continue;
        }
        try filtered.append(vm.temp(), key);
    }
    return filtered.items;
}
