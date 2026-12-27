//! Finite two-component arithmetic for the elementary functions.
//! Each operation normalizes the leading component to the nearest double.
//! The caller keeps intermediate values away from overflow and underflow.
const std = @import("std");
const Pair = @This();

hi: f64,
lo: f64 = 0,

pub const zero = of(0);
pub const one = of(1);
pub const pi = constant(std.math.pi);
pub const half_pi = constant(std.math.pi / 2.0);
pub const ln2 = constant(std.math.ln2);
pub const log2e = constant(std.math.log2e);

pub inline fn of(x: f64) Pair {
    return .{ .hi = x };
}
pub fn constant(comptime x: f128) Pair {
    const h: f64 = @floatCast(x);
    return .{ .hi = h, .lo = @floatCast(x - @as(f128, h)) };
}
pub inline fn neg(x: Pair) Pair {
    return .{ .hi = -x.hi, .lo = -x.lo };
}
pub inline fn sum(a: f64, b: f64) Pair {
    const x = a + b;
    const delta = x - a;
    return .{ .hi = x, .lo = (a - (x - delta)) + (b - delta) };
}
pub inline fn product(a: f64, b: f64) Pair {
    const x = a * b;
    return .{ .hi = x, .lo = @mulAdd(f64, a, b, -x) };
}
// The leading term dominates the residual after a product, division or
// square root. Addition has its own cancellation-safe normalization.
inline fn normalize(a: f64, b: f64) Pair {
    const x = a + b;
    return .{ .hi = x, .lo = b - (x - a) };
}
pub inline fn add(x: Pair, y: Pair) Pair {
    const d = sum(x.hi, y.hi);
    const e = sum(x.lo, y.lo);
    const v = sum(d.hi, d.lo + e.hi);
    return sum(v.hi, v.lo + e.lo);
}
pub inline fn plus(x: Pair, y: f64) Pair {
    const v = sum(x.hi, y);
    return sum(v.hi, v.lo + x.lo);
}
pub inline fn sub(x: Pair, y: Pair) Pair {
    return x.add(y.neg());
}
pub inline fn mul(x: Pair, y: Pair) Pair {
    const v = product(x.hi, y.hi);
    return normalize(v.hi, @mulAdd(f64, x.lo, y.hi, @mulAdd(f64, x.hi, y.lo, v.lo)));
}
pub inline fn scale(x: Pair, y: f64) Pair {
    const v = product(x.hi, y);
    return normalize(v.hi, @mulAdd(f64, x.lo, y, v.lo));
}
pub inline fn div(x: Pair, y: Pair) Pair {
    const q = x.hi / y.hi;
    const residual = @mulAdd(f64, -q, y.hi, x.hi);
    return normalize(q, (residual + (x.lo - q * y.lo)) / y.hi);
}
pub inline fn sqrt(x: Pair) Pair {
    const root = @sqrt(x.hi);
    return normalize(root, (@mulAdd(f64, -root, root, x.hi) + x.lo) / (2 * root));
}

/// Evaluate a polynomial whose coefficients were formed at compile time.
/// A binary64 tail saves work on intervals small enough that its rounding
/// error is negligible. The low terms carry the additional precision.
pub fn polynomial(x: Pair, comptime coefficients: []const Pair, comptime low: usize) Pair {
    comptime std.debug.assert(low <= coefficients.len);
    var i = coefficients.len;
    var tail: f64 = 0;
    inline for (0..coefficients.len - low) |_| {
        i -= 1;
        tail = @mulAdd(f64, tail, x.hi, coefficients[i].hi);
    }
    var p = of(tail);
    inline for (0..low) |_| {
        i -= 1;
        p = p.mul(x).add(coefficients[i]);
    }
    return p;
}

test "residuals retain low bits across cancellation" {
    try std.testing.expectEqual(@as(f64, 1), sum(0x1p60, 1).plus(-0x1p60).hi);
    try std.testing.expectEqual(@as(f64, -0x1p-64), product(1 + 0x1p-32, 1 - 0x1p-32).plus(-1).hi);
    try std.testing.expectEqual(@as(f64, 1), pi.div(pi).hi);
    try std.testing.expectEqual(@as(f64, 1), ln2.mul(log2e).hi);
}
