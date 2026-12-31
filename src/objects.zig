const std = @import("std");
const runtime = @import("vm.zig");
const VM = runtime.Engine;
const Error = runtime.Error;
const mem = @import("heap.zig");
const Name = mem.Name;
const Object = mem.Object;
const Descriptor = mem.Descriptor;
const bc = @import("bytecode.zig");
const V = bc.Value;
const text = @import("text.zig");
const proxy = @import("proxy.zig");
const Partial = @import("descriptor.zig").Partial;
const typed = @import("typed_arrays.zig");
const ops = @import("operations.zig");
const eq = text.eq;
const computed_limit = @import("shapes.zig").computed_limit;

/// Describe a receiver in a diagnostic. Do not run getters, user conversion
/// code or proxy traps while formatting an exception.
pub fn diagnosticClass(value: V) Name {
    if (value.isString()) return "String";
    if (value.isBool()) return "Boolean";
    if (value.isNumber()) return "Number";
    if (!value.isObject()) return "Object";
    const obj = Object.from(value);
    if (obj.data == .array) return "Array";
    if (obj.array_flags.console == .root) return "console";
    if (obj.array_flags.console == .context) return "Context";
    if (obj.data == .native or obj.data == .function) return "Function";
    var proto = obj.proto;
    var depth: usize = 0;
    while (proto.isObject() and depth < 64) : (depth += 1) {
        const p = Object.from(proto);
        if (p.props.get("constructor")) |ctor| {
            if (ctor.accessor or !ops.callable(ctor.value)) break;
            const d = Object.from(ctor.value).props.get("name") orelse break;
            if (!d.accessor and d.value.isString() and d.value.bytes().len != 0) return d.value.bytes();
            break;
        }
        proto = p.proto;
    }
    return "Object";
}

/// Error formatting must not perform ToPropertyKey on an object. In
/// particular leave proxy traps and custom primitive conversions untouched.
pub fn diagnosticKey(vm: *VM, key: V) Error!?Name {
    if (key.tag() == .symbol) return try ops.symbolString(vm, key);
    if (!key.isObject()) return try ops.toString(vm, key);
    const obj = Object.from(key);
    if (obj.data == .function and !obj.data.function.code.opaque_source) {
        return try text.fromUtf8(vm.temp(), obj.data.function.code.source);
    }
    var current = key;
    var depth: usize = 0;
    while (current.isObject() and depth < 64) : (depth += 1) {
        const p = Object.from(current);
        if (p.data == .proxy) return "#<Object>";
        if (p.props.get("toString")) |method| {
            if (method.accessor or !method.value.isObject()) return null;
            const fn_obj = Object.from(method.value);
            if (fn_obj.data != .native or fn_obj.data.native.family != .object or
                !eq(fn_obj.data.native.name, "toString")) return null;
            return try std.mem.concat(vm.temp(), u8, &.{ "#<", diagnosticClass(key), ">" });
        }
        current = p.proto;
    }
    return null;
}

pub fn nullAccess(vm: *VM, base: V, key: V, op: bc.Op) Error {
    if (op == .remove) return vm.typeError("Cannot convert undefined or null to object");
    if (op == .get and key.is(vm.sym(.iterator))) return vm.typeError(if (base.is(V.nil))
        "object null is not iterable (cannot read property Symbol(Symbol.iterator))"
    else
        "undefined is not iterable (cannot read property Symbol(Symbol.iterator))");
    const prefix: Name = if (op == .set) "Cannot set properties of " else "Cannot read properties of ";
    const subject: Name = if (base.is(V.nil)) "null" else "undefined";
    const action: Name = if (op == .set) " (setting '" else " (reading '";
    const detail = diagnosticKey(vm, key) catch |err| return err;
    const message = if (detail) |label|
        std.mem.concat(vm.temp(), u8, &.{ prefix, subject, action, label, "')" })
    else
        std.mem.concat(vm.temp(), u8, &.{ prefix, subject });
    return vm.typeError(message catch |err| return err);
}

pub fn private(key: Name) bool {
    return key.len > 0 and key[0] == 0xfe;
}

// Shell-private symbols use the private namespace without a class
// brand. They are visible only to a holder of the original symbol.
pub fn privateSymbol(key: Name) bool {
    return private(key) and key.len > 1 and key[1] == '@';
}

pub fn restricted(vm: *VM, v: V) bool {
    const obj = Object.from(v);
    if (obj.data == .access_policy) return @import("shell_test.zig").denied(vm, obj);
    const owner = obj.realm orelse return false;
    return v.is(owner.global) and (!owner.detached_bindings.is(V.undef) or
        (owner != vm.realm and (!owner.allow_global_access or !vm.realm.allow_global_access)));
}
fn globalAccess(vm: *VM, v: V) Error!void {
    if (restricted(vm, v)) return vm.typeError("no access");
}
fn privateFailure(vm: *VM, key: Name, reason: enum { brand, get, set }) Error {
    const sep = std.mem.findScalar(u8, key, ':') orelse return vm.typeError("Invalid private member");
    const name = key[sep + 1 ..];
    if (reason == .brand) {
        if (std.mem.findScalar(u8, key[0..sep], ' ')) |i| if (i + 1 < sep) {
            return vm.typeError(std.mem.concat(vm.temp(), u8, &.{ "Receiver must be an instance of class ", key[i + 1 .. sep] }) catch return error.OutOfMemory);
        };
        return vm.typeError(std.mem.concat(vm.temp(), u8, &.{ "Cannot read private member ", name, " from an object whose class did not declare it" }) catch return error.OutOfMemory);
    }
    return vm.typeError(std.mem.concat(vm.temp(), u8, &.{ "'", name, "' was defined without a ", if (reason == .set) "setter" else "getter" }) catch return error.OutOfMemory);
}

