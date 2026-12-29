//! WebAssembly embedding and JavaScript interface.
const std = @import("std");
const VM = rt.Engine;
const Error = rt.Error;
const Object = mem.Object;
const Name = mem.Name;
const b = @import("builtins.zig");
const buffers = @import("buffers.zig");
const ops = @import("operations.zig");
const text = @import("text.zig");
const eq = text.eq;
const arg = b.arg;
const promises = @import("promises.zig");
const strings = @import("wasm/strings.zig");
const memory = @import("wasm/memory.zig");
pub const link = @import("wasm/link.zig");
const Type = types.Type;
pub const types = @import("wasm/types.zig");
pub const decodeVersion = @import("wasm/decode.zig").decodeVersion;
pub const decode = @import("wasm/decode.zig").decode;

test "WebAssembly integer, float, and vector semantics" {
    const n = @import("wasm/numeric.zig");
    const simd = @import("wasm/simd.zig");
    try std.testing.expectEqual(@as(u128, 0), try n.eval(0x6a, 0xffffffff, 1));
    try std.testing.expectError(error.IntegerOverflow, n.eval(0x6d, 0x80000000, 0xffffffff));
    try std.testing.expectError(error.DivideByZero, n.eval(0x80, 31, 0));
    try std.testing.expectEqual(@as(u128, 0x80000000), try n.eval(0x90, n.bits(@as(f32, -0.5)), 0));
    try std.testing.expectEqual(@as(u128, 0x8000000000000000), try n.eval(0xa4, 0, 0x8000000000000000));
    try std.testing.expectEqual(@as(u128, 0), try n.eval(0x101, 0x7fc00000, 0));
    try std.testing.expectEqual(@as(u128, 4), simd.eval(.{ .op = 0x26e }, 0xff, 5, 0, 0));
}

const rt = @import("vm.zig");
const V = @import("value.zig").Value;
const mem = @import("heap.zig");
pub const run = @import("wasm/run.zig");
pub const store = @import("wasm/store.zig");
pub fn invoke(vm: *rt.Engine, n: mem.Native, callee: V, this: V, args: []const V, target: V) rt.Error!V {
    if (n.family == .wasm_function or n.family == .wasm_promising) {
        const fn_obj = if (n.family == .wasm_promising) n.data else callee;
        const s = store.instance(Object.from(fn_obj).data.native.data);
        const sig = store.signature(fn_obj);
        const params = try vm.temp().alloc(types.Raw, sig.params.len);
        for (params, sig.params, 0..) |*p, t, i| p.* = try store.toRaw(vm, s.owner, t, arg(args, i));
        if (n.family == .wasm_promising) return run.promising(vm, fn_obj, params);
        const out = try vm.temp().alloc(types.Raw, sig.results.len);
        try run.invokeExport(vm, fn_obj, params, out);
        return run.jsResults(vm, sig.results, out);
    }
    if (eq(n.name, "#streamCompile") or eq(n.name, "#streamPair")) return finishStreaming(vm, callee, n, arg(args, 0));
    return dispatch(vm, n, this, args, target);
}

