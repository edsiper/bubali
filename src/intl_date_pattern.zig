//! Select and adapt CLDR date and time skeletons. Pattern letters retain
//! locale-specific order, separators, stand-alone forms and quoted text.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const Name = []const u8;
const eq = @import("text.zig").eq;
const t = @import("temporal_types.zig");
const Calendar = t.Calendar;
const State = @import("intl_options.zig").State;
const opts = @import("intl_date_options.zig");
const Spec = opts.Spec;
const Field = opts.Field;
const Node = @import("cldr.zig").Node;
const interpolate = @import("intl_parts.zig").interpolate;
const fallback = @import("intl_numeric.zig").fallback;
const List = std.ArrayList(u8);
pub fn dataFor(s: *const State, c: Calendar) Node {
    const key = switch (c) {
        .gregory, .iso8601 => "ca-gregorian",
        .@"islamic-civil", .@"islamic-tbla", .@"islamic-umalqura" => "ca-islamic",
        .ethioaa, .ethiopic => "ca-ethiopic",
        .chinese => "ca-chinese",
        .dangi => "ca-dangi",
        .buddhist => "ca-buddhist",
        .coptic => "ca-coptic",
        .hebrew => "ca-hebrew",
        .indian => "ca-indian",
        .japanese => "ca-japanese",
        .persian => "ca-persian",
        .roc => "ca-roc",
    };
    return s.data.get(key).fallback(s.data.get("ca-gregorian"));
}
pub fn east(c: Calendar) bool {
    return c == .chinese or c == .dangi;
}
pub fn letterField(c: u8) ?Field {
    return switch (c) {
        'E', 'e', 'c' => .weekday,
        'G' => .era,
        'y', 'Y', 'r', 'u', 'U' => .year,
        'M', 'L' => .month,
        'd' => .day,
        'a', 'b', 'B' => .dayPeriod,
        'h', 'H', 'K', 'k' => .hour,
        'm' => .minute,
        's' => .second,
        'S' => .fractionalSecondDigits,
        'z', 'v', 'V', 'O', 'X', 'x', 'Z' => .timeZoneName,
        else => null,
    };
}
fn textWidth(n: usize) Name {
    return if (n == 5) "narrow" else if (n >= 4) "long" else "short";
}
fn styleWidths(s: *Spec, pattern: Name) void {
    var i: usize = 0;
    var quote = false;
    while (i < pattern.len) {
        const ch = pattern[i];
        const start = i;
        i += 1;
        if (ch == '\'') {
            quote = !quote;
            continue;
        }
        if (quote) continue;
        const f = letterField(ch) orelse continue;
        while (i < pattern.len and pattern[i] == ch) i += 1;
        const n = i - start;
        const numeric = if (n == 2) "2-digit" else "numeric";
        s.set(f, switch (f) {
            .month => if (n >= 3) textWidth(n) else numeric,
            .era, .weekday, .dayPeriod, .timeZoneName => textWidth(n),
            else => numeric,
        });
    }
}
fn skeleton(vm: *VM, s: Spec, era: bool, wide_year: bool, month: Name) Error!Name {
    var result: List = .empty;
    const a = vm.temp();
    if (era) try result.append(a, 'G');
    if (s.has(.year)) try result.appendSlice(a, if (wide_year) "yyyy" else "y");
    if (s.has(.month)) try result.appendSlice(a, month);
    if (s.has(.weekday)) try result.append(a, 'E');
    if (s.has(.day)) try result.append(a, 'd');
    return result.items;
}
fn patternText(value: Node) Name {
    return fallback(value.str(), value.val("_value"));
}
fn datePattern(vm: *VM, spec: Spec, data: Node, c: Calendar) Error!Name {
    const available = data.get("dateTimeFormats").get("availableFormats");
    const year = spec.has(.year);
    const month = spec.get(.month);
    const day = spec.has(.day);
    if (!year and month.len == 0 and !day and !spec.has(.weekday) and !spec.has(.era)) return "";
    const implicit_era = switch (c) {
        .buddhist, .indian, .japanese, .persian, .roc, .coptic, .ethiopic, .ethioaa, .@"islamic-civil", .@"islamic-tbla", .@"islamic-umalqura" => year,
        else => false,
    };
    const era = (spec.has(.era) or implicit_era) and !east(c);
    const month_key = if (eq(month, "long")) "MMMM" else if (eq(month, "short") or eq(month, "narrow")) "MMM" else "M";
    const date_count = @as(u8, @intFromBool(year)) + @as(u8, @intFromBool(day)) + @as(u8, @intFromBool(month.len != 0));
    if (c == .iso8601 and date_count == 3 and eq(month_key, "M") and !spec.has(.weekday) and !era) return "y-MM-dd";
    // CLDR distinguishes the era-explicit Gy... skeletons from the
    // calendar's normal yyyy... skeletons. The latter can themselves
    // contain an era, depending on the locale and other requested fields.
    if (implicit_era and !spec.has(.era)) {
        const p = patternText(available.get(try skeleton(vm, spec, false, true, month_key)));
        if (p.len != 0) return p;
        if (eq(month_key, "MMMM")) {
            const abbreviated = patternText(available.get(try skeleton(vm, spec, false, true, "MMM")));
            if (abbreviated.len != 0) return abbreviated;
        }
    }
    for ([_]bool{ true, false }) |first| {
        var pattern: Name = "";
        const wide = east(c) and date_count > 1;
        for ([_]bool{ wide, !wide }) |wide_year| {
            const key = try skeleton(vm, spec, first and era, wide_year, month_key);
            pattern = patternText(available.get(key));
            if (pattern.len == 0 and eq(month_key, "MMMM")) pattern = patternText(available.get(try skeleton(vm, spec, first and era, wide_year, "MMM")));
            if (pattern.len != 0 or !year) break;
        }
        if (pattern.len != 0) {
            if (era and std.mem.findScalar(u8, pattern, 'G') == null) return std.mem.concat(vm.temp(), u8, &.{ pattern, " G" });
            return pattern;
        }
        if (!era) break;
    }
    // A locale can omit unusual combinations such as a standalone era
    // or a weekday with a year. Preserve every requested field.
    var out: List = .empty;
    for ([_]struct { Field, Name }{ .{ .weekday, "EEE" }, .{ .month, month_key }, .{ .day, "d" }, .{ .year, if (east(c)) "r(U)" else "y" }, .{ .era, "G" } }) |item| {
        if (!spec.has(item[0]) or (item[0] == .era and !era)) continue;
        if (out.items.len != 0) try out.append(vm.temp(), ' ');
        try out.appendSlice(vm.temp(), item[1]);
    }
    return out.items;
}

