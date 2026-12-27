//! Number symbols, digit substitution, grouping and measurement units.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("value.zig").Value;
const Name = []const u8;
const text = @import("text.zig");
const eq = text.eq;
const cldr = @import("cldr.zig");
const Node = cldr.Node;
const State = @import("intl_options.zig").State;
const Rounded = @import("decimal.zig").Rounded;
const Parts = @import("intl_parts.zig").Parts;
const interpolate = @import("intl_parts.zig").interpolate;

pub fn fallback(s: Name, default: Name) Name {
    return if (s.len == 0) default else s;
}
pub fn pluralPattern(vm: *VM, node: Node, prefix: Name, category: Name) Error!Name {
    const key = try std.mem.concat(vm.temp(), u8, &.{ prefix, "-count-", category });
    if (node.get(key).exists()) return node.val(key);
    return node.val(try std.mem.concat(vm.temp(), u8, &.{ prefix, "-count-other" }));
}
pub const Symbols = struct {
    table: Node,
    system: Name,
    symbols: Node,
    currency: bool = false,
    monetary_pattern: bool = false,
    percent: bool = false,
    digits: [10]Name,
    pub fn init(vm: *VM, s: *const State) Error!Symbols {
        const nu = fallback(s.str("numberingSystem"), "latn");
        const table = s.data.get("numbers");
        const sym_key = try std.mem.concat(vm.temp(), u8, &.{ "symbols-numberSystem-", nu });
        var symbols = table.get(sym_key);
        if (!symbols.exists() and (eq(nu, "arab") or eq(nu, "arabext"))) symbols = cldr.locale(if (eq(nu, "arab")) "ar" else "fa").get("numbers").get(sym_key);
        if (!symbols.exists()) symbols = table.get("symbols-numberSystem-latn");
        const map = fallback(cldr.table("numberingSystems").get(nu).val("_digits"), "0123456789");
        var digits: [10]Name = undefined;
        var at: usize = 0;
        for (&digits) |*dest| {
            const start = at;
            if (at >= map.len) return vm.rangeError("Invalid numbering system");
            _ = text.codePoint(map, &at);
            dest.* = map[start..at];
        }
        return .{ .table = table, .system = nu, .symbols = symbols, .digits = digits, .currency = eq(s.str("style"), "currency"), .monetary_pattern = eq(s.str("style"), "currency") and !eq(s.str("currencyDisplay"), "name"), .percent = eq(s.str("style"), "percent") };
    }
    pub fn formats(s: Symbols, vm: *VM, comptime name: Name) Error!Node {
        const key = try std.mem.concat(vm.temp(), u8, &.{ name ++ "-numberSystem-", s.system });
        return s.table.get(key).fallback(s.table.get(name ++ "-numberSystem-latn"));
    }
    pub fn replace(s: Symbols, vm: *VM, digits: Name) Error!Name {
        if (eq(s.system, "latn")) return digits;
        var out: text.Bytes = .empty;
        for (digits) |c| {
            if (std.ascii.isDigit(c)) try out.appendSlice(vm.temp(), s.digits[c - '0']) else try out.append(vm.temp(), c);
        }
        return out.items;
    }
    pub fn padded(s: Symbols, vm: *VM, n: anytype, width: usize) Error!Name {
        var buf: [48]u8 = undefined;
        const digits = std.fmt.bufPrint(&buf, "{d:0>[1]}", .{ n, @min(width, buf.len) }) catch unreachable;
        return vm.temp().dupe(u8, try s.replace(vm, digits));
    }
    pub fn symbol(s: Symbols, key: Name, default: Name) Name {
        return fallback(s.symbols.val(key), default);
    }
    pub fn sign(s: Symbols, vm: *VM, out: *Parts, minus: bool, exponent: bool) Error!void {
        const raw = if (minus) s.symbol("minusSign", "-") else s.symbol("plusSign", "+");
        const part = if (exponent) "exponentMinusSign" else if (minus) "minusSign" else "plusSign";
        var at: usize = 0;
        while (at < raw.len) {
            const prev = at;
            const cp = text.codePoint(raw, &at);
            if (cp == '+' or cp == '-' or cp == 0x2212) {
                try out.literal(vm, raw[0..prev]);
                try out.add(vm, part, raw[prev..at]);
                try out.literal(vm, raw[at..]);
                return;
            }
        }
        try out.add(vm, part, raw);
    }
    pub fn number(s: Symbols, vm: *VM, out: *Parts, value: Rounded, grouping: Name) Error!void {
        const table = if (s.monetary_pattern) try s.formats(vm, "currencyFormats") else if (s.percent) try s.formats(vm, "percentFormats") else try s.formats(vm, "decimalFormats");
        const pattern = table.val("standard");
        const start_at = std.mem.findAny(u8, pattern, "#0") orelse 0;
        var end_at = start_at;
        while (end_at < pattern.len and std.mem.findScalar(u8, "0#,", pattern[end_at]) != null) end_at += 1;
        const whole = pattern[start_at..end_at];
        const last = std.mem.findScalarLast(u8, whole, ',');
        const primary = if (last) |at| whole.len - at - 1 else 3;
        const secondary = if (last) |at| if (std.mem.findScalarLast(u8, whole[0..at], ',')) |prev| at - prev - 1 else primary else primary;
        const minimum: usize = if (eq(grouping, "min2")) 2 else if (eq(grouping, "always")) 1 else @intCast(@max(1, s.table.get("minimumGroupingDigits").integer(1)));
        const all = value.integer;
        if (!eq(grouping, "false") and all.len >= primary + minimum and secondary != 0 and primary != 0) {
            var start: usize = 0;
            var end = (all.len - primary - 1) % secondary + 1;
            while (end < all.len) {
                try out.add(vm, "integer", try s.replace(vm, all[start..end]));
                try out.add(vm, "group", if (s.currency) s.symbol("currencyGroup", s.symbol("group", ",")) else s.symbol("group", ","));
                start = end;
                end += if (all.len - end == primary) primary else secondary;
            }
            try out.add(vm, "integer", try s.replace(vm, all[start..]));
        } else try out.add(vm, "integer", try s.replace(vm, all));
        if (value.fraction.len != 0) {
            try out.add(vm, "decimal", if (s.currency) s.symbol("currencyDecimal", s.symbol("decimal", ".")) else s.symbol("decimal", "."));
            try out.add(vm, "fraction", try s.replace(vm, value.fraction));
        }
    }
};

