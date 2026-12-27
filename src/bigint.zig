const std = @import("std");
const VM = @import("vm.zig").Engine;
const Error = @import("vm.zig").Error;
const text = @import("text.zig");
const bc = @import("bytecode.zig");
const V = bc.Value;
const BigInt = @import("heap.zig").BigInt;
const Int = std.math.big.int.Managed;
const max_bits = 16 * 1024 * 1024;

pub fn get(value: V) *const Int {
    std.debug.assert(value.tag() == .bigint);
    return &value.ptr(BigInt).value;
}

/// Octal and base 32 digits can cross limb boundaries. Keep a bit
/// position over the entire magnitude rather than restarting each limb.
pub fn formatRadix(vm: *VM, value: V, radix: u8) Error!V {
    const n = get(value).toConst();
    if (radix != 8 and radix != 32) return vm.str(try n.toStringAlloc(vm.temp(), radix, .lower));
    if (n.eqlZero()) return vm.str("0");
    const bits: usize = if (radix == 8) 3 else 5;
    const width = @bitSizeOf(std.math.big.Limb);
    const digits = (n.bitCountAbs() + bits - 1) / bits;
    const out = try vm.temp().alloc(u8, digits + @intFromBool(!n.positive));
    if (!n.positive) out[0] = '-';
    for (0..digits) |i| {
        const bit = i * bits;
        const slot = bit / width;
        const offset = bit % width;
        var digit = n.limbs[slot] >> @intCast(offset);
        if (offset + bits > width and slot + 1 < n.limbs.len)
            digit |= n.limbs[slot + 1] << @intCast(width - offset);
        out[out.len - 1 - i] = std.fmt.digitToChar(@intCast(digit & (radix - 1)), .lower);
    }
    return vm.str(out);
}

fn finish(vm: *VM, n: *Int) Error!V {
    if (n.eqlZero()) n.setSign(true);
    return vm.heap.bigint(n.*);
}

pub fn fromInt(vm: *VM, n: anytype) Error!V {
    if (comptime @TypeOf(n) == comptime_int or @bitSizeOf(@TypeOf(n)) <= 256) {
        var limbs: [5]usize = undefined;
        const local = std.math.big.int.Mutable.init(&limbs, n);
        return vm.heap.smallBigint(local.toConst());
    }
    var result = try Int.initSet(vm.a, n);
    errdefer result.deinit();
    return finish(vm, &result);
}

pub fn parse(vm: *VM, raw: []const u8) Error!?V {
    const s = text.trim(raw, true, true);
    if (s.len == 0) return try fromInt(vm, 0);
    const radix = text.radixOf(s);
    const signed = s[0] == '+' or s[0] == '-';
    const digits = if (radix != 10) s[2..] else if (signed) s[1..] else s;
    if (digits.len == 0) return null;
    for (digits) |c| if (text.digit(c) >= radix) return null;
    if (digits.len <= 20) {
        if (std.fmt.parseInt(u64, digits, radix)) |magnitude| {
            const signed_value: i128 = magnitude;
            return try fromInt(vm, if (s[0] == '-') -signed_value else signed_value);
        } else |_| {}
    }
    var n = try Int.init(vm.a);
    errdefer n.deinit();
    n.setString(radix, digits) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return vm.fail(.syntax_error, "Invalid BigInt literal"),
    };
    if (s[0] == '-') n.negate();
    return try finish(vm, &n);
}

pub fn fromNumber(vm: *VM, value: f64) Error!V {
    if (!std.math.isFinite(value) or @trunc(value) != value) {
        if (!vm.options.dialect.d8) return vm.rangeError("BigInt requires an integer");
        return vm.rangeError(try std.mem.concat(vm.temp(), u8, &.{ "The number ", try vm.string(V.num(value)), " cannot be converted to a BigInt because it is not an integer" }));
    }
    if (@abs(value) < 0x1p63) return fromInt(vm, @as(i64, @intFromFloat(value)));
    var n = try Int.initCapacity(vm.a, 1 + 1024 / @bitSizeOf(usize));
    errdefer n.deinit();
    var m = n.toMutable();
    _ = m.setFloat(value, .trunc);
    n.setMetadata(m.positive, m.len);
    return finish(vm, &n);
}

