//! Ordered hash collections. The hash index points into append-only pairs,
//! so an iterator observes insertions and skips entries deleted during a call.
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

pub fn install(vm: *VM) Error!void {
    const classes = [_]struct { Name, rt.Proto }{
        .{ "Map", .map }, .{ "Set", .set }, .{ "WeakMap", .weak_map }, .{ "WeakSet", .weak_set },
    };
    for (classes) |class| {
        const p = class[1];
        const map = p == .map or p == .weak_map;
        const weak = p == .weak_map or p == .weak_set;
        const proto = vm.proto(p);
        const kind = V.int(@backingInt(p));
        try b.tagObject(vm, proto, class[0]);
        try vm.builtin(proto, "has", try b.native(vm, .collection, "has", 1, kind));
        try vm.builtin(proto, "delete", try b.native(vm, .collection, "delete", 1, kind));
        if (map) {
            try vm.builtin(proto, "get", try b.native(vm, .collection, "get", 1, kind));
            try vm.builtin(proto, "set", try b.native(vm, .collection, "set", 2, kind));
            try vm.builtin(proto, "getOrInsert", try b.native(vm, .collection, "getOrInsert", 2, kind));
            try vm.builtin(proto, "getOrInsertComputed", try b.native(vm, .collection, "getOrInsertComputed", 2, kind));
        } else try vm.builtin(proto, "add", try b.native(vm, .collection, "add", 1, kind));
        if (weak) continue;
        const ctor = try vm.get(vm.realm.global, class[0]);
        const species = vm.sym(.species);
        try Object.from(ctor).put(vm.a, species.bytes(), .{
            .accessor = true,
            .enumerable = false,
            .writable = false,
            .symbol = species,
            .get = try b.native(vm, .array_static, "get [Symbol.species]", 0, V.undef),
        });
        try Object.from(proto).put(vm.a, "size", .{
            .accessor = true,
            .writable = false,
            .enumerable = false,
            .get = try b.native(vm, .collection, "get size", 0, kind),
        });
        try vm.builtin(proto, "forEach", try b.native(vm, .collection, "forEach", 1, kind));
        try vm.builtin(proto, "clear", try b.native(vm, .collection, "clear", 0, kind));
        try vm.builtin(proto, "entries", try b.native(vm, .collection, "entries", 0, kind));
        try vm.builtin(proto, "values", try b.native(vm, .collection, "values", 0, kind));
        try vm.builtin(proto, "keys", if (map) try b.native(vm, .collection, "keys", 0, kind) else try vm.get(proto, "values"));
        try b.symbolMethod(vm, proto, .iterator, try vm.get(proto, if (map) "entries" else "values"));
        if (map) {
            try vm.builtin(ctor, "groupBy", try b.native(vm, .collection, "groupBy", 2, kind));
        } else {
            for ([_]Name{ "union", "intersection", "difference", "symmetricDifference", "isDisjointFrom", "isSubsetOf", "isSupersetOf" }) |method|
                try vm.builtin(proto, method, try b.native(vm, .collection, method, 1, kind));
        }
    }
}

pub fn weakKey(vm: *VM, value: V) bool {
    if (value.isObject()) return true;
    if (value.tag() != .symbol) return false;
    var iter = vm.symbol_registry.valueIterator();
    while (iter.next()) |s| if (s.is(value)) return false;
    return true;
}

fn create(vm: *VM, proto: rt.Proto) Error!V {
    return vm.object(proto, switch (proto) {
        .map => .{ .map = .empty },
        .set => .{ .set = .empty },
        .weak_map => .{ .weak_map = .empty },
        .weak_set => .{ .weak_set = .empty },
        else => unreachable,
    });
}

