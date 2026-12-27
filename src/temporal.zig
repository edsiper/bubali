//! Temporal intrinsics. Each realm owns its constructors and prototypes.
//! Conversions, rounding and time-zone resolution share one internal
//! representation, independent of user-visible getters and subclasses.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("value.zig").Value;
const mem = @import("heap.zig");
const Object = mem.Object;
const Name = mem.Name;
const b = @import("builtins.zig");
const arg = b.arg;
const eq = @import("text.zig").eq;
const big = @import("bigint.zig");
const cal = @import("calendar.zig");
const calendars = @import("calendars.zig");
const zone = @import("temporal_zone.zig");
const opt = @import("temporal_options.zig");
const math = @import("temporal_math.zig");
const Unit = math.Unit;
const t = @import("temporal_types.zig");
const fields = @import("temporal_fields.zig");
const arithmetic = @import("temporal_arithmetic.zig");
const Record = t.Record;
const Calendar = t.Calendar;
const Kind = t.Kind;

fn methods(vm: *VM, obj: V, kind: Kind, static: bool, length: u32, names: []const Name) Error!void {
    try b.initialMethods(vm, obj, if (static) .temporal_static else .temporal, V.int(@backingInt(kind)), length, names);
}
fn getters(vm: *VM, obj: V, kind: Kind, comptime names: []const Name) Error!void {
    return b.initialGetters(vm, obj, .temporal, V.int(@backingInt(kind)), names);
}

pub fn install(vm: *VM) Error!void {
    const temporal = try vm.object(.object, .ordinary);
    try vm.builtin(vm.globalObject(), "Temporal", temporal);
    try b.tagObject(vm, temporal, "Temporal");
    for (std.meta.tags(Kind)) |k| {
        const name = @tagName(k);
        const proto = try vm.object(.object, .ordinary);
        try b.tagObject(vm, proto, try std.mem.concat(vm.temp(), u8, &.{ "Temporal.", name }));
        if (k == .Now) {
            try vm.builtin(temporal, name, proto);
            try methods(vm, proto, k, true, 0, &.{ "timeZoneId", "instant", "plainDateISO", "plainDateTimeISO", "plainTimeISO", "zonedDateTimeISO" });
            continue;
        }
        vm.setProto(k.proto(), proto);
        const length: u32 = switch (k) {
            .Instant => 1,
            .PlainDate, .PlainDateTime => 3,
            .PlainYearMonth, .PlainMonthDay, .ZonedDateTime => 2,
            else => 0,
        };
        const ctor = try b.native(vm, .temporal_ctor, name, length, V.int(@backingInt(k)));
        Object.from(ctor).data.native.constructible = true;
        try Object.from(ctor).put(vm.a, "prototype", .constant(proto));
        try vm.builtin(proto, "constructor", ctor);
        try vm.builtin(temporal, name, ctor);
        try methods(vm, ctor, k, true, 1, &.{"from"});
        if (k != .PlainMonthDay) try methods(vm, ctor, k, true, 2, &.{"compare"});
        if (k == .Instant) try methods(vm, ctor, k, true, 1, &.{ "fromEpochMilliseconds", "fromEpochNanoseconds" });
        if (k.exact()) try getters(vm, proto, k, &.{ "epochMilliseconds", "epochNanoseconds" });
        if (k.time()) try getters(vm, proto, k, &t.time_names);
        if (k.calendar()) {
            try getters(vm, proto, k, &.{ "calendarId", "monthCode" });
            if (k != .PlainMonthDay) try getters(vm, proto, k, &.{ "year", "month", "era", "eraYear", "daysInMonth", "daysInYear", "monthsInYear", "inLeapYear" });
            if (k != .PlainYearMonth) try getters(vm, proto, k, &.{"day"});
            if (k.date()) try getters(vm, proto, k, &.{ "dayOfWeek", "dayOfYear", "daysInWeek", "weekOfYear", "yearOfWeek" });
        }
        try methods(vm, proto, k, false, 0, &.{ "valueOf", "toString", "toLocaleString", "toJSON" });
        if (k != .PlainMonthDay) try methods(vm, proto, k, false, 1, &.{ "add", "subtract" });
        if (k != .Duration) try methods(vm, proto, k, false, 1, &.{"equals"});
        if (k != .Duration and k != .PlainMonthDay) try methods(vm, proto, k, false, 1, &.{ "since", "until" });
        if (k != .Instant) try methods(vm, proto, k, false, 1, &.{"with"});
        if (k.date()) {
            try methods(vm, proto, k, false, 1, &.{"withCalendar"});
            if (k == .PlainDate) try methods(vm, proto, k, false, 0, &.{ "toPlainYearMonth", "toPlainMonthDay" });
        }
        if (k == .PlainDateTime or k == .ZonedDateTime) try methods(vm, proto, k, false, 0, &.{ "withPlainTime", "toPlainDate", "toPlainTime" });
        if (k.time() or k == .Duration or k == .Instant) try methods(vm, proto, k, false, 1, &.{"round"});
        switch (k) {
            .Instant => try methods(vm, proto, k, false, 1, &.{"toZonedDateTimeISO"}),
            .PlainYearMonth, .PlainMonthDay => try methods(vm, proto, k, false, 1, &.{"toPlainDate"}),
            .PlainDate, .PlainDateTime => {
                try methods(vm, proto, k, false, 1, &.{"toZonedDateTime"});
                if (k == .PlainDate) try methods(vm, proto, k, false, 0, &.{"toPlainDateTime"});
            },
            .ZonedDateTime => {
                try getters(vm, proto, k, &.{ "timeZoneId", "offset", "offsetNanoseconds", "hoursInDay" });
                try methods(vm, proto, k, false, 0, &.{ "toInstant", "toPlainDateTime", "startOfDay" });
                try methods(vm, proto, k, false, 1, &.{ "getTimeZoneTransition", "withTimeZone" });
            },
            .Duration => {
                try getters(vm, proto, k, &Unit.names);
                try getters(vm, proto, k, &.{ "sign", "blank" });
                try methods(vm, proto, k, false, 0, &.{ "negated", "abs" });
                try methods(vm, proto, k, false, 1, &.{"total"});
            },
            else => {},
        }
    }
}