pub fn arrayIndex(key: Name) ?u32 {
    if (key.len == 0 or key.len > 10 or (key.len > 1 and key[0] == '0')) return null;
    var n: u64 = 0;
    for (key) |c| {
        if (!std.ascii.isDigit(c)) return null;
        n = n * 10 + c - '0';
    }
    if (n >= std.math.maxInt(u32)) return null;
    return @intCast(n);
}

pub fn prototype(vm: *VM, v: V) V {
    return switch (v.tag()) {
        .object => Object.from(v).proto,
        .string => vm.proto(.string),
        .primitive => if (v.isBool()) vm.proto(.boolean) else V.nil,
        .number => vm.proto(.number),
        .bigint => vm.proto(.bigint),
        .symbol => vm.proto(.symbol),
        .cell => unreachable,
    };
}

pub fn box(vm: *VM, v: V) Error!V {
    if (v.isObject()) return v;
    if (v.nullish()) return vm.typeError("Cannot convert undefined or null to object");
    return vm.heap.object(prototype(vm, v), .{ .boxed = v });
}

pub fn stringValue(v: V) ?V {
    if (v.isString()) return v;
    if (v.isObject()) switch (Object.from(v).data) {
        .boxed => |x| if (x.isString()) return x,
        else => {},
    };
    return null;
}

fn mapped(obj: *Object, key: Name) ?*V {
    const index = switch (obj.data) {
        .arguments => arrayIndex(key) orelse return null,
        .realm_api => if (eq(key, "shared")) @as(u32, 0) else return null,
        else => return null,
    };
    if (index >= obj.itemSlice().len) return null;
    const slot = &obj.itemSlice()[index];
    return if (slot.tag() == .cell) slot else null;
}

pub fn own(vm: *VM, v: V, key: Name) Error!?Descriptor {
    if (stringValue(v)) |s| {
        if (eq(key, "length")) return Descriptor.constant(V.int(s.ptr(@import("value.zig").String).length));
        if (arrayIndex(key)) |i| {
            const part = s.ptr(@import("value.zig").String).slice(i, @as(usize, i) + 1);
            if (part.len > 0) return .{ .value = try vm.str(part), .writable = false, .configurable = false };
        }
    }
    if (!v.isObject()) return null;
    if (Object.from(v).data == .access_policy) {
        if (try @import("shell_test.zig").intercepted(vm, Object.from(v), key)) |descriptor| return descriptor;
    }
    if (restricted(vm, v)) {
        if (key.len > 0 and key[0] == 0xff) return null;
        return vm.typeError("no access");
    }
    const obj = Object.from(v);
    if (obj.data == .array) {
        if (eq(key, "length")) return .{ .value = V.int(obj.indexedLength()), .enumerable = false, .configurable = false, .writable = obj.array_flags.length_writable };
        if (arrayIndex(key)) |index| {
            if (index < obj.itemSlice().len and !obj.itemSlice()[index].is(V.empty)) {
                return .{ .value = obj.itemSlice()[index], .writable = !obj.array_flags.frozen, .configurable = !obj.array_flags.sealed };
            }
        }
    }
    if (typed.numericIndex(v, key)) |i| {
        const view = obj.data.view.*;
        if (i >= view.length()) return null;
        const mutable = !view.backing().immutable;
        return .{ .value = try typed.get(vm, view, i), .writable = mutable, .configurable = mutable };
    }
    try obj.materializeFields(vm);
    if (mapped(obj, key)) |slot| {
        var d = obj.props.get(key) orelse return null;
        d.value = slot.ptr(@import("value.zig").Cell).value;
        return d;
    }
    if (private(key)) return obj.props.get(key);
    if (obj.data == .proxy) return proxy.own(vm, obj.data.proxy, key);
    if (obj.data == .namespace) {
        try @import("modules.zig").access(vm, v, key);
        var d = obj.props.get(key) orelse return null;
        if (d.value.tag() == .cell) {
            d.value = d.value.ptr(@import("value.zig").Cell).value;
            if (d.value.is(V.empty)) return vm.referenceError("Export is not yet initialized");
        }
        return d;
    }
    const d = obj.props.get(key) orelse return null;
    if (d.value.is(V.empty) and obj.data == .function and eq(key, "prototype")) return try materializePrototype(vm, obj, d);
    if (d.metadata.bound_prefixes != 0) return try materializeName(vm, obj, d);
    return d;
}

/// Complete the data property installed by makeClosure. The function may
/// have acquired a dictionary or reached the old generation since creation.
/// Publish the receiver only after its constructor link is ready.
pub fn materializePrototype(vm: *VM, obj: *Object, d: Descriptor) Error!Descriptor {
    std.debug.assert(obj.data.function.code.kind == .function and d.value.is(V.empty) and !d.configurable and !d.accessor);
    const previous = vm.enterRealm(obj.realm.?);
    defer _ = vm.enterRealm(previous);
    const proto = try vm.object(.object, .ordinary);
    try Object.from(proto).initConstructor(vm.a, obj.valueOf());
    var ready = d;
    ready.value = proto;
    obj.remember();
    if (!obj.props.replace("prototype", ready)) unreachable;
    return ready;
}

/// Copy the current name, including any pending bind prefixes. A named
/// accessor or Proxy still performs its Get now, exactly once. Later changes
/// to the source cannot alter the saved data property on the new function.
pub fn callableName(vm: *VM, target: V, bound: bool) Error!Descriptor {
    const obj = Object.from(target);
    var count: u31 = @intFromBool(bound);
    const original = blk: {
        if (obj.props.callable()) |record| {
            count +|= record.bound_prefixes;
            break :blk record.fields[1];
        }
        if (obj.data == .bound or (obj.data == .native and obj.data.native.family == .wrapped)) {
            if (obj.props.get("name")) |d| if (d.metadata.bound_prefixes != 0) {
                count +|= d.metadata.bound_prefixes;
                break :blk d.value;
            };
        }
        break :blk try vm.get(target, "name");
    };
    return .{ .value = if (original.isString()) original else try vm.str(""), .writable = false, .enumerable = false, .metadata = .{ .bound_prefixes = count } };
}