const Class = struct { Name, rt.Proto };
const classes = [_]Class{
    .{ "Module", .wasm_module },              .{ "Instance", .wasm_instance },          .{ "Table", .wasm_table },
    .{ "Memory", .wasm_memory },              .{ "Global", .wasm_global },              .{ "Tag", .wasm_tag },
    .{ "Exception", .wasm_exception },        .{ "CompileError", .wasm_compile_error }, .{ "LinkError", .wasm_link_error },
    .{ "RuntimeError", .wasm_runtime_error }, .{ "Suspending", .wasm_suspending },      .{ "SuspendError", .wasm_suspend_error },
};
const Method = struct { Name, u32 };
fn methods(vm: *VM, obj: V, entries: []const Method) Error!void {
    for (entries) |entry| try vm.put(obj, entry[0], try b.native(vm, .wasm, entry[0], entry[1], V.undef));
}
fn accessor(vm: *VM, p: V, comptime name: Name, write: bool) Error!void {
    try Object.from(p).put(vm.a, name, .{
        .accessor = true,
        .writable = false,
        .get = try b.native(vm, .wasm, "get " ++ name, 0, V.undef),
        .set = if (write) try b.native(vm, .wasm, "set " ++ name, 1, V.undef) else V.undef,
    });
}
pub fn install(vm: *VM) Error!void {
    const ns = try vm.object(.object, .ordinary);
    try vm.builtin(vm.realm.global, "WebAssembly", ns);
    try b.tagObject(vm, ns, "WebAssembly");
    try methods(vm, ns, &.{ .{ "compile", 1 }, .{ "validate", 1 }, .{ "instantiate", 1 } });
    if (!vm.options.dialect.d8) try methods(vm, ns, &.{.{ "namespaceInstance", 1 }});
    const source = try @import("modules.zig").sourceConstructor(vm);
    const source_prototype = !vm.options.dialect.d8 or vm.options.dialect.source_phase_imports;
    const error_ctor = try vm.get(vm.realm.global, "Error");
    for (classes) |entry| {
        const name = entry[0];
        const id = entry[1];
        const is_error = std.mem.endsWith(u8, name, "Error");
        const proto = try vm.object(if (is_error) .err else if (id == .wasm_module and source_prototype) .module_source else .object, .ordinary);
        vm.setProto(id, proto);
        const ctor = try buffers.ctor(vm, proto, .wasm, name, if (id == .wasm_exception) 2 else 1, V.undef);
        try vm.builtin(ns, name, ctor);
        if (is_error) {
            Object.from(ctor).replacePrototype(error_ctor);
            try vm.builtin(proto, "name", try vm.str(name));
            try vm.builtin(proto, "message", try vm.str(""));
        } else if (id == .wasm_module) {
            if (source_prototype) Object.from(ctor).replacePrototype(source);
            try b.tagObject(vm, proto, "WebAssembly.Module");
        } else try b.tagObject(vm, proto, try std.mem.concat(vm.temp(), u8, &.{ "WebAssembly.", name }));
        switch (id) {
            .wasm_module => try methods(vm, ctor, &.{ .{ "imports", 1 }, .{ "exports", 1 }, .{ "customSections", 2 } }),
            .wasm_instance => try accessor(vm, proto, "exports", false),
            .wasm_table => {
                try accessor(vm, proto, "length", false);
                try methods(vm, proto, &.{ .{ "grow", 1 }, .{ "set", 1 }, .{ "get", 1 } });
            },
            .wasm_memory => {
                try methods(vm, proto, &.{.{ "grow", 1 }});
                try accessor(vm, proto, "buffer", false);
                try methods(vm, proto, &.{ .{ "toFixedLengthBuffer", 0 }, .{ "toResizableBuffer", 0 } });
            },
            .wasm_global => {
                try methods(vm, proto, &.{.{ "valueOf", 0 }});
                try accessor(vm, proto, "value", true);
            },
            .wasm_tag => {
                const tag = try vm.object(.wasm_tag, .{ .wasm_tag = .{ .params = &.{.externref}, .js = true } });
                vm.realm.wasm_js_tag = tag;
                try Object.from(ns).put(vm.a, "JSTag", .{ .value = tag, .writable = false, .enumerable = false });
            },
            .wasm_exception => {
                try methods(vm, proto, &.{ .{ "getArg", 2 }, .{ "is", 1 } });
                try accessor(vm, proto, "stack", false);
            },
            .wasm_runtime_error => if (vm.options.wasm_test_streaming) try methods(vm, ns, &.{ .{ "compileStreaming", 1 }, .{ "instantiateStreaming", 1 } }),
            .wasm_suspending => try methods(vm, ns, &.{.{ "promising", 1 }}),
            else => {},
        }
        if (id == .wasm_table or id == .wasm_memory) Object.from(try vm.get(proto, "grow")).data.native.wasm_index = @backingInt(id);
    }
}
pub fn sourceBytes(vm: *VM, v: V) Error!Name {
    var data: *mem.Buffer = undefined;
    var off: usize = 0;
    var len: usize = 0;
    if (buffers.isBuffer(v)) {
        data = Object.from(v).data.buffer;
        len = data.length();
    } else if (buffers.isView(v)) {
        const view = Object.from(v).data.view;
        data = view.backing();
        off = view.offset;
        len = view.byteLength() orelse 0;
    } else return vm.typeError("WebAssembly bytes must be an ArrayBuffer or an ArrayBuffer view");
    if (data.detached or off > data.length()) return &.{};
    const bytes = data.bytes[off..][0..len];
    if (!data.shared) return bytes;
    const copy = try vm.temp().alloc(u8, len);
    memory.copy(copy, bytes, false, true);
    return copy;
}
fn describe(vm: *VM, name: Name, args: []const V) Error!V {
    const v = arg(args, 0);
    if (!v.isObject() or Object.from(v).data != .wasm_module) return vm.typeError(try std.fmt.allocPrint(vm.temp(), "WebAssembly.Module.{s}(): Argument 0 must be a WebAssembly.Module", .{name}));
    const m = store.module(v);
    var out: std.ArrayList(V) = .empty;
    const a = vm.temp();
    if (eq(name, "customSections")) {
        if (args.len < 2) return vm.typeError("Missing custom section name");
        const key = try text.wtf8(a, try vm.string(args[1]));
        for (m.custom) |section| {
            if (!eq(section.name, key)) continue;
            const result = try buffers.alloc(vm, section.bytes.len, null, false);
            @memcpy(Object.from(result).data.buffer.bytes, section.bytes);
            try out.append(a, result);
        }
    } else {
        const imports = eq(name, "imports");
        const n = if (imports) m.imports.len else m.exports.len;
        for (0..n) |i| {
            if (imports and strings.hidden(m, m.imports[i])) continue;
            const row = try vm.object(.object, .ordinary);
            if (imports) try vm.put(row, "module", try vm.utf8String(m.imports[i].module));
            try vm.put(row, "name", try vm.utf8String(if (imports) m.imports[i].name else m.exports[i].name));
            const kind = if (imports) m.imports[i].kind else m.exports[i].kind;
            try vm.put(row, "kind", try vm.str(@tagName(kind)));
            try out.append(a, row);
        }
    }
    return vm.array(out.items);
}
fn valueType(vm: *VM, v: V, reference: bool) Error!Type {
    const s = try vm.string(v);
    if (eq(s, "anyfunc")) return .funcref;
    inline for (.{ Type.i32, Type.i64, Type.f32, Type.f64, Type.v128, Type.externref, Type.anyref, Type.eqref, Type.i31ref, Type.structref, Type.arrayref, Type.exnref }) |t| {
        if (eq(s, @tagName(t)) and (!reference or t.ref())) return t;
    }
    if (reference) return vm.typeError("WebAssembly.Table(): Property 'element' must be a WebAssembly reference type");
    return vm.typeError("Argument 0 property 'value' must be a WebAssembly type");
}
fn index(vm: *VM, v: V, wide: bool) Error!u64 {
    if (wide) {
        const p = try ops.primitive(vm, v, .number);
        if (p.isNumber()) return vm.typeError(try std.fmt.allocPrint(vm.temp(), "Cannot convert {s} to a BigInt", .{try vm.string(p)}));
        const bigint = @import("bigint.zig");
        const n = bigint.get(try bigint.convert(vm, p));
        return n.toInt(u64) catch return vm.typeError("Invalid WebAssembly address");
    }
    const n = @trunc(try vm.number(v));
    if (!std.math.isFinite(n)) return vm.typeError("Index must be convertible to a valid number");
    if (n < 0) return vm.typeError("Index must be non-negative");
    if (n > std.math.maxInt(u32)) return vm.typeError("Index must be in the unsigned long range");
    return @intFromFloat(n);
}
fn sizeValue(vm: *VM, n: usize, wide: bool) Error!V {
    return if (wide) @import("bigint.zig").fromInt(vm, n) else V.int(n);
}
fn limits(vm: *VM, desc: V, table: bool) Error!types.Limits {
    const address = try vm.get(desc, "address");
    const type_name = if (address.is(V.undef)) "i32" else try vm.string(address);
    const wide = eq(type_name, "i64");
    if (!wide and !eq(type_name, "i32")) return vm.typeError("Invalid WebAssembly address type");
    const first = try vm.get(desc, "initial");
    if (first.is(V.undef)) return vm.typeError("Property 'initial' is required");
    const initial = try index(vm, first, wide);
    const limit: u64 = if (table) (if (wide) std.math.maxInt(u64) else std.math.maxInt(u32)) else if (wide) (@as(u64, 1) << 37) - 1 else 65536;
    if (initial > limit) return vm.rangeError("Property 'initial' is above the upper bound");
    const max = try vm.get(desc, "maximum");
    const maximum: ?u64 = if (max.is(V.undef)) null else blk: {
        if (wide and max.tag() == .bigint) {
            const n = @import("bigint.zig").get(max);
            break :blk n.toInt(u64) catch return vm.typeError(try std.fmt.allocPrint(vm.temp(), "WebAssembly.{s}(): Property 'maximum' must be in u64 range", .{if (table) "Table" else "Memory"}));
        }
        break :blk try index(vm, max, wide);
    };
    if (maximum) |end| {
        if (end < initial) return vm.rangeError("Property 'maximum' is below the lower bound");
        if (end > limit) return vm.rangeError("Property 'maximum' is above the upper bound");
    }
    const shared = !table and ops.truthy(try vm.get(desc, "shared"));
    if (shared and maximum == null) return vm.typeError("Shared memory requires maximum");
    return .{ .min = initial, .max = maximum, .shared = shared, .wide = wide };
}
fn initialValue(vm: *VM, owner: V, t: Type, args: []const V, i: usize) Error!V {
    if (args.len <= i) {
        if (!t.nullable()) return vm.typeError("Argument 1 must be specified for non-nullable element type");
        return if (t == .externref) V.undef else V.nil;
    }
    return store.value(try store.toRaw(vm, owner, t, args[i]));
}

