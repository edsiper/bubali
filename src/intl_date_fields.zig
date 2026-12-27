//! Render application-visible DateTimeFormat parts from a CLDR pattern.
//! Time-zone offsets apply to instants only. A plain record is interpreted
//! as a set of wall-clock fields, even inside a skipped local date.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const Name = []const u8;
const text = @import("text.zig");
const eq = text.eq;
const cal = @import("calendar.zig");
const calendars = @import("calendars.zig");
const t = @import("temporal_types.zig");
const zone = @import("temporal_zone.zig");
const State = @import("intl_options.zig").State;
const Fields = @import("intl_date_options.zig");
const Field = Fields.Field;
const patterns = @import("intl_date_pattern.zig");
const Pattern = patterns.Pattern;
const cldr = @import("cldr.zig");
const Node = cldr.Node;
const numeric = @import("intl_numeric.zig");
const fallback = numeric.fallback;
const Symbols = numeric.Symbols;
const parts = @import("intl_parts.zig");
const Parts = parts.Parts;
const interpolate = parts.interpolate;
const han_days = [_]Name{
    "初一",
    "初二",
    "初三",
    "初四",
    "初五",
    "初六",
    "初七",
    "初八",
    "初九",
    "初十",
    "十一",
    "十二",
    "十三",
    "十四",
    "十五",
    "十六",
    "十七",
    "十八",
    "十九",
    "二十",
    "廿一",
    "廿二",
    "廿三",
    "廿四",
    "廿五",
    "廿六",
    "廿七",
    "廿八",
    "廿九",
    "三十",
};

/// ICU switched many time and interval patterns to narrow or thin spaces.
/// Preserve the web-compatible ASCII form only in the configured languages.
pub fn spacing(vm: *VM, s: *const State, literal: Name) Error!Name {
    const compat = vm.options.date_compat;
    if (!eq(compat, "*") and !eq(compat, std.mem.sliceTo(s.locale_id.bytes(), '-'))) return literal;
    var result = literal;
    for ([_]Name{ "\u{202f}", "\u{2009}" }) |space| {
        if (std.mem.find(u8, result, space) != null) result = try std.mem.replaceOwned(u8, vm.temp(), result, space, " ");
    }
    return result;
}

