//! Internal rendering for the developer shell. Error reporting must not
//! invoke a getter, a proxy trap, Symbol.toPrimitive, or a JS toString.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const mem = @import("heap.zig");
const Name = mem.Name;
const Object = mem.Object;
const V = @import("value.zig").Value;
const text = @import("text.zig");
const ops = @import("operations.zig");
const objects = @import("objects.zig");

fn data(value: V, key: Name) ?V {
    var current = value;
    var depth: usize = 0;
    while (current.isObject() and depth < 64) : (depth += 1) {
        const obj = Object.from(current);
        if (obj.data == .proxy) return null;
        if (obj.props.get(key)) |desc| return if (desc.accessor) null else desc.value;
        current = obj.proto;
    }
    return null;
}

fn stringData(value: V, key: Name, fallback: Name) Name {
    const item = data(value, key) orelse return fallback;
    return if (item.isString()) item.bytes() else fallback;
}

fn objectTag(vm: *VM, name: Name) Error!Name {
    return std.mem.concat(vm.temp(), u8, &.{ "[object ", name, "]" });
}

fn functionPreview(vm: *VM, source: Name) Error!Name {
    const s = try text.fromUtf8(vm.temp(), source);
    const limit = 128;
    const marker = "...<omitted>...";
    const suffix = 2;
    // Slice the internal string by UTF-16 units, even at a surrogate
    // boundary. Ordinary strings and Error messages keep their full text.
    const units = text.len(s);
    if (units <= limit) return s;
    return std.mem.concat(vm.temp(), u8, &.{
        s[0..text.offset(s, limit - marker.len - suffix)], marker, s[text.offset(s, units - suffix)..],
    });
}

pub fn valueText(vm: *VM, value: V) Error!Name {
    if (!value.isObject()) {
        if (value.tag() == .symbol) return ops.symbolString(vm, value);
        return vm.string(value);
    }
    const obj = Object.from(value);
    switch (obj.data) {
        .function => |fun| if (!fun.code.opaque_source) return functionPreview(vm, fun.code.source),
        .native => |fun| return std.mem.concat(vm.temp(), u8, &.{ "function ", fun.name, "() { [native code] }" }),
        .bound => return "function () { [native code] }",
        .proxy => return "#<Object>",
        .array => return "[object Array]",
        .date => return "[object Date]",
        .regexp => return "[object RegExp]",
        .boxed => |v| return objectTag(vm, switch (v.tag()) {
            .number => "Number",
            .string => "String",
            .symbol => "Symbol",
            .bigint => "BigInt",
            else => "Boolean",
        }),
        .view => |view| if (view.kind != .data) return objectTag(vm, @import("typed_arrays.zig").typeName(view.kind)),
        .error_object => {
            const name = stringData(value, "name", "Error");
            const message = stringData(value, "message", "");
            if (name.len == 0) return message;
            if (message.len == 0) return name;
            return std.mem.concat(vm.temp(), u8, &.{ name, ": ", message });
        },
        else => {},
    }
    const method = data(value, "toString") orelse return "[object Object]";
    if (method.isObject()) {
        const f = Object.from(method);
        if (f.data == .native and f.data.native.family == .object and text.eq(f.data.native.name, "toString")) {
            return std.mem.concat(vm.temp(), u8, &.{ "#<", objects.diagnosticClass(value), ">" });
        }
    }
    return "[object Object]";
}

pub fn typeError(vm: *VM, parts: []const Name) Error {
    return vm.typeError(std.mem.concat(vm.temp(), u8, parts) catch return error.OutOfMemory);
}

pub fn receiver(vm: *VM, class: Name, method: Name, value: V) Error {
    const getter = std.mem.startsWith(u8, method, "get ");
    const desc = valueText(vm, value) catch |err| return err;
    return typeError(vm, &.{ if (getter) "Method get " else "Method ", class, ".prototype.", if (getter) method[4..] else method, " called on incompatible receiver ", desc });
}

pub fn primitive(vm: *VM, class: Name, method: Name) Error {
    const name = if (std.mem.startsWith(u8, method, "get ")) method[4..] else method;
    const conversion = text.eq(name, "[Symbol.toPrimitive]");
    return typeError(vm, &.{ class, ".prototype", if (conversion) " [ @@toPrimitive ]" else ".", if (conversion) "" else name, " requires that 'this' be a ", class });
}

pub fn bigint(vm: *VM, value: V) Error {
    const full = valueText(vm, value) catch |err| return err;
    // Limit strings by UTF-16 units. Internal CESU-8 retains a trailing
    // high surrogate when the limit falls inside a supplementary scalar.
    const limit = if (value.isString()) text.offset(full, 1000) else full.len;
    const message = std.mem.concat(vm.temp(), u8, &.{ "Cannot convert ", full[0..limit], if (limit < full.len) "…" else "", " to a BigInt" }) catch return error.OutOfMemory;
    return vm.fail(if (value.isString()) .syntax_error else .type_error, message);
}
