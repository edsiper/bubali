//! Exact decimal arithmetic for Intl. Decimal strings and BigInts retain
//! their original digits. Numbers enter via the shortest round-trippable
//! decimal representation. No floating point operations are used to round.
const std = @import("std");
const text = @import("text.zig");
const eq = text.eq;
const A = std.mem.Allocator;
const Name = []const u8;
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("value.zig").Value;
const big = @import("bigint.zig");
const State = @import("intl_options.zig").State;
pub const Mode = @import("temporal_math.zig").Mode;
pub const Rounding = struct {
    min_integer: usize = 1,
    min_fraction: usize = 0,
    max_fraction: usize = 3,
    min_significant: usize = 1,
    max_significant: usize = 0,
    priority: enum { auto, morePrecision, lessPrecision } = .auto,
    mode: Mode = .halfExpand,
    increment: usize = 1,
    strip: bool = false,

    pub fn from(s: *const State) Rounding {
        return .{
            .min_integer = s.number("minimumIntegerDigits", 1),
            .min_fraction = s.number("minimumFractionDigits", 0),
            .max_fraction = s.number("maximumFractionDigits", 3),
            .min_significant = s.number("minimumSignificantDigits", 1),
            .max_significant = s.number("maximumSignificantDigits", 0),
            .priority = std.meta.stringToEnum(@FieldType(Rounding, "priority"), s.str("roundingPriority")) orelse .auto,
            .mode = std.meta.stringToEnum(Mode, s.str("roundingMode")) orelse .halfExpand,
            .increment = s.number("roundingIncrement", 1),
            .strip = eq(s.str("trailingZeroDisplay"), "stripIfInteger"),
        };
    }
};
pub const Rounded = struct {
    integer: Name,
    fraction: Name = "",
    magnitude: i64 = 0,
    zero: bool = false,
    pub fn equal(x: Rounded, y: Rounded) bool {
        return eq(x.integer, y.integer) and eq(x.fraction, y.fraction);
    }
};
pub const Decimal = struct {
    negative: bool = false,
    kind: enum { finite, infinity, nan } = .finite,
    digits: Name = "",
    point: i64 = 1,

    pub fn zero(x: Decimal) bool {
        return x.kind == .finite and x.digits.len == 0;
    }
    pub fn magnitude(x: Decimal) i64 {
        return if (x.zero()) 0 else x.point - 1;
    }
    pub fn scale(x: Decimal, n: i64) Decimal {
        var copy = x;
        if (!x.zero()) copy.point += n;
        return copy;
    }
    fn normalized(s: Name, point: i64, sign: bool) Decimal {
        const left = std.mem.trimStart(u8, s, "0");
        if (left.len == 0) return .{ .negative = sign };
        return .{ .negative = sign, .digits = std.mem.trimEnd(u8, left, "0"), .point = point - @as(i64, @intCast(s.len - left.len)) };
    }
    /// The input is already validated by the ECMAScript numeric grammar.
    pub fn parse(a: A, s: Name) !Decimal {
        if (s.len == 0) return .{};
        const negative = s[0] == '-';
        const raw = if (negative or s[0] == '+') s[1..] else s;
        const end = std.mem.findAny(u8, raw, "eE") orelse raw.len;
        const fraction = raw[0..end];
        const shift = if (end == raw.len) 0 else std.fmt.parseInt(i32, raw[end + 1 ..], 10) catch 0;
        const dot = std.mem.findScalar(u8, fraction, '.') orelse fraction.len;
        const digits = if (dot == fraction.len) try a.dupe(u8, fraction) else try std.mem.concat(a, u8, &.{ fraction[0..dot], fraction[dot + 1 ..] });
        return normalized(digits, @as(i64, @intCast(dot)) + shift, negative);
    }
    pub fn fromFloat(a: A, n: f64) !Decimal {
        if (std.math.isNan(n)) return .{ .kind = .nan };
        if (std.math.isInf(n)) return .{ .negative = n < 0, .kind = .infinity };
        if (n == 0) return .{ .negative = std.math.signbit(n) };
        var buf: [64]u8 = undefined;
        return parse(a, text.number(&buf, n));
    }
    pub fn from(vm: *VM, value: V) Error!Decimal {
        const v = try @import("operations.zig").primitive(vm, value, .number);
        if (v.tag() == .bigint) return parse(vm.temp(), try vm.string(v));
        if (!v.isString()) return fromFloat(vm.temp(), try vm.number(v));
        const s = text.trim(v.bytes(), true, true);
        if (text.radixOf(s) != 10) {
            const x = try big.parse(vm, s) orelse return .{ .kind = .nan };
            const decimal = try vm.string(x);
            if (std.math.isInf(text.parseNumber(decimal))) return .{ .kind = .infinity };
            return parse(vm.temp(), decimal);
        }
        const numeric = text.parseNumber(s);
        if (!std.math.isFinite(numeric) or numeric == 0) return fromFloat(vm.temp(), numeric);
        return parse(vm.temp(), s);
    }
    fn digit(x: Decimal, index: i64) u8 {
        if (index < 0 or index >= x.digits.len) return 0;
        return x.digits[@intCast(index)] - '0';
    }
    /// Round to an integer multiple of increment * 10^power. The last
    /// retained digit, a guard digit, and a sticky bit determine ties.
    fn quantize(x: Decimal, a: A, power: i64, increment: usize, mode: Mode) !Decimal {
        if (x.zero() or x.kind != .finite) return x;
        const end = x.point - power;
        if (increment == 1 and end >= x.digits.len) return x;
        const count: usize = @intCast(@max(0, end));
        const size = @max(count, 4) + 1;
        const digits = try a.alloc(u8, size);
        @memset(digits, '0');
        var twice_mod: usize = 0;
        for (0..count) |i| {
            const d = x.digit(@intCast(i));
            digits[size - count + i] = d + '0';
            twice_mod = (twice_mod * 10 + d) % (2 * increment);
        }
        const rem = twice_mod % increment;
        const sticky = end + 1 < x.digits.len;
        const partial = 100 * rem + @as(usize, x.digit(end)) * 10 + @as(usize, @intFromBool(sticky));
        const unsigned = if (x.negative) mode.negate() else mode;
        const up = unsigned.up(twice_mod / increment, partial, 100 * increment, true);
        var carry: i64 = if (up) @intCast(increment - rem) else -@as(i64, @intCast(rem));
        var i = size;
        while (carry != 0) {
            i -= 1;
            const value = carry + (digits[i] - '0');
            digits[i] = @intCast(@mod(value, 10) + '0');
            carry = @divFloor(value, 10);
        }
        return normalized(digits, @as(i64, @intCast(size)) + power, x.negative);
    }
    pub fn round(x: Decimal, a: A, config: Rounding) !Rounded {
        const fixed_power = -@as(i64, @intCast(config.max_fraction));
        const significant_power = x.magnitude() + 1 - @as(i64, @intCast(config.max_significant));
        const use_sig = config.max_significant != 0 and switch (config.priority) {
            .auto => true,
            .morePrecision => significant_power <= fixed_power,
            .lessPrecision => significant_power > fixed_power,
        };
        const power = if (use_sig) significant_power else fixed_power;
        const y = try x.quantize(a, power, if (use_sig) 1 else config.increment, config.mode);
        const int_len: usize = @intCast(@max(@as(i64, @intCast(config.min_integer)), y.point));
        const exact_fraction = @max(0, @as(i64, @intCast(y.digits.len)) - y.point);
        const min_fraction = if (use_sig) @max(0, @as(i64, @intCast(config.min_significant)) - y.point) else @as(i64, @intCast(config.min_fraction));
        const frac_len: usize = if (config.strip and exact_fraction == 0) 0 else @intCast(@max(exact_fraction, min_fraction));
        const all = try a.alloc(u8, int_len + frac_len);
        @memset(all, '0');
        const start: usize = @intCast(@as(i64, @intCast(int_len)) - y.point);
        if (y.digits.len != 0) @memcpy(all[start..][0..y.digits.len], y.digits);
        return .{ .integer = all[0..int_len], .fraction = all[int_len..], .magnitude = y.magnitude(), .zero = y.zero() };
    }
};

test "exact decimal ties, increment rounding and precision carry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { Name, Rounding, Name, Name }{
        .{ "1234567890123456789.005", .{ .max_fraction = 2 }, "1234567890123456789", "01" },
        .{ "-1.125", .{ .max_fraction = 2, .increment = 25, .mode = .halfEven }, "1", "" },
        .{ "-1.1250000000000000001", .{ .max_fraction = 2, .increment = 25, .mode = .halfEven }, "1", "25" },
        .{ "0.0009999", .{ .min_significant = 3, .max_significant = 3 }, "0", "00100" },
        .{ "9999.9", .{ .max_fraction = 0, .increment = 5000 }, "10000", "" },
        .{ "0.001", .{ .max_fraction = 1, .mode = .expand }, "0", "1" },
    }) |row| {
        const d = try Decimal.parse(a, row[0]);
        const rounded = try d.round(a, row[1]);
        try std.testing.expectEqualStrings(row[2], rounded.integer);
        try std.testing.expectEqualStrings(row[3], rounded.fraction);
    }
}
