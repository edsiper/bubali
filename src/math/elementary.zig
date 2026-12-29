//! Elementary Number functions shared by bytecode and compiled call sites.
//! Range reduction and reconstruction keep an extra component through the
//! last operation. Tables are generated from convergent series at build time.
const std = @import("std");
const math = std.math;
const P = @import("extended.zig");
const inf = math.inf(f64);
const nan = math.nan(f64);
const bins = 64;

const log_table = blk: {
    @setEvalBranchQuota(80000);
    var table: [bins + 1]P = undefined;
    for (&table, 0..) |*slot, i| {
        var m = 1 + @as(f128, @floatFromInt(i)) / bins;
        if (i > bins / 2) m *= 0.5;
        const z = (m - 1) / (m + 1);
        var power = z;
        var total: f128 = 0;
        for (0..32) |j| {
            total += power / @as(f128, @floatFromInt(j * 2 + 1));
            power *= z * z;
        }
        slot.* = P.constant(2 * total);
    }
    break :blk table;
};

const exp_table = blk: {
    @setEvalBranchQuota(80000);
    var table: [bins]P = undefined;
    for (&table, 0..) |*slot, i| {
        const r = math.ln2 * @as(f128, @floatFromInt(i)) / bins;
        var term: f128 = 1;
        var total: f128 = 1;
        for (1..36) |j| {
            term *= r / @as(f128, @floatFromInt(j));
            total += term;
        }
        slot.* = P.constant(total);
    }
    break :blk table;
};

fn logSeries(z: P) P {
    const terms = comptime blk: {
        var a: [7]P = undefined;
        for (&a, 0..) |*el, i| el.* = P.constant(1 / @as(f128, @floatFromInt(i * 2 + 1)));
        break :blk a;
    };
    return z.scale(2).mul(z.mul(z).polynomial(&terms, 3));
}

// x is positive and finite. Choose the nearest bin in [1, 2], then
// re-center the upper half around 1 to avoid cancellation at powers of 2.
fn logarithm(x: f64) P {
    const parts = math.frexp(x);
    const m = parts.significand * 2;
    const idx: usize = @intFromFloat(@round((m - 1) * bins));
    const center = 1 + @as(f64, @floatFromInt(idx)) / bins;
    const k: f64 = @floatFromInt(if (idx > bins / 2) parts.exponent else parts.exponent - 1);
    const base = P.ln2.scale(k).add(log_table[idx]);
    if (center == m) return base;
    const z = P.of(m - center).div(P.sum(m, center));
    return base.add(logSeries(z));
}

pub fn log(x: f64) f64 {
    if (x == 0) return -inf;
    if (!(x > 0)) return nan;
    if (x == inf) return x;
    return logarithm(x).hi;
}
pub fn log2(x: f64) f64 {
    if (!(x > 0) or x == inf) return log(x);
    return logarithm(x).mul(P.log2e).hi;
}
pub fn log10(x: f64) f64 {
    if (!(x > 0) or x == inf) return log(x);
    return logarithm(x).mul(P.constant(1.0 / math.ln10)).hi;
}
pub fn log1p(x: f64) f64 {
    if (x == -1) return -inf;
    if (!(x > -1)) return nan;
    if (@abs(x) < 0x1p-54 or x == inf) return x;
    if (@abs(x) < 0x1p-6) return logSeries(P.of(x).div(P.sum(2, x))).hi;
    const t = P.sum(x, 1);
    return logarithm(t.hi).plus(t.lo / t.hi).hi;
}

fn expSeries(x: P) P {
    const terms = comptime blk: {
        var a: [13]P = undefined;
        var c: f128 = 1;
        for (&a, 1..) |*el, i| {
            c /= @as(f128, @floatFromInt(i));
            el.* = P.constant(c);
        }
        break :blk a;
    };
    return x.mul(x.polynomial(&terms, 4));
}

const Scaled = struct {
    m: P,
    k: i32,

    fn round(s: Scaled) f64 {
        if (s.k >= -1022 and (s.k != -1022 or s.m.hi >= 1)) return math.ldexp(s.m.hi, s.k);
        if (s.k < -1076) return 0;
        // Round once in units of the smallest subnormal. An exactly
        // halfway high component requires the sign of the residual.
        const units = s.m.scale(math.ldexp(@as(f64, 1), s.k + 1074));
        const floor = @floor(units.hi);
        const fract = units.hi - floor;
        const n: u64 = @intFromFloat(floor);
        const up = fract > 0.5 or (fract == 0.5 and (units.lo > 0 or (units.lo == 0 and n & 1 != 0)));
        return @bitCast(n + @as(u64, @intFromBool(up)));
    }
};
fn exponential(x: P) Scaled {
    const kf = @round(x.hi * (bins * math.log2e));
    const k: i32 = @intFromFloat(kf);
    const r = x.sub(P.ln2.scale(kf / bins));
    const unit = exp_table[@intCast(@mod(k, bins))];
    return .{ .m = unit.mul(expSeries(r).plus(1)), .k = @divFloor(k, bins) };
}
pub fn exp(x: f64) f64 {
    if (math.isNan(x)) return nan;
    if (x > 710) return inf;
    if (x < -746) return 0;
    return exponential(P.of(x)).round();
}

