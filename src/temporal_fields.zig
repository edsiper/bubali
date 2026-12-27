//! Conversion of Temporal strings, existing branded values, and fields.
//! Input fields are read in observable property-name order. Calendar
//! validation is separate from reading so options are observed correctly.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("value.zig").Value;
const Name = []const u8;
const eq = @import("text.zig").eq;
const cal = @import("calendar.zig");
const calendars = @import("calendars.zig");
const iso = @import("temporal_iso.zig");
const zone = @import("temporal_zone.zig");
const opt = @import("temporal_options.zig");
const ops = @import("operations.zig");
const t = @import("temporal_types.zig");
const Kind = t.Kind;
const Calendar = t.Calendar;
const Record = t.Record;

fn primitiveString(vm: *VM, v: V) Error!Name {
    const value = try ops.primitive(vm, v, .string);
    if (!value.isString()) return vm.typeError("Expected a string");
    return value.bytes();
}

const MonthCode = calendars.Code;
fn parseCode(vm: *VM, v: V) Error!MonthCode {
    const s = try primitiveString(vm, v);
    if ((s.len != 3 and (s.len != 4 or s[3] != 'L')) or s[0] != 'M' or !std.ascii.isDigit(s[1]) or !std.ascii.isDigit(s[2]))
        return vm.rangeError("Invalid month code syntax");
    return .{ .number = (s[1] - '0') * 10 + (s[2] - '0'), .leap = s.len == 4 };
}

pub const Fields = struct {
    year: ?i64 = null,
    month: ?i64 = null,
    day: ?i64 = null,
    era: ?Name = null,
    era_year: ?i64 = null,
    code: ?MonthCode = null,
    times: [6]?i64 = @splat(null),
    offset: ?i128 = null,
    tz: ?*const zone.Zone = null,
    any: bool = false,
    pub fn read(vm: *VM, v: V, k: Kind, c: Calendar, partial: bool) Error!Fields {
        var f = Fields{};
        const date = k.calendar();
        const timed = k.time();
        const era = date and calendars.hasEra(c);
        if (date and k != .PlainYearMonth) f.day = try f.numeric(vm, v, "day", true);
        if (era) {
            const item = try vm.get(v, "era");
            if (!item.is(V.undef)) {
                f.any = true;
                f.era = try vm.string(item);
            }
            f.era_year = try f.numeric(vm, v, "eraYear", false);
        }
        if (timed) {
            f.times[0] = try f.numeric(vm, v, "hour", false);
            f.times[4] = try f.numeric(vm, v, "microsecond", false);
            f.times[3] = try f.numeric(vm, v, "millisecond", false);
            f.times[1] = try f.numeric(vm, v, "minute", false);
        }
        if (date) {
            f.month = try f.numeric(vm, v, "month", true);
            const code = try vm.get(v, "monthCode");
            if (!code.is(V.undef)) {
                f.code = try parseCode(vm, code);
                f.any = true;
            }
        }
        if (timed) f.times[5] = try f.numeric(vm, v, "nanosecond", false);
        if (k == .ZonedDateTime) {
            const off = try vm.get(v, "offset");
            if (!off.is(V.undef)) {
                f.offset = iso.parseOffset(try primitiveString(vm, off), false) orelse return vm.rangeError("Invalid UTC offset");
                f.any = true;
            }
        }
        if (timed) f.times[2] = try f.numeric(vm, v, "second", false);
        if (k == .ZonedDateTime and !partial) {
            const tz = try vm.get(v, "timeZone");
            if (!tz.is(V.undef)) f.tz = try t.timeZone(vm, tz);
            f.any = f.any or f.tz != null;
        }
        if (date) f.year = try f.numeric(vm, v, "year", false);
        if ((partial or k == .PlainTime) and !f.any) return vm.typeError("Missing Temporal fields");
        return f;
    }
    fn numeric(f: *Fields, vm: *VM, v: V, name: Name, positive: bool) Error!?i64 {
        const value = try vm.get(v, name);
        if (value.is(V.undef)) return null;
        const x = try t.integer(vm, value);
        if (positive and x <= 0) return vm.rangeError("Expected a positive integer");
        f.any = true;
        return x;
    }
    fn dateValue(f: Fields, vm: *VM, k: Kind, c: Calendar, constrain: bool) Error!cal.Date {
        if (f.month == null and f.code == null) return vm.typeError("Missing month or monthCode");
        if (k != .PlainYearMonth and f.day == null) return vm.typeError("Missing day");
        const md = k == .PlainMonthDay;
        const needs_year = !md or (c != .iso8601 and (f.month != null or f.code == null));
        if ((f.era == null) != (f.era_year == null)) return vm.typeError("Expected both era and eraYear");
        if (needs_year and f.year == null and f.era == null) return vm.typeError("Missing year");
        var year = f.year;
        if (f.era) |name| {
            const y = calendars.arithmeticYear(c, name, f.era_year.?) orelse return vm.rangeError("Unknown era");
            if (year != null and year.? != y) return vm.rangeError("Inconsistent year and era");
            year = y;
        }
        const y = year orelse 1972;
        var day = f.day orelse 1;
        if (md and year == null and f.code != null and f.month == null)
            return calendars.referenceDate(c, f.code.?, day, constrain) orelse vm.rangeError("Invalid month day");
        if (c != .iso8601 and (@abs(y) > 1000000 or calendars.start(c, y) > 100000000 or calendars.start(c, y + 1) <= -100000001))
            return vm.rangeError("Year outside the supported range");
        const max = calendars.count(c, y);
        var m: i64 = 0;
        if (f.code) |code| {
            m = code.ordinal(c, y, constrain) orelse return vm.rangeError("Invalid monthCode");
            if (f.month != null and f.month.? != m) return vm.rangeError("Inconsistent month and monthCode");
        } else {
            m = f.month.?;
            if (m > max and !constrain) return vm.rangeError("Invalid month number");
            m = @min(m, max);
        }
        const limit = calendars.length(c, y, m);
        if (day > limit and !constrain) return vm.rangeError("Invalid day");
        day = @min(day, limit);
        const p = calendars.Parts{ .year = y, .month = m, .day = day };
        if (md) return calendars.referenceDate(c, p.code(c), day, constrain) orelse vm.rangeError("Invalid month day");
        return p.date(c);
    }

    pub fn regulate(f: Fields, vm: *VM, k: Kind, c: Calendar, overflow: opt.Overflow) Error!cal.DateTime {
        var dt = cal.DateTime{};
        if (k.calendar()) dt.date = try f.dateValue(vm, k, c, overflow == .constrain);
        if (k.time()) {
            var times: [6]i64 = undefined;
            for (f.times, &times) |v, *n| n.* = v orelse 0;
            dt.time = try t.toTime(vm, times, overflow == .constrain);
        }
        return dt;
    }
};

