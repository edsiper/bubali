//! Intrinsic objects and the host shell's minimal I/O interface.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Proto = rt.Proto;
const Error = rt.Error;
const mem = @import("heap.zig");
const Object = mem.Object;
const Name = mem.Name;
const V = @import("value.zig").Value;
const text = @import("text.zig");
const eq = text.eq;
const ops = @import("operations.zig");
const objects = @import("objects.zig");
const iterator = @import("iterator.zig");
const execution = @import("execution.zig");
const bigint = @import("bigint.zig");
const objectLib = @import("object_builtins.zig");
const promises = @import("promises.zig");
const collections = @import("collections.zig");
const buffers = @import("buffers.zig");
const typed = @import("typed_arrays.zig");
const arrays = @import("arrays.zig");
const numbers = @import("numbers.zig");

pub fn arg(args: []const V, i: usize) V {
    return if (i < args.len) args[i] else V.undef;
}

const Class = struct { Name, Proto, u32 };
const classes = [_]Class{
    .{ "Object", .object, 1 },                              .{ "Function", .function, 1 },                .{ "Array", .array, 1 },
    .{ "Number", .number, 1 },                              .{ "Boolean", .boolean, 1 },                  .{ "String", .string, 1 },
    .{ "Symbol", .symbol, 0 },                              .{ "BigInt", .bigint, 1 },                    .{ "Error", .err, 1 },
    .{ "TypeError", .type_error, 1 },                       .{ "RangeError", .range_error, 1 },           .{ "ReferenceError", .reference_error, 1 },
    .{ "SyntaxError", .syntax_error, 1 },                   .{ "URIError", .uri_error, 1 },               .{ "EvalError", .eval_error, 1 },
    .{ "AggregateError", .aggregate_error, 2 },             .{ "SuppressedError", .suppressed_error, 3 }, .{ "DisposableStack", .disposable, 0 },
    .{ "AsyncDisposableStack", .async_disposable, 0 },      .{ "ShadowRealm", .shadow_realm, 0 },         .{ "WeakRef", .weak_ref, 1 },
    .{ "FinalizationRegistry", .finalization_registry, 1 }, .{ "Map", .map, 0 },                          .{ "Set", .set, 0 },
    .{ "WeakMap", .weak_map, 0 },                           .{ "WeakSet", .weak_set, 0 },                 .{ "Date", .date, 7 },
    .{ "RegExp", .regexp, 2 },                              .{ "Promise", .promise, 1 },
};
const Entry = struct { Name, u32 };

pub fn native(vm: *VM, family: mem.Family, name: Name, length: u32, data: V) Error!V {
    return vm.heap.nativeFunction(vm.proto(.function), .{ .name = name, .family = family, .data = data }, length);
}

fn putInitial(vm: *VM, dict: *std.StringArrayHashMapUnmanaged(mem.Descriptor), name: Name, descriptor: mem.Descriptor) Error!void {
    std.debug.assert(name.len != 0 and std.ascii.isAscii(name[0]) and !std.ascii.isDigit(name[0]));
    const key = try vm.heap.payloadAllocator().dupe(u8, name);
    const slot = dict.getOrPutAssumeCapacity(key);
    slot.value_ptr.* = descriptor;
    if (slot.found_existing) {
        vm.heap.payloadAllocator().free(key);
        slot.value_ptr.metadata.changed = true;
    }
}

// During realm installation one reservation covers the group. Each
// descriptor still owns its key, so deletion needs no special case.
fn group(vm: *VM, obj: V, family: mem.Family, data: V, length: ?u32, names: []const Name) Error!void {
    const owner = Object.from(obj);
    std.debug.assert(vm.realm.protectors == null and owner.realm == vm.realm and !vm.realm.bindings().is(obj));
    const dict = try owner.dictionaryStorage(vm.a);
    try dict.ensureUnusedCapacity(vm.heap.payloadAllocator(), names.len);
    for (names) |name| {
        const value = try native(vm, family, name, length orelse 0, data);
        if (length != null) {
            try putInitial(vm, dict, name, .builtin(value));
        } else {
            std.debug.assert(std.mem.startsWith(u8, name, "get "));
            try putInitial(vm, dict, name[4..], .{ .accessor = true, .enumerable = false, .writable = false, .get = value });
        }
    }
}

pub fn initialMethods(vm: *VM, obj: V, family: mem.Family, data: V, length: u32, names: []const Name) Error!void {
    return group(vm, obj, family, data, length, names);
}

// The names have static lifetime, including for subsequently created realms.
pub fn initialGetters(vm: *VM, obj: V, family: mem.Family, data: V, comptime keys: []const Name) Error!void {
    const labels = comptime blk: {
        var names: [keys.len]Name = undefined;
        for (keys, 0..) |key, i| names[i] = "get " ++ key;
        break :blk names;
    };
    return group(vm, obj, family, data, null, &labels);
}