fn construct(vm: *VM, k: Kind, args: []const V, target: V) Error!V {
    if (target.is(V.undef)) return vm.typeError("Temporal constructor requires new");
    var r = Record{ .kind = k };
    if (k.exact()) {
        r.ns = try t.epoch(vm, arg(args, 0));
        if (k == .ZonedDateTime) {
            const z = arg(args, 1);
            if (!z.isString()) return vm.typeError("Expected a time zone string");
            r.tz = try zone.find(vm, z.bytes());
            r.calendar = try Calendar.constructor(vm, arg(args, 2));
        }
    } else if (k == .Duration) {
        for (&r.duration.fields, 0..) |*field, i| {
            const v = arg(args, i);
            if (!v.is(V.undef)) field.* = try t.unitValue(vm, v);
        }
    } else {
        var dt = cal.DateTime{};
        var index: usize = 0;
        if (k != .PlainTime) {
            const a = try t.integer(vm, arg(args, 0));
            const m = try t.integer(vm, arg(args, 1));
            if (k == .PlainMonthDay or k == .PlainYearMonth) {
                r.calendar = try Calendar.constructor(vm, arg(args, 2));
                const ref = arg(args, 3);
                if (k == .PlainMonthDay) {
                    dt.date = .{ .month = a, .day = m, .year = if (ref.is(V.undef)) 1972 else try t.integer(vm, ref) };
                } else dt.date = .{ .year = a, .month = m, .day = if (ref.is(V.undef)) 1 else try t.integer(vm, ref) };
            } else {
                dt.date = .{ .year = a, .month = m, .day = try t.integer(vm, arg(args, 2)) };
                index = 3;
            }
        }
        var times: [6]i64 = @splat(0);
        if (k.time()) {
            for (&times) |*field| {
                const v = arg(args, index);
                if (!v.is(V.undef)) field.* = try t.integer(vm, v);
                index += 1;
            }
        }
        if (k.date()) r.calendar = try Calendar.constructor(vm, arg(args, index));
        if (!dt.date.valid()) return vm.rangeError("Invalid ISO date");
        dt.time = try t.toTime(vm, times, false);
        r = Record.plain(k, dt, r.calendar);
    }
    return r.construct(vm, target);
}

