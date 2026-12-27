//! DateTimeFormat and the locale methods of Date and Temporal.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("value.zig").Value;
const Name = []const u8;
const eq = @import("text.zig").eq;
const arg = @import("builtins.zig").arg;
const cal = @import("calendar.zig");
const t = @import("temporal_types.zig");
const zone = @import("temporal_zone.zig");
const opt = @import("intl_options.zig");
const State = opt.State;
const config = @import("intl_date_options.zig");
const Pattern = @import("intl_date_pattern.zig").Pattern;
const fields = @import("intl_date_fields.zig");
const parts = @import("intl_parts.zig");
const Part = parts.Part;
const Parts = parts.Parts;

fn create(vm: *VM, args: []const V, mode: config.Mode, explicit_zone: ?*const zone.Zone) Error!State {
    const locales = arg(args, 0);
    const cache: ?opt.Default = if (explicit_zone == null and arg(args, 1).is(V.undef)) switch (mode) {
        .date => .date,
        .time => .time,
        .all => .all,
        else => null,
    } else null;
    if (cache) |key| if (key.get(vm, locales)) |cached| return cached.*;
    var s = State{ .kind = .DateTimeFormat };
    const list = try opt.canonicalList(vm, arg(args, 0));
    const o = try opt.options(vm, arg(args, 1), true);
    var m = try opt.resolve(vm, list, o, .DateTimeFormat);
    m.caller = switch (mode) {
        .date => "Date.prototype.toLocaleDateString",
        .time => "Date.prototype.toLocaleTimeString",
        else => "Date.prototype.toLocaleString",
    };
    try config.init(vm, &s, &m, o, mode, explicit_zone);
    try m.apply(vm, &s);
    if (cache) |key| try key.save(vm, locales, s);
    return s;
}
fn temporal(vm: *VM, s: *const State, record: t.Record, allow_zoned: bool) Error!fields.Value {
    const k = record.kind;
    if (k == .Duration or k == .ZonedDateTime and !allow_zoned) return vm.typeError("Unsupported Temporal value in DateTimeFormat");
    if (k.calendar() and !eq(@tagName(record.calendar), s.str("calendar")) and
        (record.calendar != .iso8601 or k == .PlainMonthDay or k == .PlainYearMonth)) return vm.rangeError("Calendar mismatch");
    return .{ .ns = record.ns, .plain = !k.exact(), .kind = k };
}
fn legacy(vm: *VM, n: f64) Error!fields.Value {
    if (!(@abs(n) <= cal.max_ms)) return vm.rangeError("Invalid time value");
    return .{ .ns = @as(i128, @intFromFloat(n)) * 1_000_000 };
}
fn toValue(vm: *VM, v: V) Error!V {
    if (v.is(V.undef)) return V.int(@as(i64, @intCast(@divFloor(try vm.wallClock(), std.time.ns_per_ms))));
    if (t.get(v)) |record| if (record.kind != .Duration) return v;
    return V.num(try vm.number(v));
}
fn value(vm: *VM, s: *const State, input: V) Error!fields.Value {
    if (t.get(input)) |record| return temporal(vm, s, record.*, false);
    return legacy(vm, input.asNum());
}
pub fn localZoneName(vm: *VM, ms: i64) Error!Name {
    const s = try create(vm, &.{}, .all, null);
    return fields.zoneLabel(vm, &s, try @import("intl_numeric.zig").Symbols.init(vm, &s), @as(i128, ms) * 1_000_000, "long");
}
pub fn dateLocale(vm: *VM, n: f64, name: Name, args: []const V) Error!V {
    if (!std.math.isFinite(n)) return vm.str("Invalid Date");
    const mode: config.Mode = if (eq(name, "toLocaleDateString")) .date else if (eq(name, "toLocaleTimeString")) .time else .all;
    const s = try create(vm, args, mode, null);
    const pattern = try Pattern.create(vm, &s, null);
    return (try fields.render(vm, &s, pattern, try legacy(vm, n))).result(vm, false);
}
pub fn temporalLocale(vm: *VM, r: t.Record, args: []const V) Error!V {
    if (r.kind == .Duration) return @import("intl_duration.zig").toLocale(vm, r.duration, args);
    const zoned = r.kind == .ZonedDateTime;
    const mode: config.Mode = switch (r.kind) {
        .PlainDate, .PlainYearMonth, .PlainMonthDay => .date,
        .PlainTime => .time,
        .ZonedDateTime => .zoned,
        else => .all,
    };
    const s = try create(vm, args, mode, if (zoned) r.tz else null);
    const converted = try temporal(vm, &s, r, true);
    const pattern = try Pattern.create(vm, &s, r.kind);
    return (try fields.render(vm, &s, pattern, converted)).result(vm, false);
}
fn source(vm: *VM, out: *Parts, items: []const Part, tag: Name) Error!void {
    const start = out.list.items.len;
    try out.append(vm, items);
    for (out.list.items[start..]) |*p| p.source = tag;
}
fn same(a: Part, b: Part) bool {
    return eq(a.kind, b.kind) and eq(a.value, b.value);
}
fn component(items: []const Part, kind: Name) Name {
    for (items) |item| if (eq(item.kind, kind)) return item.value;
    return "";
}
fn interval(vm: *VM, s: *const State, pattern: Pattern, left: Parts, right: Parts) Error!Parts {
    var result = Parts{};
    const a = left.list.items;
    const b = right.list.items;
    const shortest = @min(a.len, b.len);
    var prefix: usize = 0;
    while (prefix < shortest and same(a[prefix], b[prefix])) prefix += 1;
    if (prefix == shortest and a.len == b.len) {
        try source(vm, &result, a, "shared");
        return result;
    }
    var suffix: usize = 0;
    while (suffix + prefix < shortest and same(a[a.len - 1 - suffix], b[b.len - 1 - suffix])) suffix += 1;
    const year_equal = eq(component(a, "year"), component(b, "year")) and eq(component(a, "relatedYear"), component(b, "relatedYear")) and eq(component(a, "era"), component(b, "era"));
    const month_equal = eq(component(a, "month"), component(b, "month"));
    const day_equal = eq(component(a, "day"), component(b, "day"));
    const month = pattern.spec.get(.month);
    const named = eq(month, "short") or eq(month, "long") or (pattern.spec.date_style.len != 0 and !eq(pattern.spec.date_style, "short"));
    if (!year_equal or (!named and (!month_equal or !day_equal))) {
        prefix = 0;
        suffix = 0;
    } else if (!month_equal or !day_equal) {
        if (!month_equal) prefix = 0;
        while (suffix != 0) {
            const candidate = a[a.len - suffix];
            if (eq(candidate.kind, "year") or eq(candidate.kind, "relatedYear") or eq(candidate.kind, "era")) break;
            if (eq(candidate.kind, "literal") and suffix > 1 and (eq(a[a.len - suffix + 1].kind, "year") or eq(a[a.len - suffix + 1].kind, "relatedYear"))) break;
            suffix -= 1;
        }
    } else {
        // A repeated date can be shared, but a time is a single unit.
        for (a[0..prefix], 0..) |item, i| if (opt.oneOf(item.kind, &.{ "hour", "minute", "second", "fractionalSecond" })) {
            prefix = i;
            break;
        };
        while (suffix != 0) {
            const candidate = a[a.len - suffix];
            if (eq(candidate.kind, "dayPeriod") or eq(candidate.kind, "timeZoneName") or (eq(candidate.kind, "literal") and suffix > 1 and opt.oneOf(a[a.len - suffix + 1].kind, &.{ "dayPeriod", "timeZoneName" }))) break;
            suffix -= 1;
        }
    }
    const interval_data = pattern.data.path(&.{ "dateTimeFormats", "intervalFormats" });
    const separator = try parts.interpolate(vm, interval_data.val("intervalFormatFallback"), &.{ "", "" });
    try source(vm, &result, a[0..prefix], "shared");
    try source(vm, &result, a[prefix .. a.len - suffix], "startRange");
    try result.literal(vm, if (separator.len == 0) " – " else try fields.spacing(vm, s, separator));
    result.list.items[result.list.items.len - 1].source = "shared";
    try source(vm, &result, b[prefix .. b.len - suffix], "endRange");
    try source(vm, &result, a[a.len - suffix ..], "shared");
    return result;
}

pub fn invoke(vm: *VM, s: *State, name: Name, args: []const V) Error!V {
    const first = arg(args, 0);
    const second = arg(args, 1);
    const as_parts = std.mem.endsWith(u8, name, "ToParts");
    const range = std.mem.find(u8, name, "Range") != null;
    if (range and (first.is(V.undef) or second.is(V.undef))) return vm.typeError("Date range requires two endpoints");
    const x = try toValue(vm, first);
    const y = if (range) try toValue(vm, second) else V.undef;
    if (range) {
        const xr = t.get(x);
        const yr = t.get(y);
        if ((xr == null) != (yr == null) or (xr != null and xr.?.kind != yr.?.kind)) return vm.typeError("Date range types differ");
    }
    const converted = try value(vm, s, x);
    const pattern = try Pattern.create(vm, s, converted.kind);
    const left = try fields.render(vm, s, pattern, converted);
    if (!range) return left.result(vm, as_parts);
    const right = try fields.render(vm, s, pattern, try value(vm, s, y));
    return (try interval(vm, s, pattern, left, right)).result(vm, as_parts);
}
