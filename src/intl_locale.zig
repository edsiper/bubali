//! Intl.Locale, locale information and supported value enumerations.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("value.zig").Value;
const mem = @import("heap.zig");
const Object = mem.Object;
const Name = mem.Name;
const eq = @import("text.zig").eq;
const cldr = @import("cldr.zig");
const loc = @import("locale.zig");
const Tag = loc.Tag;
const opt = @import("intl_options.zig");
const State = opt.State;
const names = std.ArrayList(Name);
const ascii = std.ascii;
const weekdays = [_]Name{ "mon", "tue", "wed", "thu", "fri", "sat", "sun" };
pub const cycles = [_]Name{ "h11", "h12", "h23", "h24" };
pub const cases = [_]Name{ "upper", "lower", "false" };
pub const calendars = [_]Name{ "buddhist", "chinese", "coptic", "dangi", "ethioaa", "ethiopic", "gregory", "hebrew", "indian", "islamic-civil", "islamic-tbla", "islamic-umalqura", "iso8601", "japanese", "persian", "roc" };
pub const units = [_]Name{
    "acre", "bit", "byte", "celsius", "centimeter", "day", "degree", "fahrenheit", "fluid-ounce", "foot", "gallon", "gigabit", "gigabyte", "gram", "hectare", "hour", "inch", "kilobit", "kilobyte", "kilogram", "kilometer", "liter", "megabit", "megabyte", "meter", "microsecond", "mile", "mile-scandinavian", "milliliter", "millimeter", "millisecond", "minute", "month", "nanosecond", "ounce", "percent", "petabyte", "pound", "second", "stone", "terabit", "terabyte", "week", "yard", "year",
};
const fields = [_]struct { Name, Name }{
    .{ "calendar", "ca" }, .{ "collation", "co" }, .{ "firstDayOfWeek", "fw" }, .{ "hourCycle", "hc" }, .{ "caseFirst", "kf" }, .{ "numeric", "kn" }, .{ "numberingSystem", "nu" },
};
pub fn init(vm: *VM, s: *State, item: V, opts: V) Error!void {
    const name = try opt.localeString(vm, item);
    const o = try opt.options(vm, opts, true);
    var tag = try opt.tag(vm, name);
    if (try opt.option(vm, o, "language", &.{}, null)) |lang| {
        if (!loc.language(lang)) return vm.rangeError("Invalid language");
        tag.base.lang = lang;
    }
    if (try opt.option(vm, o, "script", &.{}, null)) |script| {
        if (!loc.script(script)) return vm.rangeError("Invalid script");
        tag.base.script = script;
    }
    if (try opt.option(vm, o, "region", &.{}, null)) |region| {
        if (!loc.region(region)) return vm.rangeError("Invalid region");
        tag.base.region = region;
    }
    if (try opt.option(vm, o, "variants", &.{}, null)) |variants| {
        if (!try loc.validVariants(vm.temp(), variants)) return vm.rangeError("Invalid variants");
        tag.base.variants = variants;
    }
    tag = try opt.tag(vm, try tag.serialize(vm.temp()));
    for (fields) |field| {
        const key, const id = field;
        if (eq(id, "kn")) {
            if (try opt.boolean(vm, o, key)) |v| try tag.set(vm.temp(), id, if (v) "true" else "false");
            continue;
        }
        const values: []const Name = if (eq(id, "hc")) &cycles else if (eq(id, "kf")) &cases else &.{};
        var value = try opt.option(vm, o, key, values, null) orelse continue;
        if (eq(id, "fw") and value.len == 1 and value[0] >= '0' and value[0] <= '7') value = weekdays[(value[0] - '0' + 6) % 7];
        if (!loc.unicodeType(value)) return vm.rangeError("Invalid Unicode locale type");
        try tag.set(vm.temp(), id, value);
    }
    s.locale_id = try vm.str(try tag.serialize(vm.temp()));
}

