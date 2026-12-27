//! Resolve number and plural rule options in observable property access
//! order. NumberFormat and PluralRules share the rounding rules.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("value.zig").Value;
const Name = []const u8;
const eq = @import("text.zig").eq;
const ops = @import("operations.zig");
const opt = @import("intl_options.zig");
const State = opt.State;
const cldr = @import("cldr.zig");
const loc = @import("intl_locale.zig");
const plural = @import("intl_plural.zig");
const rounding_modes = [_]Name{ "ceil", "floor", "expand", "trunc", "halfCeil", "halfFloor", "halfExpand", "halfTrunc", "halfEven" };
const increments = [_]usize{ 1, 2, 5, 10, 20, 25, 50, 100, 200, 250, 500, 1000, 2000, 2500, 5000 };
const displays = [_]Name{ "short", "long" };
const Defaults = struct { min: usize = 0, max: usize = 3 };

fn validUnit(unit: Name) bool {
    if (std.mem.find(u8, unit, "-per-")) |at| return opt.oneOf(unit[0..at], &loc.units) and opt.oneOf(unit[at + 5 ..], &loc.units);
    return opt.oneOf(unit, &loc.units);
}
fn unitOptions(vm: *VM, s: *State, o: V, caller: Name) Error!void {
    const style = try opt.string(vm, o, "style", &.{ "decimal", "percent", "currency", "unit" }, "decimal");
    try s.put(vm, "style", style);
    const currency = try opt.option(vm, o, "currency", &.{}, null);
    if (currency) |v| {
        if (v.len != 3 or !@import("locale.zig").alpha(v)) return vm.rangeError("Invalid currency code");
    } else if (eq(style, "currency")) return vm.typeError("Currency code is required");
    const display = try opt.string(vm, o, "currencyDisplay", &.{ "code", "symbol", "narrowSymbol", "name" }, "symbol");
    const sign = try opt.string(vm, o, "currencySign", &.{ "standard", "accounting" }, "standard");
    const unit = try opt.option(vm, o, "unit", &.{}, null);
    if (unit) |v| {
        if (!validUnit(v)) return vm.rangeError(try std.fmt.allocPrint(vm.temp(), "Invalid unit argument for {s}() '{s}'", .{ caller, v }));
    } else if (eq(style, "unit")) return vm.typeError("Unit is required");
    const unit_display = try opt.string(vm, o, "unitDisplay", &.{ "short", "narrow", "long" }, "short");
    if (eq(style, "currency")) {
        try s.put(vm, "currency", try std.ascii.allocUpperString(vm.temp(), currency.?));
        try s.put(vm, "currencyDisplay", display);
        try s.put(vm, "currencySign", sign);
    } else if (eq(style, "unit")) {
        try s.put(vm, "unit", unit.?);
        try s.put(vm, "unitDisplay", unit_display);
    }
}
fn defaults(s: *State, notation: Name) Defaults {
    const style = s.str("style");
    if (eq(style, "percent")) return .{ .max = 0 };
    if (eq(style, "currency") and eq(notation, "standard")) {
        const value = cldr.table("currencyData").get("fractions").get(s.str("currency")).get("_digits").integer(2);
        return .{ .min = @intCast(value), .max = @intCast(value) };
    }
    return .{};
}
fn grouping(vm: *VM, o: V, compact: bool) Error!V {
    const v = try opt.read(vm, o, "useGrouping");
    const default = if (compact) "min2" else "auto";
    if (v.is(V.undef)) return vm.str(default);
    if (v.is(V.yes)) return vm.str("always");
    if (!ops.truthy(v)) return V.no;
    const value = try vm.string(v);
    if (eq(value, "true") or eq(value, "false")) return vm.str(default);
    if (!opt.oneOf(value, &.{ "auto", "always", "min2" })) return vm.rangeError("Invalid grouping option");
    return vm.str(value);
}
const Rounding = struct {
    increment: usize,
    mode: Name,
    priority: Name,
    zeroes: Name,
    fn write(r: Rounding, vm: *VM, s: *State) Error!void {
        try s.set(vm, "roundingIncrement", V.int(r.increment));
        try s.put(vm, "roundingMode", r.mode);
        try s.put(vm, "roundingPriority", r.priority);
        try s.put(vm, "trailingZeroDisplay", r.zeroes);
    }
};
fn digitOptions(vm: *VM, s: *State, o: V, fd: Defaults, compact: bool) Error!Rounding {
    const min_integer = try opt.numeric(vm, try opt.read(vm, o, "minimumIntegerDigits"), 1, 21, 1);
    const min_fd = try opt.read(vm, o, "minimumFractionDigits");
    const max_fd = try opt.read(vm, o, "maximumFractionDigits");
    const min_sd = try opt.read(vm, o, "minimumSignificantDigits");
    const max_sd = try opt.read(vm, o, "maximumSignificantDigits");
    const inc = try opt.numeric(vm, try opt.read(vm, o, "roundingIncrement"), 1, 5000, 1);
    if (std.mem.findScalar(usize, &increments, inc) == null) return vm.rangeError("Invalid rounding increment");
    const mode = try opt.string(vm, o, "roundingMode", &rounding_modes, "halfExpand");
    var priority = try opt.string(vm, o, "roundingPriority", &.{ "auto", "morePrecision", "lessPrecision" }, "auto");
    const zeroes = try opt.string(vm, o, "trailingZeroDisplay", &.{ "auto", "stripIfInteger" }, "auto");
    const has_sd = !min_sd.is(V.undef) or !max_sd.is(V.undef);
    const has_fd = !min_fd.is(V.undef) or !max_fd.is(V.undef);
    const need_sd = has_sd or !eq(priority, "auto");
    const need_fd = !eq(priority, "auto") or (!has_sd and (!compact or has_fd));
    const compact_default = !need_sd and !need_fd;
    var min_sig: usize = 1;
    var max_sig: usize = 21;
    var min_frac = fd.min;
    var max_frac = if (inc == 1) fd.max else fd.min;
    if (need_sd and has_sd) {
        min_sig = try opt.numeric(vm, min_sd, 1, 21, 1);
        max_sig = try opt.numeric(vm, max_sd, min_sig, 21, 21);
    }
    if (need_fd and has_fd) {
        min_frac = try opt.numeric(vm, min_fd, 0, 100, min_frac);
        max_frac = try opt.numeric(vm, max_fd, 0, 100, max_frac);
        if (min_fd.is(V.undef)) min_frac = @min(min_frac, max_frac) else if (max_fd.is(V.undef)) max_frac = @max(min_frac, max_frac) else if (min_frac > max_frac) return vm.rangeError("Inconsistent fraction digits");
    }
    if (compact_default) {
        min_frac = 0;
        max_frac = 0;
        max_sig = 2;
        priority = "morePrecision";
    }
    if (inc != 1) {
        if (need_sd or compact_default) return vm.typeError("Rounding increment requires fraction digits");
        if (min_frac != max_frac) return vm.rangeError("Rounding increment requires fixed fraction digits");
    }
    try s.set(vm, "minimumIntegerDigits", V.int(min_integer));
    if (need_fd or compact_default) {
        try s.set(vm, "minimumFractionDigits", V.int(min_frac));
        try s.set(vm, "maximumFractionDigits", V.int(max_frac));
    }
    if (need_sd or compact_default) {
        try s.set(vm, "minimumSignificantDigits", V.int(min_sig));
        try s.set(vm, "maximumSignificantDigits", V.int(max_sig));
    }
    return .{ .increment = inc, .mode = mode, .priority = priority, .zeroes = zeroes };
}