fn materializeName(vm: *VM, obj: *Object, d: Descriptor) Error!Descriptor {
    // V8 iterates through consecutive binds. Wrapped functions require
    // another realm transition. Enforce the depth limit without recursing
    // on the native stack, even for a chain built by a long-running loop.
    if (vm.options.dialect.d8 and d.metadata.bound_prefixes >= vm.options.max_call_depth) {
        var remaining = vm.options.max_call_depth -| vm.call_depth;
        var cur = obj;
        var count = d.metadata.bound_prefixes;
        while (count > 0) {
            if (cur.data == .bound) {
                count -= 1;
                cur = Object.from(cur.data.bound.target);
            } else if (cur.data == .native and cur.data.native.family == .wrapped) {
                if (remaining == 0) return vm.rangeError("Maximum call stack size exceeded");
                remaining -= 1;
                cur = Object.from(cur.data.native.data);
            } else break;
        }
    }
    const suffix = d.value.bytes();
    const prefix = "bound ";
    const len = @as(usize, d.metadata.bound_prefixes) *| prefix.len;
    if (len +| suffix.len > 128 * 1024 * 1024) return vm.rangeError("Invalid string length");
    const buf = try vm.temp().alloc(u8, len + suffix.len);
    for (0..d.metadata.bound_prefixes) |i| @memcpy(buf[i * prefix.len ..][0..prefix.len], prefix);
    @memcpy(buf[len..], suffix);
    const name = try vm.str(buf);
    obj.remember();
    var stored = d;
    stored.value = name;
    stored.metadata.bound_prefixes = 0;
    if (!obj.props.replace("name", stored)) unreachable;
    return stored;
}

pub fn has(vm: *VM, v: V, key: Name) Error!bool {
    if (private(key)) return v.isObject() and Object.from(v).props.contains(key);
    var current = v;
    var hops: usize = 1;
    while (!current.nullish()) : (current = prototype(vm, current)) {
        if (hops % 64 == 0) try vm.work(64 * 32);
        hops += 1;
        if (current.isObject() and Object.from(current).data == .proxy)
            return proxy.has(vm, Object.from(current).data.proxy, key);
        if (current.isObject() and Object.from(current).data == .namespace) {
            try @import("modules.zig").access(vm, current, key);
            return Object.from(current).props.contains(key);
        }
        if (typed.numericIndex(current, key)) |index| return index < Object.from(current).data.view.length();
        if (current.isObject() and eq(key, "name")) {
            const fn_obj = Object.from(current);
            if ((fn_obj.data == .bound or fn_obj.data == .native) and fn_obj.props.contains(key)) return true;
        }
        if (try own(vm, current, key) != null) return true;
    }
    return false;
}

/// Reflect unboxed formal parameters from the most recent activation.
/// Parameter initialization is a short prologue. Scan it only for a legacy
/// Function.arguments read, so ordinary functions need no extra slot map.
fn reflectedArguments(vm: *VM, f: *runtime.Frame) Error![]const V {
    const code = f.code;
    if (!vm.options.dialect.d8 or f.args.len == 0) return f.args;
    const parameters = code.reflectedParameters();
    if (parameters.len == 0) return f.args;
    const args = try vm.temp().dupe(V, f.args);
    var seen: std.AutoHashMapUnmanaged(bc.Index, void) = .empty;
    // Last occurrence wins for duplicate sloppy parameter names.
    var end = parameters.len;
    while (end >= 2) : (end -= 2) {
        const load = parameters[end - 2];
        const init = parameters[end - 1];
        if ((try seen.getOrPut(vm.temp(), init.a)).found_existing or load.b >= args.len) continue;
        const value = f.registers[init.a];
        if (value.tag() != .cell and !value.is(V.empty)) args[load.b] = value;
    }
    return args;
}

/// Non-strict ordinary functions use legacy stack inspection. The d8
/// dialect puts this behavior on Function.prototype, so inherited access,
/// shadowing and an explicitly supplied receiver use normal property lookup.
pub fn legacyAccessor(vm: *VM, receiver: V, caller: bool, setter: bool) Error!V {
    if (receiver.isObject()) {
        const obj = Object.from(receiver);
        if (obj.data == .native and obj.data.native.family == .host) return if (setter) V.undef else V.nil;
        if (obj.data == .function) {
            const code = obj.data.function.code;
            if (code.kind == .function and !code.strict and !code.async_fn and !code.generator)
                return if (setter) V.undef else legacyValue(vm, receiver, caller);
        }
    }
    return vm.typeError("'caller', 'callee', and 'arguments' properties may not be accessed on strict mode functions or the arguments objects for calls to them");
}

fn legacyValue(vm: *VM, v: V, caller: bool) Error!V {
    var frame = vm.frame;
    while (frame) |f| : (frame = f.parent) {
        if (!f.callee.is(v)) continue;
        if (caller) {
            var parent = f.parent orelse return V.nil;
            while (parent.code.eval_mode) parent = parent.parent orelse return V.nil;
            if (parent.code.strict or parent.code.kind == .script or parent.code.kind == .module) return V.nil;
            if (vm.options.dialect.d8) {
                if (parent.callback != null) return V.nil;
            } else if (parent.code.kind != .function or parent.code.async_fn or parent.code.generator) return V.nil;
            return parent.callee;
        }
        const args = try vm.object(.object, .arguments);
        Object.from(args).data.arguments = @intCast(f.args.len);
        for (try reflectedArguments(vm, f), 0..) |item, i| try vm.put(args, try indexString(vm, i), item);
        try vm.builtin(args, "length", V.int(f.args.len));
        try vm.builtin(args, "callee", v);
        try vm.builtin(args, vm.sym(.iterator).bytes(), vm.realm.array_values);
        return args;
    }
    return V.nil;
}

