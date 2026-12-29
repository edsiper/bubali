//! Optional d8 API test objects. External tokens have an opaque, engine-local
//! brand. The optimized stub guards the JS signature before acting on it.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const bc = @import("bytecode.zig");
const V = bc.Value;
const mem = @import("heap.zig");
const Object = mem.Object;
const b = @import("builtins.zig");
const arg = b.arg;
const text = @import("text.zig");
const typed = @import("typed_arrays.zig");
const buffers = @import("buffers.zig");

pub const State = struct {
    attribute: i32 = 0,
    fast: u64 = 0,
    slow: u64 = 0,
};

// Order here is the prototype's observable property order. The callback
// carries its operation independently of the mutable "name" property.
const Method = enum(u8) {
    throw_no_fallback,
    copy_string,
    add_all,
    fast_attribute,
    add_all_sequence,
    add_all_uint8_typed_array,
    add_all_int32_typed_array,
    add_all_int64_typed_array,
    add_all_uint64_typed_array,
    add_all_uint32_typed_array,
    add_all_float32_typed_array,
    add_all_no_options,
    add_all_float64_typed_array,
    add_all_overload,
    overloaded_add_all_32bit_int,
    overloaded_add_all_8args,
    overloaded_add_all_32bit_int_no_sig,
    add_32bit_int,
    clamp_compare_i32,
    clamp_compare_u32,
    clamp_compare_i64,
    clamp_compare_u64,
    is_fast_c_api_object,
    call_to_number,
    test_wasm_memory,
    assert_is_external,
    get_pointer,
    get_null_pointer,
    pass_pointer,
    compare_pointers,
    sum_int64_as_number,
    sum_int64_as_bigint,
    sum_uint64_as_number,
    sum_uint64_as_bigint,
    fast_call_count,
    slow_call_count,
    reset_counts,
    set_attribute,
    supports_fp_params,
    factory,
    leaf,
    fn of(n: *const mem.Native) Method {
        return @fromBackingInt(@as(u8, @intFromFloat(n.data.asNum())));
    }
    fn element(op: Method) ?mem.Element {
        return switch (op) {
            .add_all_uint8_typed_array => .uint8,
            .add_all_int32_typed_array => .int32,
            .add_all_uint32_typed_array => .uint32,
            .add_all_int64_typed_array => .bigint64,
            .add_all_uint64_typed_array => .biguint64,
            .add_all_float32_typed_array => .float32,
            .add_all_float64_typed_array => .float64,
            else => null,
        };
    }
};

fn callback(vm: *VM, op: Method, name: mem.Name, length: u32) Error!V {
    const fn_value = try b.native(vm, .fast_api, name, length, V.int(@backingInt(op)));
    if (op == .supports_fp_params) _ = try @import("shell_test.zig").constructible(vm, fn_value);
    return fn_value;
}

pub fn install(vm: *VM, test_api: V) Error!void {
    for ([_]Method{ .leaf, .factory }) |kind| {
        const is_leaf = kind == .leaf;
        const key: mem.Name = if (is_leaf) "LeafInterfaceType" else "FastCAPI";
        const proto = try vm.object(.object, .ordinary);
        const ctor = try callback(vm, kind, if (is_leaf) key else "", 0);
        Object.from(ctor).data.native.constructible = true;
        try Object.from(ctor).put(vm.a, "prototype", .{ .value = proto, .enumerable = false, .configurable = false });
        if (!is_leaf) {
            for (0..@backingInt(Method.reset_counts) + 1) |i| {
                const op: Method = @fromBackingInt(@as(u8, @intCast(i)));
                if (op == .fast_attribute) {
                    try Object.from(proto).put(vm.a, @tagName(op), .{
                        .accessor = true,
                        .writable = false,
                        .get = try callback(vm, op, "", 1),
                        .set = try callback(vm, .set_attribute, "", 1),
                    });
                } else try vm.put(proto, @tagName(op), try callback(vm, op, @tagName(op), 1));
            }
        }
        try vm.builtin(proto, "constructor", ctor);
        try vm.put(test_api, key, ctor);
    }
}

