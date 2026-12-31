const std = @import("std");
const math = std.math;
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const mem = @import("heap.zig");
const Name = mem.Name;
const Object = mem.Object;
const V = @import("value.zig").Value;
const text = @import("text.zig");
const eq = text.eq;
const ops = @import("operations.zig");
const bigint = @import("bigint.zig");
const Operation = @import("math_ops.zig").Operation;
const builtins = @import("builtins.zig");
const arg = builtins.arg;
const max_safe: f64 = 9007199254740991.0;

pub fn install(vm: *VM) Error!void {
    const number = try vm.get(vm.realm.global, "Number");
    const constants = [_]struct { Name, f64 }{
        .{ "MAX_VALUE", math.floatMax(f64) }, .{ "MIN_VALUE", math.floatTrueMin(f64) },
        .{ "NEGATIVE_INFINITY", -text.inf },  .{ "POSITIVE_INFINITY", text.inf },
        .{ "NaN", text.nan },                 .{ "EPSILON", math.floatEps(f64) },
        .{ "MAX_SAFE_INTEGER", max_safe },    .{ "MIN_SAFE_INTEGER", -max_safe },
    };
    for (constants) |entry| try Object.from(number).put(vm.a, entry[0], .constant(V.num(entry[1])));
    try builtins.methods(vm, number, .number_static, &.{
        .{ "isNaN", 1 }, .{ "isFinite", 1 }, .{ "isInteger", 1 }, .{ "isSafeInteger", 1 }, .{ "parseInt", 2 }, .{ "parseFloat", 1 },
    });
    vm.realm.console.parse_int = try vm.get(number, "parseInt");
    vm.realm.console.parse_float = try vm.get(number, "parseFloat");
    try vm.builtin(vm.realm.global, "parseInt", vm.realm.console.parse_int);
    try vm.builtin(vm.realm.global, "parseFloat", vm.realm.console.parse_float);
    try builtins.methods(vm, vm.proto(.number), .number, &.{
        .{ "valueOf", 0 }, .{ "toString", 1 }, .{ "toFixed", 1 }, .{ "toPrecision", 1 }, .{ "toExponential", 1 }, .{ "toLocaleString", 0 },
    });
    try builtins.methods(vm, try vm.get(vm.realm.global, "BigInt"), .bigint_static, &.{ .{ "asIntN", 2 }, .{ "asUintN", 2 } });
    const m = try vm.object(.object, .ordinary);
    try vm.builtin(vm.realm.global, "Math", m);
    const tag = vm.sym(.toStringTag);
    try Object.from(m).put(vm.a, tag.bytes(), .{ .value = try vm.str("Math"), .symbol = tag, .writable = false, .enumerable = false });
    const values = [_]struct { Name, f64 }{
        .{ "PI", math.pi },   .{ "E", math.e },       .{ "SQRT2", math.sqrt2 }, .{ "SQRT1_2", math.sqrt1_2 },
        .{ "LN2", math.ln2 }, .{ "LN10", math.ln10 }, .{ "LOG2E", math.log2e }, .{ "LOG10E", math.log10e },
    };
    for (values) |entry| try Object.from(m).put(vm.a, entry[0], .constant(V.num(entry[1])));
    try builtins.methods(vm, m, .math, &.{
        .{ "abs", 1 },        .{ "acos", 1 },   .{ "acosh", 1 },    .{ "asin", 1 },  .{ "asinh", 1 },  .{ "atan", 1 },  .{ "atanh", 1 }, .{ "atan2", 2 },
        .{ "cbrt", 1 },       .{ "ceil", 1 },   .{ "clz32", 1 },    .{ "cos", 1 },   .{ "cosh", 1 },   .{ "exp", 1 },   .{ "expm1", 1 }, .{ "floor", 1 },
        .{ "sumPrecise", 1 }, .{ "fround", 1 }, .{ "f16round", 1 }, .{ "hypot", 2 }, .{ "imul", 2 },   .{ "log", 1 },   .{ "log1p", 1 }, .{ "log10", 1 },
        .{ "log2", 1 },       .{ "max", 2 },    .{ "min", 2 },      .{ "pow", 2 },   .{ "random", 0 }, .{ "round", 1 }, .{ "sign", 1 },  .{ "sin", 1 },
        .{ "sinh", 1 },       .{ "sqrt", 1 },   .{ "tan", 1 },      .{ "tanh", 1 },  .{ "trunc", 1 },
    });
    seed(vm);
}

