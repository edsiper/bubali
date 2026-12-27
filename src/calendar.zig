//! Proleptic Gregorian arithmetic. A day number is signed and based at
//! 1970-01-01. All divisions that cross the epoch use floor division.
const std = @import("std");
pub const day_ms: i64 = 86_400_000;
pub const day_ns: i128 = 86_400_000_000_000;
pub const max_ms: i64 = 100_000_000 * day_ms;
pub const max_ns: i128 = 100_000_000 * day_ns;
pub const weekdays = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
pub const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

pub fn leap(year: i64) bool {
    return @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
}

pub fn monthLength(year: i64, month: i64) i64 {
    return switch (month) {
        2 => if (leap(year)) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
}

pub fn startOfYear(year: i64) i64 {
    const y = year - 1;
    return y * 365 + @divFloor(y, 4) - @divFloor(y, 100) + @divFloor(y, 400) - 719162;
}

pub fn weekday(days: i64) i64 {
    return @mod(days + 4, 7);
}

/// Month and day are one-based and can be out of range.
pub fn dayNumber(year: i64, month: i64, day: i64) i64 {
    const y = year + @divFloor(month - 1, 12);
    const index: usize = @intCast(@mod(month - 1, 12));
    const base = [_]i64{ 0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334 };
    return startOfYear(y) + base[index] + @as(i64, @intFromBool(index >= 2 and leap(y))) + day - 1;
}

pub const Date = struct {
    year: i64 = 1970,
    month: i64 = 1,
    day: i64 = 1,

    pub fn valid(d: Date) bool {
        return d.month >= 1 and d.month <= 12 and d.day >= 1 and d.day <= monthLength(d.year, d.month);
    }

    pub fn days(d: Date) i64 {
        return dayNumber(d.year, d.month, d.day);
    }

    pub fn fromDays(n: i64) Date {
        var y = 1970 + @divFloor(n * 400, 146097);
        if (startOfYear(y) > n) y -= 1 else if (startOfYear(y + 1) <= n) y += 1;
        var left = n - startOfYear(y);
        var month: i64 = 1;
        while (left >= monthLength(y, month)) : (month += 1) left -= monthLength(y, month);
        return .{ .year = y, .month = month, .day = left + 1 };
    }

    pub fn weekdayISO(d: Date) i64 {
        return @mod(d.days() + 3, 7) + 1;
    }

    pub fn week(d: Date) struct { year: i64, number: i64 } {
        // Every ISO week belongs to the year containing its Thursday.
        const thursday = d.days() + 4 - d.weekdayISO();
        const year = fromDays(thursday).year;
        return .{ .year = year, .number = @divFloor(thursday - startOfYear(year), 7) + 1 };
    }
};

pub const Time = struct {
    hour: i64 = 0,
    minute: i64 = 0,
    second: i64 = 0,
    millisecond: i64 = 0,
    microsecond: i64 = 0,
    nanosecond: i64 = 0,

    pub fn valid(t: Time) bool {
        return t.hour >= 0 and t.hour < 24 and t.minute >= 0 and t.minute < 60 and t.second >= 0 and t.second < 60 and
            t.millisecond >= 0 and t.millisecond < 1000 and t.microsecond >= 0 and t.microsecond < 1000 and t.nanosecond >= 0 and t.nanosecond < 1000;
    }

    pub fn millis(t: Time) i64 {
        return ((t.hour * 60 + t.minute) * 60 + t.second) * 1000 + t.millisecond;
    }

    pub fn nanos(t: Time) i64 {
        return (t.millis() * 1000 + t.microsecond) * 1000 + t.nanosecond;
    }

    pub fn fromNanos(n: i128) Time {
        const v: i64 = @intCast(@mod(n, day_ns));
        return .{
            .hour = @divFloor(v, 3_600_000_000_000),
            .minute = @mod(@divFloor(v, 60_000_000_000), 60),
            .second = @mod(@divFloor(v, 1_000_000_000), 60),
            .millisecond = @mod(@divFloor(v, 1_000_000), 1000),
            .microsecond = @mod(@divFloor(v, 1000), 1000),
            .nanosecond = @mod(v, 1000),
        };
    }
};

pub const DateTime = struct {
    date: Date = .{},
    time: Time = .{},

    pub fn fromMillis(n: i64) DateTime {
        return .{ .date = Date.fromDays(@divFloor(n, day_ms)), .time = Time.fromNanos(@as(i128, n) * 1_000_000) };
    }

    pub fn fromNanos(n: i128) DateTime {
        return .{ .date = Date.fromDays(@intCast(@divFloor(n, day_ns))), .time = Time.fromNanos(n) };
    }

    pub fn millis(dt: DateTime) i64 {
        return dt.date.days() * day_ms + dt.time.millis();
    }

    pub fn nanos(dt: DateTime) i128 {
        return dt.date.days() * day_ns + dt.time.nanos();
    }
};

pub fn yearString(a: std.mem.Allocator, year: i64) ![]const u8 {
    if (year < 0 or year > 9999) return std.fmt.allocPrint(a, "{c}{d:0>6}", .{ @as(u8, if (year < 0) '-' else '+'), @abs(year) });
    return std.fmt.allocPrint(a, "{d:0>4}", .{@abs(year)});
}

test "calendar boundaries and a full leap-year cycle" {
    try std.testing.expectEqual(0, dayNumber(1970, 1, 1));
    try std.testing.expectEqual(-100000000, dayNumber(-271821, 4, 20));
    try std.testing.expectEqual(100000000, dayNumber(275760, 9, 13));
    try std.testing.expectEqual(0, dayNumber(1971, -11, 1));
    try std.testing.expectEqual(0, dayNumber(1969, 12, 32));
    for (0..146097) |i| {
        const n = @as(i64, @intCast(i)) - 750000;
        const d = Date.fromDays(n);
        try std.testing.expect(d.valid());
        try std.testing.expectEqual(n, d.days());
    }
    try std.testing.expectEqual(-1, DateTime.fromMillis(-1).millis());
    try std.testing.expectEqual(53, (Date{ .year = 2021 }).week().number);
}
