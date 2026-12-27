//! CLDR list templates, iterable conversion and language display names.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("value.zig").Value;
const Name = []const u8;
const eq = @import("text.zig").eq;
const iterator = @import("iterator.zig");
const opt = @import("intl_options.zig");
const State = opt.State;
const loc = @import("locale.zig");
const Node = @import("cldr.zig").Node;
const Parts = @import("intl_parts.zig").Parts;
const interpolate = @import("intl_parts.zig").interpolate;
pub const widths = [_]Name{ "long", "short", "narrow" };

pub fn init(vm: *VM, s: *State, o: V) Error!void {
    if (s.kind == .ListFormat) {
        try s.put(vm, "type", try opt.string(vm, o, "type", &.{ "conjunction", "disjunction", "unit" }, "conjunction"));
        try s.put(vm, "style", try opt.string(vm, o, "style", &widths, "long"));
    } else {
        try s.put(vm, "style", try opt.string(vm, o, "style", &widths, "long"));
        const kind = try opt.option(vm, o, "type", &.{ "language", "region", "script", "currency", "calendar", "dateTimeField" }, null) orelse return vm.typeError("DisplayNames requires a type");
        try s.put(vm, "type", kind);
        try s.put(vm, "fallback", try opt.string(vm, o, "fallback", &.{ "code", "none" }, "code"));
        const lang_display = try opt.string(vm, o, "languageDisplay", &.{ "dialect", "standard" }, "dialect");
        if (eq(kind, "language")) try s.put(vm, "languageDisplay", lang_display);
    }
}

fn contextual(vm: *VM, lang: Name, pattern: Name, next: Name) Error!Name {
    if (eq(lang, "es")) {
        const start = try std.ascii.allocLowerString(vm.temp(), next[0..@min(next.len, 5)]);
        const word = if (start.len > 0 and start[0] == 'h') start[1..] else start;
        if (word.len == 0) return pattern;
        if (word[0] == 'i' and (word.len == 1 or word[1] != 'a' and word[1] != 'e')) return std.mem.replaceOwned(u8, vm.temp(), pattern, " y ", " e ");
        if (word[0] == 'o' or word[0] == '8' or eq(word, "11")) return std.mem.replaceOwned(u8, vm.temp(), pattern, " o ", " u ");
    }
    return pattern;
}
pub fn formatList(vm: *VM, data: Node, lang: Name, kind: Name, style: Name, items: []const Parts) Error!Parts {
    var out = Parts{};
    if (items.len == 0) return out;
    if (items.len == 1) return items[0];
    const list_type = if (eq(kind, "conjunction")) "standard" else if (eq(kind, "disjunction")) "or" else "unit";
    const base = try std.mem.concat(vm.temp(), u8, &.{ "listPattern-type-", list_type });
    const key = if (eq(style, "long")) base else try std.mem.join(vm.temp(), "-", &.{ base, style });
    const patterns = data.get("listPatterns");
    const templates = patterns.get(key).fallback(patterns.get(base));
    var suffixes: std.ArrayList(Name) = .empty;
    for (items, 0..) |item, i| {
        if (i != 0) {
            const position = if (items.len == 2) "2" else if (i == 1) "start" else if (i == items.len - 1) "end" else "middle";
            var pattern = templates.val(position);
            if (pattern.len == 0) pattern = "{0}, {1}";
            if (i == items.len - 1 and eq(lang, "es")) pattern = try contextual(vm, lang, pattern, try item.join(vm));
            const end = std.mem.find(u8, pattern, "{1}") orelse return vm.typeError("Invalid list pattern");
            try out.literal(vm, pattern[3..end]);
            if (pattern.len > end + 3) try suffixes.append(vm.temp(), pattern[end + 3 ..]);
        }
        try out.append(vm, item.list.items);
    }
    while (suffixes.pop()) |suffix| try out.literal(vm, suffix);
    return out;
}
pub fn list(vm: *VM, s: *State, input: V, parts: bool) Error!V {
    var items: std.ArrayList(Parts) = .empty;
    if (!input.is(V.undef)) {
        const iter = try iterator.from(vm, input, false);
        while (true) {
            const step = try iterator.next(vm, iter);
            if (step.done) break;
            if (!step.value.isString()) {
                // Diagnostic formatting must not observe a user-defined conversion.
                const value = if (step.value.isObject()) "an object" else if (step.value.tag() == .symbol) "a symbol" else try vm.string(step.value);
                const err = vm.typeError(try std.mem.concat(vm.temp(), u8, &.{ "Iterable yielded ", value, " which is not a string" }));
                iterator.closeAbrupt(vm, iter);
                return err;
            }
            var item = Parts{};
            try item.add(vm, "element", step.value.bytes());
            try items.append(vm.temp(), item);
        }
    }
    const out = try formatList(vm, s.data, std.mem.sliceTo(s.locale_id.bytes(), '-'), s.str("type"), s.str("style"), items.items);
    return out.result(vm, parts);
}