pub fn affix(vm: *VM, out: *Parts, kind: Name, value: Name) Error!void {
    // Direction controls outside the label are literal parts just like
    // surrounding whitespace. Preserve controls inside the label.
    var first: usize = value.len;
    var last: usize = 0;
    var i: usize = 0;
    while (i < value.len) {
        const at = i;
        const cp = text.codePoint(value, &i);
        if (text.isSpace(cp) or @import("unicode.zig").has(cp, .Bidi_Control)) continue;
        first = @min(first, at);
        last = i;
    }
    if (last == 0) return out.literal(vm, value);
    try out.literal(vm, value[0..first]);
    try out.add(vm, kind, value[first..last]);
    try out.literal(vm, value[last..]);
}
pub fn surround(vm: *VM, source: Parts, pattern: Name, kind: Name) Error!Parts {
    var out = Parts{};
    if (std.mem.find(u8, pattern, "{0}")) |at| {
        try affix(vm, &out, kind, pattern[0..at]);
        try out.append(vm, source.list.items);
        try affix(vm, &out, kind, pattern[at + 3 ..]);
    } else try affix(vm, &out, kind, pattern);
    return out;
}
fn unitData(table: Node, unit: Name) Node {
    for (0..table.len()) |i| {
        const id = table.key(i);
        const split = std.mem.findScalar(u8, id, '-') orelse continue;
        if (eq(id[split + 1 ..], unit)) return table.at(i);
    }
    return .{};
}
pub fn unitPattern(vm: *VM, data: Node, style: Name, unit: Name, category: Name) Error!Name {
    const table = data.get("units").get(style);
    const pattern = try pluralPattern(vm, unitData(table, unit), "unitPattern", category);
    if (pattern.len != 0) return pattern;
    if (std.mem.find(u8, unit, "-per-")) |at| {
        const numerator = try unitPattern(vm, data, style, unit[0..at], category);
        const den = unit[at + 5 ..];
        const denominator = unitData(table, den);
        const single = denominator.val("perUnitPattern");
        if (single.len != 0) return interpolate(vm, single, &.{numerator});
        const one = try pluralPattern(vm, denominator, "unitPattern", "one");
        const name = if (one.len != 0) text.trim(try interpolate(vm, one, &.{""}), true, true) else den;
        const compound = table.get("per").val("compoundUnitPattern");
        return interpolate(vm, fallback(compound, "{0}/{1}"), &.{ numerator, name });
    }
    return std.mem.concat(vm.temp(), u8, &.{ "{0} ", unit });
}