pub fn constructor(vm: *VM, name: Name, target: V, iterable: V) Error!V {
    if (target.is(V.undef)) return vm.typeError("Collection constructor requires new");
    const kind: rt.Proto = if (eq(name, "Map")) .map else if (eq(name, "Set")) .set else if (eq(name, "WeakMap")) .weak_map else .weak_set;
    const result = try create(vm, kind);
    Object.from(result).replacePrototype(try vm.prototypeFrom(target, kind));
    if (iterable.nullish()) return result;
    const map = kind == .map or kind == .weak_map;
    const adder = try vm.get(result, if (map) "set" else "add");
    if (!ops.callable(adder)) {
        if (!vm.options.dialect.d8) return vm.typeError("Collection adder is not callable");
        const diag = @import("diagnostics.zig");
        return diag.typeError(vm, &.{ "'", try diag.valueText(vm, adder), "' returned for property '", if (map) "set" else "add", "' of object '", try diag.valueText(vm, result), "' is not a function" });
    }
    const it = try iterator.from(vm, iterable, false);
    while (true) {
        const entry = try iterator.next(vm, it);
        if (entry.done) break;
        errdefer iterator.closeAbrupt(vm, it);
        if (map) {
            if (!entry.value.isObject()) {
                if (!vm.options.dialect.d8) return vm.typeError("Expected a key/value pair");
                const diag = @import("diagnostics.zig");
                return diag.typeError(vm, &.{ "Iterator value ", try diag.valueText(vm, entry.value), " is not an entry object" });
            }
            const key = try vm.getIndex(entry.value, 0);
            const value = try vm.getIndex(entry.value, 1);
            _ = try vm.call(adder, result, &.{ key, value });
        } else _ = try vm.call(adder, result, &.{entry.value});
    }
    return result;
}

/// A live iterator or reentrant callback can hold a physical entry index.
/// Iterator creation and GC tracing pin the table for the current epoch.
/// Set operations hold the GC block. A forEach cursor uses a scoped
/// pin so that it can allow collection during any number of callbacks.
fn put(vm: *VM, obj: *Object, key: V, value: V) Error!void {
    const table = obj.collection();
    if (obj.itemSlice().len >= 128 and obj.itemSlice().len / 4 >= table.count()) try table.compact(&vm.heap, obj);
    try table.put(&vm.heap, obj, key, value);
}

pub fn insert(vm: *VM, obj: *Object, key: V, value: V) Error!void {
    const k = normalized(key);
    return put(vm, obj, k, if (obj.data == .set) k else value);
}

fn remove(obj: *Object, key: V) bool {
    return obj.collection().remove(obj.itemSlice(), key);
}

pub fn normalized(v: V) V {
    return if (v.isNumber() and v.asNum() == 0) V.zero else v;
}

fn groupBy(vm: *VM, items: V, callback: V) Error!V {
    if (items.nullish() or !ops.callable(callback)) return vm.typeError("Invalid Map.groupBy arguments");
    const result = try create(vm, .map);
    const obj = Object.from(result);
    const it = try iterator.from(vm, items, false);
    var count: usize = 0;
    while (true) : (count += 1) {
        const step = try iterator.next(vm, it);
        if (step.done) return result;
        errdefer iterator.closeAbrupt(vm, it);
        const key = normalized(try vm.call(callback, V.undef, &.{ step.value, V.int(count) }));
        const group = if (obj.collection().get(obj.itemSlice(), key)) |i| obj.itemSlice()[i + 1] else blk: {
            const entry = try vm.array(&.{});
            try put(vm, obj, key, entry);
            break :blk entry;
        };
        try Object.from(group).append(&vm.heap, step.value);
    }
}

fn copy(vm: *VM, obj: *Object) Error!V {
    const result = try create(vm, .set);
    var i: usize = 0;
    while (i < obj.itemSlice().len) : (i += 2) {
        const key = obj.itemSlice()[i];
        if (!key.is(V.empty)) try put(vm, Object.from(result), key, key);
    }
    return result;
}