fn timePattern(vm: *VM, spec: Spec, data: Node) Error!Name {
    const a = vm.temp();
    const available = data.get("dateTimeFormats").get("availableFormats");
    const hour = spec.has(.hour);
    const minute = spec.has(.minute);
    const second = spec.has(.second);
    const fraction = spec.has(.fractionalSecondDigits);
    const flexible = spec.has(.dayPeriod) and (!hour or spec.twelve());
    const zone = spec.has(.timeZoneName);
    var key: List = .empty;
    if (flexible) try key.append(a, 'B');
    if (hour) try key.append(a, if (spec.twelve()) 'h' else 'H');
    if (minute or hour and second) try key.append(a, 'm');
    if (second) try key.append(a, 's');
    // Zone position and punctuation are part of the skeleton. The
    // actual zone type and width still come from the requested options.
    var pattern: Name = "";
    if (zone and hour) {
        try key.append(a, 'v');
        pattern = available.val(key.items);
        _ = key.pop();
    }
    const zone_in_pattern = pattern.len != 0;
    if (!zone_in_pattern) pattern = available.val(key.items);
    if (pattern.len == 0) {
        if (hour) {
            const simplified = if (flexible) key.items[1..] else key.items;
            pattern = fallback(available.val(simplified), if (spec.twelve()) "h a" else "HH");
            if (flexible) pattern = try std.mem.replaceOwned(u8, a, pattern, "a", "B");
        } else if (minute and second) pattern = "mm:ss" else if (minute) pattern = "m" else if (second) pattern = "s" else if (flexible) pattern = "B";
    }
    if (hour and !flexible and std.mem.findScalar(u8, pattern, 'B') != null)
        pattern = try std.mem.replaceOwned(u8, a, pattern, "B", "a");
    if (fraction) {
        if (pattern.len == 0) pattern = "S" else if (std.mem.findScalar(u8, pattern, 's') == null) pattern = try std.mem.concat(a, u8, &.{ pattern, ":ss" });
    }
    if (zone) {
        const in_parens = std.mem.find(u8, patternText(data.get("timeFormats").get("long")), "(z)") != null;
        if (!zone_in_pattern) {
            pattern = if (pattern.len == 0) "z" else try std.mem.concat(a, u8, &.{ pattern, if (in_parens) " (z)" else " z" });
        } else if (in_parens and std.mem.endsWith(u8, pattern, " v")) {
            pattern = try std.mem.concat(a, u8, &.{ pattern[0 .. pattern.len - 1], "(v)" });
        }
    }
    return pattern;
}
/// Normalize component widths to those in the selected clock pattern.
/// E.g. minute and second require padding when joined to an hour.
pub fn clockWidths(vm: *VM, spec: *Spec, data: Node) Error!void {
    if (!spec.has(.hour) and !spec.has(.minute) and !spec.has(.second)) return;
    var actual = Spec{};
    styleWidths(&actual, try timePattern(vm, spec.*, data));
    for ([_]Field{ .hour, .minute, .second }) |f| {
        if (spec.has(f) and eq(actual.get(f), "2-digit")) spec.set(f, "2-digit");
    }
}
pub const Pattern = struct {
    raw: Name,
    spec: Spec,
    calendar: Calendar,
    data: Node,
    language: Name,
    field_numbers: Name = "",

    pub fn create(vm: *VM, s: *const State, kind: ?t.Kind) Error!Pattern {
        const c = try Calendar.parse(vm, s.str("calendar"));
        const data = dataFor(s, c);
        var spec = try Spec.from(vm, s, kind);
        const language = std.mem.sliceTo(s.locale_id.bytes(), '-');
        var field_numbers: Name = "";
        var date: Name = "";
        var time: Name = "";
        if (spec.styled()) {
            if (spec.date_style.len != 0) {
                const form = data.get("dateFormats").get(spec.date_style);
                date = patternText(form);
                field_numbers = form.val("_numbers");
                if (kind == .PlainYearMonth or kind == .PlainMonthDay) {
                    styleWidths(&spec, date);
                    spec.set(.weekday, "");
                    if (kind == .PlainYearMonth) spec.set(.day, "") else {
                        spec.set(.year, "");
                        spec.set(.era, "");
                    }
                    date = try datePattern(vm, spec, data, c);
                }
            }
            if (spec.time_style.len != 0) {
                time = patternText(data.get("timeFormats").get(spec.time_style));
                var time_spec = Spec{ .cycle = spec.cycle };
                styleWidths(&time_spec, time);
                const has_zone = time_spec.has(.timeZoneName);
                const plain = kind != null and !kind.?.exact();
                const uses_twelve = std.mem.findAny(u8, time, "hK") != null;
                if (plain and has_zone or spec.twelve() != uses_twelve) {
                    time_spec.set(.dayPeriod, "");
                    if (plain) time_spec.set(.timeZoneName, "");
                    time = try timePattern(vm, time_spec, data);
                    spec.set(.timeZoneName, time_spec.get(.timeZoneName));
                }
            }
        } else {
            date = try datePattern(vm, spec, data, c);
            time = try timePattern(vm, spec, data);
        }
        const label = if (spec.date_style.len != 0) spec.date_style else if (eq(spec.get(.month), "long")) "long" else "short";
        // Non-Gregorian calendars inherit locale-specific time connectors.
        const standard = s.data.get("ca-gregorian").get("dateTimeFormats-atTime").get("standard").get(label);
        var connector = standard.fallback(data.get("dateTimeFormats-atTime").get("standard").get(label)).fallback(data.get("dateTimeFormats").get(label)).str();
        if (vm.options.dialect.d8 and eq(language, "zh") and eq(connector, "{1}{0}"))
            connector = if (eq(label, "short")) "{1}\u{2009}{0}" else "{1} {0}";
        const pattern = if (date.len == 0) time else if (time.len == 0) date else try interpolate(vm, fallback(connector, "{1}, {0}"), &.{ time, date });
        return .{ .raw = pattern, .spec = spec, .calendar = c, .data = data, .language = language, .field_numbers = field_numbers };
    }
};
