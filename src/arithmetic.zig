//! Numeric semantics shared by constant folding and runtime stubs.
const std = @import("std");
const bc = @import("bytecode.zig");
const text = @import("text.zig");
const V = bc.Value;

pub fn binary(op: bc.Op, x: f64, y: f64) V {
    return switch (op) {
        .add => V.num(x + y),
        .sub => V.num(x - y),
        .mul => V.num(x * y),
        .div => V.num(x / y),
        .mod => if (y == 0 or !std.math.isFinite(x)) V.nan else if (std.math.isInf(y)) V.num(x) else V.num(@rem(x, y)),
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
