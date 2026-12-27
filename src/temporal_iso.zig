//! ISO 8601 date, time, UTC offset and RFC 9557 annotation grammar.
//! Parsing is independent of time-zone availability. Some Temporal
//! operations ignore annotations after checking their syntax.
const std = @import("std");
const cal = @import("calendar.zig");
const eq = @import("text.zig").eq;
const Name = []const u8;

pub const Goal = enum { date, time, year_month, month_day, instant, zoned, any };
pub const Parsed = struct {
    dt: cal.DateTime = .{},
    has_time: bool = false,
    short: bool = false,
    z: bool = false,
    offset: ?i128 = null,
    offset_extended: bool = false,
    zone: ?Name = null,
    calendar: ?Name = null,
};

pub const Reader = struct {
    s: Name,
    pos: usize = 0,
    pub fn peek(r: Reader) u8 {
        return if (r.pos < r.s.len) r.s[r.pos] else 0;
    }
    pub fn take(r: *Reader, c: u8) bool {
        if (r.peek() != c) return false;
        r.pos += 1;
        return true;
    }
    pub fn digit(r: Reader) bool {
        return std.ascii.isDigit(r.peek());
    }
    pub fn digits(r: *Reader, n: usize) ?i64 {
        var value: i64 = 0;
        for (0..n) |_| {
            if (!r.digit()) return null;
            value = value * 10 + (r.peek() - '0');
            r.pos += 1;
        }
        return value;
    }
    pub fn fraction(r: *Reader) ?i64 {
        if (!r.take('.') and !r.take(',')) return 0;
        if (!r.digit()) return null;
        var value: i64 = 0;
        for (0..9) |_| {
            value *= 10;
            if (r.digit()) value += r.digits(1).?;
        }
        if (r.digit()) return null;
        return value;
    }
    fn year(r: *Reader) ?i64 {
        const neg = r.take('-');
        const expanded = neg or r.take('+');
        const y = r.digits(if (expanded) 6 else 4) orelse return null;
        if (neg and y == 0) return null;
        return if (neg) -y else y;
    }
    fn date(r: *Reader, goal: Goal) ?cal.Date {
        var d = cal.Date{ .year = 1972 };
        var dashed = false;
        if (goal == .month_day) {
            if (r.take('-') and !r.take('-')) return null;
        } else {
            d.year = r.year() orelse return null;
            dashed = r.take('-');
        }
        d.month = r.digits(2) orelse return null;
        if (goal != .year_month) {
            if (r.take('-') != dashed and goal != .month_day) return null;
            d.day = r.digits(2) orelse return null;
        }
        return if (d.valid()) d else null;
    }
    fn time(r: *Reader, offset: bool, short: bool) ?cal.Time {
        var t = cal.Time{ .hour = r.digits(2) orelse return null };
        if (t.hour > 23) return null;
        const colon = r.take(':');
        if (!colon and !r.digit()) return t;
        t.minute = r.digits(2) orelse return null;
        if (t.minute > 59) return null;
        if (short or (if (colon) !r.take(':') else !r.digit())) return t;
        t.second = r.digits(2) orelse return null;
        if (!offset and t.second == 60) t.second = 59;
        if (t.second > 59) return null;
        const ns = r.fraction() orelse return null;
        t.millisecond = @divTrunc(ns, 1000000);
        t.microsecond = @mod(@divTrunc(ns, 1000), 1000);
        t.nanosecond = @mod(ns, 1000);
        return t;
    }
};

pub fn parseOffset(s: Name, short: bool) ?i64 {
    var r = Reader{ .s = s };
    const neg = r.take('-');
    if (!neg and !r.take('+')) return null;
    const time = r.time(true, short) orelse return null;
    if (r.pos != s.len) return null;
    return if (neg) -time.nanos() else time.nanos();
}

pub fn validZoneName(s: Name) bool {
    if (s.len == 0) return false;
    if (s[0] == '+' or s[0] == '-') return parseOffset(s, true) != null;
    var parts = std.mem.splitScalar(u8, s, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or (!std.ascii.isAlphabetic(part[0]) and part[0] != '_' and part[0] != '.')) return false;
        for (part) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "._+-", c) == null) return false;
    }
    return true;
}

fn annotationKey(s: Name) bool {
    if (s.len == 0 or (!std.ascii.isLower(s[0]) and s[0] != '_')) return false;
    for (s) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '_' and c != '-') return false;
    return true;
}