fn makeTag(vm: *VM, desc: V) Error!V {
    const list = try vm.get(desc, "parameters");
    if (!list.isObject()) return vm.typeError("Argument 0 must be a tag type with 'parameters'");
    const length = try vm.get(list, "length");
    if (length.is(V.undef)) return vm.typeError("Argument 0 contains parameters without 'length'");
    const n = try ops.length(vm, length);
    if (n > 1000) return vm.typeError("Too many WebAssembly tag parameters");
    const params = try vm.heap.payloadAllocator().alloc(Type, n);
    errdefer vm.heap.payloadAllocator().free(params);
    for (params, 0..) |*t, i| {
        const name = try vm.str(try vm.string(try vm.getIndex(list, i)));
        t.* = valueType(vm, name, false) catch |err| {
            if (err != error.Exception) return err;
            _ = promises.takeException(vm);
            return vm.typeError(try std.fmt.allocPrint(vm.temp(), "Argument 0 parameter type at index #{d} must be a value type", .{i}));
        };
    }
    return vm.object(.wasm_tag, .{ .wasm_tag = .{ .params = params } });
}
fn makeException(vm: *VM, tag_object: V, payload: V, options: V) Error!V {
    if (!tag_object.isObject() or Object.from(tag_object).data != .wasm_tag or Object.from(tag_object).data.wasm_tag.js) return vm.typeError("Argument 0 must be a WebAssembly tag");
    const t = Object.from(tag_object).data.wasm_tag;
    const length = if (payload.isObject()) try vm.get(payload, "length") else V.undef;
    if (length.is(V.undef)) return vm.typeError("Exception values argument has no length");
    if (try ops.length(vm, length) != t.params.len) return vm.typeError("Number of exception values does not match signature length");
    const data = try vm.temp().alloc(types.Raw, t.params.len);
    for (data, t.params, 0..) |*x, ty, i| x.* = try store.toRaw(vm, t.owner, ty, try vm.getIndex(payload, i));
    const ex = try run.exception(vm, tag_object, data, V.empty);
    if (!options.nullish()) {
        if (!options.isObject()) return vm.typeError("Argument 2 is not an object");
        if (ops.truthy(try vm.get(options, "traceStack"))) {
            const trace = try @import("error_stack.zig").trace(vm);
            try Object.from(ex).itemList().append(vm.heap.payloadAllocator(), try vm.str(trace));
        }
    }
    return ex;
}
fn compileJS(vm: *VM, input: V, opts: V, api: Name) Error!V {
    const options = try strings.options(vm, opts);
    if (!buffers.isBuffer(input) and !buffers.isView(input)) return vm.typeError(try std.fmt.allocPrint(vm.temp(), "WebAssembly.{s}(): Argument 0 must be a buffer source", .{api}));
    return link.compileAs(vm, try sourceBytes(vm, input), options, api);
}
fn constructor(vm: *VM, id: rt.Proto, name: Name, target: V, args: []const V) Error!V {
    const first = arg(args, 0);
    const second = arg(args, 1);
    if (std.mem.endsWith(u8, name, "Error")) {
        const proto = if (target.is(V.undef)) vm.proto(id) else try vm.prototypeFrom(target, id);
        const obj = try @import("error_stack.zig").create(vm, proto);
        if (!first.is(V.undef)) try vm.builtin(obj, "message", try vm.str(try vm.string(first)));
        try @import("error_stack.zig").capture(vm, obj, name);
        if (second.isObject() and try @import("objects.zig").has(vm, second, "cause")) try vm.builtin(obj, "cause", try vm.get(second, "cause"));
        return obj;
    }
    if (target.is(V.undef)) return vm.typeError(try std.fmt.allocPrint(vm.temp(), "WebAssembly.{s} must be invoked with 'new'", .{name}));
    const proto = try vm.prototypeFrom(target, id);
    if (!first.isObject()) switch (id) {
        .wasm_module, .wasm_instance, .wasm_exception => {},
        .wasm_tag => return vm.typeError("WebAssembly.Tag(): Argument 0 must be a tag type"),
        .wasm_suspending => return vm.typeError("Argument 0 must be a function"),
        else => return vm.typeError(try std.fmt.allocPrint(vm.temp(), "WebAssembly.{s}(): Argument 0 must be a {s} descriptor", .{ name, if (id == .wasm_global) "global" else if (id == .wasm_table) "table" else "memory" })),
    };
    const obj = switch (id) {
        .wasm_module => try compileJS(vm, first, second, "Module"),
        .wasm_instance => try link.instantiate(vm, first, second),
        .wasm_memory => try memory.create(vm, try limits(vm, first, false)),
        .wasm_table => blk: {
            const ty = try valueType(vm, try vm.get(first, "element"), true);
            const l = try limits(vm, first, true);
            break :blk try memory.createTable(vm, V.undef, .{ .ty = ty, .limits = l }, try initialValue(vm, V.undef, ty, args, 1));
        },
        .wasm_global => blk: {
            const mutable = ops.truthy(try vm.get(first, "mutable"));
            const ty = try valueType(vm, try vm.get(first, "value"), false);
            if (ty == .v128) return vm.typeError("Cannot create a v128 global in JavaScript");
            const init = if (ty.ref()) (try initialValue(vm, V.undef, ty, args, 1)).bits else if (second.is(V.undef)) 0 else try store.toRaw(vm, V.undef, ty, second);
            break :blk try link.makeGlobal(vm, V.undef, .{ .ty = ty, .mutable = mutable }, init);
        },
        .wasm_tag => try makeTag(vm, first),
        .wasm_exception => try makeException(vm, first, second, arg(args, 2)),
        .wasm_suspending => blk: {
            if (!ops.callable(first) or store.isFunction(first)) return vm.typeError("Expected a JavaScript function");
            break :blk try vm.object(.wasm_suspending, .{ .wasm_suspending = first });
        },
        else => unreachable,
    };
    Object.from(obj).replacePrototype(proto);
    return obj;
}
fn receiverError(vm: *VM, n: mem.Native) Error {
    const name = n.name;
    const class: Name = if (eq(name, "grow")) (if (n.wasm_index == @backingInt(rt.Proto.wasm_table)) "Table" else "Memory") else if (eq(name, "get buffer") or eq(name, "toFixedLengthBuffer") or eq(name, "toResizableBuffer")) "Memory" else if (eq(name, "get exports")) "Instance" else if (eq(name, "get length") or eq(name, "get") or eq(name, "set")) "Table" else if (eq(name, "is") or eq(name, "getArg") or eq(name, "get stack")) "Exception" else "Global";
    return vm.typeError(std.mem.concat(vm.temp(), u8, &.{ "Receiver is not a WebAssembly.", class }) catch return error.OutOfMemory);
}
fn method(vm: *VM, n: mem.Native, this: V, args: []const V) Error!V {
    const name = n.name;
    const first = arg(args, 0);
    if ((eq(n.name, "is") or eq(n.name, "getArg") or eq(n.name, "get stack")) and !store.isException(this)) return vm.typeError("Receiver is not a WebAssembly.Exception");
    if (!this.isObject()) return receiverError(vm, n);
    const o = Object.from(this);
    switch (o.data) {
        .wasm_instance => if (eq(name, "get exports")) return store.instance(this).exports,
        .wasm_global => |g| {
            if (eq(name, "get value") or eq(name, "valueOf")) return store.toJS(vm, g.kind.ty, g.get());
            if (eq(name, "set value")) {
                if (!g.kind.mutable) return vm.typeError("Cannot write immutable WebAssembly.Global");
                if (args.len == 0) return vm.typeError("Missing WebAssembly.Global value");
                try g.write(vm, try store.toRaw(vm, g.owner, g.kind.ty, first));
                return V.undef;
            }
        },
        .wasm_memory => |m| {
            if (eq(name, "get buffer")) return memory.getBuffer(vm, this, null);
            if (eq(name, "toFixedLengthBuffer")) return memory.getBuffer(vm, this, false);
            if (eq(name, "toResizableBuffer")) return memory.getBuffer(vm, this, true);
            if (eq(name, "grow") and n.wasm_index == @backingInt(rt.Proto.wasm_memory)) {
                const delta = try index(vm, first, m.limits.wide);
                const old = try memory.grow(vm, this, delta) orelse return vm.rangeError("WebAssembly.Memory.grow(): Maximum memory size exceeded");
                return sizeValue(vm, old, m.limits.wide);
            }
        },
        .wasm_table => |t| {
            const wide = t.limits.wide;
            if (eq(name, "get length")) return sizeValue(vm, o.itemSlice().len, wide);
            if (eq(name, "get") or eq(name, "set")) {
                const i = try index(vm, first, wide);
                if (i >= o.itemSlice().len) {
                    var buf: [64]u8 = undefined;
                    return vm.rangeError(try std.fmt.allocPrint(vm.temp(), "WebAssembly.Table.{s}(): invalid address {d} in {s} table of size {d}", .{ name, i, @import("wasm/describe.zig").typeName(&buf, t.ty), o.itemSlice().len }));
                }
                if (eq(name, "get")) return store.toJS(vm, t.ty, o.itemSlice()[@intCast(i)].bits);
                if (args.len > 1 and !store.matches(t.owner, t.ty, args[1])) {
                    if (store.isFunction(args[1])) return vm.typeError("Argument 1 is invalid for table: assigned exported function has to be a subtype of the expected type");
                    if (t.ty == .funcref) return vm.typeError("Argument 1 is invalid for table: expected null or a Wasm function object");
                    return vm.typeError("Argument 1 is invalid for table: JS object does not match expected wasm type");
                }
                const x = try initialValue(vm, t.owner, t.ty, args, 1);
                o.itemSlice()[@intCast(i)] = x;
                return V.undef;
            }
            if (eq(name, "grow") and n.wasm_index == @backingInt(rt.Proto.wasm_table)) {
                const delta = try index(vm, first, wide);
                const init = try initialValue(vm, t.owner, t.ty, args, 1);
                const old = try memory.growTable(vm, o, delta, init) orelse return vm.rangeError(try std.fmt.allocPrint(vm.temp(), "WebAssembly.Table.grow(): failed to grow table by {d}", .{delta}));
                return sizeValue(vm, old, wide);
            }
        },
        .wasm_exception => |e| {
            if (eq(name, "get stack")) return arg(o.itemSlice(), 0);
            if (eq(name, "is") or eq(name, "getArg")) {
                if (!first.isObject() or Object.from(first).data != .wasm_tag) return vm.typeError("Argument 0 must be a WebAssembly.Tag");
                if (eq(name, "is")) return V.boolean(e.tag.is(first));
                if (!e.tag.is(first)) return vm.typeError("First argument does not match the exception tag");
                const i = try index(vm, arg(args, 1), false);
                if (i >= e.values.len) return vm.rangeError("Index out of range");
                const k: usize = @intCast(i);
                return store.toJS(vm, Object.from(first).data.wasm_tag.params[k], e.values[k]);
            }
        },
        else => {},
    }
    return receiverError(vm, n);
}
fn asyncStart(vm: *VM, compile_only: bool, args: []const V) Error!V {
    const input = arg(args, 0);
    const imports = arg(args, 1);
    const existing = !compile_only and input.isObject() and Object.from(input).data == .wasm_module;
    if (!compile_only and !imports.is(V.undef) and !imports.isObject()) return vm.typeError("WebAssembly.instantiate(): Argument 1 must be an object");
    const module = if (existing) input else try compileJS(vm, input, arg(args, if (compile_only) 1 else 2), if (compile_only) "compile" else "instantiate");
    const result = try promises.pending(vm);
    if (compile_only) {
        try vm.jobs.pushBack(vm.heap.payloadAllocator(), .{ .context = vm.continuation_data, .callback = V.undef, .argument = module, .result = result });
    } else {
        const input_data = if (existing) try link.prepareAs(vm, module, imports, "instantiate") else module;
        const action = try b.native(vm, .wasm, if (existing) "#instance" else "#pair", 1, input_data);
        try vm.jobs.pushBack(vm.heap.payloadAllocator(), .{ .context = vm.continuation_data, .callback = action, .argument = imports, .result = result });
    }
    return result;
}
// The d8 source is a thenable or a byte source. Read options before
// touching its then getter. Copy the bytes only in the fulfillment job.
// Everything crossing a checkpoint lives in traced slots on the callback.
fn startStreaming(vm: *VM, compile_only: bool, args: []const V) Error!V {
    const imports = if (compile_only) V.undef else arg(args, 1);
    if (!imports.is(V.undef) and !imports.isObject()) return vm.typeError("WebAssembly.instantiateStreaming(): Argument 1 must be an object");
    const options = try strings.options(vm, arg(args, if (compile_only) 1 else 2));
    const callback = try b.native(vm, .wasm, if (compile_only) "#streamCompile" else "#streamPair", 1, imports);
    const constants = if (options.constants) |s| try vm.utf8String(s) else V.undef;
    try Object.from(callback).itemList().appendSlice(vm.heap.payloadAllocator(), &.{ V.boolean(options.js), V.boolean(options.js_path), constants });
    // Resolve into a fresh promise even for a native Promise with an
    // overridden then, as required by this shell embedding.
    const source = try promises.pending(vm);
    try promises.resolve(vm, source, arg(args, 0), false);
    const result = try promises.pending(vm);
    try promises.then(vm, source, callback, V.undef, result);
    return result;
}