fn prefixFloat(s: Name) f64 {
    var i: usize = 0;
    if (s.len > 0 and (s[0] == '-' or s[0] == '+')) i += 1;
    if (std.mem.startsWith(u8, s[i..], "Infinity")) return if (s[0] == '-') -text.inf else text.inf;
    const first = i;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    var count = i - first;
    if (i < s.len and s[i] == '.') {
        i += 1;
        const start = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        count += i - start;
    }
    if (count == 0) return text.nan;
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        const before = i;
        i += 1;
        if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
        const start = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        if (i == start) i = before;
    }
    return text.parseNumber(s[0..i]);
}

fn prefixInt(s: Name, base: i32) f64 {
    if (base != 0 and (base < 2 or base > 36)) return text.nan;
    var i: usize = 0;
    const negative = s.len > 0 and s[0] == '-';
    if (negative or (s.len > 0 and s[0] == '+')) i += 1;
    var base_num: u8 = if (base == 0) 10 else @intCast(base);
    if ((base == 0 or base == 16) and text.radixOf(s[i..]) == 16) {
        base_num = 16;
        i += 2;
    }
    const start = i;
    while (i < s.len and text.digit(s[i]) < base_num) : (i += 1) {}
    if (start == i) return text.nan;
    const x = if (base_num == 10) text.parseNumber(s[start..i]) else text.radixInteger(s[start..i], base_num);
    return if (negative) -x else x;
}

pub fn static(vm: *VM, name: Name, args: []const V) Error!V {
    const v = arg(args, 0);
    if (eq(name, "parseFloat")) return V.num(prefixFloat(text.trim(try vm.string(v), true, false)));
    if (eq(name, "parseInt")) {
        const s = text.trim(try vm.string(v), true, false);
        return V.num(prefixInt(s, text.toInt32(try vm.number(arg(args, 1)))));
    }
    if (!v.isNumber()) return V.no;
    const n = v.asNum();
    if (eq(name, "isNaN")) return V.boolean(math.isNan(n));
    if (eq(name, "isFinite")) return V.boolean(math.isFinite(n));
    const whole = math.isFinite(n) and @trunc(n) == n;
    return V.boolean(whole and (eq(name, "isInteger") or @abs(n) <= max_safe));
}

pub fn narrow(vm: *VM, name: Name, args: []const V) Error!V {
    const bits = ops.integer(try vm.number(arg(args, 0)));
    if (bits < 0 or bits > max_safe) return vm.rangeError("Invalid bit width");
    const v = try ops.primitive(vm, arg(args, 1), .number);
    if (v.isNumber()) return if (vm.options.dialect.d8) @import("diagnostics.zig").bigint(vm, v) else vm.typeError("Expected BigInt");
    const value = try bigint.convert(vm, v);
    const n = bigint.get(value);
    const sign: std.builtin.Signedness = if (eq(name, "asIntN")) .signed else .unsigned;
    // ToIndex permits widths up to 2^53-1. An already representable
    // integer needs no allocation, even when the width is enormous.
    const width: usize = @intCast(@min(@as(u64, @intFromFloat(bits)), math.maxInt(usize)));
    if (n.fitsInTwosComp(sign, width)) return value;
    if (width == 0) return bigint.fromInt(vm, 0);
    if (width > 16 * 1024 * 1024) return vm.rangeError("BigInt too large");
    try vm.work(2 * width / @bitSizeOf(math.big.Limb) + 2 * n.len());
    var result = try math.big.int.Managed.init(vm.a);
    errdefer result.deinit();
    try result.truncate(n, sign, width);
    if (result.eqlZero()) result.setSign(true);
    return vm.heap.bigint(result);
}

/// Start the Math.random sequence chosen by the host's entropy setting.
pub fn seed(vm: *VM) void {
    switch (vm.options.permissions.entropy) {
        .denied => {},
        .system => if (vm.options.io) |io| {
            vm.random_state ^= @truncate(@as(u96, @bitCast(std.Io.Clock.real.now(io).nanoseconds)));
        },
        .seed => |n| {
            // Nearby seeds give unrelated sequences. Zero is a fixed point.
            var mix = std.Random.SplitMix64.init(n);
            vm.random_state = @max(1, mix.next());
        },
    }
}

fn random(vm: *VM) Error!f64 {
    if (vm.options.permissions.entropy == .denied) return vm.typeError("Random numbers denied by the host");
    var x = vm.random_state;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    vm.random_state = x;
    return @as(f64, @floatFromInt(x >> 11)) * 0x1.0p-53;
}