fn widthName(n: usize) Name {
    return if (n == 5) "narrow" else if (n >= 4) "wide" else "abbreviated";
}
fn width(requested: Name, n: usize) usize {
    if (eq(requested, "long")) return 4;
    if (eq(requested, "short")) return 3;
    if (eq(requested, "narrow")) return 5;
    if (eq(requested, "2-digit")) return 2;
    return n;
}
fn decimal(vm: *VM, n: i64) Error!Name {
    return std.fmt.allocPrint(vm.temp(), "{d}", .{@abs(n)});
}
fn region(data: Node, id: Name) Node {
    var it = std.mem.tokenizeScalar(u8, id, '/');
    var result = data;
    while (it.next()) |key| result = result.get(key);
    return result;
}
fn metaZone(id: Name, epoch: i128) Name {
    const tz = cldr.table("metaZones").get("metazoneInfo").get("timezone");
    var entries = region(tz, id);
    if (!entries.exists()) {
        // CLDR retains a stable first spelling for renamed IANA zones.
        const zones = cldr.keyword("tz");
        for (0..zones.len()) |i| {
            const r = zones.at(i);
            if (!eq(r.val("_iana"), id)) continue;
            entries = region(tz, std.mem.sliceTo(r.val("_alias"), ' '));
            break;
        }
    }
    const dt = cal.DateTime.fromNanos(epoch);
    var buf: [40]u8 = undefined;
    const instant = std.fmt.bufPrint(&buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{ @abs(dt.date.year), @abs(dt.date.month), @abs(dt.date.day), @abs(dt.time.hour), @abs(dt.time.minute) }) catch return "";
    for (0..entries.len()) |i| {
        const item = entries.at(i).get("usesMetazone");
        const from = item.val("_from");
        const end = item.val("_to");
        if (from.len != 0 and (dt.date.year < 0 or (dt.date.year <= 9999 and std.mem.lessThan(u8, instant, from)))) continue;
        if (end.len != 0 and (dt.date.year > 9999 or (dt.date.year >= 0 and !std.mem.lessThan(u8, instant, end)))) continue;
        return item.val("_mzone");
    }
    return "";
}
pub fn zoneLabel(vm: *VM, s: *const State, sym: Symbols, ns: i128, style: Name) Error!Name {
    const info = s.tz.offset(@intCast(@divFloor(ns, 1_000_000_000)));
    const data = s.descriptions(vm).get("timeZoneNames");
    const long = std.mem.startsWith(u8, style, "long");
    const generic = std.mem.endsWith(u8, style, "Generic");
    const id = s.tz.canonical();
    if (!std.mem.endsWith(u8, style, "Offset") and id.len != 0 and id[0] != '+' and id[0] != '-') {
        const key = if (eq(id, "UTC")) "Etc/UTC" else id;
        const type_key = if (generic) "generic" else if (info.dst) "daylight" else "standard";
        const width_key = if (long) "long" else "short";
        const direct = region(data.get("zone"), key).get(width_key).val(type_key);
        if (direct.len != 0) return direct;
        const group = metaZone(key, ns);
        const label = data.get("metazone").get(group).get(width_key).val(type_key);
        if (label.len != 0) return label;
        if (eq(id, "UTC") and !generic) return if (long) "Coordinated Universal Time" else "UTC";
        if (generic and !std.mem.startsWith(u8, key, "Etc/")) {
            const city = std.mem.findScalarLast(u8, key, '/') orelse 0;
            const local_name = region(data.get("zone"), key).val("exemplarCity");
            const location = if (local_name.len != 0) local_name else try std.mem.replaceOwned(u8, vm.temp(), if (city == 0) key else key[city + 1 ..], "_", " ");
            return interpolate(vm, fallback(data.val("regionFormat"), "{0} Time"), &.{location});
        }
    }
    var offset: text.Bytes = .empty;
    if (info.seconds == 0 and (eq(id, "+00:00") or eq(id, "-00:00")) and !std.mem.endsWith(u8, style, "Offset")) {
        const gmt = data.get("metazone").get("GMT").get(if (long) "long" else "short").val("standard");
        if (gmt.len != 0) return gmt;
    }
    {
        // CLDR supplies the sign (including any directional controls) and
        // separator independently for the two sides of Greenwich. A short
        // whole-hour offset stops just after the hour.
        const formats = fallback(data.val("hourFormat"), "+HH:mm;-HH:mm");
        const split = std.mem.findScalar(u8, formats, ';') orelse formats.len;
        const pattern = if (info.seconds < 0 and split < formats.len) formats[split + 1 ..] else formats[0..split];
        const h = std.mem.findScalar(u8, pattern, 'H') orelse 0;
        const m = std.mem.findScalar(u8, pattern, 'm') orelse pattern.len;
        const sep = std.mem.trimStart(u8, pattern[@min(h, m)..m], "H");
        const suffix = std.mem.trimStart(u8, pattern[m..], "m");
        const a = vm.temp();
        try offset.appendSlice(a, pattern[0..h]);
        const secs = @abs(info.seconds);
        try offset.appendSlice(a, try sym.padded(vm, secs / 3600, if (long) 2 else 1));
        if (long or secs % 3600 != 0) {
            try offset.appendSlice(a, sep);
            try offset.appendSlice(a, try sym.padded(vm, secs / 60 % 60, 2));
            if (secs % 60 != 0) {
                try offset.appendSlice(a, sep);
                try offset.appendSlice(a, try sym.padded(vm, secs % 60, 2));
            }
            try offset.appendSlice(a, suffix);
        }
    }
    return interpolate(vm, fallback(data.val("gmtFormat"), "GMT{0}"), &.{offset.items});
}
fn minutes(s: Name) i64 {
    if (s.len != 5) return -1;
    const h = std.fmt.parseInt(i64, s[0..2], 10) catch return -1;
    const m = std.fmt.parseInt(i64, s[3..5], 10) catch return -1;
    return h * 60 + m;
}
fn dayPeriod(lang: Name, time: cal.Time) Name {
    const now = time.hour * 60 + time.minute;
    const rules = cldr.table("dayPeriodRuleSet").get(lang);
    if (now == 720 and time.second == 0 and rules.get("noon").exists()) return "noon";
    for (0..rules.len()) |i| {
        const rule = rules.at(i);
        const start = minutes(rule.val("_from"));
        const end = minutes(rule.val("_before"));
        if (start < 0 or end < 0) continue;
        if (if (end >= start) now >= start and now < end else now >= start or now < end) return rules.key(i);
    }
    return if (time.hour < 12) "am" else "pm";
}
pub const Value = struct {
    ns: i128,
    plain: bool = false,
    kind: ?t.Kind = null,
};
const Renderer = struct {
    vm: *VM,
    s: *const State,
    pattern: Pattern,
    sym: Symbols,
    ns: i128,
    dt: cal.DateTime,
    p: calendars.Parts,
    result: Parts = .{},

    fn month(r: Renderer, ch: u8, n: usize) Error!Name {
        const c = r.pattern.calendar;
        const code = r.p.code(c);
        const data = r.pattern.data;
        const number = code.number;
        const standalone = ch == 'L';
        const context = if (standalone) "stand-alone" else "format";
        const spec = r.pattern.spec;
        const requested = spec.get(.month);
        var size = width(requested, n);
        if (eq(requested, "numeric") and !(patterns.east(c) and n >= 3)) size = if (n == 2) 2 else 1;
        // A textual month skeleton may resolve to a numeric field. This
        // also avoids doubling a month suffix already in the pattern.
        if (n <= 2 and size >= 3) size = n;
        if (c == .hebrew and size < 3) size = 4;
        var name: Name = "";
        if (size >= 3) {
            var index = number;
            if (c == .hebrew) index = if (code.leap) 6 else if (number >= 6) number + 1 else number;
            const key = if (c == .hebrew and number == 6 and calendars.leapMonth(c, r.p.year) != 0) "7-yeartype-leap" else try decimal(r.vm, index);
            const table = data.get("months");
            const width_id = widthName(size);
            name = table.get(context).get(width_id).val(key);
            if (name.len == 0) name = table.get("format").get("wide").val(key);
        }
        if (name.len == 0) name = try r.sym.padded(r.vm, @abs(number), if (size == 2) 2 else 1);
        if (code.leap and patterns.east(c)) {
            const pattern = if (size < 3) data.get("monthPatterns").get("numeric").get("all").val("leap") else data.get("monthPatterns").get(context).get(widthName(size)).val("leap");
            return interpolate(r.vm, fallback(pattern, "{0}bis"), &.{name});
        }
        return name;
    }

    // The legacy single-era presentation uses signed Islamic years.
    // Temporal arithmetic always retains its own two-era semantics.
    fn signedEra(r: Renderer) bool {
        if (!r.vm.options.dialect.d8) return false;
        return switch (r.pattern.calendar) {
            .@"islamic-civil", .@"islamic-tbla", .@"islamic-umalqura" => true,
            else => false,
        };
    }
    fn era(r: Renderer, size: usize) Name {
        const c = r.pattern.calendar;
        const e = r.p.era(if (c == .iso8601) .gregory else c) orelse return "";
        const id = e.name;
        var data = r.pattern.data;
        const era_index: Name = switch (c) {
            .iso8601, .gregory, .roc => if (r.p.year > 0) "1" else "0",
            .ethiopic => if (eq(id, "aa")) "0" else "1",
            .@"islamic-civil", .@"islamic-tbla", .@"islamic-umalqura" => if (eq(id, "bh") and !r.signedEra()) "1" else "0",
            .coptic => "1",
            .japanese => blk: {
                for ([_]struct { Name, Name }{ .{ "reiwa", "236" }, .{ "heisei", "235" }, .{ "showa", "234" }, .{ "taisho", "233" }, .{ "meiji", "232" } }) |entry| if (eq(entry[0], id)) break :blk entry[1];
                data = r.s.data.get("ca-gregorian");
                break :blk if (r.p.year > 0) "1" else "0";
            },
            else => "0",
        };
        const table = data.get("eras");
        const group = if (size == 5) "eraNarrow" else if (size == 4) "eraNames" else "eraAbbr";
        return fallback(table.get(group).val(era_index), fallback(table.get("eraAbbr").val(era_index), id));
    }

    fn field(r: *Renderer, ch: u8, n: usize) Error!void {
        const f = patterns.letterField(ch) orelse return;
        const spec = r.pattern.spec;
        const requested = spec.get(f);
        const size = width(requested, n);
        const vm = r.vm;
        const time = r.dt.time;
        const data = r.pattern.data;
        const sym = r.sym;
        const c = r.pattern.calendar;
        var kind: Name = @tagName(f);
        const value: Name = switch (f) {
            .weekday => blk: {
                const key = ([_]Name{ "sun", "mon", "tue", "wed", "thu", "fri", "sat" })[@intCast(cal.weekday(r.dt.date.days()))];
                const context = if (ch == 'c') "stand-alone" else "format";
                const days = data.get("days");
                break :blk fallback(days.get(context).get(widthName(size)).val(key), days.get("format").get("wide").val(key));
            },
            .era => r.era(size),
            .year => blk: {
                if (ch == 'U') {
                    kind = "yearName";
                    const index = try decimal(vm, @mod(r.p.year - 4, 60) + 1);
                    const cycles = data.path(&.{ "cyclicNameSets", "years", "format", "abbreviated" });
                    break :blk cycles.val(index);
                }
                var y = r.p.year;
                if (patterns.east(c) or ch == 'r') kind = "relatedYear" else if (c != .iso8601 and !r.signedEra()) if (r.p.era(c)) |e| {
                    y = e.year;
                };
                if (y == 1 and c == .japanese and eq(r.pattern.language, "ja") and size == 1 and
                    (eq(r.pattern.field_numbers, "y=jpanyear") or std.mem.find(u8, r.pattern.raw, "y年") != null)) break :blk "元";
                if (size == 2) break :blk try sym.padded(vm, @abs(y) % 100, 2);
                const number = try sym.padded(vm, @abs(y), if (c == .iso8601) 4 else 1);
                if (y < 0) break :blk try std.mem.concat(vm.temp(), u8, &.{ sym.symbol("minusSign", "-"), number });
                break :blk number;
            },
            .month => try r.month(ch, n),
            .day => if (eq(r.pattern.field_numbers, "d=hanidays") and r.p.day >= 1 and r.p.day <= 30) han_days[@intCast(r.p.day - 1)] else try sym.padded(vm, @abs(r.p.day), if (size == 2) 2 else 1),
            .dayPeriod => blk: {
                const key = if (ch == 'B' or ch == 'b') dayPeriod(r.pattern.language, time) else if (time.hour < 12) "am" else "pm";
                const group = data.get("dayPeriods").get("format");
                const wide = group.get("wide").val(key);
                const label = group.get(widthName(size)).val(key);
                // The shell's Korean abbreviations use the native day periods.
                const use_wide = vm.options.dialect.d8 and eq(r.pattern.language, "ko") and (eq(label, "AM") or eq(label, "PM"));
                break :blk try spacing(vm, r.s, fallback(if (use_wide) wide else label, fallback(wide, if (time.hour < 12) "AM" else "PM")));
            },
            .hour => blk: {
                const h = if (eq(spec.cycle, "h11")) @mod(time.hour, 12) else if (eq(spec.cycle, "h12")) @mod(time.hour - 1, 12) + 1 else if (eq(spec.cycle, "h24")) @mod(time.hour - 1, 24) + 1 else time.hour;
                break :blk try sym.padded(vm, @abs(h), if (size == 2) 2 else 1);
            },
            .minute => try sym.padded(vm, @abs(time.minute), if (size == 2) 2 else 1),
            .second => try sym.padded(vm, @abs(time.second), if (size == 2) 2 else 1),
            .fractionalSecondDigits => blk: {
                kind = "fractionalSecond";
                const digits = if (requested.len != 0) requested[0] - '0' else @min(n, 3);
                const factor: usize = switch (digits) {
                    1 => 100,
                    2 => 10,
                    else => 1,
                };
                break :blk try sym.padded(vm, @abs(time.millisecond) / factor, digits);
            },
            .timeZoneName => try zoneLabel(vm, r.s, sym, r.ns, if (requested.len != 0) requested else if (n >= 4) "long" else "short"),
        };
        try r.result.add(vm, kind, value);
        if (f == .second and spec.has(.fractionalSecondDigits)) {
            try r.result.literal(vm, sym.symbol("decimal", "."));
            try r.field('S', 1);
        }
    }
    fn render(r: *Renderer) Error!Parts {
        var literals: text.Bytes = .empty;
        var i: usize = 0;
        var quoted = false;
        const pattern = r.pattern.raw;
        while (i < pattern.len) {
            const start = i;
            const ch = pattern[i];
            i += 1;
            if (ch == '\'') {
                if (i < pattern.len and pattern[i] == '\'') {
                    i += 1;
                    try literals.append(r.vm.temp(), ch);
                } else quoted = !quoted;
                continue;
            }
            if (quoted or patterns.letterField(ch) == null) {
                try literals.append(r.vm.temp(), ch);
                continue;
            }
            try r.result.literal(r.vm, try spacing(r.vm, r.s, literals.items));
            literals = .empty;
            while (i < pattern.len and pattern[i] == ch) i += 1;
            try r.field(ch, i - start);
        }
        try r.result.literal(r.vm, try spacing(r.vm, r.s, literals.items));
        return r.result;
    }
};
pub fn render(vm: *VM, s: *const State, pattern: Pattern, value: Value) Error!Parts {
    const offset = if (value.plain) 0 else zone.offset(s.tz, value.ns);
    const dt = cal.DateTime.fromNanos(value.ns + offset);
    var r = Renderer{
        .vm = vm,
        .s = s,
        .pattern = pattern,
        .sym = try Symbols.init(vm, s),
        .ns = value.ns,
        .dt = dt,
        .p = calendars.parts(pattern.calendar, dt.date),
    };
    return r.render();
}
