const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const mem = @import("heap.zig");
const Object = mem.Object;
const V = @import("value.zig").Value;
const text = @import("text.zig");
const eq = text.eq;
const ops = @import("operations.zig");
const b = @import("builtins.zig");
const bigint = @import("bigint.zig");
const numbers = @import("numbers.zig");

pub fn install(vm: *VM) Error!void {
    try b.methods(vm, vm.proto(.boolean), .boolean, &.{ .{ "valueOf", 0 }, .{ "toString", 0 } });
    try b.methods(vm, vm.proto(.bigint), .bigint, &.{ .{ "valueOf", 0 }, .{ "toString", 0 }, .{ "toLocaleString", 0 } });
    try b.tagObject(vm, vm.proto(.bigint), "BigInt");
    const symbol = vm.proto(.symbol);
    try b.methods(vm, symbol, .symbol, &.{ .{ "valueOf", 0 }, .{ "toString", 0 } });
    try b.tagObject(vm, symbol, "Symbol");
    try b.methods(vm, try vm.get(vm.realm.global, "Symbol"), .symbol_static, &.{ .{ "for", 1 }, .{ "keyFor", 1 } });
    const key = vm.sym(.toPrimitive);
    try Object.from(symbol).put(vm.a, key.bytes(), .{
        .value = try b.native(vm, .symbol, "[Symbol.toPrimitive]", 1, V.undef),
        .symbol = key,
        .enumerable = false,
        .writable = false,
    });
    try Object.from(symbol).put(vm.a, "description", .{
        .accessor = true,
        .enumerable = false,
        .writable = false,
        .get = try b.native(vm, .symbol, "get description", 0, V.undef),
    });
    const fn_proto = Object.from(vm.proto(.function));
    const has_instance = vm.sym(.hasInstance);
    try fn_proto.put(vm.a, has_instance.bytes(), .{
        .value = try b.native(vm, .function, "[Symbol.hasInstance]", 1, V.undef),
        .symbol = has_instance,
        .enumerable = false,
        .configurable = false,
        .writable = false,
    });
    const thrower = try b.native(vm, .function, "ThrowTypeError", 0, V.undef);
    vm.realm.thrower = thrower;
    const obj = Object.from(thrower);
    try obj.put(vm.a, "name", .constant(try vm.str("")));
    try obj.put(vm.a, "length", .constant(V.zero));
    obj.flags.extensible = false;
    // V8 exposes distinct inherited accessors. The original thrower
    // remains available for restricted arguments objects in either mode.
    inline for (.{ "arguments", "caller" }) |property_name| {
        try fn_proto.put(vm.a, property_name, .{
            .accessor = true,
            .enumerable = false,
            .writable = false,
            .get = if (vm.options.dialect.d8) try b.native(vm, .function, "get " ++ property_name, 0, V.undef) else thrower,
            .set = if (vm.options.dialect.d8) try b.native(vm, .function, "set " ++ property_name, 1, V.undef) else thrower,
        });
    }
}

pub fn installFunctions(vm: *VM) Error!void {
    const ctor_base = try vm.get(vm.realm.global, "Function");
    for ([_]struct { mem.Name, rt.Proto, ?rt.Proto }{
        .{ "GeneratorFunction", .generator_function, .generator },
        .{ "AsyncGeneratorFunction", .async_generator_function, .async_generator },
        .{ "AsyncFunction", .async_function, null },
    }) |entry| {
        const name, const id, const generator = entry;
        const proto = try vm.object(.function, .ordinary);
        vm.setProto(id, proto);
        try b.tagObject(vm, proto, name);
        const ctor = try b.native(vm, .constructor, name, 1, V.undef);
        const obj = Object.from(ctor);
        obj.data.native.constructible = true;
        obj.replacePrototype(ctor_base);
        try obj.put(vm.a, "prototype", .constant(proto));
        try Object.from(proto).put(vm.a, "constructor", .{ .value = ctor, .writable = false, .enumerable = false });
        if (generator) |gen| {
            const instance = vm.proto(gen);
            try Object.from(proto).put(vm.a, "prototype", .{ .value = instance, .writable = false, .enumerable = false });
            try Object.from(instance).put(vm.a, "constructor", .{ .value = proto, .writable = false, .enumerable = false });
        }
    }
}

