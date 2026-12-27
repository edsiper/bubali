//! Exact units, signed rounding, and ISO duration arithmetic shared by
//! Temporal classes. All intermediate counts of nanoseconds fit in i128.
const std = @import("std");
const eq = @import("text.zig").eq;
const cal = @import("calendar.zig");
const iso = @import("temporal_iso.zig");
const Name = []const u8;
pub const second_ns: i128 = 1_000_000_000;
pub const minute_ns = 60 * second_ns;
pub const hour_ns = 60 * minute_ns;
pub const max_duration_ns: i128 = (1 << 53) * second_ns - 1;

pub const Unit = enum(u8) {
    year,
    month,
    week,
    day,
    hour,
    minute,
    second,
    millisecond,
    microsecond,
    nanosecond,

    pub const names = [_]Name{ "years", "months", "weeks", "days", "hours", "minutes", "seconds", "milliseconds", "microseconds", "nanoseconds" };
    pub fn index(u: Unit) usize {
        return @backingInt(u);
    }
    pub fn at(i: usize) Unit {
        return @fromBackingInt(@as(u8, @intCast(i)));
    }
    pub fn larger(u: Unit, v: Unit) Unit {
        return if (u.index() < v.index()) u else v;
    }
    pub fn parse(s: Name) ?Unit {
        for (names, 0..) |name, i| if (eq(s, name) or eq(s, name[0 .. name.len - 1])) return at(i);
        return null;
    }
    pub fn length(u: Unit) i128 {
        return switch (u) {
            .week => cal.day_ns * 7,
            .day => cal.day_ns,
            .hour => hour_ns,
            .minute => minute_ns,
            .second => second_ns,
            .millisecond => 1000000,
            .microsecond => 1000,
            .nanosecond => 1,
            .year, .month => unreachable,
        };
    }
    pub fn radix(u: Unit) ?i128 {
        return switch (u) {
            .hour => 24,
            .minute, .second => 60,
            .millisecond, .microsecond, .nanosecond => 1000,
            else => null,
        };
    }
};

pub const Mode = enum {
    ceil,
    floor,
    expand,
    trunc,
    halfCeil,
    halfFloor,
    halfExpand,
    halfTrunc,
    halfEven,
    pub fn negate(m: Mode) Mode {
        return switch (m) {
            .ceil => .floor,
            .floor => .ceil,
            .halfCeil => .halfFloor,
            .halfFloor => .halfCeil,
            else => m,
        };
    }
    /// r1 is the floor of the exact quotient. Ties are decided without
    /// converting to binary64, even for sub-nanosecond differences.
    pub fn up(m: Mode, r1: i128, rem: i128, step: i128, as_positive: bool) bool {
        if (rem == 0) return false;
        const negative = r1 < 0 and !as_positive;
        switch (m) {
            .ceil => return true,
            .floor => return false,
            .trunc => return negative,
            .expand => return !negative,
            else => {},
        }
        if (rem * 2 != step) return rem * 2 > step;
        return switch (m) {
            .halfCeil => true,
            .halfFloor => false,
            .halfExpand => !negative,
            .halfTrunc => negative,
            .halfEven => @mod(r1, 2) == 1,
            else => unreachable,
        };
    }
    pub fn round(m: Mode, n: i128, step: i128, as_positive: bool) i128 {
        const q = @divFloor(n, step);
        const rem = @mod(n, step);
        return n - rem + if (m.up(q, rem, step, as_positive)) step else @as(i128, 0);
    }
};