fn setMethod(vm: *VM, obj: *Object, method: Name, other: V) Error!V {
    if (!other.isObject()) return vm.typeError("Expected a set-like object");
    const size = try vm.number(try vm.get(other, "size"));
    if (std.math.isNan(size)) return vm.typeError("Invalid set size");
    const other_size = ops.integer(size);
    if (other_size < 0) return vm.rangeError(try std.fmt.allocPrint(vm.temp(), "'{s}' is an invalid size", .{try vm.string(V.num(other_size))}));
    const has = try vm.get(other, "has");
    if (!ops.callable(has)) return vm.typeError("Expected a has method");
    const keys = try vm.get(other, "keys");
    if (!ops.callable(keys)) return vm.typeError("Expected a keys method");
    const our_size: f64 = @floatFromInt(obj.collection().count());
    const subset = eq(method, "isSubsetOf");
    const superset = eq(method, "isSupersetOf");
    const disjoint = eq(method, "isDisjointFrom");
    const difference = eq(method, "difference");
    const intersection = eq(method, "intersection");
    const symmetric = eq(method, "symmetricDifference");
    if ((subset and our_size > other_size) or (superset and our_size < other_size)) return V.no;
    const predicate = subset or superset or disjoint;
    // Union and symmetric difference acquire the iterator (including the
    // observable .next lookup) before copying the receiver.
    const acquired = if (symmetric or eq(method, "union")) try iterator.fromMethod(vm, other, keys) else null;
    const result = if (predicate) V.undef else if (intersection) try create(vm, .set) else try copy(vm, obj);
    if (subset or ((disjoint or difference or intersection) and our_size <= other_size)) {
        const source = if (difference) Object.from(result) else obj;
        source.collection().pin(vm.heap.collections);
        var i: usize = 0;
        while (i < source.itemSlice().len) : (i += 2) {
            const key = source.itemSlice()[i];
            if (key.is(V.empty)) continue;
            const found = ops.truthy(try vm.call(has, other, &.{key}));
            if ((subset and !found) or (disjoint and found)) return V.no;
            if (found and difference) _ = remove(Object.from(result), key);
            if (found and intersection) try put(vm, Object.from(result), key, key);
        }
    } else {
        const iter = acquired orelse try iterator.fromMethod(vm, other, keys);
        while (true) {
            const step = try iterator.next(vm, iter);
            if (step.done) break;
            const key = normalized(step.value);
            const found = obj.collection().get(obj.itemSlice(), key) != null;
            if ((superset and !found) or (disjoint and found)) {
                try iterator.close(vm, iter);
                return V.no;
            }
            if (predicate) continue;
            const dst = Object.from(result);
            if (difference or (symmetric and found)) {
                _ = remove(dst, key);
            } else if (!intersection or found) try put(vm, dst, key, key);
        }
    }
    return if (predicate) V.yes else result;
}

/// Intrinsic calls with no conversion hooks or callbacks. This is reached
/// only after checking the actual native function and its realm.
pub fn positionalMethod(vm: *VM, obj: *Object, name: Name, kind: rt.Proto) bool {
    return nativeMethod(vm, obj, name, kind) and obj.collection().positional(obj.itemSlice());
}

pub fn nativeMethod(vm: *VM, obj: *Object, name: Name, kind: rt.Proto) bool {
    if (vm.call_depth >= vm.options.max_call_depth) return false;
    if ((kind == .map and obj.data != .map) or (kind == .set and obj.data != .set)) return false;
    if (!obj.proto.is(vm.proto(kind))) return false;
    const desc = obj.props.get(name) orelse Object.from(obj.proto).props.get(name) orelse return false;
    if (desc.accessor or !desc.value.isObject()) return false;
    const method = Object.from(desc.value);
    if (method.realm != vm.realm or method.data != .native) return false;
    const n = method.data.native;
    return n.family == .collection and n.data.is(V.int(@backingInt(kind))) and eq(name, n.name);
}

pub fn direct(vm: *VM, n: *const mem.Native, this: V, args: []const V) Error!?V {
    if (!this.isObject()) return null;
    const obj = Object.from(this);
    const map = obj.data == .map;
    if (!map and obj.data != .set) return null;
    const kind: rt.Proto = if (map) .map else .set;
    if (!n.data.is(V.int(@backingInt(kind)))) return null;
    const name = n.name;
    const key = normalized(arg(args, 0));
    if (eq(name, "get") or eq(name, "has")) {
        try vm.tick();
        const index = obj.collection().get(obj.itemSlice(), key);
        if (eq(name, "has")) return V.boolean(index != null);
        return if (index) |i| obj.itemSlice()[i + 1] else V.undef;
    }
    if (eq(name, "set") or eq(name, "add")) {
        try vm.tick();
        try put(vm, obj, key, if (map) arg(args, 1) else key);
        return this;
    }
    if (eq(name, "delete")) {
        try vm.tick();
        return V.boolean(remove(obj, key));
    }
    return null;
}

fn callbackParent(vm: *VM, this: V, args: []const V, callback: V) ?V {
    const f = vm.frame orelse return null;
    const native = f.callback orelse return null;
    if (native.native.family != .collection or native.construct or native.console != null or
        !native.receiver.is(this) or !vm.canRootCall(native.callee, this, args, callback)) return null;
    return native.callee;
}

