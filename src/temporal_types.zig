//! Internal slots for Temporal values. Plain date-times use the same
//! count as instants, interpreted in an ISO calendar without a time zone.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("value.zig").Value;
const Object = @import("heap.zig").Object;
const Name = []const u8;
const eq = @import("text.zig").eq;
const math = @import("temporal_math.zig");
const zone = @import("temporal_zone.zig");
const cal = @import("calendar.zig");
const iso = @import("temporal_iso.zig");
const big = @import("bigint.zig");
const ops = @import("operations.zig");

pub const Kind = enum(u8) {
    Instant,
    PlainDate,
    PlainTime,
    PlainDateTime,
    PlainYearMonth,
    PlainMonthDay,
    ZonedDateTime,
    Duration,
    Now,
    pub fn proto(k: Kind) rt.Proto {
        return switch (k) {
            .Instant => .instant,
            .PlainDate => .plain_date,
            .PlainTime => .plain_time,
            .PlainDateTime => .plain_datetime,
            .PlainYearMonth => .plain_year_month,
            .PlainMonthDay => .plain_month_day,
            .ZonedDateTime => .zoned_datetime,
            .Duration => .duration,
            .Now => .object,
        };
    }
    pub fn date(k: Kind) bool {
        return k == .PlainDate or k == .PlainDateTime or k == .ZonedDateTime;
    }
    pub fn time(k: Kind) bool {
        return k == .PlainTime or k == .PlainDateTime or k == .ZonedDateTime;
    }
    pub fn calendar(k: Kind) bool {
        return k.date() or k == .PlainYearMonth or k == .PlainMonthDay;
    }
    pub fn exact(k: Kind) bool {
        return k == .Instant or k == .ZonedDateTime;
    }
};

pub const Calendar = enum {
    iso8601,
    gregory,
    japanese,
    buddhist,
    roc,
    hebrew,
    indian,
    persian,
    chinese,
    dangi,
    @"islamic-civil",
    @"islamic-tbla",
    @"islamic-umalqura",
    coptic,
    ethiopic,
    ethioaa,
    pub fn parse(vm: *VM, name: Name) Error!Calendar {
        for (std.meta.tags(Calendar)) |c| if (std.ascii.eqlIgnoreCase(name, @tagName(c))) return c;
        if (std.ascii.eqlIgnoreCase(name, "islamicc")) return .@"islamic-civil";
        if (std.ascii.eqlIgnoreCase(name, "ethiopic-amete-alem")) return .ethioaa;
        return vm.rangeError("Unknown calendar");
    }
    pub fn constructor(vm: *VM, v: V) Error!Calendar {
        if (v.is(V.undef)) return .iso8601;
        if (!v.isString()) return vm.typeError("Expected calendar identifier");
        return parse(vm, v.bytes());
    }
    pub fn from(vm: *VM, v: V) Error!Calendar {
        if (get(v)) |r| {
            if (r.kind.calendar()) return r.calendar;
        }
        if (!v.isString()) return vm.typeError("Expected calendar identifier");
        const s = v.bytes();
        if (iso.parse(s, .any)) |p| return parse(vm, p.calendar orelse "iso8601");
        return parse(vm, s);
    }
};

pub const Record = struct {
    kind: Kind,
    ns: i128 = 0,
    calendar: Calendar = .iso8601,
    tz: *const zone.Zone = &zone.utc,
    duration: math.Duration = .{},

    pub fn dateTime(r: Record) cal.DateTime {
        const local = if (r.kind == .ZonedDateTime) r.ns + zone.offset(r.tz, r.ns) else r.ns;
        return cal.DateTime.fromNanos(local);
    }
    pub fn valid(r: Record) bool {
        return switch (r.kind) {
            .Instant, .ZonedDateTime => @abs(r.ns) <= cal.max_ns,
            .PlainDateTime => @abs(r.ns) < cal.max_ns + cal.day_ns,
            .PlainDate, .PlainMonthDay => r.ns >= -cal.max_ns - cal.day_ns and r.ns <= cal.max_ns,
            .PlainYearMonth => r.ns >= cal.dayNumber(-271821, 4, 1) * cal.day_ns and r.ns < cal.dayNumber(275760, 10, 1) * cal.day_ns,
            .PlainTime => r.ns >= 0 and r.ns < cal.day_ns,
            .Duration => r.duration.valid(),
            .Now => false,
        };
    }
    pub fn checked(r: Record, vm: *VM) Error!Record {
        if (!r.valid()) return vm.rangeError("Temporal value outside the supported range");
        return r;
    }
    pub fn create(r: Record, vm: *VM) Error!V {
        return r.construct(vm, V.undef);
    }
    pub fn construct(r: Record, vm: *VM, target: V) Error!V {
        _ = try r.checked(vm);
        const proto = if (target.is(V.undef)) vm.proto(r.kind.proto()) else try vm.prototypeFrom(target, r.kind.proto());
        const data = try vm.heap.payloadAllocator().create(Record);
        errdefer vm.heap.payloadAllocator().destroy(data);
        data.* = r;
        return vm.heap.object(proto, .{ .temporal = data });
    }
    pub fn plain(k: Kind, dt: cal.DateTime, c: Calendar) Record {
        return .{ .kind = k, .calendar = if (k == .PlainTime) .iso8601 else c, .ns = switch (k) {
            .PlainTime => dt.time.nanos(),
            .PlainDateTime => dt.nanos(),
            else => dt.date.days() * cal.day_ns,
        } };
    }
    pub fn plainDate(k: Kind, d: cal.Date, c: Calendar) Record {
        return plain(k, .{ .date = d }, c);
    }
    pub fn span(d: math.Duration) Record {
        return .{ .kind = .Duration, .duration = d };
    }
};

