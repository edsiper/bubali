//! Canonical strings and precision options. Formatting never calls the
//! overridable methods on a Temporal instance.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("value.zig").Value;
const Name = []const u8;
const math = @import("temporal_math.zig");
const cal = @import("calendar.zig");
const t = @import("temporal_types.zig");
const zone = @import("temporal_zone.zig");
const opt = @import("temporal_options.zig");
const fmt = std.fmt.allocPrint;
const Allocator = std.mem.Allocator;

fn duration(vm: *VM, initial: math.Duration, precision: opt.Precision, mode: math.Mode) Error!V {
    var d = initial;
    if (precision.step != 1) {
        const rounded = mode.round(d.time(false), precision.step, false);
        if (@abs(rounded) > math.max_duration_ns) return vm.rangeError("Rounded duration out of range");
        const largest = d.largest().larger(.second);
        const balanced = math.Duration.balance(rounded, largest);
        for (4..10) |i| d.fields[i] = balanced.fields[i];
        d.fields[3] += balanced.fields[3];
        if (!d.valid()) return vm.rangeError("Rounded duration out of range");
    }
    const a = vm.temp();
    var bytes: std.ArrayList(u8) = .empty;
    try bytes.appendSlice(a, if (d.sign() < 0) "-P" else "P");
    const suffixes = "YMWDHM";
    var in_time = false;
    for (d.fields[0..6], 0..) |n, i| {
        if (n == 0) continue;
        if (i >= 4 and !in_time) {
            try bytes.append(a, 'T');
            in_time = true;
        }
        try bytes.print(a, "{d}{c}", .{ @abs(n), suffixes[i] });
    }
    var ns: i128 = 0;
    for (6..10) |i| ns += d.fields[i] * math.Unit.at(i).length();
    if (ns != 0 or d.sign() == 0 or precision.digits_count != null) {
        if (!in_time) try bytes.append(a, 'T');
        const frac = try precision.suffix(a, @rem(ns, math.second_ns));
        try bytes.print(a, "{d}{s}S", .{ @abs(@divTrunc(ns, math.second_ns)), frac });
    }
    return vm.str(bytes.items);
}

pub fn date(a: Allocator, d: cal.Date) Error!Name {
    return fmt(a, "{s}-{d:0>2}-{d:0>2}", .{ try cal.yearString(a, d.year), @abs(d.month), @abs(d.day) });
}

pub fn time(a: Allocator, v: cal.Time, p: opt.Precision) Error!Name {
    if (p.minute) return fmt(a, "{d:0>2}:{d:0>2}", .{ @abs(v.hour), @abs(v.minute) });
    return fmt(a, "{d:0>2}:{d:0>2}:{d:0>2}{s}", .{ @abs(v.hour), @abs(v.minute), @abs(v.second), try p.suffix(a, @mod(v.nanos(), math.second_ns)) });
}

pub fn format(vm: *VM, r: t.Record, options: V) Error!V {
    const k = r.kind;
    const o = try opt.object(vm, options);
    const a = vm.temp();
    const show_calendar = if (k.calendar()) try opt.read(vm, o, "calendarName", opt.Display.auto) else opt.Display.never;
    const timed = k.time() or k == .Instant or k == .Duration;
    const digits = if (timed) try opt.digits(vm, o) else null;
    const show_offset = if (k == .ZonedDateTime) try opt.read(vm, o, "offset", opt.ShowOffset.auto) else opt.ShowOffset.auto;
    const mode = if (timed) try opt.read(vm, o, "roundingMode", math.Mode.trunc) else math.Mode.trunc;
    const sm = if (timed) try opt.unitText(vm, o, "smallestUnit") else null;
    const tz = if (k == .Instant) try opt.get(vm, o, "timeZone") else V.undef;
    const z = if (tz.is(V.undef)) r.tz else try t.timeZone(vm, tz);
    const show_zone = if (k == .ZonedDateTime) try opt.read(vm, o, "timeZoneName", opt.ShowZone.auto) else opt.ShowZone.never;
    const precision = try opt.Precision.from(vm, sm, digits, k == .Duration);
    if (k == .Duration) return duration(vm, r.duration, precision, mode);
    const ns = mode.round(r.ns, precision.step, true);
    if (k.exact() and @abs(ns) > cal.max_ns) return vm.rangeError("Rounded instant out of range");
    if (k == .PlainDateTime and @abs(ns) >= cal.max_ns + cal.day_ns) return vm.rangeError("Rounded date-time out of range");
    const offset = if (k.exact()) zone.offset(z, ns) else 0;
    const dt = cal.DateTime.fromNanos(ns + offset);
    const d = dt.date;
    var out: std.ArrayList(u8) = .empty;
    if (k != .PlainTime) {
        const show_ref = r.calendar != .iso8601 or show_calendar == .always or show_calendar == .critical;
        if (k == .PlainYearMonth and !show_ref) {
            try out.print(a, "{s}-{d:0>2}", .{ try cal.yearString(a, d.year), @abs(d.month) });
        } else if (k == .PlainMonthDay and !show_ref) {
            try out.print(a, "{d:0>2}-{d:0>2}", .{ @abs(d.month), @abs(d.day) });
        } else try out.appendSlice(a, try date(a, d));
        if (timed) try out.append(a, 'T');
    }
    if (timed) try out.appendSlice(a, try time(a, dt.time, precision));
    if (k == .Instant and tz.is(V.undef)) try out.append(a, 'Z') else if (k.exact() and show_offset == .auto) try out.appendSlice(a, try zone.formatOffset(a, offset, false));
    if (show_zone != .never) try out.print(a, "[{s}{s}]", .{ if (show_zone == .critical) "!" else "", z.id });
    if (show_calendar != .never and (r.calendar != .iso8601 or show_calendar != .auto))
        try out.print(a, "[{s}u-ca={s}]", .{ if (show_calendar == .critical) "!" else "", @tagName(r.calendar) });
    return vm.str(out.items);
}
