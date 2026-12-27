const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const mem = @import("heap.zig");
const Name = mem.Name;
const Object = mem.Object;
const Descriptor = mem.Descriptor;
const V = @import("value.zig").Value;
const eq = @import("text.zig").eq;
const ops = @import("operations.zig");
const objects = @import("objects.zig");
const iterator = @import("iterator.zig");
const builtins = @import("builtins.zig");
const arg = builtins.arg;

pub fn install(vm: *VM) Error!void {
    const obj = try vm.get(vm.realm.global, "Object");
    try builtins.methods(vm, obj, .object_static, &.{
        .{ "is", 2 },                       .{ "assign", 2 },                    .{ "create", 2 },              .{ "defineProperty", 3 },        .{ "defineProperties", 2 },
        .{ "getOwnPropertyDescriptor", 2 }, .{ "getOwnPropertyDescriptors", 1 }, .{ "getOwnPropertyNames", 1 }, .{ "getOwnPropertySymbols", 1 }, .{ "getPrototypeOf", 1 },
        .{ "setPrototypeOf", 2 },           .{ "hasOwn", 2 },                    .{ "keys", 1 },                .{ "values", 1 },                .{ "entries", 1 },
        .{ "fromEntries", 1 },              .{ "groupBy", 2 },                   .{ "freeze", 1 },              .{ "seal", 1 },                  .{ "preventExtensions", 1 },
        .{ "isFrozen", 1 },                 .{ "isSealed", 1 },                  .{ "isExtensible", 1 },
    });
    const proto = vm.proto(.object);
    try Object.from(proto).put(vm.a, "__proto__", .{
        .get = try builtins.native(vm, .object_static, "get __proto__", 0, V.undef),
        .set = try builtins.native(vm, .object_static, "set __proto__", 1, V.undef),
        .accessor = true,
        .writable = false,
        .enumerable = false,
    });
    try builtins.methods(vm, proto, .object_static, &.{ .{ "toLocaleString", 0 }, .{ "__defineGetter__", 2 }, .{ "__defineSetter__", 2 }, .{ "__lookupGetter__", 1 }, .{ "__lookupSetter__", 1 } });
    const reflect = try vm.object(.object, .ordinary);
    try vm.builtin(vm.realm.global, "Reflect", reflect);
    try builtins.tagObject(vm, reflect, "Reflect");
    try builtins.methods(vm, reflect, .reflect, &.{
        .{ "apply", 3 },                    .{ "construct", 2 },      .{ "defineProperty", 3 }, .{ "deleteProperty", 2 }, .{ "get", 2 },
        .{ "getOwnPropertyDescriptor", 2 }, .{ "getPrototypeOf", 1 }, .{ "has", 2 },            .{ "isExtensible", 1 },   .{ "ownKeys", 1 },
        .{ "preventExtensions", 1 },        .{ "set", 3 },            .{ "setPrototypeOf", 2 },
    });
    const proxy_ctor = try builtins.native(vm, .constructor, "Proxy", 2, V.undef);
    Object.from(proxy_ctor).data.native.constructible = true;
    try vm.builtin(vm.realm.global, "Proxy", proxy_ctor);
    try builtins.methods(vm, proxy_ctor, .proxy_static, &.{.{ "revocable", 2 }});
}

pub fn proxy(vm: *VM, args: []const V) Error!V {
    const target = arg(args, 0);
    const handler = arg(args, 1);
    if (!target.isObject() or !handler.isObject()) return vm.typeError("Proxy target and handler must be objects");
    return vm.heap.object(Object.from(target).proto, .{ .proxy = .{ .target = target, .handler = handler } });
}

pub fn proxyStatic(vm: *VM, n: mem.Native, args: []const V) Error!V {
    if (eq(n.name, "revocable")) {
        const p = try proxy(vm, args);
        const obj = try vm.object(.object, .ordinary);
        try vm.put(obj, "proxy", p);
        try vm.put(obj, "revoke", try builtins.native(vm, .proxy_static, "", 0, p));
        return obj;
    }
    Object.from(n.data).data.proxy.handler = V.nil;
    return V.undef;
}

const Partial = @import("descriptor.zig").Partial;

pub fn describe(vm: *VM, desc: ?Descriptor) Error!V {
    return Partial.from(desc orelse return V.undef).object(vm);
}

