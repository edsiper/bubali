//! The numeric part of Math methods. Ordinary calls perform ToNumber in
//! the VM. The optimizing tier proves numeric inputs and can issue either
//! an instruction or a call to the same allocation-free Zig implementation.
const std = @import("std");
const math = std.math;
const text = @import("text.zig");
const trig = @import("math/trig.zig");
const real = @import("math/elementary.zig");
const arithmetic = @import("arithmetic.zig");

pub const Operation = enum(u8) {
    abs,
    acos,
    acosh,
    asin,
    asinh,
    atan,
    atanh,
    atan2,
    cbrt,
    ceil,
    clz32,
    cos,
    cosh,
    exp,
    expm1,
    floor,
    fround,
    f16round,
    hypot,
    imul,
    log,
    log1p,
    log10,
    log2,
    max,
    min,
    pow,
    round,
    sign,
    sin,
    sinh,
    sqrt,
    tan,
    tanh,
    trunc,

    pub fn lookup(name: []const u8) ?Operation {
        return std.meta.stringToEnum(Operation, name);
    }
    pub fn arity(op: Operation) u32 {
        return switch (op) {
            .atan2, .hypot, .imul, .max, .min, .pow => 2,
            else => 1,
        };
    }

    /// Operations that both JIT backends can lower without a call.
    pub fn direct(op: Operation) bool {
        const cpu = @import("builtin").cpu;
        return switch (op) {
            .sqrt, .abs, .fround, .clz32, .imul, .min, .max => true,
            .ceil, .floor, .trunc => comptime cpu.arch != .x86_64 or std.Target.x86.featureSetHas(cpu.features, .sse4_1),
            else => false,
        };
    }

    pub fn compute(op: Operation, x: f64, y: f64) f64 {
        return switch (op) {
            .pow => arithmetic.power(x, y),
            .atan2 => trig.atan2(x, y),
            inline .acos, .asin, .atan, .sin, .cos, .tan => |kind| @field(trig, @tagName(kind))(x),
            .imul => @floatFromInt(text.toInt32(x) *% text.toInt32(y)),
            .clz32 => @floatFromInt(@clz(text.toUint32(x))),
            .fround => @as(f32, @floatCast(x)),
            .f16round => @as(f16, @floatCast(x)),
            .sign => if (x == 0 or math.isNan(x)) x else if (x < 0) -1 else 1,
            .round => blk: {
                if (x >= -0.5 and x < 0) break :blk -0.0;
                const base = @floor(x);
                break :blk if (x - base >= 0.5) base + 1 else base;
            },
            .abs => @abs(x),
            .ceil => @ceil(x),
            .floor => @floor(x),
            .trunc => @trunc(x),
            .sqrt => @sqrt(x),
            inline .log, .log2, .log10, .log1p, .exp, .expm1, .cbrt, .sinh, .cosh, .tanh, .acosh, .asinh, .atanh => |op_name| @field(real, @tagName(op_name))(x),
            .max, .min => blk: {
                if (math.isNan(x) or math.isNan(y)) break :blk text.nan;
                if (x == y and x == 0) break :blk if (math.signbit(y) == (op == .min)) y else x;
                break :blk if ((x > y) == (op == .max)) x else y;
            },
            .hypot => blk: {
                if (math.isInf(x) or math.isInf(y)) break :blk text.inf;
                if (math.isNan(x) or math.isNan(y)) break :blk text.nan;
                const scale = @max(@abs(x), @abs(y));
                if (scale == 0) break :blk 0;
                const a = x / scale;
                const b = y / scale;
                break :blk @sqrt(a * a + b * b) * scale;
            },
        };
    }

    pub fn address(op: Operation) usize {
        switch (op) {
            inline else => |kind| return @intFromPtr(&struct {
                fn run(x: f64, y: f64) callconv(.c) f64 {
                    const result = kind.compute(x, y);
                    return if (math.isNan(result)) text.nan else result;
                }
            }.run),
        }
    }
};

// Cache only pure numeric operations. The empty entry is the correct
// result for pow(+0, +0). Distinguish signed zeros and NaNs by bit pattern.
pub const Powers = struct {
    const count = 16;
    const shift: comptime_int = std.math.log2_int(usize, count);
    const Entry = struct { base: u64 = 0, exponent: u64 = 0, result: f64 = 1 };
    entries: [count]Entry = @splat(.{}),

    pub fn get(self: *Powers, x: f64, y: f64) f64 {
        if (y == 2 and !math.isNan(x)) return x * x;
        const a: u64 = @bitCast(x);
        const b: u64 = @bitCast(y);
        const hash = (a ^ b) *% 0x9e3779b97f4a7c15;
        const entry = &self.entries[hash >> (64 - shift)];
        if (entry.base == a and entry.exponent == b) return entry.result;
        const raw = arithmetic.power(x, y);
        const result = if (math.isNan(raw)) text.nan else raw;
        entry.* = .{ .base = a, .exponent = b, .result = result };
        return result;
    }

    fn run(frame: *@import("vm.zig").Frame, x: f64, y: f64) callconv(.c) f64 {
        return frame.vm.power_cache.get(x, y);
    }

    // Only the pure numeric stubs have this calling convention.
    pub fn target(address: usize) ?usize {
        if (address == Operation.pow.address() or address == arithmetic.numericTarget(.pow)) return @intFromPtr(&run);
        return null;
    }
};

test "numeric power cache compares both operands including signed zeros" {
    var powers = Powers{};
    const inputs = [_]f64{ 0, -0.0, 1, -1, 0.5, 2, 3, -3, 2.5, 1.125, math.floatTrueMin(f64), text.inf, -text.inf, text.nan };
    for (inputs) |x| {
        for (inputs) |y| {
            const exact = arithmetic.power(x, y);
            const want: u64 = @bitCast(if (math.isNan(exact)) text.nan else exact);
            for (0..2) |_| try std.testing.expectEqual(want, @as(u64, @bitCast(powers.get(x, y))));
            // The reversed pair selects the same entry.
            _ = powers.get(y, x);
            try std.testing.expectEqual(want, @as(u64, @bitCast(powers.get(x, y))));
        }
    }
}