pub fn settings(vm: *VM, k: Kind, options: V, prefer: bool) Error!zone.Settings {
    const o = try opt.object(vm, options);
    var config = zone.Settings{};
    if (k == .ZonedDateTime) {
        config.disambiguation = try opt.read(vm, o, "disambiguation", opt.Disambiguation.compatible);
        config.offset_mode = try opt.read(vm, o, "offset", if (prefer) opt.Offset.prefer else opt.Offset.reject);
    }
    config.overflow = try opt.overflow(vm, o);
    return config;
}

pub fn calendarOf(vm: *VM, v: V) Error!Calendar {
    if (t.get(v)) |r| if (r.kind.calendar()) return r.calendar;
    const calendar = try vm.get(v, "calendar");
    if (calendar.is(V.undef)) return .iso8601;
    return Calendar.from(vm, calendar);
}

fn fromFields(vm: *VM, k: Kind, f: Fields, c: Calendar, config: zone.Settings) Error!Record {
    const dt = try f.regulate(vm, k, c, config.overflow);
    if (k == .ZonedDateTime) {
        const z = f.tz orelse return vm.typeError("Missing timeZone");
        const ns = try config.interpret(vm, z, dt.nanos(), f.offset, false);
        return (Record{ .kind = k, .ns = ns, .calendar = c, .tz = z }).checked(vm);
    }
    return Record.plain(k, dt, c).checked(vm);
}