fn branded(v: V, comptime brand: @FieldType(mem.Data, "api_object")) bool {
    return v.isObject() and Object.from(v).data == .api_object and Object.from(v).data.api_object == brand;
}

fn pointer(v: V) bool {
    return v.is(V.nil) or branded(v, .external);
}

fn numeric(v: V) f64 {
    return if (v.isNumber()) v.asNum() else 0;
}

fn clamp(n: f64, lo: f64, hi: f64) f64 {
    if (std.math.isNan(n)) return 0;
    return @min(@max(@trunc(n), lo), hi) + 0.0;
}

fn sumWide(vm: *VM, op: Method, args: []const V) Error!V {
    if (args.len != 2) return vm.fail(.err, "Invalid number of arguments, expected two.");
    const signed = op == .sum_int64_as_bigint or op == .sum_int64_as_number;
    const big = op == .sum_int64_as_bigint or op == .sum_uint64_as_bigint;
    var result: u64 = 0;
    for (args, 0..) |v, i| {
        if (big) {
            if (v.tag() != .bigint) return vm.fail(.err, if (i == 0) "Did not get a BigInt as first parameter." else "Did not get a BigInt as second parameter.");
            result +%= try buffers.encode(vm, .biguint64, v);
        } else {
            if (!v.isNumber()) return vm.fail(.err, if (i == 0) "Did not get a number as first parameter." else "Did not get a number as second parameter.");
            const x = v.asNum();
            if (signed) {
                if (!(x >= -0x1p63 and x < 0x1p63)) return vm.fail(.err, if (i == 0) "First number is out of int64_t range." else "Second number is out of int64_t range.");
                result +%= @bitCast(@as(i64, @intFromFloat(x)));
            } else {
                if (!(x >= 0 and x < 0x1p64)) return vm.fail(.err, if (i == 0) "First number is out of uint64_t range." else "Second number is out of uint64_t range.");
                result +%= @intFromFloat(x);
            }
        }
    }
    if (big) return buffers.decode(vm, if (signed) .bigint64 else .biguint64, result);
    return if (signed) V.int(@as(i64, @bitCast(result))) else V.int(result);
}

fn sequence(vm: *VM, op: Method, args: []const V, fast: bool) Error!V {
    if (args.len == 0) return vm.fail(.err, "This method expects at least 1 arguments.");
    const src = args[0];
    var sum: f64 = 0;
    if (typed.isTyped(src)) {
        const view = Object.from(src).data.view.*;
        switch (view.kind) {
            .int32, .uint32, .uint8, .bigint64, .biguint64, .float32, .float64 => {},
            else => return vm.fail(.err, "TypedArray type is not supported."),
        }
        for (0..view.length()) |i| {
            const value = try typed.get(vm, view, i);
            if (view.kind.big()) {
                const bits = try buffers.encode(vm, view.kind, value);
                sum += if (view.kind == .bigint64) @floatFromInt(@as(i64, @bitCast(bits))) else @floatFromInt(bits);
            } else sum += value.asNum();
        }
    } else {
        if (op.element() != null) return vm.fail(.err, "This method expects a TypedArray as a second argument.");
        if (src.is(V.undef)) return V.zero;
        if (src.isNumber()) return V.nan;
        if (!src.isObject() or Object.from(src).data != .array) return vm.fail(.err, "This method expects an array as a first argument.");
        const array = Object.from(src);
        if (array.indexedLength() > 1024) return vm.fail(.err, "Invalid length of array, must be between 0 and 1024.");
        for (0..array.indexedLength()) |i| {
            const value = if (fast) array.itemSlice()[i] else try vm.getIndex(src, i);
            if (value.is(V.undef)) {
                sum = text.nan;
            } else if (value.isNumber()) {
                sum += value.asNum();
            } else return vm.fail(.err, "unexpected element type in JSArray");
        }
    }
    return V.num(sum);
}

