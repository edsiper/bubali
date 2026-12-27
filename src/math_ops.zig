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