fn forEach(vm: *VM, this: V, args: []const V, callback: V, receiver: V) Error!V {
    if (!ops.callable(callback)) return vm.typeError("Expected callback");
    const obj = Object.from(this);
    const table = obj.collection();
    const nested = table.visiting;
    table.visiting = true;
    defer table.visiting = nested;
    // The callback can remove both key and value and grow the vector.
    // Root a copy of the current pair and reacquire the slice each time.
    const parent = callbackParent(vm, this, args, callback);
    var inputs = [_]V{ V.undef, V.undef, this };
    var scope = rt.CallbackScope{ .roots = .{
        .values = &.{ parent orelse V.undef, callback, receiver },
        .args = &inputs,
    } };
    if (parent != null) scope.enter(vm);
    defer if (parent != null) scope.leave(vm);
    var i: usize = 0;
    while (i < obj.itemSlice().len) : (i += 2) {
        const items = obj.itemSlice();
        if (items[i].is(V.empty)) continue;
        inputs[0] = items[i + 1];
        inputs[1] = items[i];
        if (parent != null) {
            _ = try @import("execution.zig").invokeCallback(vm, callback, receiver, &inputs);
        } else _ = try vm.call(callback, receiver, &inputs);
    }
    return V.undef;
}

pub fn invoke(vm: *VM, n: mem.Native, this: V, args: []const V) Error!V {
    const name = n.name;
    const first = arg(args, 0);
    const second = arg(args, 1);
    if (eq(name, "groupBy")) return groupBy(vm, first, second);
    const kind: rt.Proto = @fromBackingInt(@as(@typeInfo(rt.Proto).@"enum".tag_type, @intFromFloat(n.data.asNum())));
    const class: Name = switch (kind) {
        .map => "Map",
        .set => "Set",
        .weak_map => "WeakMap",
        .weak_set => "WeakSet",
        else => unreachable,
    };
    if (!this.isObject()) return if (vm.options.dialect.d8) @import("diagnostics.zig").receiver(vm, class, name, this) else vm.typeError("Invalid collection receiver");
    const obj = Object.from(this);
    const valid = switch (kind) {
        .map => obj.data == .map,
        .set => obj.data == .set,
        .weak_map => obj.data == .weak_map,
        .weak_set => obj.data == .weak_set,
        else => false,
    };
    if (!valid) return if (vm.options.dialect.d8) @import("diagnostics.zig").receiver(vm, class, name, this) else vm.typeError("Incompatible collection receiver");
    const table = obj.collection();
    const map = kind == .map or kind == .weak_map;
    const weak = kind == .weak_map or kind == .weak_set;
    const key = normalized(first);
    if (eq(name, "get size")) return V.int(table.count());
    if (eq(name, "get")) return if (table.get(obj.itemSlice(), key)) |i| obj.itemSlice()[i + 1] else V.undef;
    if (eq(name, "has")) return V.boolean(table.get(obj.itemSlice(), key) != null);
    if (eq(name, "delete")) return V.boolean(remove(obj, key));
    if (eq(name, "set") or eq(name, "add")) {
        if (weak and !weakKey(vm, key)) return vm.typeError("Invalid weak collection key");
        try put(vm, obj, key, if (map) second else key);
        return this;
    }
    if (eq(name, "getOrInsert") or eq(name, "getOrInsertComputed")) {
        const computed = eq(name, "getOrInsertComputed");
        if (computed and !ops.callable(second)) return vm.typeError("Expected a callback");
        if (weak and !weakKey(vm, key)) return vm.typeError("Invalid weak collection key");
        if (table.get(obj.itemSlice(), key)) |i| return obj.itemSlice()[i + 1];
        const value = if (!computed) second else if (callbackParent(vm, this, args, second)) |callee|
            try vm.callRooted(callee, second, V.undef, &.{key}, this)
        else
            try vm.call(second, V.undef, &.{key});
        try put(vm, obj, key, value);
        return value;
    }
    if (eq(name, "clear")) {
        table.clear(vm.heap.payloadAllocator());
        if (table.canMove(vm.heap.collections)) obj.itemList().clearRetainingCapacity() else @memset(obj.itemSlice(), V.empty);
        return V.undef;
    }
    if (eq(name, "forEach")) return forEach(vm, this, args, first, second);
    if (eq(name, "entries")) return iterator.create(vm, this, if (map) .map_entries else .set_entries);
    if (eq(name, "keys")) return iterator.create(vm, this, .map_keys);
    if (eq(name, "values")) return iterator.create(vm, this, if (map) .map_values else .set_values);
    return setMethod(vm, obj, name, first);
}
