//! Cardinal, ordinal and range rules from CLDR. Operands are derived
//! from the rounded decimal digits, including visible trailing zeroes.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("value.zig").Value;
const Name = []const u8;
const eq = @import("text.zig").eq;
const cldr = @import("cldr.zig");
const opt = @import("intl_options.zig");
const Rounded = @import("decimal.zig").Rounded;
const categories_order = [_]Name{ "zero", "one", "two", "few", "many", "other" };

fn rules(name: Name, ordinal: bool) cldr.Node {
    const data = cldr.table(if (ordinal) "plurals-type-ordinal" else "plurals-type-cardinal");
    var id = name;
    while (true) {
        const row = data.get(id);
        if (row.exists()) return row;
        const end = std.mem.findScalarLast(u8, id, '-') orelse break;
        id = id[0..end];
    }
    return .{};
}
fn expression(data: cldr.Node, category: Name) cldr.Node {
    var buf: [40]u8 = undefined;
    return data.get(std.fmt.bufPrint(&buf, "pluralRule-count-{s}", .{category}) catch unreachable);
}
pub fn categories(vm: *VM, name: Name, ordinal: bool) Error!V {
    const data = rules(name, ordinal);
    var list: std.ArrayList(Name) = .empty;
    for (categories_order) |cat| if (eq(cat, "other") or expression(data, cat).exists()) try list.append(vm.temp(), cat);
    return opt.array(vm, list.items);
}
fn unsigned(raw: Name, mod: u64) u64 {
    var value: u64 = 0;
    for (raw) |digit| {
        value = value *| 10 +| (digit - '0');
        if (mod != 0) value %= mod;
    }
    return value;
}
const Operands = struct {
    integer: Name,
    fraction: Name,
    exponent: i64,

    fn matches(o: Operands, part: Name) bool {
        var tokens = std.mem.tokenizeScalar(u8, part, ' ');
        const operand = tokens.next() orelse return false;
        var op = tokens.next() orelse return false;
        var mod: u64 = 0;
        if (eq(op, "%")) {
            mod = std.fmt.parseInt(u64, tokens.next() orelse return false, 10) catch return false;
            op = tokens.next() orelse return false;
        }
        const negative = eq(op, "!=");
        const stripped = std.mem.trimEnd(u8, o.fraction, "0");
        if (operand[0] == 'n' and stripped.len != 0) return negative;
        var number: u64 = switch (operand[0]) {
            'i', 'n' => unsigned(o.integer, mod),
            'v' => o.fraction.len,
            'w' => stripped.len,
            'f' => unsigned(o.fraction, mod),
            't' => unsigned(stripped, mod),
            'c', 'e' => if (o.exponent >= 0) @intCast(o.exponent) else return negative,
            else => return false,
        };
        if (mod != 0) number %= mod;
        var ranges = std.mem.tokenizeScalar(u8, tokens.next() orelse return false, ',');
        while (ranges.next()) |band| {
            var bounds = std.mem.splitSequence(u8, band, "..");
            const first = std.fmt.parseInt(u64, bounds.next().?, 10) catch continue;
            const last = if (bounds.next()) |s| std.fmt.parseInt(u64, s, 10) catch continue else first;
            if (number >= first and number <= last) return !negative;
        }
        return negative;
    }
    fn eval(o: Operands, rule: Name) bool {
        var alternatives = std.mem.splitSequence(u8, rule, " or ");
        next: while (alternatives.next()) |clause| {
            var terms = std.mem.splitSequence(u8, clause, " and ");
            while (terms.next()) |term| if (!o.matches(term)) continue :next;
            return true;
        }
        return false;
    }
};
pub fn select(vm: *VM, locale: Name, ordinal: bool, rounded: Rounded, exponent: i64) Error!Name {
    var operands = Operands{ .integer = rounded.integer, .fraction = rounded.fraction, .exponent = exponent };
    if (exponent != 0) {
        const size: i64 = @intCast(rounded.integer.len);
        const pos = size + exponent;
        const pad_before: usize = @intCast(@max(0, 1 - pos));
        const pad_after: usize = @intCast(@max(0, exponent - @as(i64, @intCast(rounded.fraction.len))));
        const bytes = try vm.temp().alloc(u8, pad_before + rounded.integer.len + rounded.fraction.len + pad_after);
        @memset(bytes, '0');
        @memcpy(bytes[pad_before..][0..rounded.integer.len], rounded.integer);
        @memcpy(bytes[pad_before + rounded.integer.len ..][0..rounded.fraction.len], rounded.fraction);
        const split: usize = @intCast(@max(1, pos));
        operands.integer = bytes[0..split];
        operands.fraction = bytes[split..];
    }
    const data = rules(locale, ordinal);
    for (categories_order[0..5]) |category| {
        const rule = expression(data, category).str();
        if (rule.len != 0 and operands.eval(rule)) return category;
    }
    return "other";
}
pub fn range(vm: *VM, locale: Name, one: Name, two: Name) Error!Name {
    const field = try std.mem.concat(vm.temp(), u8, &.{ "pluralRange-start-", one, "-end-", two });
    const result = cldr.table("plurals").get(std.mem.sliceTo(locale, '-')).val(field);
    return if (result.len == 0) "other" else result;
}
