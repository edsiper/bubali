//! Calendar arithmetic. An ISO date is the interchange format for all
//! calendar systems. Month numbers are ordinals within the year, while
//! month codes identify the same month across years with leap months.
const std = @import("std");
const cal = @import("calendar.zig");
const Calendar = @import("temporal_types.zig").Calendar;
const Name = []const u8;
const eq = @import("text.zig").eq;
const iso = cal.Date;

pub const Code = struct {
    number: i64,
    leap: bool = false,
    pub fn valid(code: Code, c: Calendar) bool {
        if (code.number < 1 or code.number > 13) return false;
        if (code.leap) return if (c == .hebrew) code.number == 5 else east(c) and code.number <= 12;
        return code.number <= 12 or thirteen(c);
    }
    pub fn ordinal(code: Code, c: Calendar, y: i64, constrain: bool) ?i64 {
        if (!code.valid(c)) return null;
        const extra = leapMonth(c, y);
        if (code.leap) {
            if (extra == code.number + 1) return extra;
            if (!constrain) return null;
            if (c == .hebrew) return 6;
        }
        return code.number + @as(i64, @intFromBool(extra != 0 and code.number >= extra));
    }
    pub fn rank(code: Code) i64 {
        return code.number * 2 + @as(i64, @intFromBool(code.leap));
    }
    pub fn format(code: Code, a: std.mem.Allocator) !Name {
        return std.fmt.allocPrint(a, "M{d:0>2}{s}", .{ @abs(code.number), if (code.leap) "L" else "" });
    }
};

pub const Parts = struct {
    year: i64,
    month: i64,
    day: i64,

    pub fn code(p: Parts, c: Calendar) Code {
        const extra = leapMonth(c, p.year);
        return .{ .number = if (extra != 0 and p.month >= extra) p.month - 1 else p.month, .leap = extra == p.month };
    }
    pub fn days(p: Parts, c: Calendar) i64 {
        var n = start(c, p.year) + p.day - 1;
        var m: i64 = 1;
        while (m < p.month) : (m += 1) n += length(c, p.year, m);
        return n;
    }
    pub fn date(p: Parts, c: Calendar) iso {
        return iso.fromDays(p.days(c));
    }
    pub fn era(p: Parts, c: Calendar) ?Era {
        const y = p.year;
        if (!hasEra(c)) return null;
        if (c == .japanese) {
            const n = p.days(c);
            for (japanese) |item| if (n >= item.start) return .{ .name = item.name, .year = y - item.offset };
        }
        if (c == .ethiopic and y <= 0) return .{ .name = "aa", .year = y + 5500 };
        const pair = eras(c);
        if (pair.before != null and y <= 0) return .{ .name = pair.before.?, .year = 1 - y };
        return .{ .name = pair.name, .year = y };
    }
    pub fn move(p: Parts, c: Calendar, years: i128, months: i128, constrain: bool) ?Parts {
        const y0 = p.year + years;
        if (@abs(y0) > 1000000 or @abs(months) > 20000000) return null;
        const year: i64 = @intCast(y0);
        const month = p.code(c).ordinal(c, year, constrain) orelse return null;
        const index = monthsBefore(c, year) + month - 1 + months;
        if (index < monthsBefore(c, -1000000) or index >= monthsBefore(c, 1000001)) return null;
        const y = yearFor(c, @intCast(index), true);
        const m: i64 = @intCast(index - monthsBefore(c, y) + 1);
        const max = length(c, y, m);
        if (!constrain and p.day > max) return null;
        return .{ .year = y, .month = m, .day = @min(p.day, max) };
    }
};

pub const Era = struct { name: Name, year: i64 };
const japanese = [_]struct { name: Name, start: i64, offset: i64 }{
    .{ .name = "reiwa", .start = cal.dayNumber(2019, 5, 1), .offset = 2018 },
    .{ .name = "heisei", .start = cal.dayNumber(1989, 1, 8), .offset = 1988 },
    .{ .name = "showa", .start = cal.dayNumber(1926, 12, 25), .offset = 1925 },
    .{ .name = "taisho", .start = cal.dayNumber(1912, 7, 30), .offset = 1911 },
    .{ .name = "meiji", .start = cal.dayNumber(1873, 1, 1), .offset = 1867 },
};