fn expMinusOne(x: f64) P {
    if (@abs(x) < 0x1p-5) return expSeries(P.of(x));
    const s = exponential(P.of(x));
    // Callers restrict x to the range in which the scale is finite.
    return s.m.scale(math.ldexp(@as(f64, 1), s.k)).plus(-1);
}

pub fn expm1(x: f64) f64 {
    if (math.isNan(x) or @abs(x) < 0x1p-54) return x;
    if (x > 40) return exp(x);
    if (x < -40) return -1;
    return expMinusOne(x).hi;
}

pub fn cbrt(x: f64) f64 {
    if (x == 0 or !math.isFinite(x)) return x;
    const f = math.frexp(@abs(x));
    const a = math.ldexp(f.significand, @mod(f.exponent, 3));
    const y = math.cbrt(a);
    const error_term = P.of(a).sub(P.product(y, y).scale(y));
    const root = y + error_term.hi / (3 * y * y);
    return math.copysign(math.ldexp(root, @divFloor(f.exponent, 3)), x);
}

fn halfExp(x: f64) f64 {
    if (x > 711) return inf;
    var s = exponential(P.of(x));
    s.k -= 1;
    return s.round();
}

pub fn sinh(x: f64) f64 {
    const a = @abs(x);
    if (math.isNan(x) or a < 0x1p-27) return x;
    if (a > 40) return math.copysign(halfExp(a), x);
    const d = expMinusOne(a);
    return math.copysign(0.5 * d.add(d.div(d.plus(1))).hi, x);
}
pub fn cosh(x: f64) f64 {
    const a = @abs(x);
    if (math.isNan(x)) return x;
    if (a < 0x1p-27) return 1;
    if (a > 40) return halfExp(a);
    const d = expMinusOne(a);
    return d.mul(d).div(d.plus(1)).scale(0.5).plus(1).hi;
}
pub fn tanh(x: f64) f64 {
    const a = @abs(x);
    if (math.isNan(x) or a < 0x1p-27) return x;
    if (a > 20) return math.copysign(@as(f64, 1), x);
    const d = expMinusOne(2 * a);
    return math.copysign(d.div(d.plus(2)).hi, x);
}

// Keep the evaluation order used by d8 for inverse hyperbolic functions.
// Rearranging the expressions near 1 can change the final rounded result.
pub fn acosh(x: f64) f64 {
    if (!(x >= 1)) return nan;
    if (x > 0x1p28) return log(x) + math.ln2;
    if (x > 2) return log(2 * x - 1 / (x + @sqrt(x * x - 1)));
    const t = x - 1;
    return log1p(t + @sqrt(t * t + 2 * t));
}
pub fn asinh(x: f64) f64 {
    const a = @abs(x);
    if (a < 0x1p-28 or !math.isFinite(a)) return x;
    const y = if (a > 0x1p28) log(a) + math.ln2 else if (a > 2) log(2 * a + 1 / (a + @sqrt(a * a + 1))) else log1p(a + a * a / (1 + @sqrt(1 + a * a)));
    return math.copysign(y, x);
}
pub fn atanh(x: f64) f64 {
    const a = @abs(x);
    if (!(a <= 1)) return nan;
    if (a == 1) return math.copysign(inf, x);
    if (a < 0x1p-28) return x;
    const u = if (a < 0.5) 2 * a + (2 * a * a) / (1 - a) else 2 * a / (1 - a);
    return math.copysign(0.5 * log1p(u), x);
}

// Keep this comparison separate. Zig 0.17.1's x86-64 backend can
// miscompile a reused float equality followed by a short-circuit
// condition in stripped debug builds, losing the sign of odd powers.
fn isIntegralExponent(y: f64) bool {
    return @trunc(y) == y;
}