fn defineAll(vm: *VM, target: V, props: V) Error!V {
    const obj = try objects.box(vm, props);
    const keys = try objects.keys(vm, obj, false, .all);
    const definitions = try vm.temp().alloc(?Partial, keys.len);
    for (keys, 0..) |key, i| {
        definitions[i] = null;
        const d = try objects.own(vm, obj, key.bytes()) orelse continue;
        if (d.enumerable) definitions[i] = try Partial.parse(vm, try vm.get(obj, key.bytes()));
    }
    for (keys, definitions) |key, d| {
        if (d) |desc| _ = try objects.definePartial(vm, target, key.bytes(), desc, objects.keySymbol(key), true);
    }
    return target;
}

fn entries(vm: *VM, obj: V, name: Name) Error!V {
    if (Object.from(obj).data == .access_policy and eq(name, "keys"))
        return vm.array(try objects.keys(vm, obj, true, .strings));
    const result = try vm.array(&.{});
    const array = Object.from(result);
    for (try objects.keys(vm, obj, false, .strings)) |key| {
        const d = (try objects.own(vm, obj, key.bytes())) orelse continue;
        if (!d.enumerable) continue;
        const item = if (eq(name, "keys")) key else blk: {
            const val = try vm.get(obj, key.bytes());
            break :blk if (eq(name, "values")) val else try vm.array(&.{ key, val });
        };
        try array.append(&vm.heap, item);
    }
    return result;
}

fn fromEntries(vm: *VM, source: V) Error!V {
    const result = try vm.object(.object, .ordinary);
    const it = try iterator.from(vm, source, false);
    errdefer iterator.closeAbrupt(vm, it);
    while (true) {
        const entry = try iterator.next(vm, it);
        if (entry.done) break;
        try vm.tick();
        if (!entry.value.isObject()) {
            if (!vm.options.dialect.d8) return vm.typeError("Expected a key/value pair");
            const diag = @import("diagnostics.zig");
            return diag.typeError(vm, &.{ "Iterator value ", try diag.valueText(vm, entry.value), " is not an entry object" });
        }
        const k = try vm.getIndex(entry.value, 0);
        const value = try vm.getIndex(entry.value, 1);
        const key = try ops.toKey(vm, k);
        _ = try objects.define(vm, result, key.bytes(), .{ .value = value, .symbol = objects.keySymbol(key) }, true);
    }
    return result;
}

fn groupBy(vm: *VM, source: V, callback: V) Error!V {
    if (!ops.callable(callback)) return vm.typeError("Expected a grouping callback");
    const result = try vm.heap.object(V.nil, .ordinary);
    const it = try iterator.from(vm, source, false);
    errdefer iterator.closeAbrupt(vm, it);
    var i: usize = 0;
    while (true) : (i += 1) {
        const item = try iterator.next(vm, it);
        if (item.done) break;
        const key = try ops.toKey(vm, try vm.call(callback, V.undef, &.{ item.value, V.int(i) }));
        var dest = try vm.get(result, key.bytes());
        if (dest.is(V.undef)) {
            dest = try vm.array(&.{});
            _ = try objects.define(vm, result, key.bytes(), .{ .value = dest, .symbol = objects.keySymbol(key) }, true);
        }
        try Object.from(dest).append(&vm.heap, item.value);
    }
    return result;
}