pub fn mathMethod(vm: *VM, name: Name, args: []const V) Error!V {
    if (eq(name, "sumPrecise")) return @import("sum.zig").precise(vm, arg(args, 0));
    if (eq(name, "random")) return V.num(try random(vm));
    if (args.len != 2 and (eq(name, "max") or eq(name, "min"))) {
        const max = eq(name, "max");
        var n = if (max) -text.inf else text.inf;
        for (args) |v| {
            const x = try vm.number(v);
            if (math.isNan(x) or (if (max) x > n else x < n) or (x == n and x == 0 and math.signbit(x) != max)) n = x;
        }
        return V.num(n);
    }
    if (args.len != 2 and eq(name, "hypot")) {
        // Scale once before compensated summation. Pairwise hypot rounds
        // intermediate roots and can lose many small contributions.
        var buf: [8]f64 = undefined;
        const values = if (args.len <= buf.len) buf[0..args.len] else try vm.temp().alloc(f64, args.len);
        var scale: f64 = 0;
        var nan = false;
        for (args, values) |v, *item| {
            item.* = @abs(try vm.number(v));
            if (math.isNan(item.*)) nan = true else scale = @max(scale, item.*);
        }
        if (math.isInf(scale)) return V.num(text.inf);
        if (nan) return V.nan;
        if (scale == 0) return V.zero;
        var sum: f64 = 0;
        var correction: f64 = 0;
        for (values) |item| {
            const ratio = item / scale;
            const add = ratio * ratio - correction;
            const next = sum + add;
            correction = (next - sum) - add;
            sum = next;
        }
        return V.num(@sqrt(sum) * scale);
    }
    const x = try vm.number(arg(args, 0));
    const op = Operation.lookup(name) orelse return vm.typeError("Unknown Math function");
    const y = if (op.arity() == 2) try vm.number(arg(args, 1)) else 0;
    return V.num(if (op == .pow) vm.power_cache.get(x, y) else op.compute(x, y));
}

pub fn radix(vm: *VM, v: V) Error!u8 {
    if (v.is(V.undef)) return 10;
    const r = ops.integer(try vm.number(v));
    if (r < 2 or r > 36) return vm.rangeError(if (vm.options.dialect.d8) "toString() radix argument must be between 2 and 36" else "Radix must be between 2 and 36");
    return @intFromFloat(r);
}

fn baseString(vm: *VM, x: f64, base: u8) Error!Name {
    if (!math.isFinite(x) or x == 0 or base == 10) return vm.string(V.num(x));
    // Generate digits on either side of the radix point. At most 1074
    // places are needed after it, even for the least positive subnormal.
    var buffer: [2104]u8 = undefined;
    const point = 1026;
    var end: usize = point;
    const magnitude = @abs(x);
    var integer = @trunc(magnitude);
    var fraction = magnitude - integer;
    const scale: f64 = @floatFromInt(base);
    if (fraction != 0) {
        const step = math.nextAfter(f64, magnitude, text.inf) - magnitude;
        var radius = @max(math.floatTrueMin(f64), step * 0.5);
        buffer[end] = '.';
        end += 1;
        while (fraction >= radius and end < buffer.len) {
            fraction *= scale;
            radius *= scale;
            const part = @floor(fraction);
            const digit: u8 = @intFromFloat(part);
            buffer[end] = std.fmt.digitToChar(digit, .lower);
            end += 1;
            fraction -= part;
            if (fraction > 0.5 or (fraction == 0.5 and digit & 1 != 0)) {
                // The next representable digit is inside the rounding
                // interval. Carry through trailing maximal digits.
                if (fraction + radius > 1) {
                    while (end > point + 1 and text.digit(buffer[end - 1]) + 1 == base) end -= 1;
                    if (end == point + 1) {
                        end = point;
                        integer += 1;
                    } else buffer[end - 1] = std.fmt.digitToChar(text.digit(buffer[end - 1]) + 1, .lower);
                    break;
                }
            }
        }
    }
    // Lower positions below the precision of the significand are zeros.
    var start: usize = point;
    while (integer / scale >= 0x1p53) {
        integer /= scale;
        start -= 1;
        buffer[start] = '0';
    }
    while (true) {
        const remainder = @rem(integer, scale);
        start -= 1;
        buffer[start] = std.fmt.digitToChar(@intFromFloat(remainder), .lower);
        integer = (integer - remainder) / scale;
        if (integer < 1) break;
    }
    if (x < 0) {
        start -= 1;
        buffer[start] = '-';
    }
    return vm.temp().dupe(u8, buffer[start..end]);
}

/// Obtain the exact decimal digits of a finite binary64. Rounding these
/// digits (instead of the shortest representation) matters for 1.005 etc.
fn decimal(vm: *VM, x: f64) Error!struct { digits: []u8, exponent: i32 } {
    const a = vm.temp();
    if (x == 0) return .{ .digits = try a.dupe(u8, "0"), .exponent = 0 };
    const bits: u64 = @bitCast(@abs(x));
    const field: i32 = @intCast(bits >> 52);
    const exp: i32 = @as(i32, @max(field, 1)) - 1023 - 52;
    const mantissa = (bits & ((1 << 52) - 1)) | (if (field == 0) @as(u64, 0) else @as(u64, 1 << 52));
    var m = try math.big.int.Managed.initSet(a, mantissa);
    if (exp < 0) {
        const five = try math.big.int.Managed.initSet(a, 5);
        var scale = try math.big.int.Managed.init(a);
        try scale.pow(&five, @intCast(-exp));
        try m.mul(&m, &scale);
    } else try m.shiftLeft(&m, @intCast(exp));
    const digits = try m.toConst().toStringAlloc(a, 10, .lower);
    return .{ .digits = digits, .exponent = @as(i32, @intCast(digits.len)) - 1 + @min(exp, 0) };
}

