//! Read TZif transition data without libc. Host and embedding code choose
//! the time zone. When zoneinfo is unavailable the default zone is UTC.
const std = @import("std");
const cal = @import("calendar.zig");
const text = @import("text.zig");
const Name = []const u8;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Offset = struct {
    seconds: i64 = 0,
    name: Name = "UTC",
    dst: bool = false,

    pub fn display(o: Offset) Name {
        const names = [_]struct { Name, Name }{
            .{ "UTC", "Coordinated Universal Time" },     .{ "GMT", "Greenwich Mean Time" },
            .{ "CST", "Central Standard Time" },          .{ "CDT", "Central Daylight Time" },
            .{ "EST", "Eastern Standard Time" },          .{ "EDT", "Eastern Daylight Time" },
            .{ "PST", "Pacific Standard Time" },          .{ "PDT", "Pacific Daylight Time" },
            .{ "MST", "Mountain Standard Time" },         .{ "MDT", "Mountain Daylight Time" },
            .{ "CET", "Central European Standard Time" }, .{ "CEST", "Central European Summer Time" },
            .{ "JST", "Japan Standard Time" },
        };
        for (names) |e| if (text.eq(o.name, e[0])) return e[1];
        return o.name;
    }
};

const Rule = struct {
    month: i64,
    week: i64,
    day: i64,
    seconds: i64 = 7200,

    fn transition(r: Rule, year: i64, prev: Offset) i64 {
        const start = cal.dayNumber(year, r.month, 1);
        var date = 1 + @mod(r.day - cal.weekday(start), 7) + 7 * (r.week - 1);
        if (date > cal.monthLength(year, r.month)) date -= 7;
        return (start + date - 1) * 86400 + r.seconds - prev.seconds;
    }
};

const Tail = struct {
    winter: Offset,
    summer: Offset,
    start: Rule,
    end: Rule,

    fn offset(t: Tail, seconds: i64) Offset {
        const y = cal.Date.fromDays(@divFloor(seconds, 86400)).year;
        const start = t.start.transition(y, t.winter);
        const end = t.end.transition(y, t.summer);
        const summer = if (start < end) seconds >= start and seconds < end else seconds >= start or seconds < end;
        return if (summer) t.summer else t.winter;
    }
};

const Posix = struct {
    s: Name,
    i: usize = 0,
    fn take(p: *Posix, c: u8) bool {
        if (p.i >= p.s.len or p.s[p.i] != c) return false;
        p.i += 1;
        return true;
    }
    fn name(p: *Posix) ?Name {
        const quoted = p.take('<');
        const start = p.i;
        while (p.i < p.s.len and if (quoted) p.s[p.i] != '>' else std.ascii.isAlphabetic(p.s[p.i])) p.i += 1;
        const value = p.s[start..p.i];
        if (value.len == 0 or (quoted and !p.take('>'))) return null;
        return value;
    }
    fn number(p: *Posix) ?i64 {
        const start = p.i;
        while (p.i < p.s.len and std.ascii.isDigit(p.s[p.i])) p.i += 1;
        if (p.i == start or p.i - start > 3) return null;
        return std.fmt.parseInt(i64, p.s[start..p.i], 10) catch null;
    }
    fn time(p: *Posix) ?i64 {
        const neg = p.take('-');
        if (!neg) _ = p.take('+');
        const hours = p.number() orelse return null;
        const minutes = if (p.take(':')) p.number() orelse return null else 0;
        const seconds = if (p.take(':')) p.number() orelse return null else 0;
        const value = hours * 3600 + minutes * 60 + seconds;
        return if (neg) -value else value;
    }
    fn rule(p: *Posix) ?Rule {
        if (!p.take('M')) return null;
        const month = p.number() orelse return null;
        if (!p.take('.')) return null;
        const week = p.number() orelse return null;
        if (!p.take('.')) return null;
        const day = p.number() orelse return null;
        if (month < 1 or month > 12 or week < 1 or week > 5 or day > 6) return null;
        const seconds = if (p.take('/')) p.time() orelse return null else 7200;
        return .{ .month = month, .week = week, .day = day, .seconds = seconds };
    }
    fn parse(s: Name) ?Tail {
        var p = Posix{ .s = s };
        const standard_name = p.name() orelse return null;
        const standard = -(p.time() orelse return null);
        const dst_name = p.name() orelse return null;
        const dst = if (p.i < s.len and s[p.i] != ',') -(p.time() orelse return null) else standard + 3600;
        if (!p.take(',')) return null;
        const start = p.rule() orelse return null;
        if (!p.take(',')) return null;
        const end = p.rule() orelse return null;
        return .{ .winter = .{ .seconds = standard, .name = standard_name }, .summer = .{ .seconds = dst, .name = dst_name, .dst = true }, .start = start, .end = end };
    }
};

fn int(comptime T: type, s: Name, i: usize) T {
    return std.mem.readInt(T, s[i..][0..@sizeOf(T)], .big);
}

const Header = struct {
    width: usize,
    size: usize,
    count: usize,
    types: usize,
    chars: usize,

    fn read(s: Name, width: usize) ?Header {
        if (s.len < 44 or !text.eq(s[0..4], "TZif")) return null;
        var fields: [6]usize = undefined;
        for (&fields, 0..) |*field, i| {
            field.* = int(u32, s, 20 + i * 4);
            if (field.* > 1_000_000) return null;
        }
        const ut, const standard, const leap, const times, const types, const chars = fields;
        const size = 44 + times * (width + 1) + types * 6 + chars + leap * (width + 4) + standard + ut;
        if (size > s.len or types == 0 or types > 256) return null;
        return .{ .width = width, .size = size, .count = times, .types = types, .chars = chars };
    }
};

pub const Disambiguation = enum { compatible, earlier, later, reject };