pub fn integrity(vm: *VM, value: V, freeze: bool, check: bool) Error!V {
    if (!value.isObject()) return if (check) V.yes else value;
    const obj = Object.from(value);
    if (check and try objects.extensible(vm, value)) return V.no;
    if (check) {
        for (try objects.keys(vm, value, false, .all)) |k| {
            const d = (try objects.own(vm, value, k.bytes())) orelse continue;
            if (d.configurable or (freeze and !d.accessor and d.writable)) return V.no;
        }
        return V.yes;
    }
    if (!try objects.prevent(vm, value)) return vm.typeError(if (!vm.options.dialect.d8) "Cannot prevent extensions" else if (freeze) "Cannot freeze" else "Cannot seal");
    if (obj.data == .proxy or obj.data == .namespace or obj.data == .arguments) {
        for (try objects.keys(vm, value, false, .all)) |k| {
            var change = Partial{ .configurable = false };
            if (freeze) {
                const current = try objects.own(vm, value, k.bytes()) orelse continue;
                if (!current.accessor) change.writable = false;
            }
            _ = try objects.definePartial(vm, value, k.bytes(), change, objects.keySymbol(k), true);
        }
        return value;
    }
    if (@import("typed_arrays.zig").isTyped(value) and obj.data.view.length() > 0 and !obj.data.view.backing().immutable)
        return vm.typeError(if (!vm.options.dialect.d8) "Cannot freeze or seal typed array elements" else if (freeze) "Cannot freeze array buffer views with elements" else "Cannot seal array buffer views with elements");
    obj.array_flags.sealed = true;
    if (freeze) {
        obj.array_flags.frozen = true;
        obj.store_barrier = true;
        obj.array_flags.length_writable = false;
    }
    if (obj.props.count() == 0) return value;
    try vm.work(16 * obj.props.count());
    if (try obj.describeFields(vm.a)) |fields| {
        for (fields) |*d| {
            d.configurable = false;
            if (freeze) d.writable = false;
        }
    } else if (!obj.sealCompact(freeze)) {
        const dict = try obj.dictionaryStorage(vm.a);
        for (dict.keys(), dict.values()) |name, *d| {
            if (objects.private(name)) continue;
            d.configurable = false;
            if (freeze and !d.accessor) d.writable = false;
        }
    }
    if (freeze) @import("jit_global.zig").changed(vm, obj, null);
    return value;
}

fn legacy(vm: *VM, name: Name, this: V, args: []const V) Error!V {
    const v = try objects.box(vm, this);
    if (std.mem.startsWith(u8, name, "__define") and !ops.callable(arg(args, 1))) return vm.typeError("Expected a function");
    const key = try ops.toKey(vm, arg(args, 0));
    const getter = std.mem.find(u8, name, "Getter") != null;
    if (std.mem.startsWith(u8, name, "__define")) {
        const fn_value = arg(args, 1);
        var d = Partial{ .enumerable = true, .configurable = true };
        if (getter) d.get = fn_value else d.set = fn_value;
        _ = try objects.definePartial(vm, v, key.bytes(), d, objects.keySymbol(key), true);

        return V.undef;
    }
    var walk: objects.PrototypeWalk = .{};
    var curr = v;
    while (curr.isObject()) : (curr = try walk.next(vm, curr)) {
        if (try objects.own(vm, curr, key.bytes())) |d| return if (getter) d.get else d.set;
    }
    return V.undef;
}