pub const Duration = struct {
    fields: [10]i128 = @splat(0),
    pub fn get(d: Duration, u: Unit) i128 {
        return d.fields[u.index()];
    }
    pub fn set(d: *Duration, u: Unit, x: i128) void {
        d.fields[u.index()] = x;
    }
    pub fn sign(d: Duration) i128 {
        for (d.fields) |n| if (n != 0) return if (n > 0) 1 else -1;
        return 0;
    }
    pub fn largest(d: Duration) Unit {
        for (d.fields, 0..) |x, i| if (x != 0) return Unit.at(i);
        return .nanosecond;
    }
    pub fn negative(d: Duration) Duration {
        var result = d;
        for (&result.fields) |*n| n.* = -n.*;
        return result;
    }
    pub fn time(d: Duration, include_days: bool) i128 {
        var n: i128 = 0;
        for (if (include_days) @as(usize, 3) else 4..10) |i| n += d.fields[i] * Unit.at(i).length();
        return n;
    }
    pub fn valid(d: Duration) bool {
        const s = d.sign();
        for (d.fields, 0..) |n, i| {
            if (n * s < 0) return false;
            if (i < 3) {
                if (@abs(n) >= 1 << 32) return false;
            } else if (@abs(n) > @as(u128, @intCast(@divTrunc(max_duration_ns, Unit.at(i).length())))) return false;
        }
        return @abs(d.time(true)) <= max_duration_ns;
    }
    pub fn normalize(d: *Duration) bool {
        // Each stored field has the precision of an ECMAScript Number.
        for (d.fields[7..]) |*n| {
            if (@abs(n.*) > 1 << 96) return false;
            n.* = @intFromFloat(@as(f64, @floatFromInt(n.*)));
        }
        return d.valid();
    }
    pub fn balance(ns: i128, largest_unit: Unit) Duration {
        var d = Duration{};
        var rest = ns;
        for (@max(largest_unit.index(), 3)..10) |i| {
            const length = Unit.at(i).length();
            d.fields[i] = @divTrunc(rest, length);
            rest = @rem(rest, length);
        }
        return d;
    }
    pub fn parse(s: Name) ?Duration {
        var r = iso.Reader{ .s = s };
        const neg = r.take('-');
        if (!neg) _ = r.take('+');
        if (!r.take('P') and !r.take('p')) return null;
        var d = Duration{};
        var next: usize = 0;
        var t = false;
        var seen = false;
        while (r.pos < s.len) {
            if (!t and (r.take('T') or r.take('t'))) {
                t = true;
                next = 4;
            }
            if (!r.digit()) return null;
            var n: i128 = 0;
            while (r.digit()) {
                n = n * 10 + r.digits(1).?;
                if (n > max_duration_ns) return null;
            }
            const fractional = r.peek() == '.' or r.peek() == ',';
            if (fractional and !t) return null;
            const fraction = r.fraction() orelse return null;
            const i: usize = switch (std.ascii.toUpper(r.peek())) {
                'Y' => 0,
                'M' => if (t) @as(usize, 5) else 1,
                'W' => 2,
                'D' => 3,
                'H' => 4,
                'S' => 6,
                else => return null,
            };
            r.pos += 1;
            if (i < next or t != (i >= 4)) return null;
            seen = true;
            next = i + 1;
            d.fields[i] = n;
            if (fractional) {
                if (r.pos != s.len) return null;
                const ns = @as(i128, fraction) * @divTrunc(Unit.at(i).length(), second_ns);
                const extra = balance(ns, Unit.at(i + 1));
                @memcpy(d.fields[i + 1 ..], extra.fields[i + 1 ..]);
            }
        }
        if (!seen or !d.valid()) return null;
        return if (neg) d.negative() else d;
    }
};

pub fn power10(n: usize) i128 {
    var x: i128 = 1;
    for (0..n) |_| x *= 10;
    return x;
}

test "duration grammar and bound at two to the 53 seconds" {
    const d = Duration.parse("-P2Y3M4W5DT2.123456789H").?;
    try std.testing.expectEqual(-2, d.get(.year));
    try std.testing.expectEqual(-3, d.get(.month));
    try std.testing.expectEqual(-7644444440400, d.time(false));
    try std.testing.expect(Duration.parse("P2MT") == null);
    try std.testing.expect(Duration.parse("PT1.00H2M") == null);
    try std.testing.expect(Duration.parse("PT9007199254740992S") == null);
    try std.testing.expectEqual(max_duration_ns, Duration.parse("PT9007199254740991.999999999S").?.time(true));
}

test "signed rounding and timeline rounding are distinct before the epoch" {
    const half: Mode = .halfEven;
    try std.testing.expectEqual(-4, half.round(-3, 2, false));
    try std.testing.expectEqual(-4, half.round(-5, 2, false));
    const trunc: Mode = .trunc;
    try std.testing.expectEqual(0, trunc.round(-1, 10, false));
    try std.testing.expectEqual(-10, trunc.round(-1, 10, true));
}
