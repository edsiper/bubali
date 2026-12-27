//! Inverse and circular functions. The inverse functions share a small
//! arctangent kernel. The circular functions share argument reduction.
const std = @import("std");
const math = std.math;
const P = @import("extended.zig");
const inf = math.inf(f64);
const nan = math.nan(f64);

const bins = 32;
const atan_table = blk: {
    @setEvalBranchQuota(80000);
    var table: [bins + 1]P = undefined;
    for (&table, 0..) |*slot, i| {
        const x = @as(f128, @floatFromInt(i)) / bins;
        const rotate = x > 0.5;
        const z = if (rotate) (x - 1) / (x + 1) else x;
        var term = z;
        var total: f128 = if (rotate) math.pi / 4.0 else 0;
        for (0..64) |j| {
            total += term / @as(f128, @floatFromInt(j * 2 + 1));
            term *= -z * z;
        }
        slot.* = P.constant(total);
    }
    break :blk table;
};

fn atanUnit(x: P) P {
    // 0 <= x <= 1. Subtract the nearest reference angle using the
    // tangent subtraction identity, leaving an argument no larger than 1/64.
    const idx: usize = @intFromFloat(@round(x.hi * bins));
    const t = @as(f64, @floatFromInt(idx)) / bins;
    const z = x.plus(-t).div(x.scale(t).plus(1));
    const terms = comptime blk: {
        var a: [9]P = undefined;
        for (&a, 0..) |*c, i| c.* = P.constant(1 / @as(f128, @floatFromInt(i * 2 + 1)));
        break :blk a;
    };
    return atan_table[idx].add(z.mul(z.mul(z).neg().polynomial(&terms, 4)));
}

// Inputs are nonnegative. Divide the smaller coordinate by the larger
// one, so the argument stays in the unit interval even near a vertical.
fn acute(y: P, x: P) P {
    if (y.hi > x.hi) return P.half_pi.sub(acute(x, y));
    if (y.hi == 0) return P.zero;
    if (y.hi / x.hi < 0x1p-53) return P.of(y.hi / x.hi);
    if (x.hi < 0x1p-900) return atanUnit(y.scale(0x1p256).div(x.scale(0x1p256)));
    return atanUnit(y.div(x));
}
pub fn atan(x: f64) f64 {
    if (math.isNan(x) or @abs(x) < 0x1p-28) return x;
    return math.copysign(acute(P.of(@abs(x)), P.one).hi, x);
}
pub fn atan2(y: f64, x: f64) f64 {
    if (math.isNan(x) or math.isNan(y)) return nan;
    const neg = math.signbit(x);
    if (y == 0) return if (neg) math.copysign(@as(f64, math.pi), y) else y;
    if (x == 0 or math.isInf(y)) {
        if (math.isInf(x)) return math.copysign(@as(f64, math.pi / 4.0) * (if (neg) @as(f64, 3) else 1), y);
        return math.copysign(@as(f64, math.pi / 2.0), y);
    }
    if (math.isInf(x)) return math.copysign(if (neg) @as(f64, math.pi) else 0, y);
    const a = acute(P.of(@abs(y)), P.of(@abs(x)));
    const angle = if (neg) P.pi.sub(a) else a;
    // d8 distinguishes an exact signed zero (above) from a finite,
    // nonzero ratio that rounded all the way down to zero.
    return if (angle.hi == 0) 0 else math.copysign(angle.hi, y);
}
fn otherLeg(a: f64) P {
    return P.product(a, -a).plus(1).sqrt();
}
pub fn asin(x: f64) f64 {
    const a = @abs(x);
    if (!(a <= 1)) return nan;
    if (a == 1) return math.copysign(P.half_pi.hi, x);
    if (a < 0x1p-28) return x;
    return math.copysign(acute(P.of(a), otherLeg(a)).hi, x);
}
pub fn acos(x: f64) f64 {
    const a = @abs(x);
    if (!(a <= 1)) return nan;
    if (a == 1) return if (x < 0) math.pi else 0;
    const angle = acute(otherLeg(a), P.of(a));
    return if (x < 0) P.pi.sub(angle).hi else angle.hi;
}

// Generate 1280 bits of 2/pi from Machin's identity at compile time.
// A table of machine words lets even the largest finite input select
// its quadrant with a small window of fixed-point arithmetic.
const precision = 1280;
fn atanReciprocal(comptime d: comptime_int, comptime unit: comptime_int) comptime_int {
    var power = @divTrunc(unit, d);
    var denominator = 1;
    var total = 0;
    while (power != 0) {
        total += @divTrunc(power, denominator);
        denominator += 2;
        power = @divTrunc(-power, d * d);
    }
    return total;
}
const inv_half_pi = blk: {
    @setEvalBranchQuota(20000);
    const unit = 1 << (precision + 40);
    const scaled_pi = 16 * atanReciprocal(5, unit) - 4 * atanReciprocal(239, unit);
    const bits = @divTrunc(unit << (precision + 1), scaled_pi);
    var digits: [precision / 64 + 4]u64 = @splat(0);
    for (&digits, 0..) |*digit, i| digit.* = (bits >> (64 * i)) & 0xffffffffffffffff;
    break :blk digits;
};
const Reduced = struct {
    quadrant: u2,
    angle: P,
};

