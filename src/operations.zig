//! ECMAScript abstract operations and operator semantics.
const std = @import("std");
const runtime = @import("vm.zig");
const VM = runtime.Engine;
const Error = runtime.Error;
const memory = @import("heap.zig");
const Object = memory.Object;
const Name = memory.Name;
const bc = @import("bytecode.zig");
const V = bc.Value;
const text = @import("text.zig");
const bigint = @import("bigint.zig");
const objects = @import("objects.zig");
const arithmetic = @import("arithmetic.zig");

pub fn isHTMLDDA(v: V) bool {
    return v.isObject() and Object.from(v).html_dda;
}

pub fn truthy(v: V) bool {
    return switch (v.tag()) {
        .number => v.asNum() != 0 and !std.math.isNan(v.asNum()),
        .object => !isHTMLDDA(v),
        .symbol => true,
        .bigint => !bigint.get(v).eqlZero(),
        .string => v.bytes().len != 0,
        .primitive => v.is(V.yes),
        .cell => unreachable,
    };
}

pub fn callable(v: V) bool {
    if (!v.isObject()) return false;
    return switch (Object.from(v).data) {
        .function, .native, .bound => true,
        .proxy => |p| callable(p.target),
        else => false,
    };
}

pub fn constructor(v: V) bool {
    if (!v.isObject()) return false;
    return switch (Object.from(v).data) {
        .function => |f| !f.code.generator and !f.code.async_fn and switch (f.code.kind) {
            .function, .constructor, .derived => true,
            else => false,
        },
        .native => |n| n.constructible,
        .bound => |b| constructor(b.target),
        .proxy => |p| constructor(p.target),
        else => false,
    };
}

pub fn runtimeType(v: V) bc.RuntimeType {
    return switch (v.tag()) {
        .number => .number,
        .bigint => .bigint,
        .string => .string,
        .symbol => .symbol,
        .object => if (isHTMLDDA(v)) .undefined else if (callable(v)) .function else .object,
        .primitive => if (v.is(V.undef)) .undefined else if (v.is(V.nil)) .object else .boolean,
        .cell => unreachable,
    };
}

/// Type names are immutable ASCII literals. They have no program or heap
/// owner and may be returned by allocation-free native code in any realm.
pub fn typeValue(v: V) V {
    switch (runtimeType(v)) {
        .never => unreachable,
        inline else => |kind| {
            const data = @tagName(kind);
            const fixed = struct {
                const string = @import("value.zig").String{
                    .header = .{ .kind = .literal },
                    .data = data,
                    .length = data.len,
                };
            };
            return V.ref(.string, &fixed.string);
        },
    }
}

pub fn strictEqual(a: V, b: V) bool {
    if (a.isNumber() and b.isNumber()) return a.asNum() == b.asNum();
    if (a.is(b)) return true;
    if (a.tag() != b.tag()) return false;
    return switch (a.tag()) {
        .string => text.eq(a.bytes(), b.bytes()),
        .bigint => bigint.get(a).eql(bigint.get(b).*),
        else => false,
    };
}

pub fn sameValue(a: V, b: V) bool {
    if (a.isNumber() and b.isNumber()) {
        return a.is(b) or (std.math.isNan(a.asNum()) and std.math.isNan(b.asNum()));
    }
    return strictEqual(a, b);
}

pub fn sameValueZero(a: V, b: V) bool {
    return strictEqual(a, b) or (a.isNumber() and b.isNumber() and std.math.isNan(a.asNum()) and std.math.isNan(b.asNum()));
}

pub const Hint = enum { default, number, string };
pub fn primitive(vm: *VM, v: V, hint: Hint) Error!V {
    if (!v.isObject()) return v;
    if (hint != .string and vm.protectors.string_wrapper) {
        const obj = Object.from(v);
        if (obj.data == .boxed and obj.data.boxed.isString() and obj.realm == vm.realm and
            obj.proto.is(vm.proto(.string)) and vm.canSkipBuiltin()) return obj.data.boxed;
    }
    const custom = try vm.get(v, vm.sym(.toPrimitive).bytes());
    if (!custom.nullish()) {
        const result = try vm.call(custom, v, &.{try vm.str(@tagName(hint))});
        if (result.isObject()) return vm.typeError("Cannot convert object to primitive value");
        return result;
    }
    return ordinaryPrimitive(vm, v, hint);
}

pub fn ordinaryPrimitive(vm: *VM, v: V, hint: Hint) Error!V {
    const prefer_string = hint == .string;
    const methods = if (prefer_string) [_]Name{ "toString", "valueOf" } else [_]Name{ "valueOf", "toString" };
    for (methods) |name| {
        const f = try vm.get(v, name);
        if (!callable(f)) continue;
        const result = try vm.call(f, v, &.{});
        if (!result.isObject()) return result;
    }
    return vm.typeError("Cannot convert object to primitive value");
}