pub fn hasEra(c: Calendar) bool {
    return c != .iso8601 and !east(c);
}
fn eras(c: Calendar) struct { name: Name, before: ?Name = null } {
    return switch (c) {
        .buddhist => .{ .name = "be" },
        .coptic, .ethiopic, .hebrew => .{ .name = "am" },
        .ethioaa => .{ .name = "aa" },
        .gregory, .japanese => .{ .name = "ce", .before = "bce" },
        .roc => .{ .name = "roc", .before = "broc" },
        .indian => .{ .name = "shaka" },
        .persian => .{ .name = "ap" },
        .@"islamic-civil", .@"islamic-tbla", .@"islamic-umalqura" => .{ .name = "ah", .before = "bh" },
        else => unreachable,
    };
}

pub fn arithmeticYear(c: Calendar, name: Name, y: i64) ?i64 {
    if (!hasEra(c)) return null;
    const pair = eras(c);
    if (eq(name, pair.name)) return y;
    if (pair.before != null and eq(name, pair.before.?)) return 1 - y;
    if (c == .gregory or c == .japanese) {
        if (eq(name, "ad")) return y;
        if (eq(name, "bc")) return 1 - y;
    }
    if (c == .ethiopic and eq(name, "aa")) return y - 5500;
    if (c == .japanese) for (japanese) |item| {
        if (eq(name, item.name)) return y + item.offset;
    };
    return null;
}

fn east(c: Calendar) bool {
    return c == .chinese or c == .dangi;
}
fn thirteen(c: Calendar) bool {
    return c == .coptic or c == .ethiopic or c == .ethioaa;
}
pub fn gregorian(c: Calendar) bool {
    return switch (c) {
        .iso8601, .gregory, .japanese, .roc, .buddhist => true,
        else => false,
    };
}

const Lunar = struct {
    first: i64,
    month_mask: u16,
    leap: i64,
    prior: i64,

    fn entry(c: Calendar, year: i64) Lunar {
        const bytes: Name = switch (c) {
            .chinese => @embedFile("unicode/china.bin"),
            .dangi => @embedFile("unicode/korea.bin"),
            .@"islamic-umalqura" => @embedFile("unicode/ummalqura.bin"),
            else => unreachable,
        };
        const base: i64 = if (c == .@"islamic-umalqura") 1300 else 1900;
        const offset: usize = @intCast((year - base) * 9);
        const row = bytes[offset..][0..9];
        return .{
            .first = cal.dayNumber(std.mem.readInt(u16, row[0..2], .little), row[2], row[3]),
            .month_mask = std.mem.readInt(u16, row[4..6], .little),
            .leap = row[6],
            .prior = std.mem.readInt(u16, row[7..9], .little),
        };
    }
    fn month(l: Lunar, m: i64) i64 {
        return 29 + @as(i64, (l.month_mask >> @intCast(m - 1)) & 1);
    }

    // Outside the table use the nearest complete 19-year cycle. This
    // approximation keeps adjacent years contiguous on both boundaries.
    fn eastAsian(c: Calendar, y: i64) Lunar {
        if (y >= 1900 and y <= 2102) return entry(c, y);
        const anchor: i64 = if (y < 1900) 1900 else 2083;
        const first = entry(c, anchor);
        const next = entry(c, anchor + 19);
        const cycles = @divFloor(y - anchor, 19);
        var data = entry(c, anchor + @mod(y - anchor, 19));
        const base = if (y < 1900) first else blk: {
            var last = entry(c, 2102);
            const size: i64 = if (last.leap == 0) 12 else 13;
            var i: i64 = 1;
            while (i <= size) : (i += 1) last.first += last.month(i);
            last.prior += size;
            break :blk last;
        };
        if (y > 2102) data = entry(c, anchor + @mod(y - 2103, 19));
        const n = if (y < 1900) cycles else @divFloor(y - 2103, 19);
        data.first += base.first - first.first + n * (next.first - first.first);
        data.prior += base.prior - first.prior + n * (next.prior - first.prior);
        return data;
    }
};

fn hebrewNewYear(y: i64) i64 {
    // A mean lunation of 29 days, 12 hours and 793 parts (1080 parts
    // per hour). Postpone the new year away from Sun, Wed and Fri.
    const months = @divFloor(235 * y - 234, 19);
    const day = 29 * months + @divFloor(12084 + 13753 * months, 25920);
    return day + @as(i64, @intFromBool(@mod(3 * (day + 1), 7) < 3));
}