fn reduceWide(x: f64) Reduced {
    const bits: u64 = @bitCast(x);
    const exponent: usize = (bits >> 52) - 1023;
    const significand = (bits & 0x000fffffffffffff) | 0x0010000000000000;
    // Retain two integer bits and 192 fractional bits after the product.
    // Lower discarded bits contribute at most 2^-139 to the fraction.
    const offset = precision + 52 - exponent - 192;
    const start = offset / 64;
    const shift: u6 = @truncate(offset);
    var window: u320 = 0;
    inline for (0..5) |i| window |= @as(u320, inv_half_pi[start + i]) << (64 * i);
    const section: u194 = @truncate(window >> shift);
    const product = section *% significand;
    const nearest: u2 = @truncate((product >> 192) + ((product >> 191) & 1));
    const frac: i192 = @bitCast(@as(u192, @truncate(product)));
    const magnitude = @abs(frac);
    var remainder = P.zero;
    inline for (0..6) |i| {
        const chunk: u32 = @truncate(magnitude >> (32 * (5 - i)));
        const power = math.ldexp(@as(f64, 1), -32 * @as(i32, i + 1));
        remainder = remainder.plus(@as(f64, @floatFromInt(chunk)) * power);
    }
    return .{ .quadrant = nearest, .angle = P.half_pi.mul(if (frac < 0) remainder.neg() else remainder) };
}

fn reduce(x: f64) Reduced {
    if (x <= math.pi / 4.0) return .{ .quadrant = 0, .angle = P.of(x) };
    if (x >= 0x1p18) return reduceWide(x);
    const n = @round(x * (2.0 / math.pi));
    // Subtract the leading product exactly before its rounded low part.
    // This also handles inputs a few ulps from an integral multiple of pi/2.
    const high = P.product(n, P.half_pi.hi);
    const angle = P.of(x).sub(high).sub(P.product(n, P.half_pi.lo));
    // Cancellation close to a multiple of pi/2 can leave too little
    // precision for the final rounding. Use fixed-point reduction there.
    if (@abs(angle.hi) < n * 0x1p-23) return reduceWide(x);
    return .{ .quadrant = @truncate(@as(u32, @intFromFloat(n))), .angle = angle };
}

fn kernel(angle: P, comptime cosine: bool) P {
    // Taylor on [-pi/4,pi/4]. Evaluate only one series unless both
    // components are needed to form the tangent.
    const terms = comptime blk: {
        var a: [14]P = undefined;
        var factorial: f128 = 1;
        const odd = @intFromBool(!cosine);
        for (&a, 0..) |*el, i| {
            if (i != 0) factorial *= @as(f128, @floatFromInt((2 * i + odd) * (2 * i + odd - 1)));
            el.* = P.constant(1 / factorial);
        }
        break :blk a;
    };
    const p = angle.mul(angle).neg().polynomial(&terms, 5);
    return if (cosine) p else p.mul(angle);
}

pub fn sin(x: f64) f64 {
    if (!math.isFinite(x)) return nan;
    if (@abs(x) < 0x1p-27) return x;
    const r = reduce(@abs(x));
    const v = if (r.quadrant & 1 == 0) kernel(r.angle, false).hi else kernel(r.angle, true).hi;
    return if ((r.quadrant >= 2) != (x < 0)) -v else v;
}
pub fn cos(x: f64) f64 {
    if (!math.isFinite(x)) return nan;
    if (@abs(x) < 0x1p-27) return 1;
    const r = reduce(@abs(x));
    const v = if (r.quadrant & 1 == 0) kernel(r.angle, true).hi else kernel(r.angle, false).hi;
    return if (r.quadrant == 1 or r.quadrant == 2) -v else v;
}
pub fn tan(x: f64) f64 {
    if (!math.isFinite(x)) return nan;
    if (@abs(x) < 0x1p-27) return x;
    const r = reduce(@abs(x));
    const a = kernel(r.angle, false);
    const b = kernel(r.angle, true);
    const v = if (r.quadrant & 1 == 0) a.div(b).hi else -b.div(a).hi;
    return if (x < 0) -v else v;
}

test "large quadrant selection and circular function boundaries" {
    try std.testing.expectEqual(@as(u64, 0xa2f9836e4e441529), inv_half_pi[precision / 64 - 1]);
    try std.testing.expectEqual(@as(f64, 1), sin(math.pi / 2.0));
    try std.testing.expectEqual(@as(f64, -1), cos(math.pi));
    try std.testing.expectEqual(@as(f64, 16331239353195370), tan(math.pi / 2.0));
    try std.testing.expect(math.signbit(sin(-0.0)));
    try std.testing.expect(math.signbit(tan(-0.0)));
    try std.testing.expect(math.isNan(sin(inf)));
    try std.testing.expect(math.isNan(acos(1.01)));
    try std.testing.expectEqual(@as(f64, -math.pi), atan2(-0.0, -0.0));
    try std.testing.expectEqual(@as(f64, math.pi / 4.0), atan2(inf, inf));
    try std.testing.expectEqual(@as(f64, -0.8178819121159085), sin(1e300));
    try std.testing.expectEqual(@as(f64, -0.6452512852657808), sin(1e20));
    try std.testing.expectEqual(@as(f64, 0.7639704044417283), cos(1e20));
    try std.testing.expectEqual(@as(f64, -4.3151955464906886e-12), sin(72419.99385055191));
    try std.testing.expectEqual(@as(f64, -14202893823462.893), tan(24578.250125359747));
    try std.testing.expectEqual(@as(f64, 2.2990249689886085e-09), atan2(1.0000000000083868, 434967002.75));
}