fn field(vm: *VM, s: *State, table: Name, code: Name) Error!Name {
    const data = if (eq(table, "territories")) s.descriptions(vm).get(table) else s.data.get(table);
    if (!eq(s.str("style"), "long")) {
        const shorter = data.val(try std.mem.concat(vm.temp(), u8, &.{ code, "-alt-short" }));
        if (shorter.len != 0) return shorter;
    }
    return data.val(code);
}
fn language(vm: *VM, s: *State, base: loc.Base) Error!Name {
    var script = base.script;
    var region = base.region;
    var label: Name = "";
    if (eq(s.str("languageDisplay"), "dialect")) {
        const codes = [_]loc.Base{
            .{ .lang = base.lang, .script = script, .region = region }, .{ .lang = base.lang, .script = script }, .{ .lang = base.lang, .region = region },
        };
        for (codes) |c| {
            if (c.script.len == 0 and c.region.len == 0) continue;
            const special = try field(vm, s, "languages", try c.formatName(vm.temp()));
            if (special.len == 0) continue;
            if (c.script.len != 0) script = "";
            if (c.region.len != 0) region = "";
            label = special;
            break;
        }
    }
    if (label.len == 0) label = try field(vm, s, "languages", base.lang);
    if (label.len == 0 and s.usesRoot(vm) and eq(s.str("fallback"), "code")) label = base.lang;
    if (label.len == 0) return "";
    const patterns = s.data.path(&.{ "localeDisplayNames", "localeDisplayPattern" });
    var details: Name = "";
    for ([_]struct { Name, Name }{ .{ "scripts", script }, .{ "territories", region }, .{ "variants", base.variants } }) |item| {
        if (item[1].len == 0) continue;
        const local = try field(vm, s, item[0], item[1]);
        const value = if (local.len == 0) item[1] else local;
        if (details.len == 0) details = value else details = try interpolate(vm, patterns.val("localeSeparator"), &.{ details, value });
    }
    if (details.len == 0) return label;
    return interpolate(vm, patterns.val("localePattern"), &.{ label, details });
}
pub fn display(vm: *VM, s: *State, input: V) Error!V {
    const value = try vm.string(input);
    const kind = s.str("type");
    const a = vm.temp();
    var code = value;
    var result: Name = "";
    if (eq(kind, "language")) {
        const tag = try opt.tag(vm, value);
        if (tag.private.len != 0 or tag.extensions.len != 0 or tag.attrs.len != 0 or tag.keywords.items.len != 0) return vm.rangeError("Language identifier must not contain extensions");
        code = try tag.base.formatName(a);
        result = try language(vm, s, tag.base);
    } else if (eq(kind, "region")) {
        if (!loc.region(value)) return vm.rangeError("Invalid region code");
        code = try std.ascii.allocUpperString(a, value);
        result = try field(vm, s, "territories", code);
    } else if (eq(kind, "script")) {
        if (!loc.script(value)) return vm.rangeError("Invalid script code");
        code = try loc.title(a, value);
        result = try field(vm, s, "scripts", code);
    } else if (eq(kind, "currency")) {
        if (value.len != 3 or !loc.alpha(value)) return vm.rangeError("Invalid currency code");
        code = try std.ascii.allocUpperString(a, value);
        result = s.descriptions(vm).get("currencies").get(code).val("displayName");
    } else if (eq(kind, "calendar")) {
        if (!loc.unicodeType(value)) return vm.rangeError("Invalid calendar type");
        code = try std.ascii.allocLowerString(a, value);
        const id = if (eq(code, "gregory")) "gregorian" else if (eq(code, "ethioaa")) "ethiopic-amete-alem" else code;
        result = s.data.path(&.{ "localeDisplayNames", "types", "calendar" }).val(id);
        if (s.usesRoot(vm)) code = id;
    } else {
        if (!opt.oneOf(code, &.{ "era", "year", "quarter", "month", "weekOfYear", "weekday", "day", "dayPeriod", "hour", "minute", "second", "timeZoneName" })) return vm.rangeError("Invalid date-time field");
        const key = if (eq(code, "weekOfYear")) "week" else if (eq(code, "dayPeriod")) "dayperiod" else if (eq(code, "timeZoneName")) "zone" else code;
        const width = s.str("style");
        const data = s.data.get("dateFields");
        const full = if (eq(width, "long")) key else try std.mem.join(a, "-", &.{ key, width });
        result = data.get(full).fallback(data.get(key)).val("displayName");
    }
    if (result.len != 0) return vm.str(result);
    return if (eq(s.str("fallback"), "none")) V.undef else vm.str(code);
}