pub fn methods(vm: *VM, obj: V, family: mem.Family, entries: []const Entry) Error!void {
    // No user code can see the new realm while its methods are
    // installed. Prepare the dictionary once, preserving key ownership
    // and insertion order even for a pre-existing descriptor.
    if (vm.realm.protectors == null and entries.len >= 4 and Object.from(obj).realm == vm.realm and !vm.realm.bindings().is(obj)) {
        const dict = try Object.from(obj).dictionaryStorage(vm.a);
        try dict.ensureUnusedCapacity(vm.heap.payloadAllocator(), entries.len);
        for (entries) |entry| {
            const name = entry[0];
            const method = try native(vm, family, name, entry[1], V.undef);
            try putInitial(vm, dict, name, .builtin(method));
        }
        return;
    }
    for (entries) |entry| try vm.builtin(obj, entry[0], try native(vm, family, entry[0], entry[1], V.undef));
}

test "realm method installation preserves duplicate key order and individual native descriptors" {
    var vm = try VM.init(std.testing.allocator, .{});
    defer vm.deinit();
    const target = try vm.object(.object, .ordinary);
    try vm.builtin(target, "old", V.int(4));
    {
        // Exercise the private installation path of a fresh realm.
        const saved = vm.realm.protectors;
        vm.realm.protectors = null;
        defer vm.realm.protectors = saved;
        try methods(&vm, target, .math, &.{
            .{ "abs", 1 }, .{ "old", 3 }, .{ "floor", 1 }, .{ "abs", 2 },
        });
    }
    const props = &Object.from(target).props;
    const names = props.keys();
    try std.testing.expectEqual(3, names.len);
    try std.testing.expectEqualStrings("old", names[0]);
    try std.testing.expectEqualStrings("abs", names[1]);
    try std.testing.expectEqualStrings("floor", names[2]);
    const abs = props.get("abs").?;
    try std.testing.expect(abs.metadata.changed and abs.writable and !abs.enumerable and abs.configurable);
    try std.testing.expect(props.get("old").?.metadata.changed);
    try std.testing.expect(!props.get("floor").?.metadata.changed);
    const fn_props = &Object.from(abs.value).props;
    try std.testing.expect(fn_props.get("length").?.value.is(V.int(2)));
    try std.testing.expectEqualStrings("abs", fn_props.get("name").?.value.bytes());
    try Object.from(target).remove(vm.a, "abs");
    try std.testing.expect(props.get("abs") == null);
}

pub fn symbolMethod(vm: *VM, obj: V, symbol: rt.Symbol, fun: V) Error!void {
    const key = vm.sym(symbol);
    try Object.from(obj).put(vm.a, key.bytes(), .{ .symbol = key, .value = fun, .enumerable = false });
}

pub fn tagObject(vm: *VM, obj: V, tag: Name) Error!void {
    const key = vm.sym(.toStringTag);
    try Object.from(obj).put(vm.a, key.bytes(), .{ .value = try vm.str(tag), .symbol = key, .enumerable = false, .writable = false });
}

fn constant(vm: *VM, obj: V, key: Name, value: V) Error!void {
    try Object.from(obj).put(vm.a, key, .constant(value));
}