pub fn start(c: Calendar, y: i64) i64 {
    return switch (c) {
        .iso8601, .gregory, .japanese => cal.startOfYear(y),
        .buddhist => cal.startOfYear(y - 543),
        .roc => cal.startOfYear(y + 1911),
        .indian => cal.dayNumber(y + 78, 3, if (cal.leap(y + 78)) 21 else 22),
        .persian => -492268 + 365 * (y - 1) + @divFloor(8 * y + 21, 33),
        .coptic => -615558 + 365 * (y - 1) + @divFloor(y, 4),
        .ethiopic => -716367 + 365 * (y - 1) + @divFloor(y, 4),
        .ethioaa => start(.ethiopic, y - 5500),
        .@"islamic-umalqura" => if (y >= 1300 and y <= 1600) Lunar.entry(c, y).first else start(.@"islamic-civil", y),
        .@"islamic-civil", .@"islamic-tbla" => -492148 - @as(i64, @intFromBool(c == .@"islamic-tbla")) + (y - 1) * 354 + @divFloor(11 * y + 3, 30),
        .chinese, .dangi => Lunar.eastAsian(c, y).first,
        .hebrew => blk: {
            const now = hebrewNewYear(y);
            const delay: i64 = if (hebrewNewYear(y + 1) - now == 356) 2 else if (now - hebrewNewYear(y - 1) == 382) 1 else 0;
            break :blk -2092590 + now + delay;
        },
    };
}
pub fn leapMonth(c: Calendar, y: i64) i64 {
    if (c == .hebrew) return if (@mod(7 * y + 1, 19) < 7) 6 else 0;
    if (east(c)) return Lunar.eastAsian(c, y).leap;
    return 0;
}
pub fn count(c: Calendar, y: i64) i64 {
    return if (thirteen(c) or leapMonth(c, y) != 0) 13 else 12;
}
pub fn monthsBefore(c: Calendar, y: i64) i64 {
    if (east(c)) return Lunar.eastAsian(c, y).prior;
    if (c == .hebrew) return @divFloor(235 * y - 234, 19);
    return y * count(c, y);
}
pub fn daysInYear(c: Calendar, y: i64) i64 {
    return start(c, y + 1) - start(c, y);
}
pub fn leap(c: Calendar, y: i64) bool {
    if (c == .hebrew or east(c)) return count(c, y) == 13;
    return switch (daysInYear(c, y)) {
        366, 355 => true,
        else => false,
    };
}

pub fn length(c: Calendar, y: i64, m: i64) i64 {
    if (gregorian(c)) return cal.monthLength(if (c == .buddhist) y - 543 else if (c == .roc) y + 1911 else y, m);
    if (thirteen(c)) return if (m == 13) daysInYear(c, y) - 360 else 30;
    if (east(c)) return Lunar.eastAsian(c, y).month(m);
    return switch (c) {
        .indian => if (m == 1) daysInYear(c, y) - 335 else if (m <= 6) @as(i64, 31) else 30,
        .persian => if (m <= 6) @as(i64, 31) else if (m == 12) daysInYear(c, y) - 336 else 30,
        .@"islamic-umalqura" => if (y >= 1300 and y <= 1600) Lunar.entry(c, y).month(m) else length(.@"islamic-civil", y, m),
        .@"islamic-civil", .@"islamic-tbla" => if (m == 12) daysInYear(c, y) - 325 else 29 + @mod(m, 2),
        .hebrew => blk: {
            const code = (Parts{ .year = y, .month = m, .day = 1 }).code(c);
            if (code.leap) return 30;
            break :blk switch (code.number) {
                1, 5, 7, 9, 11 => 30,
                2 => if (@mod(daysInYear(c, y), 10) == 5) @as(i64, 30) else 29,
                3 => if (@mod(daysInYear(c, y), 10) == 3) @as(i64, 29) else 30,
                else => 29,
            };
        },
        else => unreachable,
    };
}