fn now(vm: *VM, name: Name, first: V) Error!V {
    if (eq(name, "timeZoneId")) return vm.str(zone.local(vm).canonical());
    const exact = eq(name, "instant");
    const tz = if (exact) &zone.utc else if (first.is(V.undef)) zone.local(vm) else try t.timeZone(vm, first);
    const ns: i128 = std.Io.Clock.real.now(vm.clockIo()).nanoseconds;
    const r = Record{ .kind = if (exact) .Instant else .ZonedDateTime, .ns = ns, .tz = tz };
    if (exact or eq(name, "zonedDateTimeISO")) return r.create(vm);
    const kind: Kind = if (eq(name, "plainDateISO")) .PlainDate else if (eq(name, "plainTimeISO")) .PlainTime else .PlainDateTime;
    return Record.plain(kind, r.dateTime(), .iso8601).create(vm);
}

fn getter(vm: *VM, r: Record, name: Name) Error!V {
    if (r.kind == .Duration) {
        if (eq(name, "sign")) return V.int(r.duration.sign());
        if (eq(name, "blank")) return V.boolean(r.duration.sign() == 0);
        return V.int(r.duration.get(Unit.parse(name).?));
    }
    if (eq(name, "calendarId")) return vm.str(@tagName(r.calendar));
    if (eq(name, "epochMilliseconds")) return V.int(@divFloor(r.ns, 1_000_000));
    if (eq(name, "epochNanoseconds")) return big.fromInt(vm, r.ns);
    if (eq(name, "timeZoneId")) return vm.str(r.tz.id);
    if (eq(name, "offset")) return vm.str(try zone.formatOffset(vm.temp(), zone.offset(r.tz, r.ns), true));
    if (eq(name, "offsetNanoseconds")) return V.int(zone.offset(r.tz, r.ns));
    const dt = r.dateTime();
    const d = dt.date;
    if (eq(name, "hoursInDay")) {
        const end = zone.start(r.tz, cal.Date.fromDays(d.days() + 1));
        const start = zone.start(r.tz, d);
        if (@abs(start) > cal.max_ns or @abs(end) > cal.max_ns) return vm.rangeError("Day boundary outside range");
        return V.num(@as(f64, @floatFromInt(end - start)) / 3.6e12);
    }
    for (t.time_names, t.timeValues(dt.time)) |field, n| if (eq(field, name)) return V.int(n);
    const c = r.calendar;
    const p = calendars.parts(c, d);
    if (eq(name, "year")) return V.int(p.year);
    if (eq(name, "month")) return V.int(p.month);
    if (eq(name, "monthCode")) return vm.str(try p.code(c).format(vm.temp()));
    if (eq(name, "day")) return V.int(p.day);
    if (eq(name, "dayOfWeek")) return V.int(d.weekdayISO());
    if (eq(name, "dayOfYear")) return V.int(d.days() - calendars.start(c, p.year) + 1);
    if (eq(name, "weekOfYear")) return if (c == .iso8601) V.int(d.week().number) else V.undef;
    if (eq(name, "yearOfWeek")) return if (c == .iso8601) V.int(d.week().year) else V.undef;
    if (eq(name, "daysInWeek")) return V.int(7);
    if (eq(name, "daysInMonth")) return V.int(calendars.length(c, p.year, p.month));
    if (eq(name, "daysInYear")) return V.int(calendars.daysInYear(c, p.year));
    if (eq(name, "monthsInYear")) return V.int(calendars.count(c, p.year));
    if (eq(name, "inLeapYear")) return V.boolean(calendars.leap(c, p.year));
    if (p.era(c)) |era| return if (eq(name, "era")) vm.str(era.name) else V.int(era.year);
    return V.undef;
}