// Preserve the integer sign rules for -0 and -Infinity. For the general
// case keep the low part of log(x) through multiplication by y. Rounding
// it prematurely amplifies a one-ulp error by the size of the exponent.
pub fn pow(x: f64, y: f64) f64 {
    if (y == 0) return 1;
    if (math.isNan(x) or math.isNan(y)) return nan;
    if (y == 1) return x;
    if (y == 2) return x * x;
    if (y == -1) return 1 / x;
    const a = @abs(x);
    if (math.isInf(y)) {
        if (a == 1) return nan;
        return if ((a > 1) == (y > 0)) inf else 0;
    }
    const integral = isIntegralExponent(y);
    const odd = integral and @abs(y) < 0x1p53 and @as(u64, @intFromFloat(@abs(y))) & 1 != 0;
    const negative = math.signbit(x) and odd;
    if (a == 0 or a == inf) {
        const magnitude: f64 = if ((a == 0) == (y > 0)) 0 else inf;
        return if (negative) -magnitude else magnitude;
    }
    if (x < 0 and !integral) return nan;
    if (y == 0.5) return @sqrt(x);
    if (a == 1) return if (negative) -1 else 1;
    // Bound every intermediate in [2^-960, 2^960] so the product
    // residuals stay representable. For a >= 1/2, |log2(a)| <= 2|a-1|.
    // This also covers large integer powers of values close to one.
    if (integral and y > 0 and
        ((y <= 32 and a >= 0x1p-30 and a <= 0x1p30) or
            (y <= 4096 and a >= 0.5 and @abs(a - 1) * y <= 480)))
    {
        var count: u32 = @intFromFloat(y);
        var factor = P.of(x);
        var result = P.one;
        while (count > 0) : (count >>= 1) {
            if (count & 1 != 0) result = result.mul(factor);
            if (count != 1) factor = factor.mul(factor);
        }
        return result.hi;
    }
    // The nearest input to 1 differs by at least 2^-53.
    if (@abs(y) >= 0x1p64) return if ((a > 1) == (y > 0)) inf else 0;
    const z = logarithm(a).scale(y);
    const magnitude: f64 = if (z.hi > 710) inf else if (z.hi < -746) 0 else exponential(z).round();
    return if (negative) -magnitude else magnitude;
}

test "integer powers near one and at the product range boundaries" {
    const equal = std.testing.expectEqual;
    try equal(@as(f64, 0x1p-960), pow(0.5, 960));
    try equal(@as(f64, 0x1.fee7413dac341p-153), pow(0.9, 1000));
    try equal(@as(f64, -0x1.11692a765358ap170), pow(-1.125, 1001));
    try equal(@as(f64, 0x1.17c059c3bfd17p-797), pow(0.75, 1920));
    try equal(@as(f64, 0x1.a3a086a59fba3p-798), pow(0.75, 1921));
    try equal(@as(f64, 0x1.bd7fdfdfd9e62p58), pow(1.01, 4096));
    try equal(@as(f64, -0x1.2f082e9fcd571p-623), pow(-0.9, 4097));
    try equal(@as(f64, -inf), pow(-2, 1025));
    try equal(math.floatTrueMin(f64), pow(0.5, 1074));
    try equal(@as(f64, 0), pow(-0.5, 1077));
    try std.testing.expect(math.signbit(pow(-0.5, 1077)));
    try std.testing.expect(math.signbit(pow(-0.0, 1001)));
}

test "finite domains, overflow boundaries and residuals" {
    const expect = std.testing.expect;
    const equal = std.testing.expectEqual;
    const eta = math.floatTrueMin(f64);
    try expect(math.isNan(acosh(-58027.305046025096)));
    try expect(math.isNan(acosh(0.999)));
    try equal(@as(f64, 0), acosh(1));
    try expect(math.signbit(atanh(-0.0)));
    try expect(math.signbit(expm1(-0.0)));
    try expect(math.signbit(cbrt(-0.0)));
    try equal(@as(f64, -1074), log2(eta));
    try equal(@as(f64, -inf), log1p(-1));
    try equal(eta, exp(-745));
    try equal(@as(f64, 0), exp(-746));
    try equal(@as(f64, inf), exp(710));
    try expect(math.isFinite(cosh(710)));
    try equal(@as(f64, -inf), sinh(-711));
    try equal(@as(f64, 1), tanh(22));
    try equal(@as(f64, math.e), exp(1));
    try equal(@as(f64, 1.0000000000000002), pow(1.0000000000000002, 1));
    try equal(@as(f64, 7.228532991316537e138), pow(0.5416618511080742, -521.493736950215));
    try equal(@as(f64, -inf), pow(-0.0, -3));
    try expect(math.signbit(pow(-0.0, 3)));
    try expect(math.signbit(pow(-inf, -3)));
    try equal(@as(f64, -inf), pow(-inf, 3));
    try equal(@as(f64, -1), pow(-1, 0x1p53 - 1));
    try equal(@as(f64, 1), pow(-1, 0x1p53));
    try equal(@as(f64, -8), pow(-2, 3));
    try expect(math.isNan(pow(-1.0, inf)));
    try expect(math.isNan(pow(-2, 0.5)));
    try equal(@as(f64, 1), pow(nan, 0));
    try equal(eta, pow(2, -1074));
    try equal(@as(f64, 0), pow(2, -1075));
    try equal(@as(f64, 0x1p-30), pow(0.5, 30));
}