/// Only the outermost bytecode access has every temporary in the frame.
/// Native callers can hold other values or borrowed storage across a trap.
pub const Access = enum {
    native,
    frame,

    pub fn invoke(self: Access, vm: *VM, base: V, callback: V, receiver: V, args: []const V) Error!V {
        if (self == .frame and vm.canRootCallback(callback))
            return vm.callRooted(base, callback, receiver, args, V.undef);
        return vm.call(callback, receiver, args);
    }
};

pub fn get(vm: *VM, v: V, key: Name, receiver: V) Error!V {
    return getFrom(.native, vm, v, key, receiver);
}

pub fn getFrom(access: Access, vm: *VM, v: V, key: Name, receiver: V) Error!V {
    if (v.nullish()) return vm.typeError("Cannot read properties of null or undefined");
    if (!vm.options.dialect.d8 and v.isObject()) {
        const obj = Object.from(v);
        if (obj.data == .function and (eq(key, "caller") or eq(key, "arguments"))) {
            const code = obj.data.function.code;
            if (code.kind == .function and !code.strict and !code.async_fn and !code.generator)
                return legacyValue(vm, v, eq(key, "caller"));
        }
    }
    if (private(key)) {
        if (!v.isObject()) return vm.typeError("Invalid private field receiver");
        const d = Object.from(v).props.get(key) orelse {
            if (privateSymbol(key)) return V.undef;
            return privateFailure(vm, key, .brand);
        };
        if (!d.accessor) return d.value;
        if (d.get.is(V.undef)) return privateFailure(vm, key, .get);
        return access.invoke(vm, v, d.get, receiver, &.{});
    }
    var current = v;
    var hops: usize = 1;
    while (!current.nullish()) : (current = prototype(vm, current)) {
        if (hops % 64 == 0) try vm.work(64 * 32);
        hops += 1;
        if (current.isObject() and Object.from(current).data == .proxy)
            return proxy.get(access, vm, Object.from(current).data.proxy, key, receiver);
        if (typed.numericIndex(current, key)) |i| return typed.get(vm, Object.from(current).data.view.*, i);
        if (try own(vm, current, key)) |desc| {
            if (!desc.accessor) return desc.value;
            if (desc.get.is(V.undef)) return V.undef;
            return access.invoke(vm, v, desc.get, receiver, &.{});
        }
    }
    return V.undef;
}

pub fn reject(vm: *VM, strict: bool, msg: Name) Error!bool {
    if (strict) return vm.typeError(msg);
    return false;
}

fn arrayLength(vm: *VM, value: V) Error!u32 {
    // ArraySetLength performs ToUint32 followed by a distinct ToNumber.
    const size = text.toUint32(try vm.number(value));
    if (@as(f64, @floatFromInt(size)) != try vm.number(value)) return vm.rangeError("Invalid array length");
    return size;
}

pub fn setLength(vm: *VM, obj: *Object, value: V, strict: bool) Error!bool {
    const size = try arrayLength(vm, value);
    if (!obj.array_flags.length_writable) return reject(vm, strict, "Array length is read-only");
    if (size > 0 and obj.array_flags.intrinsic_prototype) vm.protectors.no_elements = false;
    if (size < obj.indexedLength()) {
        var limit = size;
        if (obj.array_flags.sealed) {
            var i = obj.itemSlice().len;
            while (i > size) {
                i -= 1;
                if (!obj.itemSlice()[i].is(V.empty)) {
                    limit = @intCast(i + 1);
                    break;
                }
            }
        }
        for (obj.props.keys(), 0..) |name, field_index| {
            const d = obj.props.at(field_index);
            if (arrayIndex(name)) |i| if (i >= limit and !d.configurable) {
                limit = i + 1;
            };
        }
        var i = obj.props.count();
        while (i != 0) {
            i -= 1;
            const name = obj.props.keys()[i];
            if (arrayIndex(name)) |index| if (index >= limit) try obj.remove(vm.a, name);
        }
        if (obj.itemSlice().len > limit) {
            try obj.writableElements(&vm.heap, 0);
            obj.itemList().shrinkRetainingCapacity(limit);
        }
        obj.data.array.length = limit;
        if (limit != size) return reject(vm, strict, "Cannot delete array element");
    } else {
        if (size > obj.indexedLength()) {
            obj.array_flags.had_holes = true;
            obj.array_flags.initial_dense = false;
        }
        obj.data.array.length = size;
    }
    return true;
}

pub fn definePartial(vm: *VM, v: V, key: Name, partial: Partial, symbol: V, strict: bool) Error!bool {
    if (!v.isObject()) return reject(vm, strict, "Expected object");
    const obj = Object.from(v);
    if (obj.data == .proxy and privateSymbol(key)) return reject(vm, strict, "Cannot define a private symbol on a proxy");
    if (obj.data == .proxy) return proxy.define(vm, obj.data.proxy, key, partial, symbol, strict);
    var normalized = partial;
    if (obj.data == .array and eq(key, "length") and partial.value != null)
        normalized.value = V.int(try arrayLength(vm, partial.value.?));
    const prior = try own(vm, v, key);
    return define(vm, v, key, normalized.complete(prior, symbol), strict);
}