fn compare(_: void, x: Name, y: Name) bool {
    return std.mem.lessThan(u8, x, y);
}
fn unique(vm: *VM, list: *names, value: Name) Error!void {
    if (!opt.oneOf(value, list.items)) try list.append(vm.temp(), value);
}
pub fn collations(lang: Name) []const Name {
    if (eq(lang, "de")) return &.{ "emoji", "eor", "phonebk" };
    if (eq(lang, "zh")) return &.{ "emoji", "eor", "pinyin", "stroke", "unihan", "zhuyin" };
    if (eq(lang, "ja")) return &.{ "emoji", "eor", "unihan" };
    if (eq(lang, "ko")) return &.{ "emoji", "eor", "searchjl", "unihan" };
    if (eq(lang, "ln")) return &.{ "emoji", "eor", "phonetic" };
    if (opt.oneOf(lang, &.{ "es", "sv", "fi", "kn", "bn", "vi" })) return &.{ "emoji", "eor", "trad" };
    if (eq(lang, "ar")) return &.{ "compat", "emoji", "eor" };
    if (eq(lang, "si")) return &.{ "dict", "emoji", "eor" };
    return &.{ "emoji", "eor" };
}
/// d8 identifies zones by their stable CLDR spelling. Preserve the
/// supplied spelling in Temporal and the normal identifier in the host's
/// tzdata for transitions.
pub fn shellZone(id: Name) Name {
    if (eq(id, "UTC") or id.len == 0 or id[0] == '+' or id[0] == '-') return id;
    const zones = cldr.keyword("tz");
    for (0..zones.len()) |i| {
        const record = zones.at(i);
        if (!eq(record.val("_iana"), id)) continue;
        const alias = record.val("_alias");
        if (alias.len != 0) return std.mem.sliceTo(alias, ' ');
    }
    return id;
}
fn zoneList(vm: *VM, region: ?Name) Error!V {
    const ids = cldr.table("zoneIds");
    var available: std.StringArrayHashMapUnmanaged(void) = .empty;
    if (region != null or vm.options.dialect.d8) {
        const zones = cldr.keyword("tz");
        for (0..zones.len()) |i| {
            const id = zones.key(i);
            if (id.len < 3) continue;
            const info = zones.at(i);
            const area = info.val("_region");
            if (region) |code| {
                if (!ascii.eqlIgnoreCase(if (area.len == 0) id[0..2] else area, code)) continue;
            }
            const alias = std.mem.sliceTo(info.val("_alias"), ' ');
            if (vm.options.dialect.d8 and (std.mem.findScalar(u8, alias, '/') == null or std.mem.startsWith(u8, alias, "Etc/"))) continue;
            const primary = if (vm.options.dialect.d8) alias else ids.val(alias);
            if (primary.len != 0) try available.put(vm.temp(), primary, {});
        }
    } else {
        try available.put(vm.temp(), "UTC", {});
        // Use installed primary zones. CLDR normalizes distributions
        // built with different selections of backward links.
        var lines = std.mem.tokenizeScalar(u8, vm.zones.source(vm), '\n');
        while (lines.next()) |line| {
            if (line[0] != 'Z') continue;
            var fields_it = std.mem.tokenizeAny(u8, line, " \t");
            _ = fields_it.next();
            const id = fields_it.next() orelse continue;
            const primary = ids.val(id);
            if (eq(id, "Factory") or (primary.len != 0 and !eq(primary, id))) continue;
            try available.put(vm.temp(), id, {});
        }
    }
    const items = available.keys();
    std.mem.sortUnstable(Name, items, {}, compare);
    return opt.array(vm, items);
}
pub fn supported(vm: *VM, key: Name) Error!V {
    if (eq(key, "calendar")) return opt.array(vm, &calendars);
    if (eq(key, "unit")) return opt.array(vm, &units);
    if (eq(key, "timeZone")) return zoneList(vm, null);
    if (eq(key, "collation")) {
        var list: names = .empty;
        const locales = cldr.table("main");
        for (0..locales.len()) |i| for (collations(locales.key(i))) |co| try unique(vm, &list, co);
        std.mem.sortUnstable(Name, list.items, {}, compare);
        return opt.array(vm, list.items);
    }
    const currency = eq(key, "currency");
    const source = if (currency) cldr.locale("en").get("currencies") else if (eq(key, "numberingSystem")) cldr.table("numberingSystems") else return vm.rangeError("Unknown Intl value category");
    const out = try vm.array(&.{});
    for (0..source.len()) |i| {
        const id = source.key(i);
        if (currency) {
            if (id.len != 3 or !loc.alpha(id)) continue;
        } else if (!source.at(i).get("_digits").exists()) continue;
        try Object.from(out).append(&vm.heap, try vm.str(id));
    }
    return out;
}