fn finishStreaming(vm: *VM, callee: V, n: mem.Native, input: V) Error!V {
    if (if (buffers.isBuffer(input)) Object.from(input).data.buffer.shared else !buffers.isView(input) or Object.from(input).data.view.kind == .data)
        return vm.typeError("WebAssembly.compile(): Argument 0 must be a buffer source");
    const bytes = try sourceBytes(vm, input);
    if (bytes.len == 0) return vm.fail(.wasm_compile_error, "WebAssembly.compile(): BufferSource argument is empty");
    const slots = Object.from(callee).itemSlice();
    const options = strings.Options{
        .js = slots[0].is(V.yes),
        .js_path = slots[1].is(V.yes),
        .constants = if (slots[2].isString()) try text.utf8(vm.temp(), slots[2].bytes()) else null,
    };
    const compile_only = eq(n.name, "#streamCompile");
    const api = if (compile_only) "compileStreaming" else "instantiateStreaming";
    const module = try link.compileAs(vm, bytes, options, api);
    return if (compile_only) module else instancePair(vm, module, n.data);
}

fn instancePair(vm: *VM, module: V, imports: V) Error!V {
    const inst = try link.initialize(vm, try link.prepareAs(vm, module, imports, "instantiate"));
    const obj = try vm.object(.object, .ordinary);
    try vm.put(obj, "module", module);
    try vm.put(obj, "instance", inst);
    return obj;
}