// An insertion can make a normalized array dense enough to store in a
// contiguous prefix again. Existing-key writes keep the dictionary. Do
// not move indexed accessors or properties with nonstandard attributes.
fn restoreElements(vm: *VM, obj: *Object, index: u32) Error!void {
    const n = @max(obj.indexedLength(), index + 1);
    if (n > (1 << 25) or n > 8 * (obj.props.count() + 1)) return;
    const dict = try obj.dictionaryStorage(vm.a);
    var count: usize = 0;
    for (dict.keys(), dict.values()) |key, d| {
        if (arrayIndex(key) == null) continue;
        if (d.accessor or !d.writable or !d.enumerable or !d.configurable) return;
        count += 1;
    }
    if (n > 8 * (count + 1)) return;
    try obj.writableElements(&vm.heap, n);
    obj.itemList().items.len = n;
    @memset(obj.itemSlice(), V.empty);
    obj.array_flags.profile = .smi;
    obj.array_flags.had_holes = true;
    obj.array_flags.sparse_indices = false;
    var i = dict.count();
    while (i > 0) {
        i -= 1;
        const key = dict.keys()[i];
        const k = arrayIndex(key) orelse continue;
        const value = dict.values()[i].value;
        obj.itemSlice()[k] = value;
        obj.observeElement(value);
        vm.heap.payloadAllocator().free(key);
        dict.orderedRemoveAt(i);
    }
}

/// Define a complete descriptor. Array holes and sparse descriptors share
/// one logical index space, even when the length is close to 2^32.
pub fn define(vm: *VM, v: V, key: Name, input: Descriptor, strict: bool) Error!bool {
    var desc = input;
    if (!v.isObject()) return reject(vm, strict, "Cannot define a property on a primitive");
    const obj = Object.from(v);
    if (obj.data == .access_policy) try globalAccess(vm, v);
    if (obj.data == .wasm_aggregate) return vm.typeError("Cannot define a property of a WebAssembly object");
    if (obj.data == .proxy and privateSymbol(key)) return reject(vm, strict, "Cannot define a private symbol on a proxy");
    if (obj.data == .proxy) return proxy.define(vm, obj.data.proxy, key, Partial.from(desc), desc.symbol, strict);
    if (typed.numericIndex(v, key)) |i| {
        const view = obj.data.view.*;
        if (view.backing().immutable and i < view.length() and !desc.accessor and desc.enumerable and !desc.writable and !desc.configurable and
            ops.sameValue(try typed.get(vm, view, i), desc.value)) return true;
        if (view.backing().immutable or i >= view.length() or desc.accessor or !desc.enumerable or !desc.writable or !desc.configurable)
            return reject(vm, strict, "Invalid typed array property");
        try typed.set(vm, view, i, desc.value);
        return true;
    }
    if (obj.data == .array and eq(key, "length") and !desc.accessor) desc.value = V.int(try arrayLength(vm, desc.value));
    const old = try own(vm, v, key);
    if (old) |current| {
        if (obj.data == .namespace) {
            if (!desc.accessor and !desc.configurable and current.enumerable == desc.enumerable and desc.writable == current.writable and ops.sameValue(desc.value, current.value)) return true;
            return reject(vm, strict, "Cannot change an export");
        }
        if (!@import("descriptor.zig").compatible(current, desc))
            return reject(vm, strict, try std.mem.concat(vm.temp(), u8, &.{ "Cannot redefine property: ", if (key.len > 0 and key[0] >= 0xfe) "[symbol]" else key }));
    } else if (!obj.flags.extensible and !privateSymbol(key)) {
        if (!strict) return false;
        return vm.typeError(try std.mem.concat(vm.temp(), u8, &.{ "Cannot define property ", if (key.len > 0 and key[0] >= 0xfe) "[symbol]" else key, ", object is not extensible" }));
    }
    if (mapped(obj, key)) |slot| {
        if (!desc.accessor) vm.heap.setCell(slot.*, desc.value);
        if (desc.accessor or !desc.writable) slot.* = V.undef else if (obj.data == .realm_api) desc.value = V.undef;
    }
    if (obj.data == .array) {
        if (eq(key, "length")) {
            if (!obj.array_flags.length_writable) return true;
            // A failed shrink restores the length to one past the last
            // undeletable element, but a requested writable change sticks.
            defer obj.array_flags.length_writable = desc.writable;
            return setLength(vm, obj, desc.value, strict);
        }
        if (arrayIndex(key)) |index| {
            if (index >= obj.indexedLength() and !obj.array_flags.length_writable) return reject(vm, strict, "Array length is read-only");
            if (obj.array_flags.profile == .dictionary and old == null and !desc.accessor and desc.writable and desc.configurable and desc.enumerable)
                try restoreElements(vm, obj, index);
            if (!desc.accessor and desc.enumerable and desc.configurable == !obj.array_flags.sealed and desc.writable == !obj.array_flags.frozen and
                obj.denseIndex(index))
            {
                try obj.writableElements(&vm.heap, index + 1);
                if (index >= obj.itemSlice().len) {
                    const start = obj.itemSlice().len;
                    try obj.itemList().resize(vm.heap.payloadAllocator(), index + 1);
                    @memset(obj.itemSlice()[start..], V.empty);
                }
                try obj.remove(vm.a, key);
                obj.itemSlice()[index] = desc.value;
                if (vm.options.dialect.native_syntax) obj.observeElement(desc.value);
            } else {
                try obj.put(vm.a, key, desc);
                if (index < obj.itemSlice().len) {
                    try obj.writableElements(&vm.heap, 0);
                    obj.itemSlice()[index] = V.empty;
                }
            }
            if (index > obj.indexedLength()) obj.array_flags.had_holes = true;
            obj.data.array.length = @max(obj.indexedLength(), index + 1);
            return true;
        }
    }
    try obj.put(vm.a, key, desc);
    if (obj.array_flags.profile == .dictionary and old == null and obj.data == .ordinary and !desc.accessor and
        desc.writable and desc.configurable and desc.enumerable and (arrayIndex(key) orelse bc.none) < 8 * obj.props.count())
        obj.array_flags.profile = .object;
    if (old) |previous| {
        if (!previous.accessor and previous.writable and (desc.accessor or !desc.writable))
            @import("jit_global.zig").changed(vm, obj, key);
    }
    return true;
}