pub fn get(v: V) ?*const Record {
    if (!v.isObject() or Object.from(v).data != .temporal) return null;
    return Object.from(v).data.temporal;
}
pub fn timeZone(vm: *VM, v: V) Error!*const zone.Zone {
    if (get(v)) |r| {
        if (r.kind == .ZonedDateTime) return r.tz;
    }
    if (!v.isString()) return vm.typeError("Expected a time zone identifier");
    return zone.parse(vm, v.bytes());
}
pub fn epoch(vm: *VM, v: V) Error!i128 {
    const p = try ops.primitive(vm, v, .number);
    if (p.isNumber()) return vm.typeError("Epoch nanoseconds must be a BigInt");
    const n = big.get(try big.convert(vm, p)).toInt(i128) catch return vm.rangeError("Epoch outside the supported range");
    if (@abs(n) > cal.max_ns) return vm.rangeError("Epoch outside the supported range");
    return n;
}
pub fn integer(vm: *VM, v: V) Error!i64 {
    const n = try vm.number(v);
    if (!std.math.isFinite(n)) return vm.rangeError("Expected finite number");
    // Keep the out-of-range sentinel until all observable field reads are
    // complete. Constrained month, day and time fields can still be valid.
    if (@abs(n) > 1e9) return @intFromFloat((if (n < 0) @as(f64, -1e9) else 1e9) + @rem(@trunc(n), 400));
    return @intFromFloat(n);
}
pub fn unitValue(vm: *VM, v: V) Error!i128 {
    const n = try vm.number(v);
    if (!std.math.isFinite(n) or @trunc(n) != n) return vm.rangeError("Duration fields must be integers");
    return @intFromFloat(std.math.clamp(n, -1e26, 1e26));
}
pub const time_names = [_]Name{ "hour", "minute", "second", "millisecond", "microsecond", "nanosecond" };
pub fn timeValues(t: cal.Time) [6]i64 {
    return .{ t.hour, t.minute, t.second, t.millisecond, t.microsecond, t.nanosecond };
}
pub fn toTime(vm: *VM, fields: [6]i64, constrain: bool) Error!cal.Time {
    var f = fields;
    if (constrain) for (&f, [_]i64{ 23, 59, 59, 999, 999, 999 }) |*n, max| {
        n.* = std.math.clamp(n.*, 0, max);
    };
    const time = cal.Time{ .hour = f[0], .minute = f[1], .second = f[2], .millisecond = f[3], .microsecond = f[4], .nanosecond = f[5] };
    if (!time.valid()) return vm.rangeError("Invalid time");
    return time;
}

pub fn duration(vm: *VM, v: V, base: ?math.Duration) Error!math.Duration {
    if (base == null) {
        if (get(v)) |r| if (r.kind == .Duration) return r.duration;
        if (v.isString()) return math.Duration.parse(v.bytes()) orelse vm.rangeError("Invalid duration string");
    }
    if (!v.isObject()) return vm.typeError("Expected a duration or fields object");
    var d = base orelse math.Duration{};
    var any = false;
    for ([_]usize{ 3, 4, 8, 7, 5, 1, 9, 6, 2, 0 }) |i| {
        const value = try vm.get(v, math.Unit.names[i]);
        if (value.is(V.undef)) continue;
        any = true;
        d.fields[i] = try unitValue(vm, value);
    }
    if (!any) return vm.typeError("Missing duration fields");
    if (!d.valid()) return vm.rangeError("Invalid duration");
    return d;
}

pub fn instant(vm: *VM, input: V) Error!Record {
    if (get(input)) |r| if (r.kind.exact()) return .{ .kind = .Instant, .ns = r.ns };
    const v = try ops.primitive(vm, input, .string);
    if (!v.isString()) return vm.typeError("Expected an instant string");
    const p = iso.parse(v.bytes(), .instant) orelse return vm.rangeError("Invalid instant string");
    return (Record{ .kind = .Instant, .ns = p.dt.nanos() - (p.offset orelse 0) }).checked(vm);
}