fn reject(vm: *VM, err: Error) Error!V {
    if (err != error.Exception) return err;
    return promises.wrap(vm, promises.takeException(vm), true);
}
fn dispatch(vm: *VM, n: mem.Native, this: V, args: []const V, target: V) Error!V {
    const first = arg(args, 0);
    const name = n.name;
    if (eq(name, "#resume") or eq(name, "#throw")) return run.continueCall(vm, n.data, first, eq(name, "#throw"));
    if (eq(name, "namespaceInstance")) {
        if (first.isObject() and Object.from(first).data == .namespace) {
            if (Object.from(first).data.namespace.module.wasm) |record| {
                if (!record.instance.isObject()) return vm.fail(.reference_error, "Module has not been instantiated");
                return record.instance;
            }
        }
        return vm.typeError("Expected WebAssembly module namespace");
    }
    if (eq(name, "validate")) {
        const options = try strings.options(vm, arg(args, 1));
        const bytes = try sourceBytes(vm, first);
        var d = types.Diagnostic{};
        const m = decodeVersion(vm.a, bytes, &d, .v8) catch |err| return if (err == error.InvalidModule) V.no else error.OutOfMemory;
        defer m.deinit();
        return V.boolean(try strings.configure(m, options));
    }
    if (eq(name, "compile") or eq(name, "instantiate")) return asyncStart(vm, eq(name, "compile"), args) catch |err| reject(vm, err);
    if (eq(name, "#instance")) return link.initialize(vm, n.data);
    if (eq(name, "#pair")) return instancePair(vm, n.data, first);
    if (eq(name, "compileStreaming") or eq(name, "instantiateStreaming")) return startStreaming(vm, eq(name, "compileStreaming"), args) catch |err| reject(vm, err);
    if (eq(name, "imports") or eq(name, "exports") or eq(name, "customSections")) return describe(vm, name, args);
    if (eq(name, "promising")) {
        if (!store.isFunction(first)) return vm.typeError("Expected WebAssembly exported function");
        const fn_obj = Object.from(first).data.native;
        const s = store.instance(fn_obj.data);
        return b.native(vm, .wasm_promising, fn_obj.name, @intCast(s.m.signature(fn_obj.wasm_index).params.len), first);
    }
    if (n.constructible) for (classes) |entry| {
        if (eq(entry[0], name)) return constructor(vm, entry[1], name, target, args);
    };
    return method(vm, n, this, args);
}