fn rounded(vm: *VM, x: f64, name: Name, digits: i32) Error!Name {
    const a = vm.temp();
    const fixed = eq(name, "toFixed");
    const precision = eq(name, "toPrecision");
    const exact = try decimal(vm, x);
    var exponent = exact.exponent;
    const keep = if (fixed) exponent + 1 + digits else if (precision) digits else digits + 1;
    const count: usize = @intCast(@max(keep, 1));
    var significand = try a.alloc(u8, count + 1);
    @memset(significand, '0');
    if (keep > 0) {
        const n = @min(exact.digits.len, count);
        @memcpy(significand[0..n], exact.digits[0..n]);
    }
    if (keep <= 0) {
        exponent = -digits;
        if (keep == 0 and exact.digits[0] >= '5') significand[0] = '1';
    } else if (exact.digits.len > count and exact.digits[count] >= '5') {
        var i = count;
        while (i > 0 and significand[i - 1] == '9') {
            i -= 1;
            significand[i] = '0';
        }
        if (i == 0) {
            exponent += 1;
            significand[0] = '1';
        } else significand[i - 1] += 1;
    }
    const sci = !fixed and (!precision or exponent < -6 or exponent >= digits);
    var result: text.Bytes = .empty;
    if (x < 0) try result.append(a, '-');
    if (sci) {
        try result.append(a, significand[0]);
        if (count > 1) {
            try result.append(a, '.');
            try result.appendSlice(a, significand[1..count]);
        }
        try result.append(a, 'e');
        if (exponent >= 0) try result.append(a, '+');
        try result.appendSlice(a, try std.fmt.allocPrint(a, "{d}", .{exponent}));
    } else {
        const places: i32 = if (fixed) digits else @max(0, digits - exponent - 1);
        var pos: i32 = @max(0, exponent);
        while (pos >= -places) : (pos -= 1) {
            if (pos == -1) try result.append(a, '.');
            const index = exponent - pos;
            try result.append(a, if (index < 0 or index >= count) '0' else significand[@intCast(index)]);
        }
    }
    return result.items;
}

pub fn method(vm: *VM, name: Name, this: V, args: []const V) Error!V {
    const v = if (this.isObject() and Object.from(this).data == .boxed) Object.from(this).data.boxed else this;
    if (!v.isNumber()) return if (vm.options.dialect.d8) @import("diagnostics.zig").primitive(vm, "Number", name) else vm.typeError("Expected a Number receiver");
    const x = v.asNum();
    const first = arg(args, 0);
    if (eq(name, "valueOf")) return v;
    if (eq(name, "toString")) return vm.str(try baseString(vm, x, try radix(vm, first)));
    if (eq(name, "toLocaleString")) return @import("intl_number.zig").toLocale(vm, v, args);
    if (eq(name, "toPrecision") and first.is(V.undef)) return vm.str(try vm.string(v));
    const n = ops.integer(try vm.number(first));
    if (!eq(name, "toFixed") and !math.isFinite(x)) return vm.str(try vm.string(v));
    if (n < 0 or n > 100 or (eq(name, "toPrecision") and n == 0)) {
        if (!vm.options.dialect.d8) return vm.rangeError("Invalid number of digits");
        return vm.rangeError(if (eq(name, "toFixed")) "toFixed() digits argument must be between 0 and 100" else if (eq(name, "toPrecision")) "toPrecision() argument must be between 1 and 100" else "toExponential() argument must be between 0 and 100");
    }
    if (eq(name, "toFixed") and (!math.isFinite(x) or @abs(x) >= 1e21)) return vm.str(try vm.string(v));
    if (eq(name, "toExponential") and first.is(V.undef)) {
        var buf: [64]u8 = undefined;
        const str = std.fmt.float.render(&buf, if (x == 0) @as(f64, 0) else x, .{ .mode = .scientific }) catch unreachable;
        const e = std.mem.findScalar(u8, str, 'e').? + 1;
        return vm.str(if (str[e] == '-') str else try std.mem.concat(vm.temp(), u8, &.{ str[0..e], "+", str[e..] }));
    }
    return vm.str(try rounded(vm, x, name, @intFromFloat(n)));
}
