//! SIMD128 operations. A vector keeps its original bits when changing
//! lane interpretation. Relaxed operations choose the strict alternative
//! where the specification permits that result.
const std = @import("std");
const w = @import("types.zig");
const Raw = w.Raw;
const num = @import("numeric.zig");
const as = num.as;
const bits = num.bits;
fn Lanes(comptime T: type) type {
    return [128 / @bitSizeOf(T)]T;
}
fn S(comptime T: type) type {
    return @Int(.signed, @bitSizeOf(T));
}
fn U(comptime T: type) type {
    return @Int(.unsigned, @bitSizeOf(T));
}
pub fn splat(comptime T: type, x: Raw) Raw {
    const out: Lanes(T) = @splat(as(T, x));
    return @bitCast(out);
}
pub fn insert(comptime T: type, x: Raw, y: Raw, i: u32) Raw {
    var out: Lanes(T) = @bitCast(x);
    out[i] = as(T, y);
    return @bitCast(out);
}
pub fn extract(comptime T: type, x: Raw, i: u32) Raw {
    const lanes: Lanes(T) = @bitCast(x);
    return bits(lanes[i]);
}
fn shuffle(x: Raw, y: Raw, indices: Raw) Raw {
    const a: Lanes(u8) = @bitCast(x);
    const b: Lanes(u8) = @bitCast(y);
    var idx: Lanes(u8) = @bitCast(indices);
    for (&idx) |*i| i.* = if (i.* < 16) a[i.*] else b[i.* - 16];
    return @bitCast(idx);
}
fn swizzle(x: Raw, y: Raw) Raw {
    const a: Lanes(u8) = @bitCast(x);
    var out: Lanes(u8) = @bitCast(y);
    for (&out) |*i| i.* = if (i.* < 16) a[i.*] else 0;
    return @bitCast(out);
}
fn cmp(comptime T: type, op: u16, x: Raw, y: Raw) Raw {
    const left: Lanes(T) = @bitCast(x);
    const right: Lanes(T) = @bitCast(y);
    var out: Lanes(U(T)) = undefined;
    for (left, right, &out) |a, b, *z| {
        const result = if (@typeInfo(T) == .float) num.cmpFloat(op, a, b) else blk: {
            const s: S(T) = @bitCast(a);
            const t: S(T) = @bitCast(b);
            break :blk switch (op) {
                0 => a == b,
                1 => a != b,
                2 => s < t,
                3 => a < b,
                4 => s > t,
                5 => a > b,
                6 => s <= t,
                7 => a <= b,
                8 => s >= t,
                9 => a >= b,
                else => unreachable,
            };
        };
        z.* = if (result) std.math.maxInt(U(T)) else 0;
    }
    return @bitCast(out);
}
fn int(comptime T: type, op: u16, x: Raw, y: Raw) Raw {
    const left: Lanes(T) = @bitCast(x);
    const right: Lanes(T) = @bitCast(y);
    var out: Lanes(T) = undefined;
    const k: std.math.Log2Int(T) = @truncate(y);
    var mask: u32 = 0;
    for (left, right, &out, 0..) |a, b, *z, i| {
        const s: S(T) = @bitCast(a);
        const t: S(T) = @bitCast(b);
        if (op == 3 and a == 0) return 0;
        if (op == 4 and s < 0) mask |= @as(u32, 1) << @intCast(i);
        z.* = switch (op) {
            0 => @abs(s),
            1 => 0 -% a,
            2 => @popCount(a),
            3, 4 => 0,
            11 => a << k,
            12 => @bitCast(s >> k),
            13 => a >> k,
            14 => a +% b,
            15 => @bitCast(s +| t),
            16 => a +| b,
            17 => a -% b,
            18 => @bitCast(s -| t),
            19 => a -| b,
            21 => a *% b,
            22 => @bitCast(@min(s, t)),
            23 => @min(a, b),
            24 => @bitCast(@max(s, t)),
            25 => @max(a, b),
            27 => (a | b) - ((a ^ b) >> 1),
            else => unreachable,
        };
    }
    if (op == 3) return 1;
    if (op == 4) return mask;
    return @bitCast(out);
}
fn narrow(comptime T: type, x: Raw, y: Raw, signed: bool) Raw {
    const Small = @Int(.unsigned, @bitSizeOf(T) / 2);
    const a: Lanes(T) = @bitCast(x);
    const b: Lanes(T) = @bitCast(y);
    var out: Lanes(Small) = undefined;
    for (&out, 0..) |*z, i| {
        const t = if (i < a.len) a[i] else b[i - a.len];
        z.* = if (signed) @bitCast(std.math.lossyCast(S(Small), t)) else std.math.lossyCast(Small, t);
    }
    return @bitCast(out);
}
pub fn extend(comptime T: type, x: Raw, high: bool) Raw {
    const Wide = @Int(@typeInfo(T).int.signedness, @bitSizeOf(T) * 2);
    const a: Lanes(T) = @bitCast(x);
    var out: Lanes(Wide) = undefined;
    for (&out, 0..) |*z, i| z.* = a[i + if (high) out.len else 0];
    return @bitCast(out);
}
fn ext(comptime T: type, op: u16, x: Raw, y: Raw) Raw {
    const W = @Int(.unsigned, @bitSizeOf(T) * 2);
    const high = op & 1 != 0;
    const a = if (op & 2 == 0) extend(S(T), x, high) else extend(T, x, high);
    if (op < 4) return a;
    const b = if (op & 2 == 0) extend(S(T), y, high) else extend(T, y, high);
    return int(W, 21, a, b);
}
fn pairwise(comptime T: type, x: Raw) Raw {
    const W = @Int(@typeInfo(T).int.signedness, @bitSizeOf(T) * 2);
    const a: Lanes(T) = @bitCast(x);
    var out: Lanes(W) = undefined;
    for (&out, 0..) |*z, i| z.* = @as(W, a[2 * i]) + a[2 * i + 1];
    return @bitCast(out);
}
fn dot(comptime T: type, x: Raw, y: Raw) Raw {
    const W = @Int(.signed, @bitSizeOf(T) * 2);
    const a: Lanes(T) = @bitCast(x);
    const b: Lanes(T) = @bitCast(y);
    var out: Lanes(W) = undefined;
    for (&out, 0..) |*z, i| z.* = (@as(W, a[2 * i]) * b[2 * i]) +% (@as(W, a[2 * i + 1]) * b[2 * i + 1]);
    return @bitCast(out);
}
fn dotAdd(x: Raw, y: Raw, z: Raw) Raw {
    const a: Lanes(i8) = @bitCast(x);
    const b: Lanes(i8) = @bitCast(y);
    var out: Lanes(i32) = @bitCast(z);
    for (a, b, 0..) |p, q, i| out[i / 4] +%= @as(i32, p) * q;
    return @bitCast(out);
}
fn q15(x: Raw, y: Raw) Raw {
    const a: Lanes(i16) = @bitCast(x);
    const b: Lanes(i16) = @bitCast(y);
    var out: Lanes(i16) = undefined;
    for (&out, a, b) |*z, p, q| z.* = std.math.lossyCast(i16, (@as(i32, p) * q + 0x4000) >> 15);
    return @bitCast(out);
}
fn floats(comptime F: type, op: u16, x: Raw, y: Raw, c: Raw) Raw {
    const a: Lanes(F) = @bitCast(x);
    const b: Lanes(F) = @bitCast(y);
    const add: Lanes(F) = @bitCast(c);
    var out: Lanes(F) = undefined;
    const sign: U(F) = 1 << (@bitSizeOf(F) - 1);
    for (a, b, add, &out) |p, q, r, *z| {
        z.* = switch (op) {
            0 => @bitCast(@as(U(F), @bitCast(p)) & ~sign),
            1 => @bitCast(@as(U(F), @bitCast(p)) ^ sign),
            3 => @sqrt(p),
            4 => p + q,
            5 => p - q,
            6 => p * q,
            7 => p / q,
            8, 9 => num.minmax(p, q, op == 9),
            10 => if (q < p) q else p,
            11 => if (p < q) q else p,
            12 => @ceil(p),
            13 => @floor(p),
            14 => @trunc(p),
            15 => num.rounded(p),
            16 => @mulAdd(F, p, q, r),
            17 => @mulAdd(F, -p, q, r),
            else => unreachable,
        };
        if (op != 0 and op != 1 and op != 10 and op != 11 and std.math.isNan(z.*)) z.* = std.math.nan(F);
    }
    return @bitCast(out);
}
fn convert(comptime A: type, comptime B: type, x: Raw) Raw {
    const a: Lanes(A) = @bitCast(x);
    var out: Lanes(B) = @splat(0);
    const count = @min(a.len, out.len);
    for (a[0..count], out[0..count]) |p, *z| {
        if (@typeInfo(A) == .int) z.* = @floatFromInt(p) else if (@typeInfo(B) == .float) z.* = @floatCast(p) else z.* = num.convert(B, p, true) catch unreachable;
    }
    return @bitCast(out);
}
pub fn eval(inst: w.Inst, x: Raw, y: Raw, z: Raw, constant: Raw) Raw {
    const op = inst.op - w.vector;
    const i = inst.a;
    return switch (op) {
        0x0c => constant,
        0x0d => shuffle(x, y, constant),
        0x0e, 0x100 => swizzle(x, y),
        0x0f => splat(u8, x),
        0x10 => splat(u16, x),
        0x11, 0x13 => splat(u32, x),
        0x12, 0x14 => splat(u64, x),
        0x15 => bits(@as(i32, as(i8, extract(u8, x, i)))),
        0x16 => extract(u8, x, i),
        0x17 => insert(u8, x, y, i),
        0x18 => bits(@as(i32, as(i16, extract(u16, x, i)))),
        0x19 => extract(u16, x, i),
        0x1a => insert(u16, x, y, i),
        0x1b, 0x1f => extract(u32, x, i),
        0x1c, 0x20 => insert(u32, x, y, i),
        0x1d, 0x21 => extract(u64, x, i),
        0x1e, 0x22 => insert(u64, x, y, i),
        0x23...0x2c => cmp(u8, op - 0x23, x, y),
        0x2d...0x36 => cmp(u16, op - 0x2d, x, y),
        0x37...0x40 => cmp(u32, op - 0x37, x, y),
        0x41...0x46 => cmp(f32, op - 0x41, x, y),
        0x47...0x4c => cmp(f64, op - 0x47, x, y),
        0x4d => ~x,
        0x4e => x & y,
        0x4f => x & ~y,
        0x50 => x | y,
        0x51 => x ^ y,
        0x52, 0x109...0x10c => (x & z) | (y & ~z),
        0x53 => @intFromBool(x != 0),
        0x5e => convert(f64, f32, x),
        0x5f => convert(f32, f64, x),
        0x60...0x64, 0x6b...0x73, 0x76...0x79, 0x7b => int(u8, op - 0x60, x, y),
        0x65, 0x66 => narrow(i16, x, y, op == 0x65),
        0x67...0x6a => floats(f32, 12 + op - 0x67, x, y, z),
        0x74, 0x75 => floats(f64, 12 + op - 0x74, x, y, z),
        0x7a => floats(f64, 14, x, y, z),
        0x7c => pairwise(i8, x),
        0x7d => pairwise(u8, x),
        0x7e => pairwise(i16, x),
        0x7f => pairwise(u16, x),
        0x80, 0x81, 0x83, 0x84, 0x8b...0x93, 0x95...0x99, 0x9b => int(u16, op - 0x80, x, y),
        0x82, 0x111 => q15(x, y),
        0x85, 0x86 => narrow(i32, x, y, op == 0x85),
        0x87...0x8a => ext(u8, op - 0x87, x, y),
        0x94 => floats(f64, 15, x, y, z),
        0x9c...0x9f => ext(u8, op - 0x9c + 4, x, y),
        0xa0, 0xa1, 0xa3, 0xa4, 0xab...0xae, 0xb1, 0xb5...0xb9 => int(u32, op - 0xa0, x, y),
        0xa7...0xaa => ext(u16, op - 0xa7, x, y),
        0xba => dot(i16, x, y),
        0xbc...0xbf => ext(u16, op - 0xbc + 4, x, y),
        0xc0, 0xc1, 0xc3, 0xc4, 0xcb...0xce, 0xd1, 0xd5 => int(u64, op - 0xc0, x, y),
        0xc7...0xca => ext(u32, op - 0xc7, x, y),
        0xd6...0xdb => cmp(u64, ([_]u16{ 0, 1, 2, 4, 6, 8 })[op - 0xd6], x, y),
        0xdc...0xdf => ext(u32, op - 0xdc + 4, x, y),
        0xe0...0xeb => floats(f32, op - 0xe0, x, y, z),
        0xec...0xf7 => floats(f64, op - 0xec, x, y, z),
        0xf8, 0x101 => convert(f32, i32, x),
        0xf9, 0x102 => convert(f32, u32, x),
        0xfa => convert(i32, f32, x),
        0xfb => convert(u32, f32, x),
        0xfc, 0x103 => convert(f64, i32, x),
        0xfd, 0x104 => convert(f64, u32, x),
        0xfe => convert(i32, f64, x),
        0xff => convert(u32, f64, x),
        0x105, 0x106 => floats(f32, op - 0x105 + 16, x, y, z),
        0x107, 0x108 => floats(f64, op - 0x107 + 16, x, y, z),
        0x10d, 0x10e => floats(f32, op - 0x10d + 8, x, y, z),
        0x10f, 0x110 => floats(f64, op - 0x10f + 8, x, y, z),
        0x112 => dot(i8, x, y),
        0x113 => dotAdd(x, y, z),
        else => unreachable,
    };
}