pub fn invoke(vm: *VM, n: mem.Native, this: V, args: []const V) Error!V {
    const first = b.arg(args, 0);
    const name = n.name;
    if (n.family == .symbol_static) {
        if (eq(name, "for")) {
            const desc = try vm.string(first);
            if (vm.symbol_registry.get(desc)) |s| return s;
            const result = try vm.symbol(desc);
            // Registered symbols are strong roots. Their immutable key
            // already owns the description for the registry's lifetime.
            try vm.symbol_registry.put(vm.heap.payloadAllocator(), ops.symbolDescription(result).?, result);
            return result;
        }
        if (first.tag() != .symbol) return vm.typeError("Expected a Symbol");
        var it = vm.symbol_registry.iterator();
        while (it.next()) |entry| if (entry.value_ptr.is(first)) return vm.str(entry.key_ptr.*);
        return V.undef;
    }
    const v = if (this.isObject() and Object.from(this).data == .boxed) Object.from(this).data.boxed else this;
    const valid = switch (n.family) {
        .boolean => v.isBool(),
        .symbol => v.tag() == .symbol,
        .bigint => v.tag() == .bigint,
        else => false,
    };
    if (!valid) {
        if (!vm.options.dialect.d8) return vm.typeError("Incompatible primitive receiver");
        return @import("diagnostics.zig").primitive(vm, switch (n.family) {
            .boolean => "Boolean",
            .bigint => "BigInt",
            .symbol => "Symbol",
            else => unreachable,
        }, name);
    }
    if (eq(name, "valueOf") or eq(name, "[Symbol.toPrimitive]")) return v;
    if (n.family == .symbol) {
        if (eq(name, "get description")) return vm.str(ops.symbolDescription(v) orelse return V.undef);
        return vm.str(try ops.symbolString(vm, v));
    }
    if (n.family == .bigint and eq(name, "toLocaleString")) return @import("intl_number.zig").toLocale(vm, v, args);
    if (n.family == .bigint and eq(name, "toString")) {
        const radix = try numbers.radix(vm, first);
        return bigint.formatRadix(vm, v, radix);
    }
    return vm.str(try vm.string(v));
}

pub fn dynamicFunction(vm: *VM, args: []const V, name: mem.Name, target: V) Error!V {
    try vm.requireEval();
    const gen = eq(name, "GeneratorFunction") or eq(name, "AsyncGeneratorFunction");
    const async_fn = eq(name, "AsyncFunction") or eq(name, "AsyncGeneratorFunction");
    const prefix: mem.Name = if (async_fn) (if (gen) "async function*" else "async function") else if (gen) "function*" else "function";
    const proto: rt.Proto = if (async_fn) (if (gen) .async_generator_function else .async_function) else if (gen) .generator_function else .function;
    var src: text.Bytes = .empty;
    const a = vm.temp();
    try src.appendSlice(a, prefix);
    try src.appendSlice(a, " anonymous(");
    for (args[0..args.len -| 1], 0..) |v, i| {
        if (i > 0) try src.append(a, ',');
        try src.appendSlice(a, try vm.string(v));
    }
    try src.appendSlice(a, "\n)");
    const params_end = (try text.wtf8(a, src.items)).len;
    try src.appendSlice(a, " {\n");
    if (args.len != 0) try src.appendSlice(a, try vm.string(args[args.len - 1]));
    try src.appendSlice(a, "\n}");
    var arena = std.heap.ArenaAllocator.init(vm.heap.payloadAllocator());
    defer arena.deinit();
    const storage = arena.allocator();
    const source = try vm.dynamicSource(storage, try text.wtf8(a, src.items), false);
    vm.freshDiagnostic();
    const code = @import("compiler.zig").compileDynamic(vm.syntax.allocator(), storage, source, params_end, &vm.diagnostic, vm.options.dialect, .v3) catch |err| {
        try vm.keepDiagnostic();
        if (err == error.SyntaxError) return vm.fail(.syntax_error, vm.diagnostic.message);
        return err;
    };
    try vm.adopt(&arena, code, null);
    code.owner.?.dynamic_params_end = params_end;
    defer vm.releaseCode(code);

    const parent = if (target.is(V.undef)) vm.proto(proto) else try vm.prototypeFrom(target, proto);
    const result = try vm.run(code);
    Object.from(result).replacePrototype(parent);
    return result;
}
