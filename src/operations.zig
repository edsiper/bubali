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
const String = @import("value.zig").String;
const text = @import("text.zig");
const bigint = @import("bigint.zig");
const objects = @import("objects.zig");
const arithmetic = @import("arithmetic.zig");

pub fn isHTMLDDA(v: V) bool {
    return v.isObject() and Object.from(v).flags.html_dda;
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
                const string = String{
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
    return primitiveFrom(.native, vm, v, hint);
}

fn primitiveFrom(access: objects.Access, vm: *VM, v: V, hint: Hint) Error!V {
    if (!v.isObject()) return v;
    if (hint != .string and vm.protectors.string_wrapper) {
        const obj = Object.from(v);
        if (obj.data == .boxed and obj.data.boxed.isString() and obj.realm == vm.realm and
            obj.proto.is(vm.proto(.string)) and vm.canSkipBuiltin()) return obj.data.boxed;
    }
    const custom = objects.getFrom(access, vm, v, vm.sym(.toPrimitive).bytes(), v) catch |err| return vm.allocationError(err);
    if (!custom.nullish()) {
        const result = try access.invoke(vm, v, custom, v, &.{try vm.str(@tagName(hint))});
        if (result.isObject()) return vm.typeError("Cannot convert object to primitive value");
        return result;
    }
    return ordinaryFrom(access, vm, v, hint);
}

pub fn ordinaryPrimitive(vm: *VM, v: V, hint: Hint) Error!V {
    return ordinaryFrom(.native, vm, v, hint);
}

fn ordinaryFrom(access: objects.Access, vm: *VM, v: V, hint: Hint) Error!V {
    const prefer_string = hint == .string;
    const methods = if (prefer_string) [_]Name{ "toString", "valueOf" } else [_]Name{ "valueOf", "toString" };
    for (methods) |name| {
        const f = objects.getFrom(access, vm, v, name, v) catch |err| return vm.allocationError(err);
        if (!callable(f)) continue;
        const result = try access.invoke(vm, v, f, v, &.{});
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

// Read-only literals have no owning program, heap or cached hash.
// Their bytes remain valid across calls and collections.
const decimal_strings = table: {
    @setEvalBranchQuota(400000);
    var entries: [512]String = undefined;
    for (&entries, 0..) |*entry, i| {
        const digits = comptime_digits: {
            var buf: [11]u8 = undefined;
            const bytes = text.shortInteger(&buf, @intCast(i));
            break :comptime_digits bytes[0..bytes.len].*;
        };
        entry.* = .{ .header = .{ .kind = .literal }, .data = &digits, .length = digits.len };
    }
    break :table entries;
};

pub inline fn integerString(i: i32) ?V {
    return indexLiteral(@as(u32, @bitCast(i)));
}

pub inline fn indexLiteral(index: usize) ?V {
    return if (index < decimal_strings.len) V.ref(.string, &decimal_strings[index]) else null;
}

pub inline fn numberLiteral(n: f64) ?V {
    if (n >= 0 and n < decimal_strings.len and n == @trunc(n)) return V.ref(.string, &decimal_strings[@as(usize, @intFromFloat(n))]);
    return null;
}

test "small decimal strings survive collection and preserve the conversion boundaries" {
    var vm = try VM.init(std.testing.allocator, .{});
    defer vm.deinit();
    for (0..decimal_strings.len) |i| {
        const expected = V.int(i);
        const value = try stringValue(&vm, expected);
        var buf: [64]u8 = undefined;
        try std.testing.expectEqualStrings(text.number(&buf, expected.asNum()), value.bytes());
        try std.testing.expectEqual(value.bytes().len, value.ptr(String).length);
        try std.testing.expect(value.is(integerString(@intCast(i)).?));
        try std.testing.expect(value.is(try toKey(&vm, expected)));
    }
    const last = try stringValue(&vm, V.int(decimal_strings.len - 1));
    try vm.collect();
    try std.testing.expect(last.is(try stringValue(&vm, V.int(decimal_strings.len - 1))));
    try std.testing.expect(numberLiteral(-0.0).?.is(integerString(0).?));
    try std.testing.expect((try toKey(&vm, V.num(-0.0))).is(integerString(0).?));
    try std.testing.expect(integerString(-1) == null);
    try std.testing.expect(integerString(decimal_strings.len) == null);
    for ([_]f64{ -1, 0.1, @floatFromInt(decimal_strings.len), text.nan, text.inf, -text.inf }) |n|
        try std.testing.expect(numberLiteral(n) == null);
}

/// When the result is a JS string, an existing immutable value can be
/// returned directly. A formatted number only needs storage until str
/// copies it, so it need not live in the VM's temporary arena.
pub fn stringValue(vm: *VM, v: V) Error!V {
    if (v.isString()) return v;
    if (v.isNumber()) {
        var buf: [64]u8 = undefined;
        if (numberLiteral(v.asNum())) |hit| return hit;
        return vm.str(text.number(&buf, v.asNum()));
    }
    return vm.str(try vm.string(v));
}

pub fn toString(vm: *VM, v: V) Error!Name {
    return switch (v.tag()) {
        .string => v.bytes(),
        .symbol => vm.typeError("Cannot convert a Symbol to a string"),
        .number => blk: {
            var buf: [64]u8 = undefined;
            if (numberLiteral(v.asNum())) |hit| break :blk hit.bytes();
            break :blk vm.temp().dupe(u8, text.number(&buf, v.asNum()));
        },
        .bigint => bigint.format(vm, v, 10),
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

pub inline fn toKey(vm: *VM, value: V) Error!V {
    const key = try primitive(vm, value, .string);
    if (key.tag() == .symbol or key.isString()) return key;
    // Numeric keys can reuse a decimal literal. Other numbers go straight
    // from the formatting buffer to a heap string.
    return stringValue(vm, key);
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
    const left = a.ptr(String);
    const right = b.ptr(String);
    if (left.data.len + right.data.len > max_string_bytes) return null;
    if (left.data.len == 0) return b;
    return try vm.heap.joinStrings(a, left.data, right.data, left.length + right.length);
}

pub fn addStrings(vm: *VM, a: V, b: V) Error!V {
    return try tryAddStrings(vm, a, b) orelse vm.rangeError("Invalid string length");
}

// The original operands occupy traced registers. A call to the right
// operand's conversion hook can collect a freshly converted left string
// or BigInt, so keep that intermediate alive until both are primitive.
pub fn frameBinary(vm: *VM, op: bc.Op, left: V, right: V) Error!V {
    if (!left.isObject() and !right.isObject()) return binary(vm, op, left, right);
    const hint: Hint = switch (op) {
        .strict_eq, .strict_ne, .instance, .has => return binary(vm, op, left, right),
        .eq, .ne => if (left.nullish() or right.nullish() or left.isObject() == right.isObject())
            return binary(vm, op, left, right)
        else
            .default,
        .add => .default,
        else => .number,
    };
    var a = try primitiveFrom(.frame, vm, left, hint);
    if (!right.isObject()) return binary(vm, op, a, right);
    // Arithmetic completes ToNumeric on the left before touching the
    // right. A relational comparison first converts both to primitives.
    switch (op) {
        .eq, .ne, .add, .lt, .le, .gt, .ge => {},
        else => a = try numeric(vm, a),
    }
    var roots = runtime.NativeRoots{ .values = &.{a} };
    roots.link(vm);
    defer roots.unlink(vm);
    return binary(vm, op, a, try primitiveFrom(.frame, vm, right, hint));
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

pub fn frameUnary(vm: *VM, op: bc.Op, value: V) Error!V {
    if (!value.isObject() or op == .typeof or op == .not) return unary(vm, op, value);
    const hint: Hint = if (op == .to_key or op == .to_string) .string else .number;
    return unary(vm, op, try primitiveFrom(.frame, vm, value, hint));
}

pub fn unary(vm: *VM, op: bc.Op, value: V) Error!V {
    switch (op) {
        .not => return V.boolean(!truthy(value)),
        .typeof => return typeValue(value),
        .to_string => return stringValue(vm, value),
        .to_numeric => return numeric(vm, value),
        .to_key => return toKey(vm, value),
        .pos => return V.num(try toNumber(vm, value)),
        else => {},
    }
    const n = try numeric(vm, value);
    if (n.tag() == .bigint) return bigint.unary(vm, op, n);
    return numberUnary(op, n.asNum());
}

/// The operand has already passed ToNumeric and is a Number.
pub inline fn numberUnary(op: bc.Op, x: f64) V {
    return switch (op) {
        .neg => V.num(-x),
        .bnot => V.int(~text.toInt32(x)),
        .inc => V.num(x + 1),
        .dec => V.num(x - 1),
        else => unreachable,
    };
}
