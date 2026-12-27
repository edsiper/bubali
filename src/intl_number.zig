//! NumberFormat, PluralRules, and RelativeTimeFormat use the same decimal
//! value, notation exponent and CLDR plural operands.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("value.zig").Value;
const Name = []const u8;
const text = @import("text.zig");
const eq = text.eq;
const arg = @import("builtins.zig").arg;
const opt = @import("intl_options.zig");
const State = opt.State;
const numeric = @import("intl_numeric.zig");
const Symbols = numeric.Symbols;
const fallback = numeric.fallback;
const dec = @import("decimal.zig");
const Decimal = dec.Decimal;
const Rounded = dec.Rounded;
const plural = @import("intl_plural.zig");
const parts = @import("intl_parts.zig");
const Parts = parts.Parts;
const Part = parts.Part;
const Node = @import("cldr.zig").Node;

const Scale = struct {
    exponent: i64 = 0,
    patterns: Node = .{},
    key: Name = "",
    fn compute(vm: *VM, s: *const State, sym: Symbols, magnitude: i64) Error!Scale {
        const notation = s.str("notation");
        if (eq(notation, "scientific")) return .{ .exponent = magnitude };
        if (eq(notation, "engineering")) return .{ .exponent = @divFloor(magnitude, 3) * 3 };
        if (!eq(notation, "compact") or magnitude < 3) return .{};
        const formats = try sym.formats(vm, "decimalFormats");
        const table = formats.get(s.str("compactDisplay")).fallback(formats.get("short")).get("decimalFormat");
        var exp = @min(magnitude, 18);
        while (exp >= 3) : (exp -= 1) {
            const key = "1000000000000000000"[0..@intCast(exp + 1)];
            const pattern = std.mem.sliceTo(try numeric.pluralPattern(vm, table, key, "other"), ';');
            if (pattern.len == 0) continue;
            const zeros = std.mem.countScalar(u8, pattern, '0');
            if (zeros == 0 or eq(pattern, "0")) return .{};
            return .{ .exponent = exp + 1 - @as(i64, @intCast(zeros)), .patterns = table, .key = key };
        }
        return .{};
    }
};
const Scaled = struct {
    value: Rounded,
    scale: Scale,
    category: Name,
    fn compute(vm: *VM, s: *const State, sym: Symbols, x: Decimal) Error!Scaled {
        const config = dec.Rounding.from(s);
        var scale = try Scale.compute(vm, s, sym, x.magnitude());
        var value = try x.scale(-scale.exponent).round(vm.temp(), config);
        if (!value.zero and value.magnitude + scale.exponent > x.magnitude()) {
            scale = try Scale.compute(vm, s, sym, x.magnitude() + 1);
            value = try x.scale(-scale.exponent).round(vm.temp(), config);
        }
        const category = try plural.select(vm, s.locale_id.bytes(), eq(s.str("type"), "ordinal"), value, if (s.kind == .PluralRules) scale.exponent else 0);
        return .{ .value = value, .scale = scale, .category = category };
    }
};
fn compact(vm: *VM, number: Parts, scaled: Scaled, sym: Symbols, sign: *Sign) Error!Parts {
    const scale = scaled.scale;
    if (scale.key.len == 0) return number;
    const raw = try numeric.pluralPattern(vm, scale.patterns, scale.key, scaled.category);
    const patterns = try std.mem.replaceOwned(u8, vm.temp(), raw, "'", "");
    const split = std.mem.findScalar(u8, patterns, ';');
    const explicit = sign.* != .none and split != null;
    const pattern = if (explicit) patterns[split.? + 1 ..] else std.mem.sliceTo(patterns, ';');
    var out = Parts{};
    if (std.mem.findScalar(u8, pattern, '0')) |start| {
        var end = start;
        while (end < pattern.len and pattern[end] == '0') end += 1;
        if (explicit and start != 0 and pattern[start - 1] == '-') {
            try numeric.affix(vm, &out, "compact", pattern[0 .. start - 1]);
            try sym.sign(vm, &out, sign.* == .minus, false);
            sign.* = .none;
        } else try numeric.affix(vm, &out, "compact", pattern[0..start]);
        try out.append(vm, number.list.items);
        try numeric.affix(vm, &out, "compact", pattern[end..]);
    } else try numeric.affix(vm, &out, "compact", pattern);
    return out;
}
const Sign = enum { none, minus, plus };
fn signOf(s: *const State, x: Decimal, zero: bool) Sign {
    const display = s.str("signDisplay");
    const is_zero = zero or x.kind == .nan;
    if (eq(display, "never") or (is_zero and (eq(display, "negative") or eq(display, "exceptZero")))) return .none;
    if (x.negative) return .minus;
    if (eq(display, "always") or eq(display, "exceptZero")) return .plus;
    return .none;
}