pub fn symbolDescription(v: V) ?Name {
    const key = v.bytes();
    const i = std.mem.indexOfScalar(u8, key, ':') orelse return null;
    return key[i + 1 ..];
}

pub fn symbolString(vm: *VM, v: V) Error!Name {
    return std.mem.concat(vm.temp(), u8, &.{ "Symbol(", symbolDescription(v) orelse "", ")" });
}

pub fn toString(vm: *VM, v: V) Error!Name {
    return switch (v.tag()) {
        .string => v.bytes(),
        .symbol => vm.typeError("Cannot convert a Symbol to a string"),
        .number => blk: {
            var buf: [64]u8 = undefined;
            break :blk vm.temp().dupe(u8, text.number(&buf, v.asNum()));
        },
        .bigint => bigint.get(v).toConst().toStringAlloc(vm.temp(), 10, .lower),
        .primitive => if (v.is(V.undef)) "undefined" else if (v.is(V.nil)) "null" else if (v.is(V.yes)) "true" else "false",
        .object => toString(vm, try primitive(vm, v, .string)),
        .cell => unreachable,
    };
}

pub fn toNumber(vm: *VM, v: V) Error!f64 {
    return switch (v.tag()) {
        .number => v.asNum(),
        .primitive => if (v.is(V.undef)) text.nan else if (v.is(V.yes)) 1 else 0,
        .string => text.parseNumber(v.bytes()),
        .object => toNumber(vm, try primitive(vm, v, .number)),
        .symbol => vm.typeError("Cannot convert a Symbol value to a number"),
        .bigint => vm.typeError("Cannot convert a BigInt value to a number"),
        .cell => unreachable,
    };
}

pub fn integer(n: f64) f64 {
    return if (std.math.isNan(n) or n == 0) 0 else @trunc(n);
}

pub fn length(vm: *VM, v: V) Error!usize {
    const n = integer(try vm.number(v));
    if (n <= 0) return 0;
    return @intFromFloat(@min(n, 9007199254740991.0, @as(f64, @floatFromInt(std.math.maxInt(usize)))));
}

pub fn relative(n: f64, len: usize) usize {
    const i = integer(n);
    const size: f64 = @floatFromInt(len);
    return @intFromFloat(if (i < 0) @max(0, size + i) else @min(size, i));
}

pub fn toKey(vm: *VM, value: V) Error!V {
    const key = try primitive(vm, value, .string);
    if (key.tag() == .symbol or key.isString()) return key;
    return vm.str(try toString(vm, key));
}

pub fn numeric(vm: *VM, v: V) Error!V {
    const p = try primitive(vm, v, .number);
    return if (p.tag() == .bigint) p else V.num(try toNumber(vm, p));
}

pub fn looseEqual(vm: *VM, a: V, b: V) Error!bool {
    if (a.nullish()) return b.nullish() or isHTMLDDA(b);
    if (b.nullish()) return isHTMLDDA(a);
    if (a.tag() == b.tag()) return strictEqual(a, b);
    if (a.isBool()) return looseEqual(vm, V.num(try toNumber(vm, a)), b);
    if (b.isBool()) return looseEqual(vm, a, V.num(try toNumber(vm, b)));
    if (a.isObject()) return looseEqual(vm, try primitive(vm, a, .default), b);
    if (b.isObject()) return looseEqual(vm, a, try primitive(vm, b, .default));
    if (a.tag() == .symbol or b.tag() == .symbol) return false;
    if (b.tag() == .bigint) return looseEqual(vm, b, a);
    if (a.tag() == .bigint) {
        if (b.isString()) return strictEqual(a, (try bigint.parse(vm, b.bytes())) orelse return false);
        return bigint.compareNumber(a, b.asNum()) == .eq;
    }
    return try toNumber(vm, a) == try toNumber(vm, b);
}

fn compare(vm: *VM, left: V, right: V) Error!?std.math.Order {
    const a = try primitive(vm, left, .number);
    const b = try primitive(vm, right, .number);
    if (a.isString() and b.isString()) return std.mem.order(u8, a.bytes(), b.bytes());
    if (a.tag() == .bigint) {
        if (b.tag() == .bigint) return bigint.get(a).order(bigint.get(b).*);
        if (b.isString()) return bigint.get(a).order(bigint.get((try bigint.parse(vm, b.bytes())) orelse return null).*);
        return bigint.compareNumber(a, try toNumber(vm, b));
    }
    if (b.tag() == .bigint) {
        if (a.isString()) return bigint.get((try bigint.parse(vm, a.bytes())) orelse return null).order(bigint.get(b).*);
        return (bigint.compareNumber(b, try toNumber(vm, a)) orelse return null).invert();
    }
    const x = try toNumber(vm, a);
    const y = try toNumber(vm, b);
    if (std.math.isNan(x) or std.math.isNan(y)) return null;
    return std.math.order(x, y);
}