pub fn convert(vm: *VM, v: V) Error!V {
    return switch (v.tag()) {
        .bigint => v,
        .number => fromNumber(vm, v.asNum()),
        .primitive => if (v.isBool()) fromInt(vm, @as(u8, @intFromBool(v.is(V.yes)))) else if (vm.options.dialect.d8) @import("diagnostics.zig").bigint(vm, v) else vm.typeError("Cannot convert to BigInt"),
        .string => (try parse(vm, v.bytes())) orelse if (vm.options.dialect.d8) @import("diagnostics.zig").bigint(vm, v) else vm.fail(.syntax_error, "Invalid BigInt string"),
        .object => convert(vm, try @import("operations.zig").primitive(vm, v, .number)),
        else => if (vm.options.dialect.d8) @import("diagnostics.zig").bigint(vm, v) else vm.typeError("Cannot convert to BigInt"),
    };
}

pub fn compareNumber(a: V, n: f64) ?std.math.Order {
    if (std.math.isNan(n)) return null;
    if (std.math.isInf(n)) return if (n > 0) .lt else .gt;
    var limbs: [1 + 1024 / @bitSizeOf(usize)]usize = undefined;
    var b = std.math.big.int.Mutable.init(&limbs, 0);
    const exactness = b.setFloat(n, .trunc);
    const order = get(a).toConst().order(b.toConst());
    if (order != .eq or exactness == .exact) return order;
    return if (n > 0) .lt else .gt;
}

pub fn unary(vm: *VM, op: bc.Op, value: V) Error!V {
    const x = get(value);
    var result = try Int.init(vm.a);
    errdefer result.deinit();
    switch (op) {
        .neg => {
            try result.copy(x.toConst());
            result.negate();
        },
        .bnot => {
            try result.addScalar(x, 1);
            result.negate();
        },
        .inc => try result.addScalar(x, 1),
        .dec => try result.addScalar(x, -1),
        else => return vm.typeError("Cannot convert a BigInt to a number"),
    }
    return finish(vm, &result);
}

pub fn binary(vm: *VM, op: bc.Op, left: V, right: V) Error!V {
    const x = get(left);
    const y = get(right);
    if ((op == .add or op == .sub) and @max(x.len(), y.len()) <= 4) {
        var limbs: [5]usize = undefined;
        var out = std.math.big.int.Mutable.init(&limbs, 0);
        if (op == .add) out.add(x.toConst(), y.toConst()) else out.sub(x.toConst(), y.toConst());
        return vm.heap.smallBigint(out.toConst());
    }
    var result = try Int.init(vm.a);
    errdefer result.deinit();
    switch (op) {
        .add => try result.add(x, y),
        .sub => try result.sub(x, y),
        .mul => try result.mul(x, y),
        .div, .mod => {
            if (y.eqlZero()) return vm.rangeError("Division by zero");
            var other = try Int.init(vm.a);
            defer other.deinit();
            if (op == .div) try result.divTrunc(&other, x, y) else try other.divTrunc(&result, x, y);
        },
        .pow => {
            if (!y.isPositive()) return vm.rangeError("Negative BigInt exponent");
            if (y.eqlZero() or x.eqlZero() or (x.len() == 1 and x.limbs[0] == 1)) {
                const v: i8 = if (y.eqlZero()) 1 else if (x.eqlZero()) 0 else if (!x.isPositive() and y.limbs[0] & 1 == 1) -1 else 1;
                try result.set(v);
                return finish(vm, &result);
            }
            const exp = y.toInt(u32) catch return vm.rangeError("BigInt exponent too large");
            if (x.bitCountAbs() > max_bits / exp) return vm.rangeError("BigInt too large") else try result.pow(x, exp);
        },
        .band => try result.bitAnd(x, y),
        .bor => try result.bitOr(x, y),
        .bxor => try result.bitXor(x, y),
        .shl, .shr => {
            const count = @abs(y.toInt(i64) catch std.math.maxInt(i64));
            if ((op == .shl) == y.isPositive()) {
                if (count > max_bits) return vm.rangeError("BigInt too large");
                try result.shiftLeft(x, @intCast(count));
            } else try result.shiftRight(x, @intCast(@min(count, max_bits)));
        },
        else => return vm.typeError("BigInt has no unsigned right shift"),
    }
    return finish(vm, &result);
}