fn writeFailure(vm: *VM, receiver: V, key: Name, strict: bool, reason: enum { getter, frozen, redefine }) Error!bool {
    if (!strict) return false;
    const name = try vm.describe(try vm.keyValue(key));
    const class = diagnosticClass(receiver);
    return vm.typeError(switch (reason) {
        .getter => try std.mem.concat(vm.temp(), u8, &.{ "Cannot set property ", name, " of #<", class, "> which has only a getter" }),
        .frozen => try std.mem.concat(vm.temp(), u8, &.{ "Cannot assign to read only property '", name, "' of object '#<", class, ">'" }),
        .redefine => try std.mem.concat(vm.temp(), u8, &.{ "Cannot redefine property: ", name }),
    });
}

/// Whether assigning an absent key to a plain object only has to append it.
/// Every object on the prototype chain must be plain too, and an inherited
/// property must neither run a setter nor forbid the write.
fn addable(vm: *VM, first: *Object, key: Name) bool {
    if (first.data != .ordinary or !first.flags.extensible or first.array_flags.profile == .dictionary or first.valueOf().is(vm.realm.global) or
        first.valueOf().is(vm.realm.bindings())) return false;
    var obj = first;
    for (0..8) |depth| {
        if (obj.data != .ordinary or obj.realm != vm.realm or restricted(vm, obj.valueOf())) return false;
        if (obj.props.getIndex(key)) |i| {
            if (depth == 0) return false;
            const d = obj.props.at(i);
            return !d.accessor and d.writable;
        }
        if (obj.proto.is(V.nil)) return true;
        if (!obj.proto.isObject()) return false;
        obj = Object.from(obj.proto);
    }
    return false;
}

pub fn set(vm: *VM, v: V, key: Name, value: V, receiver: V, strict: bool, symbol: V) Error!bool {
    return setFrom(.native, vm, v, key, value, receiver, strict, symbol);
}

pub fn setFrom(access: Access, vm: *VM, v: V, key: Name, value: V, receiver: V, strict: bool, symbol: V) Error!bool {
    if (v.nullish()) return vm.typeError("Cannot set properties of null or undefined");
    // A new key can go straight to put without a descriptor lookup.
    if (v.isObject()) try Object.from(v).materializeFields(vm);
    if (private(key)) {
        if (!v.isObject()) return vm.typeError("Invalid private field receiver");
        Object.from(v).remember();
        const d = Object.from(v).props.descriptorPtr(key) orelse {
            if (!privateSymbol(key)) return privateFailure(vm, key, .brand);
            if (Object.from(v).data == .proxy) return reject(vm, strict, "Cannot define a private symbol on a proxy");
            try Object.from(v).put(vm.a, key, .{ .symbol = symbol, .value = value, .enumerable = false });
            return true;
        };
        if (d.accessor) {
            if (d.set.is(V.undef)) return privateFailure(vm, key, .set);
            _ = try access.invoke(vm, v, d.set, receiver, &.{value});
        } else if (d.writable) d.value = value else return vm.typeError(try std.mem.concat(vm.temp(), u8, &.{ "Private method '", key[(std.mem.findScalar(u8, key, ':') orelse 0) + 1 ..], "' is not writable" }));
        return true;
    }
    if (v.isObject() and v.is(receiver)) if (addable(vm, Object.from(v), key)) {
        const obj = Object.from(v);
        // See the end of this function for the limit on transitions.
        if (obj.props.layout != null and obj.props.count() >= computed_limit and vm.heap.newestString(key) and arrayIndex(key) == null)
            _ = try obj.dictionaryStorage(vm.a);
        try obj.put(vm.a, key, .{ .symbol = symbol, .value = value });
        return true;
    };
    var current = v;
    while (!current.nullish()) : (current = prototype(vm, current)) {
        if (current.isObject() and Object.from(current).data == .proxy)
            return proxy.set(vm, Object.from(current).data.proxy, key, value, receiver, strict, symbol);
        if (current.isObject() and Object.from(current).data == .access_policy) try globalAccess(vm, current);
        if (current.isObject() and Object.from(current).data == .namespace) return reject(vm, strict, "Cannot write a module namespace");
        if (typed.numericIndex(current, key)) |i| {
            const view = Object.from(current).data.view.*;
            if (view.backing().immutable) return reject(vm, strict, "Cannot write immutable array element");
            if (receiver.is(current)) {
                try typed.set(vm, view, i, value);
                return true;
            }
            if (i >= view.length()) return true;
        }
        if (try own(vm, current, key)) |desc| {
            if (desc.accessor) {
                if (desc.set.is(V.undef)) return writeFailure(vm, receiver, key, strict, .getter);
                _ = try access.invoke(vm, v, desc.set, receiver, &.{value});
                return true;
            }
            if (!desc.writable) return writeFailure(vm, receiver, key, strict, .frozen);
            break;
        }
    }
    if (!receiver.isObject()) return reject(vm, strict, "Cannot set property of primitive");
    // A named interceptor supplies both the attributes and the value.
    if (Object.from(receiver).data == .access_policy) _ = try @import("shell_test.zig").intercepted(vm, Object.from(receiver), key);
    const prior = try own(vm, receiver, key);
    var desc = prior orelse Descriptor{ .symbol = symbol };
    if (desc.accessor) return writeFailure(vm, receiver, key, strict, .redefine);
    if (!desc.writable) return writeFailure(vm, receiver, key, strict, .frozen);
    if (prior != null and Object.from(receiver).data == .proxy)
        return proxy.define(vm, Object.from(receiver).data.proxy, key, .{ .value = value }, symbol, strict);
    desc.value = value;
    // Limit the number of permanent transitions for one-off computed
    // names. Let stable keys continue to share offsets in wider records.
    // Wait for the prototype walk and check the actual receiver first.
    const obj = Object.from(receiver);
    if (prior == null and obj.data == .ordinary and obj.flags.extensible and obj.props.layout != null and
        obj.props.count() >= computed_limit and vm.heap.newestString(key) and arrayIndex(key) == null)
        _ = try obj.dictionaryStorage(vm.a);
    return define(vm, receiver, key, desc, strict);
}