fn currencyName(vm: *VM, s: *const State, cat: Name) Error!Name {
    const code = s.str("currency");
    const record = s.descriptions(vm).get("currencies").get(code);
    const display = s.str("currencyDisplay");
    if (eq(display, "code")) return code;
    if (eq(display, "name")) return fallback(try numeric.pluralPattern(vm, record, "displayName", cat), fallback(record.val("displayName"), code));
    if (eq(display, "narrowSymbol") and record.get("symbol-alt-narrow").exists()) return record.val("symbol-alt-narrow");
    return fallback(record.val("symbol"), code);
}
fn adjacentLetter(s: Name, pattern: Name) bool {
    if (s.len == 0) return false;
    const currency_at = std.mem.find(u8, pattern, "\u{a4}") orelse return false;
    const number_at = std.mem.findAny(u8, pattern, "#0") orelse return false;
    var i: usize = 0;
    var cp = text.codePoint(s, &i);
    if (currency_at < number_at) while (i < s.len) {
        cp = text.codePoint(s, &i);
    };
    return @import("unicode.zig").category(cp)[0] == 'L';
}
const PatternSign = struct {
    sign: Sign,
    approximate: bool,
    fn write(self: PatternSign, vm: *VM, sym: Symbols, out: *Parts) Error!void {
        if (self.approximate) try out.add(vm, "approximatelySign", sym.symbol("approximatelySign", "~"));
        if (self.sign != .none) try sym.sign(vm, out, self.sign == .minus, false);
    }
};
fn symbolText(vm: *VM, sym: Symbols, out: *Parts, raw: Name, currency: Name, sign: PatternSign) Error!void {
    var at: usize = 0;
    var start: usize = 0;
    while (at < raw.len) {
        const prev = at;
        const cp = text.codePoint(raw, &at);
        switch (cp) {
            0xa4, '-', '+', '%' => {
                try out.literal(vm, raw[start..prev]);
                if (cp == 0xa4) {
                    try out.add(vm, "currency", currency);
                } else if (cp == '%') {
                    const percent = sym.symbol("percentSign", "%");
                    var i: usize = 0;
                    var symbol: usize = 0;
                    while (i < percent.len) {
                        symbol = i;
                        if (!@import("unicode.zig").has(text.codePoint(percent, &i), .Bidi_Control)) break;
                    }
                    try out.literal(vm, percent[0..symbol]);
                    try out.add(vm, "percentSign", percent[symbol..i]);
                    try out.literal(vm, percent[i..]);
                } else try sign.write(vm, sym, out);
                start = at;
            },
            else => {},
        }
    }
    try out.literal(vm, raw[start..]);
}
fn applyPattern(vm: *VM, sym: Symbols, body: Parts, pattern: Name, currency: Name, sign: PatternSign, spacing: bool) Error!Parts {
    const semi = std.mem.findScalar(u8, pattern, ';');
    // Explicit sign positions also determine where a requested plus
    // sign or approximation marker goes. Accounting parentheses have
    // no sign slot and only apply to negative numbers.
    const explicit = if (semi) |at| sign.sign == .minus or
        ((sign.sign == .plus or sign.approximate) and std.mem.findScalar(u8, pattern[at + 1 ..], '-') != null) else false;
    const sub = if (explicit) pattern[semi.? + 1 ..] else std.mem.sliceTo(pattern, ';');
    const start = std.mem.findAny(u8, sub, "#0") orelse return body;
    var end = start;
    while (end < sub.len and std.mem.findScalar(u8, "#0,.", sub[end]) != null) end += 1;
    var out = Parts{};
    if (!explicit) try sign.write(vm, sym, &out);
    try symbolText(vm, sym, &out, sub[0..start], currency, sign);
    if (spacing and std.mem.endsWith(u8, sub[0..start], "\u{a4}")) try out.literal(vm, "\u{a0}");
    try out.append(vm, body.list.items);
    if (spacing and std.mem.startsWith(u8, sub[end..], "\u{a4}")) try out.literal(vm, "\u{a0}");
    try symbolText(vm, sym, &out, sub[end..], currency, sign);
    return out;
}