pub const Zone = struct {
    id: Name = "UTC",
    primary: Name = "",

    records: Name = "",
    indices: Name = "",
    offsets: []const Offset = &.{},
    fallback: Offset = .{},
    width: usize = 8,
    tail: ?Tail = null,

    pub fn canonical(z: Zone) Name {
        return if (z.primary.len == 0) z.id else z.primary;
    }

    pub fn load(a: Allocator, io: Io, id: ?Name) ?Zone {
        if (id) |value| {
            if (value.len == 0 or text.eq(value, "UTC") or text.eq(value, "Etc/UTC") or text.eq(value, "GMT") or text.eq(value, "UTC0")) return .{};
            if (value.len > 256 or value[0] == '/' or std.mem.find(u8, value, "..") != null) return null;
            for (value) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "/_.-+", c) == null) return null;
        }
        const file = if (id) |value| std.mem.concat(a, u8, &.{ "/usr/share/zoneinfo/", value }) catch return null else "/etc/localtime";
        const data = Io.Dir.cwd().readFileAlloc(io, file, a, .limited(4 * 1024 * 1024)) catch return null;
        const first = Header.read(data, 4) orelse return null;
        const modern = data[4] >= '2';
        const s = if (modern) data[first.size..] else data;
        const h = if (modern) Header.read(s, 8) orelse return null else first;
        const records = s[44..][0 .. h.count * h.width];
        const indices = s[44 + records.len ..][0..h.count];
        const info = s[44 + records.len + h.count ..];
        const chars = info[h.types * 6 ..][0..h.chars];
        for (indices) |i| if (i >= h.types) return null;
        const offsets = a.alloc(Offset, h.types) catch return null;
        for (offsets, 0..) |*o, i| {
            const index = info[i * 6 + 5];
            if (index >= chars.len) return null;
            o.* = .{ .seconds = int(i32, info, 6 * i), .dst = info[i * 6 + 4] != 0, .name = std.mem.sliceTo(chars[index..], 0) };
        }
        return .{
            .id = id orelse localIdentifier(a, io),
            .records = records,
            .indices = indices,
            .width = h.width,
            .offsets = offsets,
            .fallback = offsets[0],
            .tail = Posix.parse(std.mem.trim(u8, s[h.size..], "\r\n")),
        };
    }

    fn localIdentifier(a: Allocator, io: Io) Name {
        const path = Io.Dir.realPathFileAbsoluteAlloc(io, "/etc/localtime", a) catch return "UTC";
        const prefix = "/usr/share/zoneinfo/";
        return if (std.mem.startsWith(u8, path, prefix)) path[prefix.len..] else "UTC";
    }

    fn transition(z: Zone, i: usize) i64 {
        return if (z.width == 4) int(i32, z.records, i * 4) else int(i64, z.records, i * 8);
    }

    fn upperBound(z: Zone, seconds: i64) usize {
        var lo: usize = 0;
        var hi = z.indices.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (z.transition(mid) <= seconds) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    pub fn offset(z: Zone, seconds: i64) Offset {
        const index = z.upperBound(seconds);
        if (index == z.indices.len) {
            if (z.tail) |future| return future.offset(seconds);
        }
        if (index == 0) return z.fallback;
        return z.offsets[z.indices[index - 1]];
    }

    pub fn adjacent(z: Zone, seconds: i64, later: bool) ?i64 {
        const index = z.upperBound(if (later) seconds else seconds - 1);
        var answer: ?i64 = null;
        if (later and index < z.indices.len) answer = z.transition(index);
        if (!later and index > 0) answer = z.transition(index - 1);
        if (z.tail) |tail| {
            const y = cal.Date.fromDays(@divFloor(seconds, 86400)).year;
            for ([_]i64{ y - 1, y, y + 1 }) |year| {
                for ([_]i64{ tail.start.transition(year, tail.winter), tail.end.transition(year, tail.summer) }) |candidate| {
                    if (z.indices.len > 0 and candidate <= z.transition(z.indices.len - 1)) continue;
                    if (later) {
                        if (candidate > seconds and (answer == null or candidate < answer.?)) answer = candidate;
                    } else if (candidate < seconds and (answer == null or candidate > answer.?)) answer = candidate;
                }
            }
        }
        return answer;
    }

    /// For a fold, choose the earlier instant by default. For a gap, use
    /// the offset before the transition, moving the wall time forward.
    pub fn resolve(z: Zone, local: i64, mode: Disambiguation) ?i64 {
        const before = z.offset(local - 2 * 86400).seconds;
        const after = z.offset(local + 2 * 86400).seconds;
        if (before == after) return local - before;
        const a = local - before;
        const b = local - after;
        const a_valid = z.offset(a).seconds == before;
        const b_valid = z.offset(b).seconds == after;
        if (a_valid != b_valid) return if (a_valid) a else b;
        return switch (mode) {
            .reject => null,
            .compatible => a,
            .earlier => @min(a, b),
            .later => @max(a, b),
        };
    }
};

test "recurring transitions resolve spring gaps and autumn folds" {
    const z = Zone{ .tail = Posix.parse("EST5EDT,M3.2.0,M11.1.0").? };
    const spring = cal.dayNumber(2020, 3, 8) * 86400 + 9000;
    try std.testing.expectEqual(spring + 18000, z.resolve(spring, .compatible).?);
    try std.testing.expectEqual(spring + 14400, z.resolve(spring, .earlier).?);
    try std.testing.expect(z.resolve(spring, .reject) == null);
    const fall = cal.dayNumber(2020, 11, 1) * 86400 + 5400;
    try std.testing.expectEqual(fall + 14400, z.resolve(fall, .compatible).?);
    try std.testing.expectEqual(fall + 18000, z.resolve(fall, .later).?);
}