pub fn remove(vm: *VM, v: V, key: Name, strict: bool) Error!bool {
    if (v.nullish()) return vm.typeError(if (vm.options.dialect.d8) "Cannot convert undefined or null to object" else "Cannot delete property");
    if (v.isObject() and Object.from(v).data == .wasm_aggregate) return vm.typeError("Cannot delete a WebAssembly property");
    if (v.isObject() and Object.from(v).data == .proxy and privateSymbol(key)) return true;
    if (v.isObject() and Object.from(v).data == .proxy) return proxy.remove(vm, Object.from(v).data.proxy, key, strict);
    if (v.isObject() and Object.from(v).data == .namespace) {
        try @import("modules.zig").access(vm, v, key);
        if (Object.from(v).props.contains(key)) return reject(vm, strict, "Cannot delete an export");
        return true;
    }
    if (v.isObject()) @import("protectors.zig").property(Object.from(v), key);
    const d = if (v.isObject() and Object.from(v).data == .access_policy) blk: {
        try globalAccess(vm, v);
        break :blk Object.from(v).props.get(key) orelse return true;
    } else (try own(vm, v, key)) orelse return true;
    if (!d.configurable or typed.numericIndex(v, key) != null) return reject(vm, strict, "Cannot delete non-configurable property");
    if (!v.isObject()) return true;
    const obj = Object.from(v);
    if (obj.data == .array) {
        if (arrayIndex(key)) |index| if (index < obj.itemSlice().len) {
            try obj.writableElements(&vm.heap, 0);
            obj.itemSlice()[index] = V.empty;
            obj.array_flags.had_holes = true;
        };
    }
    if (mapped(obj, key)) |slot| slot.* = V.undef;
    if (!d.accessor and d.writable) @import("jit_global.zig").changed(vm, obj, key);
    try obj.remove(vm.a, key);
    return true;
}

/// Proxy traps can return the same receiver repeatedly before making
/// progress. Bound these steps without treating a repeated object as an
/// immediate cycle or truncating ordinary prototype chains.
pub const PrototypeWalk = struct {
    proxy_steps: u32 = 0,

    pub fn next(w: *PrototypeWalk, vm: *VM, obj: V) Error!V {
        if (obj.isObject() and Object.from(obj).data == .proxy) {
            if (w.proxy_steps >= 100 * 1024) return vm.rangeError("Maximum call stack size exceeded");
            w.proxy_steps += 1;
        }
        return getPrototype(vm, obj);
    }
};

pub fn getPrototype(vm: *VM, obj: V) Error!V {
    if (obj.isObject() and restricted(vm, obj)) return V.nil;
    if (obj.isObject() and Object.from(obj).data == .proxy) return proxy.getPrototype(vm, Object.from(obj).data.proxy);
    return prototype(vm, obj);
}

pub fn extensible(vm: *VM, v: V) Error!bool {
    try globalAccess(vm, v);
    const obj = Object.from(v);
    if (obj.data == .proxy) return proxy.extensible(vm, obj.data.proxy);
    return obj.flags.extensible;
}

pub fn prevent(vm: *VM, v: V) Error!bool {
    try globalAccess(vm, v);
    const obj = Object.from(v);
    if (obj.data == .proxy) return proxy.prevent(vm, obj.data.proxy);
    if (obj.data == .wasm_aggregate) return vm.typeError("Cannot change extensibility of a WebAssembly object");
    if (typed.isTyped(v)) {
        const view = obj.data.view.*;
        if (view.backing().resizable and !view.backing().detached and (!view.backing().shared or view.fixed == null)) return false;
    }
    obj.flags.extensible = false;
    return true;
}

pub fn setPrototype(vm: *VM, obj: V, proto: V, strict: bool) Error!bool {
    if (!obj.isObject() or !(proto.isObject() or proto.is(V.nil))) return reject(vm, strict, "Invalid prototype");
    try globalAccess(vm, obj);
    const o = Object.from(obj);
    if (o.data == .proxy) return proxy.setPrototype(vm, o.data.proxy, proto, strict);
    if (o.proto.is(proto)) return true;
    if (obj.is(vm.proto(.object))) return reject(vm, strict, "Immutable prototype object 'Object.prototype' cannot have their prototype set");
    if (!o.flags.extensible) return reject(vm, strict, "Object is not extensible");
    var parent = proto;
    while (parent.isObject()) : (parent = Object.from(parent).proto) {
        if (Object.from(parent).data == .proxy) break;
        if (parent.is(obj)) return reject(vm, strict, "Cyclic prototype");
    }
    o.replacePrototype(proto);
    return true;
}

pub inline fn indexValue(vm: *VM, i: usize) Error!V {
    return ops.indexLiteral(i) orelse vm.heap.decimalString(i) catch |err| vm.allocationError(err);
}

pub fn indexString(vm: *VM, i: usize) Error!Name {
    if (ops.indexLiteral(i)) |v| return v.bytes();
    var buf: [20]u8 = undefined;
    return vm.temp().dupe(u8, text.indexBytes(&buf, i));
}

fn lessThan(_: void, a: u32, b: u32) bool {
    return a < b;
}