pub fn install(vm: *VM) Error!void {
    vm.setProto(.object, try vm.heap.object(V.nil, .ordinary));
    vm.setProto(.function, try vm.object(.object, .{ .native = .{ .family = .function, .name = "" } }));
    const fn_proto = Object.from(vm.proto(.function));
    fn_proto.initNativeProperties(try vm.str(""), 0);
    vm.setProto(.array, try vm.object(.object, .array));
    vm.setProto(.string, try vm.object(.object, .{ .boxed = try vm.str("") }));
    vm.setProto(.boolean, try vm.object(.object, .{ .boxed = V.no }));
    vm.setProto(.number, try vm.object(.object, .{ .boxed = V.zero }));
    vm.setProto(.err, try vm.object(.object, .ordinary));
    vm.setProto(.iterator, try vm.object(.object, .ordinary));
    vm.setProto(.generator, try vm.object(.iterator, .ordinary));
    vm.realm.global = try vm.object(.object, .ordinary);
    const globals = try Object.from(vm.realm.global).dictionaryStorage(vm.a);
    try globals.ensureTotalCapacity(vm.heap.payloadAllocator(), 96);
    try vm.builtin(vm.realm.global, "globalThis", vm.realm.global);
    try constant(vm, vm.realm.global, "undefined", V.undef);
    try constant(vm, vm.realm.global, "NaN", V.nan);
    try constant(vm, vm.realm.global, "Infinity", V.num(text.inf));
    for (classes) |class| {
        const name, const p, const len = class;
        const err = std.mem.endsWith(u8, name, "Error");
        if (vm.proto(p).is(V.nil)) vm.setProto(p, try vm.object(if (err) .err else .object, .ordinary));
        const ctor = try native(vm, .constructor, name, len, V.undef);
        Object.from(ctor).data.native.constructible = true;
        try constant(vm, ctor, "prototype", vm.proto(p));
        try vm.builtin(vm.proto(p), "constructor", ctor);
        if (err) {
            try vm.builtin(vm.proto(p), "name", try vm.str(name));
            try vm.builtin(vm.proto(p), "message", try vm.str(""));
            if (p != .err) Object.from(ctor).replacePrototype(try vm.get(vm.realm.global, "Error"));
        }
        try vm.builtin(vm.realm.global, name, ctor);
    }
    const symbol = try vm.get(vm.realm.global, "Symbol");
    for (std.meta.tags(rt.Symbol)) |sym| {
        const s = if (!vm.sym(sym).is(V.undef)) vm.sym(sym) else try vm.symbol(try std.mem.concat(vm.temp(), u8, &.{ "Symbol.", @tagName(sym) }));
        vm.symbols[@backingInt(sym)] = s;
        if (sym != .metadata or !vm.options.dialect.d8) try constant(vm, symbol, @tagName(sym), s);
    }
    try @import("console.zig").install(vm);

    try methods(vm, vm.realm.global, .global, &.{ .{ "isNaN", 1 }, .{ "isFinite", 1 }, .{ "eval", 1 }, .{ "queueMicrotask", 1 } });
    vm.realm.eval_fn = try vm.get(vm.realm.global, "eval");
    try methods(vm, vm.realm.global, .global, &.{ .{ "encodeURI", 1 }, .{ "decodeURI", 1 }, .{ "encodeURIComponent", 1 }, .{ "decodeURIComponent", 1 }, .{ "escape", 1 }, .{ "unescape", 1 } });
    try methods(vm, vm.proto(.object), .object, &.{ .{ "toString", 0 }, .{ "valueOf", 0 }, .{ "hasOwnProperty", 1 }, .{ "propertyIsEnumerable", 1 }, .{ "isPrototypeOf", 1 } });
    try methods(vm, vm.proto(.function), .function, &.{ .{ "apply", 2 }, .{ "bind", 1 }, .{ "call", 1 }, .{ "toString", 0 } });
    try methods(vm, try vm.get(vm.realm.global, "Error"), .error_object, &.{.{ "isError", 1 }});
    try methods(vm, vm.proto(.err), .error_object, &.{.{ "toString", 0 }});
    try @import("error_stack.zig").install(vm);
    try numbers.install(vm);
    try objectLib.install(vm);
    try @import("primitives.zig").install(vm);
    try @import("strings.zig").install(vm);
    try iterator.install(vm);
    try symbolMethod(vm, vm.proto(.iterator), .iterator, try native(vm, .iterator, "[Symbol.iterator]", 0, V.undef));
    try @import("iterator_helpers.zig").install(vm);
    try methods(vm, vm.proto(.generator), .generator, &.{ .{ "next", 1 }, .{ "return", 1 }, .{ "throw", 1 } });

    vm.realm.array_ctor = try vm.get(vm.realm.global, "Array");
    try arrays.install(vm);
    try promises.install(vm);
    try @import("primitives.zig").installFunctions(vm);
    try @import("resources.zig").install(vm);
    try collections.install(vm);
    try @import("weak.zig").install(vm);
    try @import("shadow_realm.zig").install(vm);
    try @import("regexp.zig").install(vm);
    try @import("date.zig").install(vm);
    try @import("temporal.zig").install(vm);
    try @import("intl.zig").install(vm);
    try buffers.install(vm);
    try typed.install(vm);
    try @import("wasm.zig").install(vm);
    try @import("json.zig").install(vm);
    // Install these anyway. The engine refers to their prototypes, and the
    // numbering of builtins must not depend on what the host allows.
    const allowed = vm.options.permissions;
    if (!allowed.wasm) _ = try objects.remove(vm, vm.realm.global, "WebAssembly", true);
    if (!allowed.shared_memory) _ = try objects.remove(vm, vm.realm.global, "SharedArrayBuffer", true);
    // An intrinsic prototype can have watched names even when no
    // optimized function currently holds a revision watch on it.
    for (vm.realm.prototypes) |value| {
        if (value.isObject()) Object.from(value).array_flags.intrinsic_prototype = true;
    }
    for (vm.realm.typed_protos) |value| {
        if (value.isObject()) Object.from(value).array_flags.intrinsic_prototype = true;
    }
}