fn annotationValue(s: Name) bool {
    var parts = std.mem.splitScalar(u8, s, '-');
    while (parts.next()) |part| {
        if (part.len == 0) return false;
        for (part) |c| if (!std.ascii.isAlphanumeric(c)) return false;
    }
    return true;
}

fn annotations(out: *Parsed, s: Name) bool {
    var r = Reader{ .s = s };
    var first = true;
    var critical_calendar = false;
    while (r.take('[')) {
        const critical = r.take('!');
        const end = std.mem.findScalarPos(u8, s, r.pos, ']') orelse return false;
        const entry = s[r.pos..end];
        r.pos = end + 1;
        if (std.mem.findScalar(u8, entry, '=')) |i| {
            const key = entry[0..i];
            const value = entry[i + 1 ..];
            if (!annotationKey(key) or !annotationValue(value)) return false;
            if (eq(key, "u-ca")) {
                if (out.calendar == null) {
                    out.calendar = value;
                    critical_calendar = critical;
                } else if (critical_calendar or critical) return false;
            } else if (critical) return false;
        } else if (first and validZoneName(entry)) {
            out.zone = entry;
        } else return false;
        first = false;
    }
    return r.pos == s.len;
}

fn partial(s: Name, goal: Goal) ?cal.Date {
    var r = Reader{ .s = s };
    const d = r.date(goal) orelse return null;
    return if (r.pos == s.len) d else null;
}

pub fn parse(s: Name, goal: Goal) ?Parsed {
    var out = Parsed{};
    const end = std.mem.findScalar(u8, s, '[') orelse s.len;
    if (end == 0 or !annotations(&out, s[end..])) return null;
    const main = s[0..end];
    var r = Reader{ .s = main };
    const date = r.date(.date);
    if (date != null and (r.pos == end or r.peek() == 'T' or r.peek() == 't' or r.peek() == ' ')) {
        out.dt.date = date.?;
        if (r.pos < end) {
            r.pos += 1;
            out.has_time = true;
        } else if (goal == .time or goal == .instant) return null;
    } else {
        const md = partial(main, .month_day);
        const ym = partial(main, .year_month);
        if ((goal == .month_day or goal == .any) and md != null) {
            out.dt.date = md.?;
            out.short = true;
            return out;
        }
        if ((goal == .year_month or goal == .any) and ym != null) {
            out.dt.date = ym.?;
            out.short = true;
            return out;
        }
        if (goal != .time and goal != .any) return null;
        r.pos = 0;
        if (!r.take('T') and !r.take('t') and (md != null or ym != null)) return null;
        out.has_time = true;
    }
    if (out.has_time) {
        out.dt.time = r.time(false, false) orelse return null;
        if (r.take('Z') or r.take('z')) {
            if (goal != .instant and goal != .zoned and goal != .any) return null;
            out.z = true;
        } else if (r.pos < end) {
            out.offset = parseOffset(main[r.pos..], false) orelse return null;
            out.offset_extended = parseOffset(main[r.pos..], true) == null;
            r.pos = end;
        }
    }
    if (r.pos != end or (goal == .instant and !out.z and out.offset == null) or (goal == .zoned and out.zone == null)) return null;
    return out;
}

test "ISO dates, leap seconds, signed offsets, annotations and ambiguous times" {
    const p = parse("-000001-11-08T125960,123456789-013045.25[!Etc/GMT][u-ca=iso8601]", .instant).?;
    try std.testing.expectEqual(-1, p.dt.date.year);
    try std.testing.expectEqual(59, p.dt.time.second);
    try std.testing.expectEqual(789, p.dt.time.nanosecond);
    try std.testing.expectEqual(-5445250000000, p.offset.?);
    try std.testing.expectEqualStrings("Etc/GMT", p.zone.?);
    try std.testing.expect(parse("2023-02-29", .date) == null);
    try std.testing.expect(parse("200001-01T15", .date) == null);
    try std.testing.expect(parse("20000101T15:1020", .date) == null);
    try std.testing.expect(parse("1970-01-01T00Z[!unknown=yes]", .instant) == null);
    try std.testing.expect(parse("2021-12", .time) == null);
    try std.testing.expect(parse("T2021-12", .time) != null);
    try std.testing.expect(parse("0230", .time) != null);
}