fn subdivision(vm: *VM, tag: Tag, id: Name) Error!?Name {
    const value = tag.get(id) orelse return null;
    if (value.len < 3 or value.len > 8) return null;
    const n: usize = if (ascii.isDigit(value[0])) 3 else 2;
    if (value.len <= n or !loc.region(value[0..n])) return null;
    return try ascii.allocUpperString(vm.temp(), value[0..n]);
}
fn regions(vm: *VM, tag: Tag) Error![3]Name {
    const override = try subdivision(vm, tag, "rg") orelse "";
    const rg = if (tag.base.region.len != 0) tag.base.region else try subdivision(vm, tag, "sd") orelse tag.base.maximize().region;
    return .{ override, rg, "001" };
}
fn regional(vm: *VM, tag: Tag, table: Name) Error!cldr.Node {
    const data = if (vm.options.dialect.d8 and eq(table, "timeData")) cldr.table("shellTimeData").fallback(cldr.table(table)) else cldr.table(table);
    for (try regions(vm, tag)) |rg| {
        if (rg.len == 0) continue;
        const key = try std.mem.join(vm.temp(), "-", &.{ tag.base.lang, rg });
        const entry = data.get(key).fallback(data.get(rg));
        if (entry.exists()) return entry;
    }
    return .{};
}
pub fn calendarList(vm: *VM, tag: Tag) Error![]const Name {
    const preferred = try regional(vm, tag, "calendarPreferenceData");
    var list: names = .empty;
    for (0..preferred.len()) |i| {
        const name = loc.canonicalValue("ca", preferred.at(i).str());
        if (opt.oneOf(name, &calendars)) try unique(vm, &list, name);
    }
    return if (list.items.len == 0) &.{"gregory"} else list.items;
}
fn cycle(value: Name) Name {
    if (value.len == 0) return "h23";
    return switch (value[0]) {
        'K' => "h11",
        'h' => "h12",
        'k' => "h24",
        else => "h23",
    };
}
pub fn hourCycles(vm: *VM, tag: Tag) Error![]const Name {
    const data = try regional(vm, tag, "timeData");
    var list: names = .empty;
    try unique(vm, &list, cycle(data.val("_preferred")));
    var it = std.mem.tokenizeScalar(u8, data.val("_allowed"), ' ');
    while (it.next()) |item| try unique(vm, &list, cycle(item));
    return list.items;
}
fn numbering(vm: *VM, tag: Tag) Error!V {
    const m = try opt.lookup(vm, tag) orelse return opt.array(vm, &.{"latn"});
    const data = m.data.get("numbers");
    var list: names = .empty;
    try unique(vm, &list, data.val("defaultNumberingSystem"));
    const other = data.get("otherNumberingSystems");
    for (0..other.len()) |i| {
        const nu = other.at(i).str();
        if (cldr.table("numberingSystems").get(nu).get("_digits").exists()) try unique(vm, &list, nu);
    }
    return opt.array(vm, list.items);
}
fn dayNumber(value: Name) ?usize {
    for (weekdays, 1..) |d, i| if (eq(value, d)) return i;
    return null;
}
fn week(vm: *VM, tag: Tag) Error!V {
    const data = cldr.table("weekData");
    var region: Name = "001";
    for (try regions(vm, tag)) |id| {
        if (id.len == 0) continue;
        if (data.get("firstDay").get(id).exists() or data.get("weekendStart").get(id).exists() or data.get("weekendEnd").get(id).exists()) {
            region = id;
            break;
        }
    }
    var days: [3]usize = undefined;
    for ([_]Name{ "firstDay", "weekendStart", "weekendEnd" }, 0..) |key, i| {
        const row = data.get(key);
        days[i] = dayNumber(row.get(region).fallback(row.get("001")).str()) orelse 1;
    }
    if (tag.get("fw")) |override| if (dayNumber(override)) |d| {
        days[0] = d;
    };
    const weekend = try vm.array(&.{});
    for (1..8) |d| if (if (days[1] <= days[2]) d >= days[1] and d <= days[2] else d >= days[1] or d <= days[2])
        try Object.from(weekend).append(&vm.heap, V.int(d));
    const out = try vm.object(.object, .ordinary);
    try vm.put(out, "firstDay", V.int(days[0]));
    try vm.put(out, "weekend", weekend);
    return out;
}
pub fn invoke(vm: *VM, s: *State, method: Name) Error!V {
    if (eq(method, "toString")) return if (vm.options.dialect.d8) vm.str(try opt.displayTag(vm, s.locale_id.bytes())) else s.locale_id;
    var tag = try opt.tag(vm, s.locale_id.bytes());
    const a = vm.temp();
    if (std.mem.startsWith(u8, method, "get ")) {
        const key = method[4..];
        const base = tag.base;
        if (eq(key, "baseName")) return vm.str(try base.formatName(a));
        for (fields) |f| if (eq(key, f[0])) {
            const value = tag.get(f[1]);
            if (eq(key, "numeric")) return V.boolean(value != null and value.?.len == 0);
            return if (value) |v| vm.str(v) else V.undef;
        };
        const value = if (eq(key, "language")) base.lang else if (eq(key, "script")) base.script else if (eq(key, "region")) base.region else base.variants;
        return if (value.len == 0) V.undef else vm.str(value);
    }
    if (eq(method, "maximize") or eq(method, "minimize")) {
        tag.base = if (eq(method, "maximize")) tag.base.maximize() else tag.base.minimize();
        return vm.object(.intl_locale, .{ .intl = .{ .kind = .Locale, .locale_id = try vm.str(try tag.serialize(a)) } });
    }
    if (eq(method, "getTextInfo")) {
        const out = try vm.object(.object, .ordinary);
        const script = if (tag.base.script.len == 0) tag.base.maximize().script else tag.base.script;
        const direction = cldr.table("direction").val(script);
        try vm.put(out, "direction", if (direction.len == 0) V.undef else try vm.str(direction));
        return out;
    }
    if (eq(method, "getWeekInfo")) return week(vm, tag);
    if (eq(method, "getTimeZones")) return if (tag.base.region.len == 0) V.undef else zoneList(vm, tag.base.region);
    const key: Name = if (eq(method, "getCalendars")) "ca" else if (eq(method, "getCollations")) "co" else if (eq(method, "getHourCycles")) "hc" else "nu";
    if (tag.get(key)) |v| return opt.array(vm, &.{v});
    if (eq(key, "ca")) return opt.array(vm, try calendarList(vm, tag));
    if (eq(key, "co")) return opt.array(vm, collations(tag.base.lang));
    if (eq(key, "hc")) return opt.array(vm, try hourCycles(vm, tag));
    return numbering(vm, tag);
}