fn constructor(vm: *VM, callee: V, name: Name, args: []const V, target: V) Error!V {
    const first = arg(args, 0);
    const called = target.is(V.undef);
    if (eq(name, "ShadowRealm")) return @import("shadow_realm.zig").construct(vm, target);
    if (eq(name, "WeakRef") or eq(name, "FinalizationRegistry")) return @import("weak.zig").construct(vm, eq(name, "WeakRef"), target, first);
    if (eq(name, "Map") or eq(name, "Set") or eq(name, "WeakMap") or eq(name, "WeakSet")) return collections.constructor(vm, name, target, first);
    if (eq(name, "DisposableStack") or eq(name, "AsyncDisposableStack")) {
        if (called) return vm.typeError("DisposableStack requires new");
        const async_stack = eq(name, "AsyncDisposableStack");
        const proto = try vm.prototypeFrom(target, if (async_stack) .async_disposable else .disposable);
        const stack = try @import("resources.zig").create(vm, async_stack);
        Object.from(stack).replacePrototype(proto);
        return stack;
    }
    if (eq(name, "Promise")) return promises.constructor(vm, target, first);
    if (eq(name, "Date")) return @import("date.zig").construct(vm, args, target);
    if (eq(name, "Proxy")) return if (called) vm.typeError("Proxy requires new") else objectLib.proxy(vm, args);
    if (std.mem.endsWith(u8, name, "Function")) return @import("primitives.zig").dynamicFunction(vm, args, name, target);
    if (eq(name, "Object")) {
        if (!called and !target.is(try vm.get(vm.proto(.object), "constructor"))) {
            return vm.heap.object(try vm.prototypeFrom(target, .object), .ordinary);
        }
        return if (first.nullish()) vm.object(.object, .ordinary) else objects.box(vm, first);
    }
    if (eq(name, "Array")) {
        if (args.len == 1 and first.isNumber()) {
            const result = try vm.array(&.{});
            _ = try objects.setLength(vm, Object.from(result), first, true);
            Object.from(result).array_flags.had_holes = true;
            if (vm.options.dialect.native_syntax) Object.from(result).observeCapacity();
            return result;
        }
        return vm.array(args);
    }
    if (!called and (eq(name, "Symbol") or eq(name, "BigInt"))) return vm.typeError(if (!vm.options.dialect.d8) "Cannot construct Symbol or BigInt" else if (eq(name, "Symbol")) "Symbol is not a constructor" else "BigInt is not a constructor");
    if (eq(name, "Symbol")) return vm.symbol(if (first.is(V.undef)) null else try vm.string(first));
    if (eq(name, "BigInt")) return bigint.convert(vm, first);
    if (eq(name, "String") or eq(name, "Boolean") or eq(name, "Number")) {
        const value = if (eq(name, "Boolean")) V.boolean(ops.truthy(first)) else if (eq(name, "Number")) blk: {
            if (args.len == 0) break :blk V.zero;
            const number = try ops.numeric(vm, first);
            break :blk if (number.tag() == .bigint) V.num(bigint.get(number).toFloat(f64, .nearest_even)[0]) else number;
        } else if (args.len == 0)
            try vm.str("")
        else if (called and first.tag() == .symbol)
            try vm.str(try ops.symbolString(vm, first))
        else
            try ops.stringValue(vm, first);
        return if (called) value else objects.box(vm, value);
    }
    if (std.mem.endsWith(u8, name, "Error")) {
        for (classes) |class| if (eq(name, class[0])) {
            const proto = if (called) vm.proto(class[1]) else try vm.prototypeFrom(target, class[1]);
            const result = try @import("error_stack.zig").create(vm, proto);
            const msg = if (class[1] == .aggregate_error) arg(args, 1) else if (class[1] == .suppressed_error) arg(args, 2) else first;
            if (!msg.is(V.undef)) try vm.builtin(result, "message", try vm.str(try vm.string(msg)));
            try @import("error_stack.zig").constructed(vm, result, name, callee, target);
            if (class[1] == .suppressed_error) {
                try vm.builtin(result, "error", first);
                try vm.builtin(result, "suppressed", arg(args, 1));
                return result;
            }
            const options = arg(args, if (class[1] == .aggregate_error) 2 else 1);
            if (options.isObject() and try objects.has(vm, options, "cause")) try vm.builtin(result, "cause", try vm.get(options, "cause"));
            if (class[1] == .aggregate_error) {
                const errors = try vm.array(&.{});
                try iterator.appendAll(vm, errors, first);
                try vm.builtin(result, "errors", errors);
            }
            return result;
        };
    }
    if (eq(name, "RegExp")) return @import("regexp.zig").construct(vm, args, target);
    return vm.typeError("Unsupported constructor");
}

pub fn queueMicrotask(vm: *VM, callback: V) Error!V {
    if (!ops.callable(callback)) return vm.typeError("Callback must be callable");
    try vm.jobs.pushBack(vm.heap.payloadAllocator(), .{ .context = vm.continuation_data, .callback = callback, .argument = V.undef, .empty_args = true });
    return V.undef;
}

fn global(vm: *VM, name: Name, args: []const V) Error!V {
    const v = arg(args, 0);
    if (eq(name, "isNaN")) return V.boolean(std.math.isNan(try vm.number(v)));
    if (eq(name, "isFinite")) return V.boolean(std.math.isFinite(try vm.number(v)));
    if (eq(name, "queueMicrotask")) return queueMicrotask(vm, v);
    if (eq(name, "eval")) return execution.performEval(vm, v, null, null);
    return @import("uri.zig").invoke(vm, name, v);
}