fn yearFor(c: Calendar, n: i64, months: bool) i64 {
    var lo: i64 = -1000000;
    var hi: i64 = 1000001;
    while (lo + 1 < hi) {
        const mid = lo + @divFloor(hi - lo, 2);
        const base = if (months) monthsBefore(c, mid) else start(c, mid);
        if (base <= n) lo = mid else hi = mid;
    }
    return lo;
}
pub fn parts(c: Calendar, d: iso) Parts {
    if (gregorian(c)) return .{ .year = if (c == .buddhist) d.year + 543 else if (c == .roc) d.year - 1911 else d.year, .month = d.month, .day = d.day };
    const n = d.days();
    const y = yearFor(c, n, false);
    var left = n - start(c, y);
    var m: i64 = 1;
    while (m < count(c, y)) : (m += 1) {
        const len = length(c, y, m);
        if (left < len) break;
        left -= len;
    }
    return .{ .year = y, .month = m, .day = left + 1 };
}

test "calendar month lengths, year boundaries and ordinals form contiguous years" {
    for (std.meta.tags(Calendar)) |c| {
        var year: i64 = if (c == .hebrew) 5000 else 1100;
        const end = year + 1150;
        while (year < end) : (year += 1) {
            var days: i64 = 0;
            var m: i64 = 1;
            while (m <= count(c, year)) : (m += 1) {
                const p = Parts{ .year = year, .month = m, .day = 1 };
                try std.testing.expectEqual(m, p.code(c).ordinal(c, year, false).?);
                days += length(c, year, m);
            }
            if (days != daysInYear(c, year)) std.debug.print("{t} {d}\n", .{ c, year });
            try std.testing.expectEqual(daysInYear(c, year), days);
            try std.testing.expectEqual(count(c, year), monthsBefore(c, year + 1) - monthsBefore(c, year));
        }
        for ([_]i64{ -100000001, -1234567, 0, 23450, 100000000 }) |day| {
            const p = parts(c, iso.fromDays(day));
            try std.testing.expect(p.day >= 1 and p.day <= length(c, p.year, p.month));
            try std.testing.expectEqual(day, p.days(c));
        }
    }
}

test "calendars agree on day numbers and imperial eras" {
    try std.testing.expectEqual(Parts{ .year = 5784, .month = 1, .day = 1 }, parts(.hebrew, .{ .year = 2023, .month = 9, .day = 16 }));
    try std.testing.expectEqual(Parts{ .year = 1403, .month = 1, .day = 1 }, parts(.persian, .{ .year = 2024, .month = 3, .day = 20 }));
    try std.testing.expectEqual(Parts{ .year = 2024, .month = 1, .day = 1 }, parts(.chinese, .{ .year = 2024, .month = 2, .day = 10 }));
    const p = parts(.japanese, .{ .year = 2019, .month = 5, .day = 1 });
    try std.testing.expectEqualStrings("reiwa", p.era(.japanese).?.name);
    try std.testing.expectEqual(1, p.era(.japanese).?.year);
}

// Search the standardized ISO reference period backwards. A small
// number of East Asian leap months have their reference after 1972.
pub fn referenceDate(c: Calendar, code: Code, day: i64, constrain: bool) ?iso {
    if (!code.valid(c) or day < 1) return null;
    if (c == .iso8601) {
        const limit = cal.monthLength(1972, code.number);
        if (!constrain and day > limit) return null;
        return .{ .year = 1972, .month = code.number, .day = @min(day, limit) };
    }
    if (east(c) and code.leap and day <= 29) {
        const year: i64 = switch (code.number) {
            9 => 2014,
            10 => 1984,
            11 => 2033,
            else => 0,
        };
        if (year != 0) {
            const month = code.ordinal(c, year, false) orelse return null;
            return (Parts{ .year = year, .month = month, .day = day }).date(c);
        }
    }
    const end = cal.dayNumber(1972, 12, 31);
    const initial = parts(c, .{ .year = 1972, .month = 12, .day = 31 }).year;
    var best: ?iso = null;
    var max: i64 = 0;
    var y = initial;
    while (start(c, y + 1) > cal.dayNumber(1900, 1, 1)) : (y -= 1) {
        const month = code.ordinal(c, y, false) orelse continue;
        const limit = length(c, y, month);
        const value = Parts{ .year = y, .month = month, .day = @min(day, limit) };
        const n = value.days(c);
        if (n > end or n < cal.dayNumber(1900, 1, 1)) continue;
        if (day <= limit) return iso.fromDays(n);
        if (limit > max) {
            best = iso.fromDays(n);
            max = limit;
        }
    }
    if (!constrain) return null;
    if (east(c) and code.leap) {
        if (day > 30) return referenceDate(c, code, 30, true);
        return referenceDate(c, .{ .number = code.number }, day, true);
    }
    return best;
}