pub fn init(vm: *VM, s: *State, m: *opt.Match, o: V) Error!void {
    const is_plural = s.kind == .PluralRules;
    if (is_plural) {
        try s.put(vm, "type", try opt.string(vm, o, "type", &.{ "cardinal", "ordinal" }, "cardinal"));
    } else {
        const nu = try m.numbering(vm, try opt.unicodeOption(vm, o, "numberingSystem"));
        if (s.kind == .RelativeTimeFormat) {
            try s.put(vm, "style", try opt.string(vm, o, "style", &.{ "long", "short", "narrow" }, "long"));
            try s.put(vm, "numeric", try opt.string(vm, o, "numeric", &.{ "always", "auto" }, "always"));
            try s.put(vm, "numberingSystem", nu);
            return;
        }
        try s.put(vm, "numberingSystem", nu);
        try unitOptions(vm, s, o, m.caller);
    }
    const notation = try opt.string(vm, o, "notation", &.{ "standard", "scientific", "engineering", "compact" }, "standard");
    const compact = eq(notation, "compact");
    if (is_plural) {
        try s.put(vm, "notation", notation);
        const display = try opt.string(vm, o, "compactDisplay", &displays, "short");
        if (compact) try s.put(vm, "compactDisplay", display);
    }
    const rounding = try digitOptions(vm, s, o, defaults(s, notation), compact);
    if (is_plural) {
        try s.set(vm, "pluralCategories", try plural.categories(vm, m.name, eq(s.str("type"), "ordinal")));
    } else {
        const display = try opt.string(vm, o, "compactDisplay", &displays, "short");
        try s.set(vm, "useGrouping", try grouping(vm, o, compact));
        try s.put(vm, "notation", notation);
        if (compact) try s.put(vm, "compactDisplay", display);
        try s.put(vm, "signDisplay", try opt.string(vm, o, "signDisplay", &.{ "auto", "never", "always", "exceptZero", "negative" }, "auto"));
    }
    try rounding.write(vm, s);
}