/// CreateListFromArrayLike takes a snapshot before the call. Even a
/// packed array can be truncated or reallocated by the callee. Reserve
/// space below its registers when possible and release it on every exit.
pub const ArgumentList = struct {
    values: []const V = &.{},
    base: ?usize = null,

    pub fn init(vm: *VM, value: V) Error!ArgumentList {
        const direct = @import("array_copy.zig").direct(vm, value);
        const len = if (direct) |array| array.indexedLength() else try ops.length(vm, try vm.get(value, "length"));
        if (len > 16 * 1024 * 1024) return vm.rangeError("Too many arguments");
        if (len == 0) return .{};
        if (direct) |array| {
            const base = vm.register_top;
            const stacked = len <= vm.register_stack.len - base;
            const list = if (stacked) vm.register_stack[base..][0..len] else try vm.temp().alloc(V, len);
            const n = @min(array.itemSlice().len, len);
            copy(list[0..n], array.itemSlice()[0..n]);
            @memset(list[n..], V.undef);
            if (stacked) vm.register_top += len;
            return .{ .values = list, .base = if (stacked) base else null };
        }
        const list = try vm.temp().alloc(V, len);
        for (list, 0..) |*item, i| item.* = try vm.getIndex(value, i);
        return .{ .values = list };
    }

    pub fn deinit(list: ArgumentList, vm: *VM) void {
        if (list.base) |base| {
            std.debug.assert(vm.register_top == base + list.values.len);
            vm.register_top = base;
        }
    }

    // The direct array check excluded indexed descriptors and inherited
    // elements. Holes therefore contribute explicit undefined arguments.
    fn copy(dst: []V, src: []const V) void {
        const n = 4;
        const Bits = @Vector(n, u64);
        var i: usize = 0;
        while (i + n <= src.len) : (i += n) {
            const bits = @as(*align(@alignOf(V)) const Bits, @ptrCast(src[i..].ptr)).*;
            const out: *align(@alignOf(V)) Bits = @ptrCast(dst[i..].ptr);
            out.* = @select(u64, bits == @as(Bits, @splat(V.empty.bits)), @as(Bits, @splat(V.undef.bits)), bits);
        }
        for (dst[i..], src[i..]) |*out, v| out.* = if (v.is(V.empty)) V.undef else v;
    }
};

pub fn notCallable(vm: *VM, name: Name, receiver: V) Error!V {
    if (!vm.options.dialect.d8) return vm.typeError("Expected a function");
    if (eq(name, "bind")) return vm.typeError("Bind must be called on a function");
    if (eq(name, "toString")) return vm.typeError("Function.prototype.toString requires that 'this' be a Function");
    const kind = ops.runtimeType(receiver);
    const description: Name = if (receiver.is(V.nil)) "null" else switch (kind) {
        .object => "an object",
        .undefined => "undefined",
        else => try std.mem.concat(vm.temp(), u8, &.{ "a ", @tagName(kind) }),
    };
    const value = try objects.diagnosticKey(vm, receiver) orelse
        try std.mem.concat(vm.temp(), u8, &.{ "[object ", objects.diagnosticClass(receiver), "]" });
    return vm.typeError(try std.mem.concat(vm.temp(), u8, &.{
        "Function.prototype.", name, " was called on ", value, ", which is ", description, " and not a function",
    }));
}

fn function(vm: *VM, callee: V, name: Name, this: V, args: []const V) Error!V {
    if (name.len == 0) return V.undef;
    // Forwarding calls are by far the most frequent.
    if (ops.callable(this)) {
        if (eq(name, "call")) {
            const receiver = arg(args, 0);
            const inputs = args[@min(1, args.len)..];
            if (vm.canRootCall(callee, this, args, this))
                return vm.callRooted(callee, this, receiver, inputs, V.undef);
            return vm.call(this, receiver, inputs);
        }
        if (eq(name, "apply")) {
            const receiver = arg(args, 0);
            const list = arg(args, 1);
            if (!list.nullish() and !list.isObject()) return vm.typeError("Expected an array-like object");
            const inputs: ArgumentList = if (list.nullish()) .{} else try ArgumentList.init(vm, list);
            defer inputs.deinit(vm);
            if (vm.canRootCall(callee, this, args, this))
                return vm.callRooted(callee, this, receiver, inputs.values, V.undef);
            return vm.call(this, receiver, inputs.values);
        }
    }
    if (eq(name, "ThrowTypeError")) return vm.typeError("Restricted function property");
    if (eq(name, "get caller") or eq(name, "set caller") or eq(name, "get arguments") or eq(name, "set arguments"))
        return objects.legacyAccessor(vm, this, eq(name[4..], "caller"), name[0] == 's');
    if (eq(name, "[Symbol.hasInstance]")) return V.boolean(ops.callable(this) and try ops.ordinaryInstanceOf(vm, arg(args, 0), this));
    if (!ops.callable(this)) return notCallable(vm, name, this);
    if (eq(name, "toString")) {
        const obj = Object.from(this);
        if (obj.data == .function and !obj.data.function.code.opaque_source) return vm.str(try text.fromUtf8(vm.temp(), obj.data.function.code.source));
        if (obj.data == .native and obj.data.native.family == .instance_initializer)
            return @import("script_source.zig").read(vm, this, .FunctionGetSourceCode);
        var id: Name = if (obj.data == .native and !eq(obj.data.native.name, "ThrowTypeError")) obj.data.native.name else if (obj.data == .function) obj.data.function.code.name else "";
        // Symbols and punctuation aliases need not have a printable
        // IdentifierName in the NativeFunction grammar.
        const ident = if (std.mem.startsWith(u8, id, "get ") or std.mem.startsWith(u8, id, "set ")) id[4..] else id;
        const symbol = std.mem.startsWith(u8, ident, "[Symbol.") and std.mem.endsWith(u8, ident, "]");
        for (if (symbol) ident[8 .. ident.len - 1] else ident, 0..) |c, i| if (c != '$' and c != '_' and !std.ascii.isAlphabetic(c) and (i == 0 or !std.ascii.isDigit(c))) {
            id = "";
            break;
        };
        return vm.str(try std.fmt.allocPrint(vm.temp(), "function {s}() {{ [native code] }}", .{id}));
    }
    return bind(vm, this, args);
}

