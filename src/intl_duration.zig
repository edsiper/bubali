//! DurationFormat shares the Temporal duration bounds, the exact decimal
//! number formatter, and the unit list templates.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("value.zig").Value;
const Name = []const u8;
const eq = @import("text.zig").eq;
const arg = @import("builtins.zig").arg;
const opt = @import("intl_options.zig");
const State = opt.State;
const Parts = @import("intl_parts.zig").Parts;
const Decimal = @import("decimal.zig").Decimal;
const math = @import("temporal_math.zig");
const Duration = math.Duration;
const names = math.Unit.names;
const displays = [_]Name{
    "yearsDisplay",        "monthsDisplay",       "weeksDisplay",       "daysDisplay", "hoursDisplay", "minutesDisplay", "secondsDisplay",
    "millisecondsDisplay", "microsecondsDisplay", "nanosecondsDisplay",
};
const styles = [_]Name{ "long", "short", "narrow", "numeric", "2-digit" };
fn numeric(s: Name) bool {
    return eq(s, "numeric") or eq(s, "2-digit");
}
fn hoursPattern(data: @import("cldr.zig").Node) Name {
    const pattern = data.path(&.{ "units", "durationUnit-type-hms", "durationUnitPattern" }).str();
    return if (pattern.len == 0) "h:mm:ss" else pattern;
}
pub fn init(vm: *VM, s: *State, m: *opt.Match, o: V) Error!void {
    try s.put(vm, "numberingSystem", try m.numbering(vm, try opt.unicodeOption(vm, o, "numberingSystem")));
    const base = try opt.string(vm, o, "style", &.{ "long", "short", "narrow", "digital" }, "short");
    try s.put(vm, "style", base);
    var previous: Name = "";
    for (names, 0..) |unit, i| {
        const allowed: []const Name = if (i < 4) styles[0..3] else if (i < 7) &styles else styles[0..4];
        const provided = try opt.option(vm, o, unit, allowed, null);
        var always = true;
        var style: Name = undefined;
        if (provided) |value| style = value else if (eq(base, "digital")) {
            style = if (i < 4) "short" else "numeric";
            always = i >= 4 and i < 7;
        } else if (numeric(previous)) {
            style = "numeric";
            always = i == 5 or i == 6;
        } else {
            style = base;
            always = false;
        }
        const fractional = i >= 7 and numeric(style);
        const display = try opt.string(vm, o, displays[i], &.{ "auto", "always" }, if (always and !fractional) "always" else "auto");
        if ((fractional and eq(display, "always")) or (numeric(previous) and !numeric(style)))
            return vm.rangeError("Incompatible duration styles");
        if (i == 4 and numeric(style) and std.mem.startsWith(u8, hoursPattern(m.data), "hh")) style = "2-digit";
        if ((i == 5 or i == 6) and numeric(previous)) style = "2-digit";
        if (i >= 4) previous = style;
        try s.put(vm, unit, style);
        try s.put(vm, displays[i], display);
    }
    const digits = try opt.read(vm, o, "fractionalDigits");
    if (!digits.is(V.undef)) try s.set(vm, "fractionalDigits", V.int(try opt.numeric(vm, digits, 0, 9, 0)));
}
fn count(vm: *VM, d: Duration, unit: usize, fractional: bool) Error!Decimal {
    var value = d.fields[unit];
    if (fractional) {
        for (d.fields[unit + 1 ..]) |part| value = value * 1000 + part;
    }
    var buf: [64]u8 = undefined;
    const number = try Decimal.parse(vm.temp(), std.fmt.bufPrint(&buf, "{d}", .{@abs(value)}) catch unreachable);
    return if (fractional) number.scale(-3 * (@as(i64, 9) - @as(i64, @intCast(unit)))) else number;
}
fn shown(s: *State, unit: usize, value: Decimal) bool {
    return !value.zero() or eq(s.str(displays[unit]), "always");
}
fn element(vm: *VM, s: *State, i: usize, x: Decimal, digital: bool, fractional: bool, minus: bool) Error!Parts {
    const unit = names[i][0 .. names[i].len - 1];
    const style = s.str(names[i]);
    var formatter = State{ .kind = .NumberFormat, .locale_id = s.locale_id, .data = s.data };
    try formatter.set(vm, "numberingSystem", s.get("numberingSystem"));
    if (digital) {
        if (eq(style, "2-digit")) try formatter.set(vm, "minimumIntegerDigits", V.int(2));
        try formatter.set(vm, "useGrouping", V.no);
    } else {
        try formatter.put(vm, "style", "unit");
        try formatter.put(vm, "unit", unit);
        try formatter.put(vm, "unitDisplay", style);
    }
    if (fractional) {
        try formatter.set(vm, "maximumFractionDigits", V.int(s.number("fractionalDigits", 9)));
        try formatter.set(vm, "minimumFractionDigits", V.int(s.number("fractionalDigits", 0)));
        try formatter.put(vm, "roundingMode", "trunc");
    }
    var value = x;
    value.negative = minus;
    const out = try @import("intl_number.zig").format(vm, &formatter, value);
    for (out.list.items) |*part| part.unit = unit;
    return out;
}
fn clock(vm: *VM, s: *State, d: Duration, first: usize, minus: bool) Error!Parts {
    const hours = try count(vm, d, 4, false);
    const minutes = try count(vm, d, 5, false);
    const seconds = try count(vm, d, 6, true);
    const show_hours = first == 4 and shown(s, 4, hours);
    const show_seconds = shown(s, 6, seconds);
    const show_minutes = first <= 5 and ((show_hours and show_seconds) or shown(s, 5, minutes));
    const separator: Name = if (std.mem.findScalar(u8, hoursPattern(s.data), '.') != null) "." else ":";
    var out = Parts{};
    for ([_]Decimal{ hours, minutes, seconds }, [_]bool{ show_hours, show_minutes, show_seconds }, 4..) |value, show, i| {
        if (!show) continue;
        const first_value = out.list.items.len == 0;
        if (!first_value) try out.literal(vm, separator);
        const part = try element(vm, s, i, value, true, i == 6, minus and first_value);
        try out.append(vm, part.list.items);
    }
    return out;
}
pub fn format(vm: *VM, s: *State, d: Duration) Error!Parts {
    var items: std.ArrayList(Parts) = .empty;
    const negative = d.sign() < 0;
    for (names, 0..) |name, i| {
        const minus = negative and items.items.len == 0;
        if (i >= 4 and i <= 6 and numeric(s.str(name))) {
            const time = try clock(vm, s, d, i, minus);
            if (time.list.items.len != 0) try items.append(vm.temp(), time);
            break;
        }
        const fractional = i >= 6 and i < 9 and numeric(s.str(names[i + 1]));
        const value = try count(vm, d, i, fractional);
        if (shown(s, i, value)) try items.append(vm.temp(), try element(vm, s, i, value, false, fractional, minus));
        if (fractional) break;
    }
    const base = s.str("style");
    return @import("intl_list.zig").formatList(vm, s.data, std.mem.sliceTo(s.locale_id.bytes(), '-'), "unit", if (eq(base, "digital")) "short" else base, items.items);
}
pub fn invoke(vm: *VM, s: *State, input: V, as_parts: bool) Error!V {
    const d = try @import("temporal_types.zig").duration(vm, input, null);
    return (try format(vm, s, d)).result(vm, as_parts);
}
pub fn toLocale(vm: *VM, d: Duration, args: []const V) Error!V {
    var s = try @import("intl.zig").initialize(vm, .DurationFormat, arg(args, 0), arg(args, 1));
    return (try format(vm, &s, d)).result(vm, false);
}