pub fn from(vm: *VM, k: Kind, v: V, options: V) Error!Record {
    if (k == .Instant) return t.instant(vm, v);
    if (k == .Duration) return Record.span(try t.duration(vm, v, null));
    if (v.isObject()) {
        if (t.get(v)) |r| {
            if (r.kind == k) {
                _ = try settings(vm, k, options, false);
                return r.*;
            }
            if (((k == .PlainDate or k == .PlainDateTime) and r.kind.date()) or (k == .PlainTime and r.kind.time())) {
                _ = try settings(vm, k, options, false);
                return Record.plain(k, r.dateTime(), r.calendar).checked(vm);
            }
        }
        const c = if (k == .PlainTime) Calendar.iso8601 else try calendarOf(vm, v);
        const f = try Fields.read(vm, v, k, c, false);
        if (k == .ZonedDateTime and f.tz == null) return vm.typeError("Missing timeZone");
        return fromFields(vm, k, f, c, try settings(vm, k, options, false));
    }
    if (!v.isString()) return vm.typeError("Expected a Temporal string or fields");
    const goal: iso.Goal = switch (k) {
        .PlainYearMonth => .year_month,
        .PlainMonthDay => .month_day,
        .PlainTime => .time,
        .ZonedDateTime => .zoned,
        else => .date,
    };
    const p = iso.parse(v.bytes(), goal) orelse return vm.rangeError("Invalid Temporal string");
    const c = if (k == .PlainTime) Calendar.iso8601 else try Calendar.parse(vm, p.calendar orelse "iso8601");
    if (p.short and c != .iso8601) return vm.rangeError("Calendar requires a reference date");
    const z = if (k == .ZonedDateTime) try zone.find(vm, p.zone.?) else &zone.utc;
    const config = try settings(vm, k, options, false);
    var dt = p.dt;
    if (k == .PlainYearMonth or k == .PlainMonthDay) {
        if (c != .iso8601 and !Record.plainDate(.PlainDate, dt.date, c).valid()) return vm.rangeError("Reference date outside range");
        dt.date = try reference(vm, k, dt.date, c);
    }
    if (k != .ZonedDateTime) return Record.plain(k, dt, c).checked(vm);
    const ns = if (!p.has_time) zone.start(z, dt.date) else if (p.z) dt.nanos() else try config.interpret(vm, z, dt.nanos(), p.offset, !p.offset_extended);
    return (Record{ .kind = k, .ns = ns, .calendar = c, .tz = z }).checked(vm);
}

fn reference(vm: *VM, k: Kind, d: cal.Date, c: Calendar) Error!cal.Date {
    const p = calendars.parts(c, d);
    if (k == .PlainYearMonth) return cal.Date.fromDays(d.days() - p.day + 1);
    return calendars.referenceDate(c, p.code(c), p.day, true) orelse vm.rangeError("Invalid month day");
}

pub fn with(vm: *VM, r: Record, item: V, options: V) Error!Record {
    if (!item.isObject()) return vm.typeError("Expected partial Temporal fields");
    if (t.get(item)) |other| if (other.kind.calendar() or other.kind == .PlainTime) return vm.typeError("Expected partial Temporal fields");
    if (!(try vm.get(item, "calendar")).is(V.undef) or !(try vm.get(item, "timeZone")).is(V.undef))
        return vm.typeError("Unexpected calendar or time zone");
    var f = try Fields.read(vm, item, r.kind, r.calendar, true);
    const dt = r.dateTime();
    if (r.kind.calendar()) {
        const p = calendars.parts(r.calendar, dt.date);
        if (f.month == null and f.code == null) f.code = p.code(r.calendar);
        if (f.day == null and r.kind != .PlainYearMonth) f.day = p.day;
        if (f.year == null and f.era == null and f.era_year == null and r.kind != .PlainMonthDay) f.year = p.year;
    }
    if (r.kind.time()) {
        for (&f.times, t.timeValues(dt.time)) |*v, n| if (v.* == null) {
            v.* = n;
        };
    }
    if (r.kind == .ZonedDateTime) {
        f.tz = r.tz;
        if (f.offset == null) f.offset = zone.offset(r.tz, r.ns);
    }
    return fromFields(vm, r.kind, f, r.calendar, try settings(vm, r.kind, options, true));
}

pub fn optionalTime(vm: *VM, v: V) Error!cal.Time {
    return if (v.is(V.undef)) .{} else (try from(vm, .PlainTime, v, V.undef)).dateTime().time;
}

fn atZone(vm: *VM, r: Record, item: V, options: V) Error!Record {
    var dt = r.dateTime();
    var z: *const zone.Zone = undefined;
    var dis = opt.Disambiguation.compatible;
    var midnight = false;
    if (r.kind == .PlainDate) {
        const tz = if (item.isObject()) try vm.get(item, "timeZone") else V.undef;
        z = try t.timeZone(vm, if (tz.is(V.undef)) item else tz);
        const time = if (tz.is(V.undef)) V.undef else try vm.get(item, "plainTime");
        dt.time = try optionalTime(vm, time);
        midnight = time.is(V.undef);
    } else {
        z = try t.timeZone(vm, item);
        dis = try opt.read(vm, try opt.object(vm, options), "disambiguation", dis);
    }
    const ns = if (midnight) zone.start(z, dt.date) else try (zone.Settings{ .disambiguation = dis }).interpret(vm, z, dt.nanos(), null, false);
    return .{ .kind = .ZonedDateTime, .tz = z, .ns = ns, .calendar = r.calendar };
}