/// The caller has verified that the target is callable. The native path
/// keeps its collection block across observable descriptor queries.
pub fn bind(vm: *VM, this: V, args: []const V) Error!V {
    const receiver = arg(args, 0);
    const rest = args[@min(1, args.len)..];
    const bound = try vm.heap.boundFunction(try objects.getPrototype(vm, this), this, receiver);
    // Bound arguments never grow. Avoid reserving append capacity.
    if (rest.len > 0) {
        const list = Object.from(bound).itemList();
        try list.ensureTotalCapacityPrecise(vm.heap.payloadAllocator(), rest.len);
        list.appendSliceAssumeCapacity(rest);
    }
    // Preserve GetPrototypeOf, HasOwnProperty, Get(length), Get(name)
    // order for proxies and recheck storage after any accessor runs.
    const len = if (Object.from(this).props.callable()) |record|
        record.fields[0]
    else if (try objects.own(vm, this, "length") != null)
        try vm.get(this, "length")
    else
        V.undef;
    const length = if (len.isNumber()) @max(0, ops.integer(len.asNum()) - @as(f64, @floatFromInt(rest.len))) else 0;
    const label = try objects.callableName(vm, this, true);
    Object.from(bound).initBoundProperties(label, length);
    return bound;
}

pub fn objectMethod(vm: *VM, name: Name, this: V, args: []const V) Error!V {
    if (eq(name, "toString")) {
        const tag: Name = if (this.is(V.nil)) "Null" else if (this.is(V.undef)) "Undefined" else blk: {
            if (this.isObject()) {
                const obj = Object.from(this);
                if (obj.data == .proxy and obj.data.proxy.handler.is(V.nil))
                    return @import("proxy.zig").revoked(vm, "Object.prototype.toString");
            }
            const array = try arrays.isArray(vm, this);
            const custom = try vm.get(this, vm.sym(.toStringTag).bytes());
            if (custom.isString()) break :blk custom.bytes();
            if (array) break :blk "Array";
            const primitive = if (this.isObject() and Object.from(this).data == .boxed) Object.from(this).data.boxed else this;
            if (primitive.isString()) break :blk "String";
            if (primitive.isNumber()) break :blk "Number";
            if (primitive.isBool()) break :blk "Boolean";
            if (this.isObject()) {
                const obj = Object.from(this);
                if (obj.data == .native and obj.data.native.family == .shell_callable) break :blk "Object";
            }
            if (ops.callable(this)) break :blk "Function";
            if (!this.isObject()) break :blk "Object";
            break :blk switch (Object.from(this).data) {
                .array => "Array",
                .arguments => "Arguments",
                .error_object => "Error",
                .regexp => "RegExp",
                .date => "Date",
                else => "Object",
            };
        };
        return vm.str(try std.mem.concat(vm.temp(), u8, &.{ "[object ", tag, "]" }));
    }
    if (eq(name, "valueOf")) return objects.box(vm, this);
    if (eq(name, "isPrototypeOf")) {
        var curr = arg(args, 0);
        if (!curr.isObject()) return V.no;
        const obj = try objects.box(vm, this);
        var walk: objects.PrototypeWalk = .{};
        while (curr.isObject()) {
            curr = try walk.next(vm, curr);
            if (curr.is(obj)) return V.yes;
        }
        return V.no;
    }
    const key = try ops.toKey(vm, arg(args, 0));
    const obj = try objects.box(vm, this);
    const own = (try objects.own(vm, obj, key.bytes())) orelse return V.no;
    return V.boolean(eq(name, "hasOwnProperty") or own.enumerable);
}