fn dispatch(vm: *VM, op: Method, args: []const V, comptime fast: bool) Error!V {
    const a = arg(args, 0);
    const b_arg = arg(args, 1);
    const x = numeric(a);
    const y = numeric(b_arg);
    switch (op) {
        .throw_no_fallback => return vm.fail(.err, if (fast) "Exception from fast callback" else "Exception from slow callback"),
        .fast_attribute => return V.int(vm.fast_api.attribute),
        .set_attribute => {
            if (!a.isNumber()) return vm.fail(.err, "The attribute requires a number as a new value");
            vm.fast_api.attribute = text.toInt32(x);
            return V.undef;
        },
        .copy_string => {
            if (fast) {
                const view = Object.from(b_arg).data.view.*;
                var i: usize = 0;
                var cursor: usize = 0;
                while (cursor < a.bytes().len and i < view.length()) : (i += 1)
                    try typed.set(vm, view, i, V.int(text.codePoint(a.bytes(), &cursor)));
            }
            return V.undef;
        },
        .add_32bit_int => {
            if (fast) return V.int(text.toInt32(x) +% text.toInt32(y));
            return V.int(@as(i64, text.toInt32(x)) + text.toUint32(y));
        },
        .add_all, .add_all_no_options => {
            if (!arg(args, 4).isNumber() or !arg(args, 5).isNumber()) return V.nan;
            const start: f64 = @floatFromInt(@as(i64, text.toInt32(x)) + text.toUint32(y));
            const c = clamp(numeric(arg(args, 2)), -0x1p63, 0x1p63);
            const d = clamp(numeric(arg(args, 3)), -0x1p63, 0x1p63);
            const e: f32 = @floatCast(args[4].asNum());
            return V.num(start + c + d + e + args[5].asNum());
        },
        .overloaded_add_all_32bit_int, .overloaded_add_all_32bit_int_no_sig, .overloaded_add_all_8args => {
            var sum: i64 = 0;
            for (args[0..if (args.len >= 8) 8 else @min(args.len, 6)]) |v| sum += text.toInt32(numeric(v));
            return V.int(sum);
        },
        .clamp_compare_i32 => return V.num(clamp(y, -0x1p31, 0x1p31 - 1)),
        .clamp_compare_u32 => return V.num(clamp(y, 0, 0x1p32 - 1)),
        .clamp_compare_i64 => return V.num(clamp(y, -9007199254740991, 9007199254740991)),
        .clamp_compare_u64 => return V.num(clamp(y, 0, 9007199254740991)),
        .sum_int64_as_bigint, .sum_uint64_as_bigint, .sum_int64_as_number, .sum_uint64_as_number => return sumWide(vm, op, args),
        .is_fast_c_api_object, .call_to_number => {
            if (args.len == 0) return vm.fail(.err, "is_valid_api_object should be called with an argument");
            if (op == .is_fast_c_api_object) return V.boolean(branded(a, .fast));
            _ = try vm.number(a);
            return V.undef;
        },
        .test_wasm_memory => return vm.fail(.err, "should be unreachable from wasm"),
        .get_pointer => return vm.heap.object(V.nil, .{ .api_object = .external }),
        .get_null_pointer => return V.nil,
        .assert_is_external, .pass_pointer => {
            if (args.len != 1) return vm.fail(.err, "Invalid number of arguments, expected one.");
            if (!pointer(a)) return vm.fail(.err, "Did not get an external.");
            return if (op == .pass_pointer) a else V.undef;
        },
        .compare_pointers => {
            if (args.len != 2) return vm.fail(.err, "Invalid number of arguments, expected two.");
            if (!pointer(a)) return vm.fail(.err, "Did not get an external as first parameter.");
            if (!pointer(b_arg)) return vm.fail(.err, "Did not get an external as second parameter.");
            return V.boolean(a.is(V.nil) == b_arg.is(V.nil));
        },
        .add_all_sequence, .add_all_overload, .add_all_uint8_typed_array, .add_all_int32_typed_array, .add_all_uint32_typed_array, .add_all_int64_typed_array, .add_all_uint64_typed_array, .add_all_float32_typed_array, .add_all_float64_typed_array => return sequence(vm, op, args, fast),
        else => unreachable,
    }
}