/// Unit names and currency names are the outer layer. In a range the
/// label agrees with the plural category of both rounded endpoints.
fn withLabel(vm: *VM, s: *const State, source: Parts, category: Name) Error!Parts {
    if (eq(s.str("style"), "unit")) {
        const pattern = try numeric.unitPattern(vm, s.descriptions(vm), s.str("unitDisplay"), s.str("unit"), category);
        return numeric.surround(vm, source, pattern, "unit");
    }
    if (eq(s.str("currencyDisplay"), "name")) {
        const currency = try currencyName(vm, s, category);
        const sym = try Symbols.init(vm, s);
        const data = try sym.formats(vm, "currencyFormats");
        const pattern = try numeric.pluralPattern(vm, data, "unitPattern", category);
        const template = try parts.interpolate(vm, fallback(pattern, "{0} {1}"), &.{ "{0}", currency });
        return numeric.surround(vm, source, template, "currency");
    }
    return source;
}

pub fn format(vm: *VM, s: *const State, x: Decimal) Error!Parts {
    var category: Name = undefined;
    const body = try endpoint(vm, s, x, &category, false);
    return withLabel(vm, s, body, category);
}
fn endpoint(vm: *VM, s: *const State, x: Decimal, category_out: *Name, approximate: bool) Error!Parts {
    const sym = try Symbols.init(vm, s);
    const style = s.str("style");
    const notation = s.str("notation");
    const value = if (eq(style, "percent")) x.scale(2) else x;
    var body = Parts{};
    var category: Name = "other";
    var sign = signOf(s, value, false);
    switch (value.kind) {
        .nan => try body.add(vm, "nan", sym.symbol("nan", "NaN")),
        .infinity => try body.add(vm, "infinity", sym.symbol("infinity", "∞")),
        .finite => {
            const scaled = try Scaled.compute(vm, s, sym, value);
            sign = signOf(s, value, scaled.value.zero);
            category = scaled.category;
            const grouping = if (s.get("useGrouping").is(V.no)) "false" else s.str("useGrouping");
            try sym.number(vm, &body, scaled.value, grouping);
            if (eq(notation, "scientific") or eq(notation, "engineering")) {
                try body.add(vm, "exponentSeparator", sym.symbol("exponential", "E"));
                if (scaled.scale.exponent < 0) try sym.sign(vm, &body, true, true);
                try body.add(vm, "exponentInteger", try sym.padded(vm, @abs(scaled.scale.exponent), 1));
            } else if (eq(notation, "compact")) body = try compact(vm, body, scaled, sym, &sign);
        },
    }
    category_out.* = category;
    const modifier = PatternSign{ .sign = sign, .approximate = approximate };
    if (eq(style, "percent")) {
        const pattern = fallback((try sym.formats(vm, "percentFormats")).val("standard"), "#,##0%");
        return applyPattern(vm, sym, body, pattern, "", modifier, false);
    }
    const decimal_pattern = fallback((try sym.formats(vm, "decimalFormats")).val("standard"), "#,##0.###");
    if (eq(style, "currency") and !eq(s.str("currencyDisplay"), "name")) {
        const currency = try currencyName(vm, s, category);
        const data = try sym.formats(vm, "currencyFormats");
        const key = s.str("currencySign");
        const code = try std.mem.concat(vm.temp(), u8, &.{ key, "-alphaNextToNumber" });
        const default = fallback(data.val(key), fallback(data.val("standard"), "\u{a4}#,##0.00"));
        // Currency spacing is conditional on an adjacent digit. NaN and
        // infinity keep only explicit spacing in the ordinary pattern.
        const spacing = value.kind == .finite and adjacentLetter(currency, default);
        const pattern = if (spacing) fallback(data.val(code), default) else default;
        return applyPattern(vm, sym, body, pattern, currency, modifier, spacing);
    }
    return applyPattern(vm, sym, body, decimal_pattern, "", modifier, false);
}
pub fn toLocale(vm: *VM, v: V, args: []const V) Error!V {
    const s = try @import("intl.zig").prototypeFormatter(vm, .NumberFormat, arg(args, 0), arg(args, 1), if (v.isNumber()) "Number.prototype.toLocaleString" else "BigInt.prototype.toLocaleString");
    return (try format(vm, &s, try Decimal.from(vm, v))).result(vm, false);
}
fn same(one: Part, two: Part) bool {
    return eq(one.kind, two.kind) and eq(one.value, two.value);
}
const Affixes = struct {
    prefix: usize = 0,
    suffix: usize = 0,
    width: usize = 0,
    scientific: bool = false,
    fn core(p: Part) bool {
        return opt.oneOf(p.kind, &.{ "integer", "fraction", "decimal", "group", "infinity", "nan" });
    }
    fn of(parts_in: []const Part) Affixes {
        var r = Affixes{};
        while (r.prefix < parts_in.len and !core(parts_in[r.prefix])) : (r.prefix += 1) r.width += text.len(parts_in[r.prefix].value);
        for (parts_in) |item| {
            if (eq(item.kind, "exponentSeparator")) {
                r.scientific = true;
                break;
            }
        }
        while (!r.scientific and r.suffix + r.prefix < parts_in.len and !core(parts_in[parts_in.len - 1 - r.suffix])) : (r.suffix += 1) r.width += text.len(parts_in[parts_in.len - 1 - r.suffix].value);
        return r;
    }
    fn unspacedPrefix(items: []const Part) []const Part {
        const n = items.len;
        if (n >= 2 and eq(items[n - 2].kind, "currency") and eq(items[n - 1].kind, "literal") and eq(items[n - 1].value, "\u{a0}")) return items[0 .. n - 1];
        return items;
    }
    fn unspacedSuffix(items: []const Part) []const Part {
        if (items.len >= 2 and eq(items[1].kind, "currency") and eq(items[0].kind, "literal") and eq(items[0].value, "\u{a0}")) return items[1..];
        return items;
    }
    fn share(r: Affixes, other: Affixes, a: []const Part, b: []const Part) bool {
        if (r.width <= 1 or other.width <= 1 or r.prefix + r.suffix >= a.len or other.prefix + other.suffix >= b.len) return false;
        // An alphabetic currency symbol acquires a non-breaking space
        // next to a digit but not infinity. Compare the underlying
        // currency and keep the spacing of the adjacent endpoint.
        var p = a[0..r.prefix];
        var q = b[0..other.prefix];
        var u = a[a.len - r.suffix ..];
        var v = b[b.len - other.suffix ..];
        if (p.len != q.len) {
            p = unspacedPrefix(p);
            q = unspacedPrefix(q);
        }
        if (u.len != v.len) {
            u = unspacedSuffix(u);
            v = unspacedSuffix(v);
        }
        if (p.len != q.len or u.len != v.len) return false;
        for (p, q) |x, y| if (!same(x, y)) return false;
        for (u, v) |x, y| {
            if (!same(x, y) or eq(x.kind, "exponentSeparator")) return false;
        }
        return true;
    }
};
fn sourced(vm: *VM, out: *Parts, from: []const Part, source: Name) Error!void {
    const start = out.list.items.len;
    try out.append(vm, from);
    for (out.list.items[start..]) |*item| item.source = source;
}
fn range(vm: *VM, s: *State, x: Decimal, y: Decimal) Error!Parts {
    if (x.kind == .nan or y.kind == .nan) return vm.rangeError("Invalid range endpoint");
    var first: Name = undefined;
    var last: Name = undefined;
    const left = try endpoint(vm, s, x, &first, false);
    const right = try endpoint(vm, s, y, &last, false);
    const sym = try Symbols.init(vm, s);
    const a = left.list.items;
    const b = right.list.items;
    var out = Parts{};
    if (eq(try left.join(vm), try right.join(vm))) {
        // Approximation belongs to the numeric pattern. Some unit
        // labels replace the entire number, including the sign.
        const approx = try endpoint(vm, s, x, &first, true);
        const labeled = try withLabel(vm, s, approx, first);
        try sourced(vm, &out, labeled.list.items, "shared");
        return out;
    }
    const one = Affixes.of(a);
    const two = Affixes.of(b);
    const shared = one.share(two, a, b);
    const prefix = if (shared) one.prefix else 0;
    const suffix = if (shared) one.suffix else 0;
    const end_prefix = if (shared) two.prefix else 0;
    const end_suffix = if (shared) two.suffix else 0;
    const pattern = fallback((try sym.formats(vm, "miscPatterns")).val("range"), "{0}–{1}");
    const sep = try parts.interpolate(vm, pattern, &.{ "", "" });
    try sourced(vm, &out, a[0..prefix], "shared");
    try sourced(vm, &out, a[prefix .. a.len - suffix], "startRange");
    // The leading modifier determines the separator spacing. An
    // unadorned value followed by a negative value stays compact.
    const pad = (one.scientific or (!shared and one.width != 0)) and text.trim(sep, true, true).len == sep.len;
    try out.literal(vm, if (pad) try std.mem.concat(vm.temp(), u8, &.{ " ", sep, " " }) else sep);
    out.list.items[out.list.items.len - 1].source = "shared";
    try sourced(vm, &out, b[end_prefix .. b.len - end_suffix], "endRange");
    try sourced(vm, &out, b[b.len - end_suffix ..], "shared");
    if (!eq(s.str("style"), "unit") and !eq(s.str("currencyDisplay"), "name")) return out;
    const label = try plural.range(vm, s.locale_id.bytes(), first, last);
    const result = try withLabel(vm, s, out, label);
    for (result.list.items) |*part| if (part.source.len == 0) {
        part.source = "shared";
    };
    return result;
}
fn choose(vm: *VM, s: *State, x: Decimal) Error!Scaled {
    if (x.kind != .finite) return .{ .value = .{ .integer = "" }, .category = "other", .scale = .{} };
    return Scaled.compute(vm, s, try Symbols.init(vm, s), x);
}
fn relative(vm: *VM, s: *State, first: V, second: V) Error!Parts {
    const n = try vm.number(first);
    const raw = try vm.string(second);
    if (!std.math.isFinite(n)) return vm.rangeError("Invalid relative time value");
    const unit = if (std.mem.endsWith(u8, raw, "s")) raw[0 .. raw.len - 1] else raw;
    if (!opt.oneOf(unit, &.{ "year", "quarter", "month", "week", "day", "hour", "minute", "second" })) return vm.rangeError("Invalid relative time unit");
    const table = s.data.get("dateFields");
    const style = s.str("style");
    const field = if (eq(style, "long")) unit else try std.mem.join(vm.temp(), "-", &.{ unit, style });
    const data = table.get(field).fallback(table.get(unit));
    var out = Parts{};
    if (eq(s.str("numeric"), "auto") and @abs(n) <= 10 and @floor(n) == n) {
        var buf: [64]u8 = undefined;
        const key = try std.mem.concat(vm.temp(), u8, &.{ "relative-type-", text.number(&buf, n) });
        if (data.get(key).exists()) {
            try out.literal(vm, data.val(key));
            return out;
        }
    }
    const rounded = try choose(vm, s, try Decimal.fromFloat(vm.temp(), @abs(n)));
    const which = if (std.math.signbit(n)) "relativeTime-type-past" else "relativeTime-type-future";
    const pattern = try numeric.pluralPattern(vm, data.get(which), "relativeTimePattern", rounded.category);
    if (std.mem.find(u8, pattern, "{0}")) |pos| {
        try out.literal(vm, pattern[0..pos]);
        const start = out.list.items.len;
        const sym = try Symbols.init(vm, s);
        try sym.number(vm, &out, rounded.value, "auto");
        for (out.list.items[start..]) |*part| part.unit = unit;
        try out.literal(vm, pattern[pos + 3 ..]);
    } else try out.literal(vm, pattern);
    return out;
}
pub fn invoke(vm: *VM, s: *State, name: Name, args: []const V) Error!V {
    const first = arg(args, 0);
    const second = arg(args, 1);
    const as_parts = std.mem.endsWith(u8, name, "ToParts");
    if (s.kind == .RelativeTimeFormat) return (try relative(vm, s, first, second)).result(vm, as_parts);
    const is_range = std.mem.find(u8, name, "Range") != null;
    if (is_range and (first.is(V.undef) or second.is(V.undef))) return vm.typeError("Range requires two endpoints");
    if (s.kind == .PluralRules) {
        const x = try Decimal.from(vm, first);
        if (!is_range) return vm.str((try choose(vm, s, x)).category);
        const y = try Decimal.from(vm, second);
        if (x.kind == .nan or y.kind == .nan) return vm.rangeError("Invalid plural range");
        const a = try choose(vm, s, x);
        const b = try choose(vm, s, y);
        // The reference shell consults CLDR range data even when
        // rounding leaves just one distinct set of plural operands.
        if (!vm.options.dialect.d8 and a.value.equal(b.value) and a.scale.exponent == b.scale.exponent) return vm.str(a.category);
        return vm.str(try plural.range(vm, s.locale_id.bytes(), a.category, b.category));
    }
    const x = try Decimal.from(vm, first);
    var out = if (is_range) try range(vm, s, x, try Decimal.from(vm, second)) else try format(vm, s, x);
    if (as_parts) {
        // A bidi control touching another literal, including the separator
        // between endpoints, belongs to that same literal partition.
        var n: usize = 0;
        for (out.list.items) |part| {
            if (n != 0 and eq(part.kind, "literal") and eq(out.list.items[n - 1].kind, "literal")) {
                const last = &out.list.items[n - 1];
                last.value = try std.mem.concat(vm.temp(), u8, &.{ last.value, part.value });
                if (!eq(last.source, part.source)) last.source = "shared";
            } else {
                out.list.items[n] = part;
                n += 1;
            }
        }
        out.list.items.len = n;
    }
    return out.result(vm, as_parts);
}