fn errorString(vm: *VM, this: V) Error!V {
    if (!this.isObject()) return vm.typeError("Invalid Error receiver");
    const n = try vm.get(this, "name");
    const name = if (n.is(V.undef)) "Error" else try vm.string(n);
    const m = try vm.get(this, "message");
    const message = if (m.is(V.undef)) "" else try vm.string(m);
    if (name.len == 0) return vm.str(message);
    if (message.len == 0) return vm.str(name);
    return vm.str(try std.mem.concat(vm.temp(), u8, &.{ name, ": ", message }));
}

pub fn regexp(vm: *VM, pattern: Name, flags: Name) Error!V {
    return @import("regexp.zig").dynamic(vm, pattern, flags, vm.proto(.regexp));
}

pub const promise = promises.wrap;

pub const drainJobs = promises.drain;

pub fn invoke(vm: *VM, n: mem.Native, callee: V, this: V, args: []const V, target: V) Error!V {
    const name = n.name;
    return switch (n.family) {
        .host => blk: {
            if (target.is(V.undef)) break :blk n.callback.?(vm, this, args);
            const instance = try vm.heap.object(try vm.prototypeFrom(target, .object), .ordinary);
            const result = try n.callback.?(vm, instance, args);
            break :blk if (result.isObject()) result else instance;
        },
        .shell_callable => blk: {
            if (n.data.is(V.undef)) break :blk V.nil;
            const method = try vm.get(vm.realm.global, n.data.bytes());
            break :blk vm.call(method, callee, args);
        },
        .global_constructor => blk: {
            if (target.is(V.undef)) break :blk if (this.nullish()) vm.realm.global else try objects.box(vm, this);
            const value = try vm.heap.object(try vm.prototypeFrom(target, .object), .ordinary);
            try tagObject(vm, value, "global");
            break :blk value;
        },
        .intl, .intl_static, .intl_ctor, .intl_bound => @import("intl.zig").invoke(vm, n, callee, this, args, target),
        .temporal, .temporal_static, .temporal_ctor => @import("temporal.zig").invoke(vm, n, this, args, target),
        .date_static => @import("date.zig").static(vm, name, args),
        .date => @import("date.zig").invoke(vm, name, this, args),
        .regexp => @import("regexp.zig").invoke(vm, name, this, args),
        .regexp_legacy => @import("regexp.zig").legacy(vm, n, this, args),
        .console => blk: {
            const instance = if (!target.is(V.undef)) try vm.heap.object(try vm.prototypeFrom(target, .object), .ordinary) else V.undef;
            const result = try @import("console.zig").invoke(vm, name, args);
            break :blk if (instance.isObject()) instance else result;
        },
        .buffer_ctor => buffers.construct(vm, n, target, args),
        .buffer => buffers.invoke(vm, n, this, args),
        .buffer_static => V.boolean(buffers.isView(arg(args, 0))),
        .data_view => buffers.dataView(vm, n, this, args),
        .typed_ctor => typed.construct(vm, n, target, args),
        .typed_static => typed.static(vm, name, this, args),
        .typed_array => typed.invoke(vm, name, this, args),
        .wasm, .wasm_function, .wasm_promising => @import("wasm.zig").invoke(vm, n, callee, this, args, target),
        .atomics => typed.atomics(vm, name, args),
        .instance_initializer => blk: {
            if (!this.isObject()) return vm.typeError("Expected an object for instance fields");
            try @import("execution.zig").initializeFields(vm, n.data, this);
            break :blk V.undef;
        },
        .worker => @import("worker.zig").invoke(vm, n, callee, this, args, target),
        .shadow => @import("shadow_realm.zig").invoke(vm, n, this, args),
        .wrapped => @import("shadow_realm.zig").call(vm, n.data, this, args),
        .async_array => @import("array_async.zig").resumeNext(vm, n, arg(args, 0)),
        .weak => @import("weak.zig").invoke(vm, name, this, args),
        .collection => collections.invoke(vm, n, this, args),
        .json => @import("json.zig").invoke(vm, name, args),
        .global => global(vm, name, args),
        .constructor => blk: {
            const result = try constructor(vm, callee, name, args, target);
            if (!target.is(V.undef) and !target.is(callee) and result.isObject()) {
                if (eq(name, "String")) vm.protectors.string_wrapper = false;
                for (classes) |class| if (eq(name, class[0])) {
                    switch (class[1]) {
                        .object, .function, .promise, .map, .set, .weak_map, .weak_set, .weak_ref, .finalization_registry, .shadow_realm, .regexp, .disposable, .async_disposable, .err, .type_error, .syntax_error, .range_error, .eval_error, .reference_error, .uri_error, .aggregate_error, .suppressed_error => {},
                        else => _ = try objects.setPrototype(vm, result, try vm.prototypeFrom(target, class[1]), true),
                    }
                    break;
                };
            }
            break :blk result;
        },
        .function => function(vm, callee, name, this, args),
        .object => objectMethod(vm, name, this, args),
        .array => arrays.invoke(vm, name, this, args),
        .array_static => arrays.static(vm, name, this, args),
        .callsite => @import("error_stack.zig").method(vm, name, this),
        .error_object => if (eq(name, "captureStackTrace")) @import("error_stack.zig").captureOn(vm, arg(args, 0), arg(args, 1)) else if (eq(name, "get stack") or eq(name, "set stack")) @import("error_stack.zig").invoke(vm, n, this, arg(args, 0)) else if (eq(name, "isError")) V.boolean(arg(args, 0).isObject() and Object.from(args[0]).data == .error_object) else errorString(vm, this),
        .decorator => @import("decorators.zig").invoke(vm, n, this, args),
        .resource => @import("resources.zig").invoke(vm, n, this, args),
        .module_handler => @import("modules.zig").handle(vm, n, this, arg(args, 0)),
        .iterator_helper => @import("iterator_helpers.zig").invoke(vm, n, callee, this, args, target),
        .iterator => if (eq(name, "next")) iterator.result(vm, try iterator.next(vm, this)) else this,
        .async_from_sync => iterator.invokeAdapter(vm, this, name, args),
        .generator => execution.resumeGenerator(vm, this, name, arg(args, 0), n.data.is(V.yes)),
        .debugger_unavailable => vm.referenceError(try std.fmt.allocPrint(vm.temp(), "Cannot access '{s}' from debugger", .{n.data.bytes()})),
        .fast_api => @import("fast_api.zig").invoke(vm, n, this, args, target),
        .dom => @import("shell_extra.zig").domCallback(vm, n, this, target),
        .shell_test => blk: {
            const instance = if (target.is(V.undef)) V.undef else try vm.heap.object(try vm.prototypeFrom(target, .object), .ordinary);
            const result = if (n.name.len == 0) V.undef else try @import("shell_test.zig").invoke(vm, n.name, args);
            break :blk if (result.isObject() or instance.is(V.undef)) result else instance;
        },
        .async_hooks => @import("async_hooks.zig").invoke(vm, n, callee, this, args),
        .promise_executor => promises.capabilityExecutor(vm, n.data, args),
        .promise_resolver => promises.resolver(vm, callee, n.data, arg(args, 0)),
        .promise_handler => promises.handler(vm, n, arg(args, 0)),
        .promise_static => promises.static(vm, name, callee, this, args),
        .promise => promises.method(vm, name, this, args),
        .async_resume => if (eq(name, "returnFulfilled")) execution.resumeReturn(vm, n.data, arg(args, 0)) else execution.resumeAsync(vm, n.data, arg(args, 0), eq(name, "reject")),
        .object_static, .reflect => objectLib.invoke(vm, callee, name, this, args, n.family == .reflect),
        .proxy_static => objectLib.proxyStatic(vm, n, args),
        .number => numbers.method(vm, name, this, args),
        .number_static => numbers.static(vm, name, args),
        .bigint_static => numbers.narrow(vm, name, args),
        .math => numbers.mathMethod(vm, name, args),
        .string_static => @import("strings.zig").static(vm, name, args),
        .string => @import("strings.zig").invoke(vm, callee, name, this, args),
        .boolean, .symbol, .symbol_static, .bigint => @import("primitives.zig").invoke(vm, n, this, args),
    };
}

