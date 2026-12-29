//! Numeric semantics shared by constant folding and runtime stubs.
const std = @import("std");
const bc = @import("bytecode.zig");
const text = @import("text.zig");
const V = bc.Value;

// With x >= y > 0 both inputs are multiples of the spacing at y.
// A remainder in [0,y) is therefore representable exactly. The fused
// operation checks the quotient without rounding the product first.
// Rounding the division across an integer or overflowing the quotient
// takes the exact reduction below. Restore the dividend sign even at zero.
fn remainder(x: f64, y: f64) f64 {
    const a: u64 = @bitCast(@abs(x));
    const b: u64 = @bitCast(@abs(y));
    const infinity: u64 = @bitCast(text.inf);
    if (a >= infinity or b > infinity or b == 0) return text.nan;
    if (a < b) return x;
    if (a < 1 << 52) return std.math.copysign(@as(f64, @bitCast(a % b)), x);
    const cpu = @import("builtin").cpu;
    if (comptime cpu.arch == .aarch64 or (cpu.arch == .x86_64 and std.Target.x86.featureSetHas(cpu.features, .fma))) {
        const q = @trunc(@abs(x) / @abs(y));
        if (q < 0x1p53) {
            const r = @mulAdd(f64, -q, @abs(y), @abs(x));
            if (r >= 0 and r < @abs(y)) return std.math.copysign(r, x);
        }
    }
    return std.math.copysign(reduceMagnitude(a, b), x);
}

// a is normal, b can be subnormal. Express both significands in
// units of the least significant bit of b. Each reduction frees at
// least eleven top bits for the next chunk of the exponent gap.
noinline fn reduceMagnitude(a: u64, b: u64) f64 {
    const leading = 1 << 52;
    const x = (a & (leading - 1)) | leading;
    const exponent = b >> 52;
    var y = if (exponent == 0) b else (b & (leading - 1)) | leading;
    var base = @max(exponent, 1);
    var shift = (a >> 52) - base;
    if (shift > 11) {
        const drop: u6 = @intCast(@min(shift, @ctz(y)));
        y >>= drop;
        base += drop;
        shift -= drop;
    }
    var rem = x % y;
    const step = @clz(y);
    while (shift != 0 and rem != 0) {
        const take: u6 = @intCast(@min(shift, step));
        rem = (rem << take) % y;
        shift -= take;
    }
    if (rem == 0) return 0;
    // Shift until the leading one reaches bit 52 or we reach the
    // subnormal range. Adding that bit supplies one exponent unit.
    const down: u6 = @intCast(@min(@clz(rem) - 11, base - 1));
    return @bitCast((rem << down) + ((base - 1 - down) << 52));
}

pub fn binary(op: bc.Op, x: f64, y: f64) V {
    return switch (op) {
        .add => V.num(x + y),
        .sub => V.num(x - y),
        .mul => V.num(x * y),
        .div => V.num(x / y),
        .mod => V.num(remainder(x, y)),
        .pow => V.num(power(x, y)),
        .band => V.int(text.toInt32(x) & text.toInt32(y)),
        .bor => V.int(text.toInt32(x) | text.toInt32(y)),
        .bxor => V.int(text.toInt32(x) ^ text.toInt32(y)),
        .shl => V.int(text.toInt32(x) << @as(u5, @truncate(text.toUint32(y)))),
        .shr => V.int(text.toInt32(x) >> @as(u5, @truncate(text.toUint32(y)))),
        .ushr => V.int(text.toUint32(x) >> @as(u5, @truncate(text.toUint32(y)))),
        .eq, .strict_eq => V.boolean(x == y),
        .ne, .strict_ne => V.boolean(x != y),
        .lt => V.boolean(x < y),
        .gt => V.boolean(x > y),
        .le => V.boolean(x <= y),
        .ge => V.boolean(x >= y),
        else => unreachable,
    };
}

pub fn power(x: f64, y: f64) f64 {
    return @import("math/elementary.zig").pow(x, y);
}

test "numeric edge cases" {
    try std.testing.expect(binary(.ushr, -1, 0).is(V.int(4294967295)));
    try std.testing.expect(binary(.div, 1, -0.0).is(V.num(-text.inf)));
    try std.testing.expect(binary(.pow, 1, text.inf).is(V.nan));
    try std.testing.expect(binary(.mod, 123, 0).is(V.nan));
}

test "remainder preserves signed zero and agrees with exact reduction at quotient boundaries" {
    const tiny = std.math.floatTrueMin(f64);
    const inputs = [_]f64{
        0,    -0.0,      1,                -1,        2,                3,        0.1,     0.3,                    -5.7,     0x1p31,    0x1p32 - 1, 0x1p53 - 1, 0x1p53, 0x1p53 + 2, 0x1p64,
        tiny, 13 * tiny, 0x1p-1022 - tiny, 0x1p-1022, 0x1p-1022 + tiny, 0x1p-900, 0x1p900, std.math.floatMax(f64), text.inf, -text.inf, text.nan,
    };
    for (inputs) |a| for (inputs) |b| {
        const x = -a;
        const expected = if (b == 0 or !std.math.isFinite(x)) V.nan else if (std.math.isInf(b)) V.num(x) else V.num(@rem(x, b));
        try std.testing.expectEqual(expected.bits, binary(.mod, x, b).bits);
    };
}

/// Primitive-only entry points for machine code. These helpers perform no
/// allocations or callbacks and canonicalize the NaN payload on return.
fn remainderCall(x: f64, y: f64) callconv(.c) f64 {
    return binary(.mod, x, y).asNum();
}
fn powerCall(x: f64, y: f64) callconv(.c) f64 {
    return binary(.pow, x, y).asNum();
}
pub fn numericTarget(op: bc.Op) usize {
    return switch (op) {
        .mod => @intFromPtr(&remainderCall),
        .pow => @intFromPtr(&powerCall),
        else => unreachable,
    };
}