pub fn invoke(vm: *VM, name: Name, this: V, args: []const V, reflect: bool) Error!V {
    const target = arg(args, 0);
    const second = arg(args, 1);
    const third = arg(args, 2);
    if (reflect and vm.options.dialect.d8 and eq(name, "apply")) {
        if (!ops.callable(target)) return builtins.notCallable(vm, name, target);
        if (!third.isObject()) return vm.typeError("CreateListFromArrayLike called on non-object");
    }
    if (reflect and !target.isObject()) return vm.typeError(try std.mem.concat(vm.temp(), u8, &.{ "Reflect.", name, " called on non-object" }));
    if (eq(name, "get __proto__")) return objects.getPrototype(vm, try objects.box(vm, this));
    if (eq(name, "set __proto__")) {
        if (this.nullish()) return vm.typeError("Invalid receiver");
        if (this.isObject() and (target.isObject() or target.is(V.nil))) _ = try objects.setPrototype(vm, this, target, true);
        return V.undef;
    }
    if (std.mem.startsWith(u8, name, "__")) return legacy(vm, name, this, args);
    if (eq(name, "toLocaleString")) {
        if (this.nullish()) return vm.typeError("Object.prototype.toLocaleString called on null or undefined");
        return vm.call(try vm.get(this, "toString"), this, &.{});
    }
    if (eq(name, "is")) return V.boolean(ops.sameValue(target, second));
    if (eq(name, "create")) {
        if (!target.isObject() and !target.is(V.nil)) return vm.typeError("Object prototype may only be an Object or null");
        const obj = try vm.heap.object(target, .ordinary);
        return if (second.is(V.undef)) obj else defineAll(vm, obj, second);
    }
    if (eq(name, "assign")) {
        const obj = try objects.box(vm, target);
        for (args[1..]) |source| try objects.copy(vm, obj, source, &.{}, true);
        return obj;
    }
    if (eq(name, "getPrototypeOf")) return objects.getPrototype(vm, try objects.box(vm, target));
    if (eq(name, "setPrototypeOf")) {
        if (target.nullish() or (!second.isObject() and !second.is(V.nil))) return vm.typeError("Invalid prototype");
        if (!target.isObject()) return target;
        const ok = try objects.setPrototype(vm, target, second, !reflect);
        return if (reflect) V.boolean(ok) else target;
    }
    if (eq(name, "defineProperties")) {
        if (!target.isObject()) return vm.typeError(try std.mem.concat(vm.temp(), u8, &.{ "Object.", name, " called on non-object" }));
        return defineAll(vm, target, second);
    }
    if (eq(name, "defineProperty")) {
        if (!target.isObject()) return vm.typeError(try std.mem.concat(vm.temp(), u8, &.{ "Object.", name, " called on non-object" }));
        const key = try ops.toKey(vm, second);
        const desc = try Partial.parse(vm, third);
        const ok = try objects.definePartial(vm, target, key.bytes(), desc, objects.keySymbol(key), !reflect);
        return if (reflect) V.boolean(ok) else target;
    }
    if (eq(name, "getOwnPropertyDescriptor") or eq(name, "hasOwn")) {
        const obj = try objects.box(vm, target);
        const key = try ops.toKey(vm, second);
        if (Object.from(obj).data == .access_policy and !eq(name, "hasOwn"))
            _ = try @import("shell_test.zig").intercepted(vm, Object.from(obj), key.bytes());
        const d = try objects.own(vm, obj, key.bytes());
        return if (eq(name, "hasOwn")) V.boolean(d != null) else describe(vm, d);
    }
    if (eq(name, "keys") or eq(name, "entries") or eq(name, "values")) return entries(vm, try objects.box(vm, target), name);
    if (eq(name, "getOwnPropertyNames") or eq(name, "getOwnPropertySymbols") or eq(name, "ownKeys")) {
        return vm.array(try objects.keys(vm, target, false, if (eq(name, "ownKeys")) .all else if (eq(name, "getOwnPropertyNames")) .strings else .symbols));
    }
    if (eq(name, "getOwnPropertyDescriptors")) {
        const obj = try objects.box(vm, target);
        const result = try vm.object(.object, .ordinary);
        for (try objects.keys(vm, obj, false, .all)) |key| {
            const d = try describe(vm, try objects.own(vm, obj, key.bytes()));
            if (!d.is(V.undef)) _ = try objects.define(vm, result, key.bytes(), .{ .value = d, .symbol = objects.keySymbol(key) }, true);
        }
        return result;
    }
    if (eq(name, "fromEntries")) return fromEntries(vm, target);
    if (eq(name, "groupBy")) return groupBy(vm, target, second);
    if (eq(name, "freeze") or eq(name, "seal")) return integrity(vm, target, eq(name, "freeze"), false);
    if (eq(name, "isFrozen") or eq(name, "isSealed")) return integrity(vm, target, eq(name, "isFrozen"), true);
    if (eq(name, "preventExtensions")) {
        const ok = !target.isObject() or try objects.prevent(vm, target);
        if (!reflect and !ok) return vm.typeError("Cannot prevent extensions");
        return if (reflect) V.boolean(ok) else target;
    }
    if (eq(name, "isExtensible")) return V.boolean(target.isObject() and try objects.extensible(vm, target));
    if (eq(name, "apply")) {
        if (!ops.callable(target) or !third.isObject()) return vm.typeError("Invalid Reflect.apply arguments");
        return vm.call(target, second, try builtins.arrayLike(vm, third));
    }
    if (eq(name, "construct")) {
        const new_target = if (args.len < 3) target else third;
        if (!ops.constructor(target) or !second.isObject() or !ops.constructor(new_target)) return vm.typeError("Invalid Reflect.construct arguments");
        return vm.construct(target, try builtins.arrayLike(vm, second), new_target);
    }
    const key = try ops.toKey(vm, second);
    if (eq(name, "get")) return objects.get(vm, target, key.bytes(), if (args.len >= 3) third else target);
    if (eq(name, "set")) return V.boolean(try objects.set(vm, target, key.bytes(), third, if (args.len >= 4) args[3] else target, false, objects.keySymbol(key)));
    if (eq(name, "has")) return V.boolean(try objects.has(vm, target, key.bytes()));
    if (eq(name, "deleteProperty")) return V.boolean(try objects.remove(vm, target, key.bytes(), false));
    return vm.typeError("Unknown Object method");
}