test "installed getter identities and field descriptors are private to each realm after a collection" {
    var vm = try VM.init(std.testing.allocator, .{});
    defer vm.deinit();
    const other = try vm.createRealm();
    try vm.builtin(vm.globalObject(), "other", other.global);
    try vm.collect();
    const result = try vm.eval(
        \\let log = [];
        \\for (const r of [globalThis, other]) {
        \\    const p = r.Temporal.PlainDate.prototype;
        \\    const d = Object.getOwnPropertyDescriptor(p, "year");
        \\    const f = Object.getOwnPropertyDescriptor(p, "add");
        \\    log.push(d.get.name, d.get.length, d.set === undefined, d.enumerable, d.configurable,
        \\        d.get instanceof r.Function, d.get.call(new r.Temporal.PlainDate(2024, 2, 29)),
        \\        f.value.name, f.value.length, f.writable, f.enumerable, f.configurable);
        \\    const t = Object.getOwnPropertyDescriptor(r.Intl.Locale.prototype, "language");
        \\    log.push(t.get.name, t.get.length, t.get.call(new r.Intl.Locale("es-CR")));
        \\}
        \\delete other.Temporal.PlainDate.prototype.year;
        \\log.push("year" in Temporal.PlainDate.prototype, "year" in other.Temporal.PlainDate.prototype);
        \\log.join()
    , "installed-names.js");
    const one = "get year,0,true,false,true,true,2024,add,1,true,false,true,get language,0,es,";
    try std.testing.expectEqualStrings(one ++ one ++ "true,false", result.bytes());
}
