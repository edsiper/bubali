//! Ordered option reads for Temporal. Read each property once and convert
//! it before moving on, even if another option will take precedence.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("value.zig").Value;
const Name = []const u8;
const math = @import("temporal_math.zig");
const Unit = math.Unit;
const Mode = math.Mode;
const eq = @import("text.zig").eq;
const cal = @import("calendar.zig");
pub const Overflow = enum { constrain, reject };
pub const Offset = enum { prefer, use, ignore, reject };
pub const Disambiguation = @import("timezone.zig").Disambiguation;
pub const Display = enum { auto, never, always, critical };
pub const ShowZone = enum { auto, never, critical };
pub const ShowOffset = enum { auto, never };

pub fn object(vm: *VM, v: V) Error!V {
    if (v.is(V.undef) or v.isObject()) return v;
    return vm.typeError("Expected an options object");
}
pub fn get(vm: *VM, v: V, key: Name) Error!V {
    return if (v.is(V.undef)) V.undef else vm.get(v, key);
}
pub fn read(vm: *VM, v: V, key: Name, default: anytype) Error!@TypeOf(default) {
    const val = try get(vm, v, key);
    if (val.is(V.undef)) return default;
    const s = try vm.string(val);
    return std.meta.stringToEnum(@TypeOf(default), s) orelse vm.rangeError("Invalid Temporal option");
}
pub fn overflow(vm: *VM, opts: V) Error!Overflow {
    return read(vm, try object(vm, opts), "overflow", Overflow.constrain);
}
pub fn increment(vm: *VM, v: V) Error!i128 {
    const val = try get(vm, v, "roundingIncrement");
    if (val.is(V.undef)) return 1;
    const n = @trunc(try vm.number(val));
    if (!(n >= 1 and n <= 1e9)) return vm.rangeError("Invalid rounding increment");
    return @intFromFloat(n);
}
pub fn validateStep(vm: *VM, step: i128, max: i128, inclusive: bool) Error!void {
    if (step > max or (!inclusive and step == max) or @mod(max, step) != 0)
        return vm.rangeError("Invalid rounding increment for unit");
}
pub fn unitText(vm: *VM, v: V, key: Name) Error!?Name {
    const value = try get(vm, v, key);
    return if (value.is(V.undef)) null else try vm.string(value);
}
pub fn toUnit(vm: *VM, s: Name) Error!Unit {
    return Unit.parse(s) orelse vm.rangeError("Invalid Temporal unit");
}
pub fn digits(vm: *VM, opts: V) Error!?usize {
    const v = try get(vm, opts, "fractionalSecondDigits");
    if (v.is(V.undef)) return null;
    if (v.isNumber()) {
        const n = @floor(v.asNum());
        if (n >= 0 and n <= 9) return @intFromFloat(n);
    } else if (eq(try vm.string(v), "auto")) return null;
    return vm.rangeError("Invalid fractional second precision");
}

pub const Rounding = struct {
    unit: Unit = .nanosecond,
    mode: Mode = .trunc,
    step: i128 = 1,

    pub fn ns(r: Rounding, n: i128, positive: bool) i128 {
        return r.mode.round(n, r.step * r.unit.length(), positive);
    }

    pub fn parse(vm: *VM, arg: V, instant: bool, allow_day: bool) Error!Rounding {
        if (!arg.isString() and !arg.isObject()) return vm.typeError("Expected a rounding unit or options");
        const options = if (arg.isObject()) arg else V.undef;
        const step = try increment(vm, options);
        const mode = try read(vm, options, "roundingMode", Mode.halfExpand);
        const s = if (arg.isString()) arg.bytes() else (try unitText(vm, options, "smallestUnit")) orelse return vm.rangeError("A smallest unit is required");
        const unit = try toUnit(vm, s);
        if (unit.index() < if (allow_day) @as(usize, 3) else 4) return vm.rangeError("Invalid rounding unit");
        if (instant) try validateStep(vm, step, @divTrunc(cal.day_ns, unit.length()), true) else if (unit == .day) try validateStep(vm, step, 1, true) else try validateStep(vm, step, unit.radix().?, false);
        return .{ .unit = unit, .mode = mode, .step = step };
    }
};

pub const Difference = struct {
    largest: Unit,
    rounding: Rounding,
    pub fn readOptions(vm: *VM, v: V, min: Unit, max: Unit, default: Unit, since: bool) Error!Difference {
        const options = try object(vm, v);
        const lg = try unitText(vm, options, "largestUnit");
        const step = try increment(vm, options);
        const mode = try read(vm, options, "roundingMode", Mode.trunc);
        const sm = try unitText(vm, options, "smallestUnit");
        const smallest = if (sm) |s| try toUnit(vm, s) else max;
        const largest = if (lg != null and !eq(lg.?, "auto")) try toUnit(vm, lg.?) else default.larger(smallest);
        if (largest.index() < min.index() or largest.index() > smallest.index() or smallest.index() > max.index())
            return vm.rangeError("Invalid difference units");
        if (smallest.radix()) |radix| try validateStep(vm, step, radix, false);
        return .{ .largest = largest, .rounding = .{ .unit = smallest, .step = step, .mode = if (since) mode.negate() else mode } };
    }
};

pub const Precision = struct {
    digits_count: ?usize = null,
    minute: bool = false,
    step: i128 = 1,
    pub fn from(vm: *VM, sm: ?Name, places: ?usize, duration: bool) Error!Precision {
        if (sm) |s| {
            const unit = try toUnit(vm, s);
            if (unit == .minute and !duration) return .{ .minute = true, .step = math.minute_ns };
            if (unit.index() < 6) return vm.rangeError("Invalid smallest unit");
            return .{ .digits_count = (unit.index() - 6) * 3, .step = unit.length() };
        }
        if (places) |d| return .{ .digits_count = d, .step = math.power10(9 - d) };
        return .{};
    }
    pub fn suffix(p: Precision, a: std.mem.Allocator, ns: i128) Error!Name {
        if (p.digits_count == 0 or (ns == 0 and p.digits_count == null)) return "";
        const full = try std.fmt.allocPrint(a, ".{d:0>9}", .{@abs(ns)});
        if (p.digits_count) |n| return full[0 .. n + 1];
        return std.mem.trimEnd(u8, full, "0");
    }
};