pub const KeyMode = enum { strings, symbols, all };
pub fn keys(vm: *VM, value: V, enumerable_only: bool, mode: KeyMode) Error![]const V {
    const v = try box(vm, value);
    if (Object.from(v).data == .access_policy and restricted(vm, v)) return &.{};
    try globalAccess(vm, v);
    const obj = Object.from(v);
    if (obj.data == .proxy) return proxy.keys(vm, v, enumerable_only, mode);
    var result: std.ArrayList(V) = .empty;
    if (obj.data == .namespace) {
        try @import("modules.zig").access(vm, v, null);
        for (obj.props.keys(), 0..) |name, field_index| {
            const d = obj.props.at(field_index);
            if (mode == .symbols and d.symbol.is(V.undef) or mode == .strings and !d.symbol.is(V.undef)) continue;
            if (enumerable_only and !(try own(vm, v, name)).?.enumerable) continue;
            try result.append(vm.temp(), try vm.keyValue(name));
        }
        return result.items;
    }
    var indices: std.ArrayList(u32) = .empty;
    const a = vm.temp();
    if (mode != .symbols) {
        if (typed.isTyped(v)) {
            const len = obj.data.view.length();
            if (!vm.metered() and vm.options.parent_interrupt == null)
                try result.ensureUnusedCapacity(a, @min(len, 16384));
            for (0..len) |i| {
                try vm.tick();
                try result.append(a, try indexValue(vm, i));
            }
        }
        if (obj.data == .array) {
            // Dense storage is already ordered. Additional properties can
            // include sparse indices that must be merged before enumeration.
            const direct = obj.props.count() == 0;
            for (obj.itemSlice(), 0..) |item, i| if (!item.is(V.empty)) {
                if (direct) {
                    try result.append(a, try indexValue(vm, i));
                } else try indices.append(a, @intCast(i));
            };
        }
        if (stringValue(v)) |s| {
            for (0..s.ptr(@import("value.zig").String).length) |i| try indices.append(a, @intCast(i));
        }
        const ordered = indices.items.len;
        for (obj.props.keys(), 0..) |name, field_index| {
            const d = obj.props.at(field_index);
            if (enumerable_only and !d.enumerable) continue;
            if (arrayIndex(name)) |i| try indices.append(a, i);
        }
        if (indices.items.len != ordered) std.mem.sortUnstable(u32, indices.items, {}, lessThan);
        try result.ensureUnusedCapacity(a, indices.items.len);
        for (indices.items) |i| try result.append(a, try indexValue(vm, i));
        if (!enumerable_only and (obj.data == .array or stringValue(v) != null)) try result.append(a, try vm.str("length"));
        for (obj.props.keys(), 0..) |name, field_index| {
            const d = obj.props.at(field_index);
            if ((enumerable_only and !d.enumerable) or arrayIndex(name) != null or !d.symbol.is(V.undef)) continue;
            try result.append(a, try vm.str(name));
        }
    }
    if (mode != .strings) {
        for (0..obj.props.count()) |field_index| {
            const d = obj.props.at(field_index);
            if ((enumerable_only and !d.enumerable) or d.symbol.is(V.undef) or private(d.symbol.bytes())) continue;
            try result.append(a, d.symbol);
        }
    }
    return result.items;
}

pub fn keySymbol(key: V) V {
    return if (key.tag() == .symbol) key else V.undef;
}

/// An assign site can reuse the permissions for this exact key set.
pub const AssignProof = struct {
    shape: u32 = 0,
    revision: u32 = 0,

    fn permits(proof: AssignProof, shape: u32, holder: *const Object) bool {
        return proof.shape == shape and proof.revision != 0 and proof.revision == holder.header.revision;
    }
};

// Plain spread defines data properties even when the prototype has a
// setter. Object.assign performs Set instead, so validate every inherited
// descriptor before publishing any fields. A miss must not replay stores.
pub fn copyRecord(vm: *VM, target: V, source: V, assign: bool, proof: ?*AssignProof) Error!bool {
    if (!source.isObject() or !target.isObject() or source.is(target)) return false;
    const src = Object.from(source);
    const dst = Object.from(target);
    if (src.data != .ordinary or dst.data != .ordinary or dst.shape != @import("shapes.zig").initial or
        !dst.flags.extensible or dst.realm != vm.realm or src.realm != vm.realm or dst.array_flags.intrinsic_prototype or
        target.is(vm.realm.global) or target.is(vm.realm.bindings()) or restricted(vm, source)) return false;
    const layout = src.props.sharedKeys() orelse return false;
    if (layout.external) return false;
    if (src.props.descriptions()) |fields| for (fields) |d| {
        if (!d.enumerable or d.accessor or !d.symbol.is(V.undef)) return false;
    };
    if (assign and !dst.proto.is(V.nil)) {
        if (!dst.proto.is(vm.proto(.object))) return false;
        const proto = Object.from(dst.proto);
        // Adding a setter, changing writability or relinking the
        // prototype retires its revision. Recheck the source descriptors
        // above on every copy, even when they share the same key layout.
        if (proof == null or !proof.?.permits(layout.id, proto)) {
            if (proto.data != .ordinary or !proto.proto.is(V.nil)) return false;
            for (layout.names) |name| {
                if (proto.props.get(name)) |d| if (!d.writable or d.accessor) return false;
            }
            if (proof) |cache| cache.* = .{ .shape = layout.id, .revision = vm.heap.revision(proto) orelse 0 };
        }
    }
    try dst.copyFields(vm.a, src);
    vm.stats.record_copies += 1;
    return true;
}

pub fn copy(vm: *VM, target: V, source: V, exclude: []const V, assign: bool) Error!void {
    _ = try copyWithFeedback(vm, target, source, exclude, assign);
}

pub fn copyWithFeedback(vm: *VM, target: V, source: V, exclude: []const V, assign: bool) Error!bool {
    if (source.nullish()) return false;
    if (exclude.len == 0 and try copyRecord(vm, target, source, assign, null)) return true;
    outer: for (try keys(vm, source, false, .all)) |key| {
        for (exclude) |skip| if (ops.strictEqual(skip, key)) continue :outer;
        const d = try own(vm, source, key.bytes()) orelse continue;
        if (!d.enumerable) continue;
        const value = try vm.get(source, key.bytes());
        if (assign) {
            _ = try set(vm, target, key.bytes(), value, target, true, keySymbol(key));
        } else _ = try define(vm, target, key.bytes(), .{ .value = value, .symbol = keySymbol(key) }, true);
    }
    return false;
}