pub fn instanceOf(vm: *VM, value: V, target: V) Error!bool {
    if (!target.isObject()) return vm.typeError(if (vm.options.dialect.d8) "Right-hand side of 'instanceof' is not an object" else "Right-hand side of instanceof must be an object");
    const custom = try vm.get(target, vm.sym(.hasInstance).bytes());
    if (!custom.nullish()) return truthy(try vm.call(custom, target, &.{value}));
    return ordinaryInstanceOf(vm, value, target);
}

pub fn ordinaryInstanceOf(vm: *VM, value: V, target: V) Error!bool {
    if (!callable(target)) return vm.typeError("Right-hand side of instanceof is not callable");
    if (Object.from(target).data == .bound) return instanceOf(vm, value, Object.from(target).data.bound.target);
    if (!value.isObject()) return false;
    const proto = try vm.get(target, "prototype");
    if (!proto.isObject()) return vm.typeError("Invalid constructor prototype");
    var walk: objects.PrototypeWalk = .{};
    var p = try walk.next(vm, value);
    while (p.isObject()) : (p = try walk.next(vm, p)) if (p.is(proto)) return true;
    return false;
}

pub const max_string_bytes = 128 * 1024 * 1024;

/// Inlined callers must first reconstruct the JS frame to raise RangeError.
pub fn tryAddStrings(vm: *VM, a: V, b: V) error{OutOfMemory}!?V {
    const s = a.bytes();
    const t = b.bytes();
    if (s.len + t.len > max_string_bytes) return null;
    if (s.len == 0) return b;
    return try vm.heap.concatenate(a, s, t);
}

pub fn addStrings(vm: *VM, a: V, b: V) Error!V {
    return try tryAddStrings(vm, a, b) orelse vm.rangeError("Invalid string length");
}

pub fn binary(vm: *VM, op: bc.Op, left: V, right: V) Error!V {
    if (left.isNumber() and right.isNumber() and op != .has and op != .instance)
        return arithmetic.binary(op, left.asNum(), right.asNum());
    switch (op) {
        .strict_eq, .strict_ne => return V.boolean(strictEqual(left, right) == (op == .strict_eq)),
        .eq, .ne => return V.boolean(try looseEqual(vm, left, right) == (op == .eq)),
        .lt, .le, .gt, .ge => {
            const order = (try compare(vm, left, right)) orelse return V.no;
            return V.boolean(switch (op) {
                .lt => order == .lt,
                .le => order != .gt,
                .gt => order == .gt,
                .ge => order != .lt,
                else => unreachable,
            });
        },
        .instance => return V.boolean(try instanceOf(vm, left, right)),
        .has => {
            if (!right.isObject()) {
                if (!vm.options.dialect.d8) return vm.typeError("Right-hand side of in must be an object");
                const diag = @import("diagnostics.zig");
                return diag.typeError(vm, &.{ "Cannot use 'in' operator to search for '", try diag.valueText(vm, left), "' in ", try diag.valueText(vm, right) });
            }
            return V.boolean(try objects.has(vm, right, (try toKey(vm, left)).bytes()));
        },
        else => {},
    }
    var a = left;
    var b = right;
    if (op == .add) {
        if (a.isString() and b.isString()) return addStrings(vm, a, b);
        a = try primitive(vm, a, .default);
        b = try primitive(vm, b, .default);
        if (a.isString() or b.isString()) {
            // At most one operand is numeric here. Its text only has to
            // survive the copy into the immutable concatenated string.
            var buf: [64]u8 = undefined;
            const s = if (a.isNumber()) text.number(&buf, a.asNum()) else try toString(vm, a);
            const t = if (b.isNumber()) text.number(&buf, b.asNum()) else try toString(vm, b);
            if (s.len + t.len > max_string_bytes) return vm.rangeError("Invalid string length");
            if (s.len == 0 and b.isString()) return b;
            return vm.heap.concatenate(a, s, t);
        }
    }
    a = try numeric(vm, a);
    b = try numeric(vm, b);
    if (a.tag() == .bigint and b.tag() == .bigint) return bigint.binary(vm, op, a, b);
    if (a.tag() != b.tag()) return vm.typeError("Cannot mix BigInt and other types");
    return arithmetic.binary(op, a.asNum(), b.asNum());
}

pub fn unary(vm: *VM, op: bc.Op, value: V) Error!V {
    switch (op) {
        .not => return V.boolean(!truthy(value)),
        .typeof => return typeValue(value),
        .to_string => return vm.str(try toString(vm, value)),
        .to_numeric => return numeric(vm, value),
        .to_key => return toKey(vm, value),
        .pos => return V.num(try toNumber(vm, value)),
        else => {},
    }
    const n = try numeric(vm, value);
    if (n.tag() == .bigint) return bigint.unary(vm, op, n);
    const x = n.asNum();
    return switch (op) {
        .neg => V.num(-x),
        .bnot => V.int(~text.toInt32(x)),
        .inc => V.num(x + 1),
        .dec => V.num(x - 1),
        else => unreachable,
    };
}