pub fn invoke(vm: *VM, n: mem.Native, this: V, args: []const V, target: V) Error!V {
    const op = Method.of(&n);
    if (op == .factory or op == .leaf) {
        if (target.is(V.undef)) return vm.fail(.err, if (op == .factory) "FastCAPI helper must be constructed with new." else "LeafInterfaceType helper must be constructed with new.");
        const obj = try vm.heap.object(try vm.prototypeFrom(target, .object), .{ .api_object = if (op == .leaf) .leaf else .fast });
        if (op == .factory) try Object.from(obj).put(vm.a, "supports_fp_params", .{
            .accessor = true,
            .writable = false,
            .get = try callback(vm, .supports_fp_params, "", 0),
        });
        return obj;
    }
    if (!branded(this, .fast)) {
        if (op == .overloaded_add_all_32bit_int_no_sig or op == .supports_fp_params)
            return vm.fail(.err, "This method is not defined on objects inheriting from FastCAPI.");
        return vm.typeError("Illegal invocation");
    }
    switch (op) {
        .supports_fp_params => return V.yes,
        .fast_call_count => return V.int(vm.fast_api.fast),
        .slow_call_count => return V.int(vm.fast_api.slow),
        .reset_counts => {
            vm.fast_api.fast = 0;
            vm.fast_api.slow = 0;
            return V.undef;
        },
        else => {
            vm.fast_api.slow +%= 1;
            return dispatch(vm, op, args, false);
        },
    }
}

pub fn classify(f: *rt.Frame, site: *const bc.Inst, n: *const mem.Native) bc.Intrinsic {
    if (!f.vm.options.turbo_fast_api_calls or !branded(f.registers[site.c], .fast)) return .unsupported;
    const op = Method.of(n);
    const argc = site.e;
    const compatible = switch (op) {
        .get_pointer, .get_null_pointer, .throw_no_fallback => argc == 0,
        .pass_pointer, .is_fast_c_api_object, .call_to_number, .assert_is_external, .add_all_sequence, .add_all_overload => argc == 1,
        .sum_int64_as_number, .sum_uint64_as_number, .sum_int64_as_bigint, .sum_uint64_as_bigint, .compare_pointers, .copy_string, .add_32bit_int => argc == 2,
        .add_all => argc == 6,
        .overloaded_add_all_32bit_int, .overloaded_add_all_32bit_int_no_sig => argc == 5 or argc == 6,
        .overloaded_add_all_8args => argc == 8,
        else => op.element() != null and argc == 1,
    };
    if (!compatible) return .unsupported;
    if (op == .add_32bit_int and f.registers[site.d + 1].is(V.undef)) return .fast_api_undefined;
    return .fast_api;
}