pub fn convert(vm: *VM, r: Record, name: Name, first: V, second: V) Error!V {
    var result = r;
    const dt = r.dateTime();
    if (eq(name, "toInstant")) return (Record{ .kind = .Instant, .ns = r.ns }).create(vm);
    if (eq(name, "toZonedDateTime")) return (try atZone(vm, r, first, second)).create(vm);
    if (eq(name, "toPlainTime")) return Record.plain(.PlainTime, dt, .iso8601).create(vm);
    if (eq(name, "toPlainYearMonth")) {
        return Record.plainDate(.PlainYearMonth, try reference(vm, .PlainYearMonth, dt.date, r.calendar), r.calendar).create(vm);
    }
    if (eq(name, "toPlainMonthDay")) {
        return Record.plainDate(.PlainMonthDay, try reference(vm, .PlainMonthDay, dt.date, r.calendar), r.calendar).create(vm);
    }
    if (eq(name, "toPlainDate")) {
        var d = dt.date;
        if (r.kind == .PlainYearMonth or r.kind == .PlainMonthDay) {
            if (!first.isObject()) return vm.typeError("Expected a fields object");
            const p = calendars.parts(r.calendar, d);
            var f = Fields{ .code = p.code(r.calendar) };
            if (r.kind == .PlainYearMonth) {
                f.year = p.year;
                f.day = try f.numeric(vm, first, "day", true);
            } else {
                f.day = p.day;
                if (calendars.hasEra(r.calendar)) {
                    const era = try vm.get(first, "era");
                    if (!era.is(V.undef)) f.era = try vm.string(era);
                    f.era_year = try f.numeric(vm, first, "eraYear", false);
                }
                f.year = try f.numeric(vm, first, "year", false);
            }
            d = (try f.regulate(vm, .PlainDate, r.calendar, .constrain)).date;
        }
        return Record.plainDate(.PlainDate, d, r.calendar).create(vm);
    }
    if (eq(name, "toPlainDateTime") or eq(name, "withPlainTime")) {
        var local = dt;
        if (r.kind == .PlainDate or eq(name, "withPlainTime")) local.time = try optionalTime(vm, first);
        if (r.kind != .ZonedDateTime or eq(name, "toPlainDateTime")) return Record.plain(.PlainDateTime, local, r.calendar).create(vm);
        result.ns = if (first.is(V.undef)) zone.start(r.tz, dt.date) else try (zone.Settings{}).interpret(vm, r.tz, local.nanos(), null, false);
    } else if (eq(name, "withCalendar")) {
        result.calendar = try Calendar.from(vm, first);
    } else if (eq(name, "withTimeZone")) {
        result.tz = try t.timeZone(vm, first);
    } else if (eq(name, "startOfDay")) {
        result.ns = zone.start(r.tz, dt.date);
    } else if (eq(name, "getTimeZoneTransition")) {
        const direction = if (first.isString()) first else try opt.get(vm, try opt.object(vm, first), "direction");
        if (first.is(V.undef)) return vm.typeError("Expected a transition direction");
        if (direction.is(V.undef)) return vm.rangeError("Missing transition direction");
        const s = try vm.string(direction);
        const later = eq(s, "next");
        if (!later and !eq(s, "previous")) return vm.rangeError("Invalid transition direction");
        result.ns = zone.adjacent(r.tz, r.ns, later) orelse return V.nil;
    } else return vm.typeError("Invalid Temporal conversion");
    return result.create(vm);
}

/// The relativeTo option accepts a date or a zoned date-time. Object
/// properties are fetched once, including time fields discarded for dates.
pub fn relative(vm: *VM, options: V) Error!?Record {
    const value = try opt.get(vm, try opt.object(vm, options), "relativeTo");
    if (value.is(V.undef)) return null;
    if (t.get(value)) |r| {
        if (r.kind == .ZonedDateTime or r.kind == .PlainDate) return r.*;
        if (r.kind == .PlainDateTime) return Record.plain(.PlainDate, r.dateTime(), r.calendar);
    }
    if (value.isObject()) {
        const c = try calendarOf(vm, value);
        const f = try Fields.read(vm, value, .ZonedDateTime, c, false);
        if (f.tz != null) return try fromFields(vm, .ZonedDateTime, f, c, .{});
        const dt = try f.regulate(vm, .PlainDateTime, c, .constrain);
        return try Record.plain(.PlainDate, dt, c).checked(vm);
    }
    if (!value.isString()) return vm.typeError("Expected a relative date or zoned date-time");
    const s = value.bytes();
    if (iso.parse(s, .zoned)) |p| {
        const z = try zone.find(vm, p.zone.?);
        const c = try Calendar.parse(vm, p.calendar orelse "iso8601");
        const ns = if (!p.has_time) zone.start(z, p.dt.date) else if (p.z) p.dt.nanos() else try (zone.Settings{}).interpret(vm, z, p.dt.nanos(), p.offset, !p.offset_extended);
        return try (Record{ .kind = .ZonedDateTime, .ns = ns, .tz = z, .calendar = c }).checked(vm);
    }
    return try from(vm, .PlainDate, value, V.undef);
}
