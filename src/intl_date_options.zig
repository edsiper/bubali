//! DateTimeFormat option resolution. Store the requested fields separately
//! from the default fields. A single formatter can receive a Date, an
//! Instant, or a plain Temporal type with different applicable fields.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("value.zig").Value;
const Name = []const u8;
const eq = @import("text.zig").eq;
const t = @import("temporal_types.zig");
const loc = @import("intl_locale.zig");
const opt = @import("intl_options.zig");
const State = opt.State;
const zone = @import("temporal_zone.zig");
const widths = [_]Name{ "narrow", "short", "long" };
const numbers = [_]Name{ "numeric", "2-digit" };
const styles = [_]Name{ "full", "long", "medium", "short" };
const fractions = [_]Name{ "", "1", "2", "3" };
pub const Mode = enum { standard, date, time, all, zoned };

pub const Field = enum(u8) {
    weekday,
    era,
    year,
    month,
    day,
    dayPeriod,
    hour,
    minute,
    second,
    fractionalSecondDigits,
    timeZoneName,
    pub fn date(f: Field) bool {
        return @backingInt(f) <= @backingInt(Field.day);
    }
    fn bit(f: Field) u16 {
        return @as(u16, 1) << @intCast(@backingInt(f));
    }
    fn allowed(f: Field) []const Name {
        return switch (f) {
            .weekday, .era, .dayPeriod => &widths,
            .month => &.{ "numeric", "2-digit", "narrow", "short", "long" },
            .timeZoneName => &.{ "short", "long", "shortOffset", "longOffset", "shortGeneric", "longGeneric" },
            else => &numbers,
        };
    }
    fn relevant(f: Field, kind: t.Kind) bool {
        return switch (kind) {
            .PlainDate => f.date(),
            .PlainTime => !f.date() and f != .timeZoneName,
            .PlainYearMonth => f == .year or f == .month or f == .era,
            .PlainMonthDay => f == .month or f == .day,
            .PlainDateTime => f != .timeZoneName,
            else => true,
        };
    }
};
const fields = std.meta.tags(Field);
pub const Spec = struct {
    values: [fields.len]Name = @splat(""),
    date_style: Name = "",
    time_style: Name = "",
    cycle: Name = "h23",
    pub fn get(r: Spec, f: Field) Name {
        return r.values[@backingInt(f)];
    }
    pub fn has(r: Spec, f: Field) bool {
        return r.get(f).len != 0;
    }
    pub fn set(r: *Spec, f: Field, s: Name) void {
        r.values[@backingInt(f)] = s;
    }
    pub fn twelve(r: Spec) bool {
        return eq(r.cycle, "h11") or eq(r.cycle, "h12");
    }
    pub fn styled(r: Spec) bool {
        return r.date_style.len != 0 or r.time_style.len != 0;
    }
    fn any(r: Spec, mode: Mode) bool {
        for (fields) |f| {
            if (f == .timeZoneName or f == .era) continue;
            if (mode == .date and !f.date() or mode == .time and f.date()) continue;
            if (r.has(f)) return true;
        }
        return false;
    }
    fn defaults(r: *Spec, mode: Mode) void {
        if (mode != .time) for ([_]Field{ .year, .month, .day }) |f| r.set(f, "numeric");
        if (mode != .date and mode != .standard) for ([_]Field{ .hour, .minute, .second }) |f| r.set(f, "numeric");
        if (mode == .zoned and !r.has(.timeZoneName)) r.set(.timeZoneName, "short");
    }
    pub fn from(vm: *VM, s: *const State, kind: ?t.Kind) Error!Spec {
        const mode = std.meta.stringToEnum(Mode, s.str("_mode")).?;
        var result = Spec{ .date_style = s.str("dateStyle"), .time_style = s.str("timeStyle"), .cycle = s.str("_cycle") };
        const mask: u16 = @intFromFloat(s.extra.asNum());
        for (fields) |f| {
            if ((mask & f.bit()) == 0) continue;
            const value = if (f == .fractionalSecondDigits) fractions[s.number("fractionalSecondDigits", 0)] else s.str(@tagName(f));
            result.set(f, value);
        }
        const target = kind orelse {
            if (!result.styled() and !result.any(mode)) result.defaults(mode);
            return result;
        };
        if (result.styled()) {
            if (target == .PlainTime) result.date_style = "";
            if (target == .PlainDate or target == .PlainMonthDay or target == .PlainYearMonth) result.time_style = "";
            if (!result.styled()) return vm.typeError("Date or time style is incompatible with Temporal value");
            return result;
        }
        if (target.exact()) {
            if (!result.any(.all)) result.defaults(if (mode == .zoned) .zoned else .all);
            return result;
        }
        const supplied = result.any(.all);
        for (fields) |f| if (!f.relevant(target)) result.set(f, "");
        if (!result.any(.all)) {
            if (supplied) return vm.typeError("No applicable format options for Temporal value");
            for ([_]Field{ .year, .month, .day, .hour, .minute, .second }) |f| if (f.relevant(target)) result.set(f, "numeric");
        }
        return result;
    }
};