fn staticMethod(vm: *VM, k: Kind, name: Name, args: []const V) Error!V {
    const first = arg(args, 0);
    const second = arg(args, 1);
    if (k == .Now) return now(vm, name, first);
    if (eq(name, "fromEpochNanoseconds")) return (Record{ .kind = .Instant, .ns = try t.epoch(vm, first) }).create(vm);
    if (eq(name, "fromEpochMilliseconds")) {
        const n = try vm.number(first);
        if (!(@abs(n) <= cal.max_ms) or @trunc(n) != n) return vm.rangeError("Invalid epoch milliseconds");
        return (Record{ .kind = .Instant, .ns = @as(i128, @intFromFloat(n)) * 1000000 }).create(vm);
    }
    if (eq(name, "from")) return (try fields.from(vm, k, first, second)).create(vm);
    const left = try fields.from(vm, k, first, V.undef);
    const right = try fields.from(vm, k, second, V.undef);
    if (k == .Duration) return arithmetic.compareDuration(vm, left.duration, right.duration, arg(args, 2));
    return compare(left.ns, right.ns);
}
fn compare(a: i128, other: i128) V {
    return V.int(if (a < other) @as(i8, -1) else if (a == other) @as(i8, 0) else 1);
}

pub fn invoke(vm: *VM, n: mem.Native, this: V, args: []const V, target: V) Error!V {
    const k: Kind = @fromBackingInt(@as(u8, @intFromFloat(n.data.asNum())));
    const name = n.name;
    if (n.family == .temporal_ctor) return construct(vm, k, args, target);
    if (n.family == .temporal_static) return staticMethod(vm, k, name, args);
    const r = (t.get(this) orelse return vm.typeError("Incompatible Temporal receiver")).*;
    if (r.kind != k or eq(name, "valueOf")) return vm.typeError("Incompatible Temporal operation");
    if (std.mem.startsWith(u8, name, "get ")) return getter(vm, r, name[4..]);
    const first = arg(args, 0);
    if (eq(name, "toLocaleString")) return @import("intl_datetime.zig").temporalLocale(vm, r, args);
    if (eq(name, "toString") or eq(name, "toJSON"))
        return @import("temporal_format.zig").format(vm, r, if (eq(name, "toString")) first else V.undef);
    if (k == .Duration) {
        if (eq(name, "round")) return arithmetic.roundDuration(vm, r.duration, first);
        if (eq(name, "total")) return arithmetic.total(vm, r.duration, first);
        if (eq(name, "with")) return Record.span(try t.duration(vm, first, r.duration)).create(vm);
        if (eq(name, "abs") or eq(name, "negated")) return Record.span(if (eq(name, "negated") or r.duration.sign() < 0) r.duration.negative() else r.duration).create(vm);
    }
    if (k == .Instant) {
        if (eq(name, "toZonedDateTimeISO")) return (Record{ .kind = .ZonedDateTime, .tz = try t.timeZone(vm, first), .ns = r.ns }).create(vm);
    }
    if (eq(name, "equals")) {
        const other = try fields.from(vm, k, first, V.undef);
        return V.boolean(r.ns == other.ns and r.calendar == other.calendar and eq(r.tz.canonical(), other.tz.canonical()));
    }
    if (eq(name, "with")) return (try fields.with(vm, r, first, arg(args, 1))).create(vm);
    if (eq(name, "since") or eq(name, "until")) return arithmetic.difference(vm, r, first, arg(args, 1), eq(name, "since"));
    if (eq(name, "add") or eq(name, "subtract")) return arithmetic.add(vm, r, first, arg(args, 1), eq(name, "subtract"));
    if (eq(name, "round") and k != .Duration) return arithmetic.round(vm, r, first);
    return fields.convert(vm, r, name, first, arg(args, 1));
}
