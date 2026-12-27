//! Exact scalar WebAssembly operations. Slots carry bits, including the
//! payload and sign of a non-arithmetic NaN. Traps are explicit so generated
//! code and the interpreter use the same rules for exceptional inputs.
const std = @import("std");
const Raw = @import("types.zig").Raw;
pub const Trap = error{ IntegerOverflow, DivideByZero, InvalidConversion };
pub fn as(comptime T: type, x: Raw) T {
    return @bitCast(@as(@Int(.unsigned, @bitSizeOf(T)), @truncate(x)));
}
pub fn bits(x: anytype) Raw {
    return @as(@Int(.unsigned, @bitSizeOf(@TypeOf(x))), @bitCast(x));
}
fn cmpInt(comptime U: type, op: u16, x: Raw, y: Raw) Raw {
    const S = @Int(.signed, @bitSizeOf(U));
    const a = as(U, x);
    const b = as(U, y);
    const p = as(S, x);
    const q = as(S, y);
    return @intFromBool(switch (op) {
        0 => a == 0,
        1 => a == b,
        2 => a != b,
        3 => p < q,
        4 => a < b,
        5 => p > q,
        6 => a > b,
        7 => p <= q,
        8 => a <= b,
        9 => p >= q,
        10 => a >= b,
        else => unreachable,
    });
}
pub fn cmpFloat(op: u16, a: anytype, b: @TypeOf(a)) bool {
    return switch (op) {
        0 => a == b,
        1 => a != b,
        2 => a < b,
        3 => a > b,
        4 => a <= b,
        5 => a >= b,
        else => unreachable,
    };
}
fn integer(comptime U: type, op: u16, x: Raw, y: Raw) Trap!Raw {
    const S = @Int(.signed, @bitSizeOf(U));
    const a = as(U, x);
    const b = as(U, y);
    const p = as(S, x);
    const q = as(S, y);
    const shift: std.math.Log2Int(U) = @truncate(b);
    return switch (op) {
        0 => @clz(a),
        1 => @ctz(a),
        2 => @popCount(a),
        3 => a +% b,
        4 => a -% b,
        5 => a *% b,
        6 => if (q == 0) error.DivideByZero else if (p == std.math.minInt(S) and q == -1) error.IntegerOverflow else bits(@divTrunc(p, q)),
        7 => if (b == 0) error.DivideByZero else a / b,
        8 => if (q == 0) error.DivideByZero else if (q == -1) 0 else bits(@rem(p, q)),
        9 => if (b == 0) error.DivideByZero else a % b,
        10 => a & b,
        11 => a | b,
        12 => a ^ b,
        13 => a << shift,
        14 => bits(p >> shift),
        15 => a >> shift,
        16 => std.math.rotl(U, a, shift),
        17 => std.math.rotr(U, a, shift),
        else => unreachable,
    };
}
pub fn rounded(x: anytype) @TypeOf(x) {
    const F = @TypeOf(x);
    if (std.math.isNan(x)) return std.math.nan(F);
    const magnitude = @abs(x);
    const whole = @trunc(magnitude);
    const fraction = magnitude - whole;
    const up = fraction > 0.5 or (fraction == 0.5 and @rem(whole, 2.0) != 0);
    const y = if (up) whole + 1 else whole;
    return std.math.copysign(y, x);
}
pub fn minmax(a: anytype, b: @TypeOf(a), max: bool) @TypeOf(a) {
    if (std.math.isNan(a) or std.math.isNan(b)) return std.math.nan(@TypeOf(a));
    if (a == b) {
        const U = @Int(.unsigned, @bitSizeOf(@TypeOf(a)));
        const p: U = @bitCast(a);
        const q: U = @bitCast(b);
        return @bitCast(if (max) p & q else p | q);
    }
    return if ((a > b) == max) a else b;
}
fn float(comptime F: type, op: u16, x: Raw, y: Raw) Raw {
    const a = as(F, x);
    const b = as(F, y);
    const sign: Raw = 1 << (@bitSizeOf(F) - 1);
    const mask: Raw = sign * 2 - 1;
    switch (op) {
        0 => return x & (sign - 1),
        1 => return (x ^ sign) & mask,
        13 => return (x & (sign - 1)) | (y & sign),
        else => {},
    }
    const value: F = switch (op) {
        2 => @ceil(a),
        3 => @floor(a),
        4 => @trunc(a),
        5 => rounded(a),
        6 => @sqrt(a),
        7 => a + b,
        8 => a - b,
        9 => a * b,
        10 => a / b,
        11, 12 => minmax(a, b, op == 12),
        else => unreachable,
    };
    if (!std.math.isNan(value)) return bits(value);
    // Preserve the payload of an input NaN while quieting it, including
    // when the caller later reinterprets the result as an integer.
    const quiet: Raw = if (F == f32) 1 << 22 else @as(Raw, 1) << 51;
    if (std.math.isNan(a)) return (x | quiet) & mask;
    if (op >= 7 and std.math.isNan(b)) return (y | quiet) & mask;
    return bits(std.math.nan(F));
}
pub fn convert(comptime T: type, x: anytype, saturating: bool) Trap!T {
    if (std.math.isNan(x)) return if (saturating) 0 else error.InvalidConversion;
    const t = @trunc(x);
    const low: @TypeOf(x) = std.math.minInt(T);
    const high: @TypeOf(x) = std.math.maxInt(T) + 1;
    if (t < low) return if (saturating) std.math.minInt(T) else error.IntegerOverflow;
    if (t >= high) return if (saturating) std.math.maxInt(T) else error.IntegerOverflow;
    return @intFromFloat(t);
}
fn castInt(op: u16, x: Raw, saturating: bool) Trap!Raw {
    return switch (op) {
        0 => bits(try convert(i32, as(f32, x), saturating)),
        1 => try convert(u32, as(f32, x), saturating),
        2 => bits(try convert(i32, as(f64, x), saturating)),
        3 => try convert(u32, as(f64, x), saturating),
        4 => bits(try convert(i64, as(f32, x), saturating)),
        5 => try convert(u64, as(f32, x), saturating),
        6 => bits(try convert(i64, as(f64, x), saturating)),
        7 => try convert(u64, as(f64, x), saturating),
        else => unreachable,
    };
}
pub fn eval(op: u16, x: Raw, y: Raw) Trap!Raw {
    return switch (op) {
        0x45...0x4f => cmpInt(u32, op - 0x45, x, y),
        0x50...0x5a => cmpInt(u64, op - 0x50, x, y),
        0x5b...0x60 => @intFromBool(cmpFloat(op - 0x5b, as(f32, x), as(f32, y))),
        0x61...0x66 => @intFromBool(cmpFloat(op - 0x61, as(f64, x), as(f64, y))),
        0x67...0x78 => integer(u32, op - 0x67, x, y),
        0x79...0x8a => integer(u64, op - 0x79, x, y),
        0x8b...0x98 => float(f32, op - 0x8b, x, y),
        0x99...0xa6 => float(f64, op - 0x99, x, y),
        0xa7, 0xad, 0xbc, 0xbe => as(u32, x),
        0xa8...0xab => castInt(op - 0xa8, x, false),
        0xac, 0xc4 => bits(@as(i64, as(i32, x))),
        0xae...0xb1 => castInt(op - 0xae + 4, x, false),
        0xb2 => bits(@as(f32, @floatFromInt(as(i32, x)))),
        0xb3 => bits(@as(f32, @floatFromInt(as(u32, x)))),
        0xb4 => bits(@as(f32, @floatFromInt(as(i64, x)))),
        0xb5 => bits(@as(f32, @floatFromInt(as(u64, x)))),
        0xb6 => bits(@as(f32, @floatCast(as(f64, x)))),
        0xb7 => bits(@as(f64, @floatFromInt(as(i32, x)))),
        0xb8 => bits(@as(f64, @floatFromInt(as(u32, x)))),
        0xb9 => bits(@as(f64, @floatFromInt(as(i64, x)))),
        0xba => bits(@as(f64, @floatFromInt(as(u64, x)))),
        0xbb => bits(@as(f64, @floatCast(as(f32, x)))),
        0xbd, 0xbf => as(u64, x),
        0xc0 => bits(@as(i32, as(i8, x))),
        0xc1 => bits(@as(i32, as(i16, x))),
        0xc2 => bits(@as(i64, as(i8, x))),
        0xc3 => bits(@as(i64, as(i16, x))),
        0x100...0x107 => castInt(op - 0x100, x, true),
        else => unreachable,
    };
}