// No conversion which can call user code may happen until all guards pass.
// The call instruction also checks function identity and the current realm.
fn matches(op: Method, args: []const V, allow_undefined: bool) bool {
    if (op.element()) |kind|
        return typed.isTyped(args[0]) and Object.from(args[0]).data.view.kind == kind;
    switch (op) {
        .add_32bit_int => return args[0].isNumber() and (args[1].isNumber() or (allow_undefined and args[1].is(V.undef))),
        .add_all, .add_all_no_options, .overloaded_add_all_32bit_int, .overloaded_add_all_32bit_int_no_sig, .overloaded_add_all_8args => {
            for (args) |v| if (!v.isNumber()) return false;
            if (op == .add_all or op == .add_all_no_options) {
                const s = args[2].asNum();
                const u = args[3].asNum();
                if (!(@trunc(s) == s and s >= -0x1p63 and s < 0x1p63 and @trunc(u) == u and u >= 0 and u < 0x1p64)) return false;
            }
        },
        .sum_int64_as_number, .sum_uint64_as_number => {
            for (args) |v| {
                if (!v.isNumber()) return false;
                const x = v.asNum();
                if (@trunc(x) != x) return false;
                if (op == .sum_int64_as_number) {
                    if (!(x >= -0x1p63 and x < 0x1p63)) return false;
                } else if (!(x >= 0 and x < 0x1p64)) return false;
            }
        },
        .sum_int64_as_bigint, .sum_uint64_as_bigint => return args[0].tag() == .bigint and args[1].tag() == .bigint,
        .compare_pointers => return pointer(args[0]) and pointer(args[1]),
        .assert_is_external, .pass_pointer => return pointer(args[0]),
        .copy_string => {
            if (!args[0].isString() or !typed.isTyped(args[1])) return false;
            const view = Object.from(args[1]).data.view.*;
            if (view.kind != .uint8 or view.backing().immutable or view.length() < args[0].ptr(@import("value.zig").String).length) return false;
            const bytes = args[0].bytes();
            var cursor: usize = 0;
            while (cursor < bytes.len) if (text.codePoint(bytes, &cursor) > 255) return false;
        },
        .add_all_sequence, .add_all_overload => {
            const src = args[0];
            if (op == .add_all_overload and typed.isTyped(src)) return Object.from(src).data.view.kind == .uint32;
            if (!src.isObject() or Object.from(src).data != .array) return false;
            const array = Object.from(src);
            if (array.indexedLength() > 1024 or array.itemSlice().len < array.indexedLength()) return false;
            for (array.itemSlice()[0..array.indexedLength()]) |v| if (!v.isNumber()) return false;
        },
        else => {},
    }
    return true;
}

pub fn direct(f: *rt.Frame, n: *const mem.Native, recv: V, args: []const V, allow_undefined: bool) Error!?V {
    if (!f.optimized or !branded(recv, .fast) or f.vm.callLimitReached()) return null;
    const op = Method.of(n);
    if (!matches(op, args, allow_undefined)) return null;
    try f.vm.tick();
    f.vm.fast_api.fast +%= 1;
    return try dispatch(f.vm, op, args, true);
}

// Check the actual accessor before bypassing a call. Own shadowing, prototype
// replacement and descriptor changes must stay observable.
pub fn attribute(f: *rt.Frame, obj: *Object, key: V, input: ?V) Error!?V {
    if (!f.optimized or !f.vm.options.turbo_fast_api_calls or !key.isString() or !text.eq(key.bytes(), "fast_attribute") or
        obj.data.api_object != .fast or obj.realm != f.vm.realm or obj.props.contains("fast_attribute") or !obj.proto.isObject()) return null;
    const proto = Object.from(obj.proto);
    if (proto.data != .ordinary or proto.realm != f.vm.realm or @import("objects.zig").restricted(f.vm, obj.proto)) return null;
    const d = proto.props.get("fast_attribute") orelse return null;
    if (!d.accessor) return null;
    const func = if (input != null) d.set else d.get;
    if (!func.isObject() or Object.from(func).data != .native or Object.from(func).realm != f.vm.realm) return null;
    const n = Object.from(func).data.native;
    if (n.family != .fast_api or Method.of(n) != (if (input != null) Method.set_attribute else Method.fast_attribute)) return null;
    if (input) |v| {
        if (!v.isNumber()) return null;
        return direct(f, n, obj.valueOf(), &.{v}, false);
    }
    return direct(f, n, obj.valueOf(), &.{}, false);
}