pub fn init(vm: *VM, s: *State, m: *opt.Match, o: V, mode: Mode, explicit_zone: ?*const zone.Zone) Error!void {
    const requested = try opt.unicodeOption(vm, o, "calendar");
    const numbering = try opt.unicodeOption(vm, o, "numberingSystem");
    const hour12 = try opt.boolean(vm, o, "hour12");
    const hour_cycle = try opt.option(vm, o, "hourCycle", &loc.cycles, null);
    const calendar = if (requested) |id| @import("locale.zig").canonicalValue("ca", try std.ascii.allocLowerString(vm.temp(), id)) else "";
    const extension = m.requested.get("ca") orelse "";
    const ca = try m.key(vm, "ca", if (opt.oneOf(calendar, &loc.calendars) or eq(calendar, "islamic")) calendar else null, opt.oneOf(extension, &loc.calendars) or eq(extension, "islamic"), (try loc.calendarList(vm, m.selected))[0]);
    // Keep the requested extension in the resolved locale while using the
    // tabular algorithm in place of the legacy observational calendar.
    const chosen = if (eq(ca, "islamic")) "islamic-tbla" else ca;
    const nu = try m.numbering(vm, numbering);
    const default = (try loc.hourCycles(vm, m.selected))[0];
    const cycle = if (hour12) |twelve| if (twelve) if (eq(m.selected.base.lang, "ja")) "h11" else "h12" else "h23" else try m.key(vm, "hc", hour_cycle, opt.oneOf(m.requested.get("hc") orelse "", &loc.cycles), default);
    const time_zone = try opt.read(vm, o, "timeZone");
    if (explicit_zone != null and !time_zone.is(V.undef)) return vm.typeError("Cannot override a ZonedDateTime time zone");
    s.tz = explicit_zone orelse if (time_zone.is(V.undef)) zone.local(vm) else try zone.find(vm, try vm.string(time_zone));
    var spec = Spec{ .cycle = cycle };
    var mask: u16 = 0;
    for (fields) |f| {
        const key = @tagName(f);
        if (f == .fractionalSecondDigits) {
            const digits = try opt.numericField(vm, try opt.read(vm, o, key), 1, 3, 0, key);
            spec.set(f, fractions[digits]);
        } else spec.set(f, try m.string(vm, o, key, f.allowed(), ""));
        if (spec.has(f)) mask |= f.bit();
    }
    _ = try m.string(vm, o, "formatMatcher", &.{ "basic", "best fit" }, "best fit");
    spec.date_style = try m.string(vm, o, "dateStyle", &styles, "");
    spec.time_style = try m.string(vm, o, "timeStyle", &styles, "");
    if (spec.styled()) {
        if (mask != 0) return vm.typeError("Invalid option : option");
        if (mode == .time and spec.date_style.len != 0 or mode == .date and spec.time_style.len != 0) return vm.typeError(if (mode == .time) "Invalid option : dateStyle" else "Invalid option : timeStyle");
    } else if (!spec.any(mode)) spec.defaults(mode);

    if (!spec.styled()) {
        const patterns = @import("intl_date_pattern.zig");
        const data = patterns.dataFor(&.{ .kind = .DateTimeFormat, .data = m.data }, try t.Calendar.parse(vm, chosen));
        try patterns.clockWidths(vm, &spec, data);
    }
    s.extra = V.int(mask);
    try s.put(vm, "_mode", @tagName(mode));
    try s.put(vm, "_cycle", cycle);
    try s.put(vm, "calendar", chosen);
    try s.put(vm, "numberingSystem", nu);
    try s.put(vm, "timeZone", if (vm.options.dialect.d8) loc.shellZone(s.tz.canonical()) else s.tz.id);
    if (spec.has(.hour) or spec.time_style.len != 0) {
        try s.put(vm, "hourCycle", cycle);
        try s.set(vm, "hour12", V.boolean(spec.twelve()));
    }
    for (fields) |f| if (spec.has(f)) {
        const key = @tagName(f);
        if (f == .fractionalSecondDigits) try s.set(vm, key, V.int(spec.get(f)[0] - '0')) else try s.put(vm, key, spec.get(f));
    };
    if (spec.date_style.len != 0) try s.put(vm, "dateStyle", spec.date_style);
    if (spec.time_style.len != 0) try s.put(vm, "timeStyle", spec.time_style);
}
