//! Temporal arithmetic. Calendar components advance in wall time. Time
//! components advance on the timeline, including across DST transitions.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("value.zig").Value;
const cal = @import("calendar.zig");
const calendars = @import("calendars.zig");
const zone = @import("temporal_zone.zig");
const opt = @import("temporal_options.zig");
const math = @import("temporal_math.zig");
const fields = @import("temporal_fields.zig");
const t = @import("temporal_types.zig");
const Unit = math.Unit;
const Duration = math.Duration;
const Kind = t.Kind;
const Record = t.Record;
const eq = @import("text.zig").eq;

fn checkTime(vm: *VM, ns: i128) Error!i128 {
    if (@abs(ns) > math.max_duration_ns) return vm.rangeError("Time duration outside the supported range");
    return ns;
}

fn span(vm: *VM, input: Duration) Error!V {
    var d = input;
    if (!d.normalize()) return vm.rangeError("Duration outside the supported range");
    return Record.span(d).create(vm);
}

pub fn shiftMonths(d: cal.Date, months: i128, overflow: opt.Overflow) ?cal.Date {
    const index = d.year * 12 + d.month - 1 + months;
    const year = @divFloor(index, 12);
    if (@abs(year) > 1000000) return null;
    var result = cal.Date{ .year = @intCast(year), .month = @intCast(@mod(index, 12) + 1), .day = d.day };
    const limit = cal.monthLength(result.year, result.month);
    if (result.day > limit) {
        if (overflow == .reject) return null;
        result.day = limit;
    }
    return result;
}

pub fn addDate(vm: *VM, c: t.Calendar, d: cal.Date, delta: Duration, days: i128, overflow: opt.Overflow) Error!cal.Date {
    const shifted = if (delta.fields[0] == 0 and delta.fields[1] == 0) d else if (calendars.gregorian(c))
        shiftMonths(d, delta.fields[0] * 12 + delta.fields[1], overflow) orelse return vm.rangeError("Invalid calendar arithmetic")
    else
        (calendars.parts(c, d).move(c, delta.fields[0], delta.fields[1], overflow == .constrain) orelse return vm.rangeError("Invalid calendar arithmetic")).date(c);
    const n = shifted.days() + delta.fields[2] * 7 + days;
    if (n < -100000001 or n > 100000000) return vm.rangeError("Date outside the supported range");
    return cal.Date.fromDays(@intCast(n));
}

pub fn advance(vm: *VM, r: Record, d: Duration, overflow: opt.Overflow) Error!Record {
    var result = r;
    const time = d.time(false);
    switch (r.kind) {
        .Instant => {
            if (d.largest().index() < 4) return vm.rangeError("Adding a calendar unit requires a time zone");
            result.ns += time;
        },
        .PlainTime => result.ns = @mod(r.ns + time, cal.day_ns),
        .PlainYearMonth => {
            if (time != 0 or d.fields[2] != 0 or d.fields[3] != 0) return vm.rangeError("Expected years and months");
            const date = monthStart(r);
            _ = try Record.plainDate(.PlainDate, date, r.calendar).checked(vm);
            const next = try addDate(vm, r.calendar, date, d, 0, overflow);
            result.ns = next.days() * cal.day_ns;
        },
        .PlainDate => {
            const days = @divTrunc(d.time(true), cal.day_ns);
            result.ns = (try addDate(vm, r.calendar, r.dateTime().date, d, days, overflow)).days() * cal.day_ns;
        },
        .PlainDateTime => {
            var dt = r.dateTime();
            const ns = dt.time.nanos() + time;
            dt.time = cal.Time.fromNanos(ns);
            dt.date = try addDate(vm, r.calendar, dt.date, d, d.fields[3] + @divFloor(ns, cal.day_ns), overflow);
            result.ns = dt.nanos();
        },
        .ZonedDateTime => {
            if (d.largest().index() <= 3) {
                var dt = r.dateTime();
                dt.date = try addDate(vm, r.calendar, dt.date, d, d.fields[3], overflow);
                result.ns = try (zone.Settings{}).interpret(vm, r.tz, dt.nanos(), null, false);
                _ = try result.checked(vm);
            }
            result.ns += time;
        },
        else => unreachable,
    }
    return result.checked(vm);
}

pub fn add(vm: *VM, r: Record, input: V, options: V, subtract: bool) Error!V {
    var d = try t.duration(vm, input, null);
    if (subtract) d = d.negative();
    if (r.kind == .Duration) {
        const largest = d.largest().larger(r.duration.largest());
        if (largest.index() < 3) return vm.rangeError("Calendar arithmetic requires a starting point");
        const ns = try checkTime(vm, d.time(true) + r.duration.time(true));
        return span(vm, Duration.balance(ns, largest));
    }
    const overflow = if (r.kind.calendar()) try opt.overflow(vm, options) else opt.Overflow.constrain;
    return (try advance(vm, r, d, overflow)).create(vm);
}

pub fn round(vm: *VM, r: Record, input: V) Error!V {
    const rounding = try opt.Rounding.parse(vm, input, r.kind == .Instant, r.kind == .PlainDateTime or r.kind == .ZonedDateTime);
    var result = r;
    if (rounding.unit == .nanosecond and rounding.step == 1) return r.create(vm);
    switch (r.kind) {
        .Instant, .PlainDateTime => result.ns = rounding.ns(r.ns, true),
        .PlainTime => result.ns = @mod(rounding.ns(r.ns, true), cal.day_ns),
        .ZonedDateTime => {
            const dt = r.dateTime();
            if (rounding.unit == .day) {
                const start = zone.start(r.tz, dt.date);
                const end = zone.start(r.tz, cal.Date.fromDays(dt.date.days() + 1));
                if (@abs(start) > cal.max_ns or @abs(end) > cal.max_ns or end <= start) return vm.rangeError("Day outside the supported range");
                // Backward changes across midnight can put a repeated local
                // time beyond the first midnight on the following date.
                result.ns = if (rounding.mode.up(0, r.ns - start, end - start, false)) end else start;
            } else {
                const wall = rounding.ns(dt.nanos(), true);
                result.ns = try (zone.Settings{ .offset_mode = .prefer }).interpret(vm, r.tz, wall, zone.offset(r.tz, r.ns), false);
            }
        },
        else => unreachable,
    }
    return result.create(vm);
}

// Compute whole months by comparing the original day to the destination
// before constraining it. For example Jan 31 to Feb 28 is 28 days.
fn monthStart(r: Record) cal.Date {
    const d = r.dateTime().date;
    return cal.Date.fromDays(d.days() - calendars.parts(r.calendar, d).day + 1);
}

pub fn dateUntil(c: t.Calendar, one: cal.Date, two: cal.Date, largest: Unit) Duration {
    var d = Duration{};
    var start = one;
    if (largest.index() <= 1 and !calendars.gregorian(c)) {
        const from = calendars.parts(c, one);
        const to = calendars.parts(c, two);
        const sign: i64 = if (one.days() < two.days()) 1 else -1;
        if (largest == .year) {
            var years = to.year - from.year;
            const code_diff = from.code(c).rank() - to.code(c).rank();
            const day_diff = from.day - to.day;
            // The candidate must fit both before and after constraining
            // a leap month into a common year. Keep the original day.
            const ordinal_diff = from.code(c).ordinal(c, to.year, true).? - to.month;
            if (years != 0 and (code_diff * sign > 0 or (code_diff == 0 and day_diff * sign > 0) or
                ordinal_diff * sign > 0 or (ordinal_diff == 0 and day_diff * sign > 0))) years -= sign;
            d.fields[0] = years;
        }
        const y: i64 = @intCast(from.year + d.fields[0]);
        const m = from.code(c).ordinal(c, y, true).?;
        var months = calendars.monthsBefore(c, to.year) + to.month - calendars.monthsBefore(c, y) - m;
        if (months * sign > 0 and (from.day - to.day) * sign > 0) months -= sign;
        d.fields[1] = months;
        start = from.move(c, d.fields[0], months, true).?.date(c);
    } else if (largest.index() <= 1) {
        var months: i128 = (two.year - one.year) * 12 + two.month - one.month;
        if (months > 0 and two.day < one.day) months -= 1;
        if (months < 0 and two.day > one.day) months += 1;
        if (largest == .year) d.fields[0] = @divTrunc(months, 12);
        d.fields[1] = months - 12 * d.fields[0];
        start = shiftMonths(one, months, .constrain).?;
    }
    const days: i128 = two.days() - start.days();
    if (largest == .week) d.fields[2] = @divTrunc(days, 7);
    d.fields[3] = days - d.fields[2] * 7;
    return d;
}

const Delta = struct {
    date: Duration = .{},
    time: i128 = 0,

    fn combine(delta: Delta, largest: Unit) Duration {
        var d = Duration.balance(delta.time, if (largest.index() < 4) .hour else largest);
        @memcpy(d.fields[0..4], delta.date.fields[0..4]);
        return d;
    }
};

fn between(vm: *VM, a: Record, b: Record, largest: Unit) Error!Delta {
    const diff = b.ns - a.ns;
    if (largest.index() >= 4 or diff == 0) return .{ .time = diff };
    const first = a.dateTime();
    const last = b.dateTime();
    if (first.date.days() == last.date.days()) return .{ .time = diff };
    const sign: i64 = if (diff > 0) 1 else -1;
    var days = last.date.days();
    if ((last.time.nanos() - first.time.nanos()) * sign < 0) days -= sign;
    var correction: usize = 0;
    while (correction < 3) : (correction += 1) {
        const date = cal.Date.fromDays(days);
        const wall = (cal.DateTime{ .date = date, .time = first.time }).nanos();
        const candidate = if (a.kind == .ZonedDateTime) zone.resolve(a.tz, wall, .compatible).? else wall;
        if (a.kind == .ZonedDateTime and @abs(candidate) > cal.max_ns) return vm.rangeError("Intermediate date outside the supported range");
        const rest = b.ns - candidate;
        if (rest * sign >= 0) return .{ .date = dateUntil(a.calendar, first.date, date, largest), .time = rest };
        days -= sign;
    }
    return vm.rangeError("Unable to calculate calendar difference");
}

const Window = struct {
    lower: Duration,
    upper: Duration,
    origin: i128,
    limit: i128,
    step: i128,
    unit: Unit,
    sign: i128,
    fn choose(w: Window, dest: i128, mode: math.Mode) bool {
        const n = (dest - w.origin) * w.sign;
        const size = (w.limit - w.origin) * w.sign;
        if (n <= 0) return false;
        if (n >= size) return true;
        const magnitude = @divTrunc(w.lower.get(w.unit) * w.sign, w.step);
        const unsigned = if (w.sign < 0) mode.negate() else mode;
        return unsigned.up(magnitude, n, size, true);
    }
    fn total(w: Window, dest: i128) f64 {
        const width = w.limit - w.origin;
        const n = w.lower.get(w.unit) * width + (dest - w.origin) * w.step * w.sign;
        return ratio(n, width);
    }
};

fn ratio(n: i128, denom: i128) f64 {
    // One conversion to binary64 at the end. Integer inputs to Temporal
    // totals can have substantially more than 53 significant bits.
    return @floatCast(@as(f128, @floatFromInt(n)) / @as(f128, @floatFromInt(denom)));
}

fn window(vm: *VM, a: Record, b: Record, delta: Delta, u: Unit, step: i128) Error!Window {
    const sign: i128 = if (b.ns < a.ns) -1 else 1;
    var d = delta.date;
    if (u == .week) d.fields[2] += @divTrunc(d.fields[3], 7);
    @memset(d.fields[u.index() + 1 ..], 0);
    d.set(u, @divTrunc(d.get(u), step) * step);
    var first = if (d.sign() == 0) a.ns else (try advance(vm, a, d, .constrain)).ns;
    for (0..2) |_| {
        var next = d;
        next.set(u, d.get(u) + sign * step);
        const last = (try advance(vm, a, next, .constrain)).ns;
        if ((b.ns - first) * sign >= 0 and (last - b.ns) * sign >= 0 and first != last) {
            return .{ .lower = d, .upper = next, .origin = first, .limit = last, .unit = u, .step = step, .sign = sign };
        }
        first = last;
        d = next;
    }
    return vm.rangeError("Unable to round calendar duration");
}

fn rounded(vm: *VM, a: Record, b: Record, largest: Unit, rounding: opt.Rounding) Error!Duration {
    if (a.ns == b.ns and a.kind != .ZonedDateTime) return .{};
    const u = rounding.unit;
    if (largest.index() >= 4) return Duration.balance(try checkTime(vm, rounding.ns(b.ns - a.ns, false)), largest);
    const delta = try between(vm, a, b, largest);
    if (u == .nanosecond and rounding.step == 1) return delta.combine(largest);
    if (u.index() < 3 or (u == .day and a.kind == .ZonedDateTime)) {
        const w = try window(vm, a, b, delta, u, rounding.step);
        if (!w.choose(b.ns, rounding.mode)) return w.lower;
        if (u == .week or u == largest) return w.upper;
        return bubble(vm, a, w.upper, w.limit, largest, u);
    }
    if (a.kind == .ZonedDateTime) {
        const sign: i128 = if (b.ns < a.ns) -1 else 1;
        const first = b.ns - delta.time;
        const tomorrow = cal.Date.fromDays(cal.DateTime.fromNanos(first + zone.offset(a.tz, first)).date.days() + @as(i64, @intCast(sign)));
        const next_wall = (cal.DateTime{ .date = tomorrow, .time = a.dateTime().time }).nanos();
        const next = zone.resolve(a.tz, next_wall, .compatible).?;
        if (@abs(next) > cal.max_ns) return vm.rangeError("Day boundary outside the supported range");
        const ns = rounding.ns(delta.time, false);
        if ((ns - (next - first)) * sign >= 0) {
            var d = delta.date;
            d.fields[3] += sign;
            const extra = rounding.ns(ns - (next - first), false);
            const promoted = try bubble(vm, a, d, next + extra, largest, .day);
            return (Delta{ .date = promoted, .time = extra }).combine(largest);
        }
        return (Delta{ .date = delta.date, .time = ns }).combine(largest);
    }
    const time = delta.date.fields[3] * cal.day_ns + delta.time;
    const ns = rounding.ns(time, false);
    var result = Duration.balance(ns, .day);
    @memcpy(result.fields[0..3], delta.date.fields[0..3]);
    if (@abs(result.fields[3]) > @abs(delta.date.fields[3])) return bubble(vm, a, result, b.ns + ns - time, largest, .day);
    return result;
}

fn bubble(vm: *VM, a: Record, d: Duration, dest: i128, largest: Unit, start: Unit) Error!Duration {
    var result = d;
    const sign: i128 = if (dest < a.ns) -1 else 1;
    var i = start.index();
    while (i > largest.index()) {
        i -= 1;
        if (i == 2 and largest != .week) continue;
        var next = result;
        @memset(next.fields[i + 1 ..], 0);
        next.fields[i] += sign;
        // A date boundary can be representable even when combining it
        // with midnight would fall one tick before PlainDateTime's range.
        const candidate = if (a.kind == .PlainDateTime)
            (try addDate(vm, a.calendar, a.dateTime().date, next, next.fields[3], .constrain)).days() * cal.day_ns + a.dateTime().time.nanos()
        else
            (try advance(vm, a, next, .constrain)).ns;
        if ((dest - candidate) * sign < 0) break;
        result = next;
    }
    return result;
}

pub fn difference(vm: *VM, r: Record, input: V, options: V, since: bool) Error!V {
    var a = r;
    var b = try fields.from(vm, r.kind, input, V.undef);
    if (b.calendar != r.calendar) return vm.rangeError("Different calendars");
    const units: [3]Unit = switch (r.kind) {
        .PlainDate => .{ .year, .day, .day },
        .PlainYearMonth => .{ .year, .month, .year },
        .PlainDateTime => .{ .year, .nanosecond, .day },
        .ZonedDateTime => .{ .year, .nanosecond, .hour },
        .Instant => .{ .hour, .nanosecond, .second },
        .PlainTime => .{ .hour, .nanosecond, .hour },
        else => unreachable,
    };
    const config = try opt.Difference.readOptions(vm, options, units[0], units[1], units[2], since);
    if (r.kind == .ZonedDateTime and config.largest.index() < 4 and !eq(a.tz.canonical(), b.tz.canonical()))
        return vm.rangeError("Calendar differences require equal time zones");
    if (a.ns == b.ns) return span(vm, .{});
    if (r.kind == .PlainYearMonth) {
        const one = monthStart(a);
        const two = monthStart(b);
        a = try Record.plainDate(.PlainDate, one, r.calendar).checked(vm);
        b = try Record.plainDate(.PlainDate, two, r.calendar).checked(vm);
        if (config.rounding.unit == .month and config.rounding.step == 1) {
            const d = dateUntil(r.calendar, one, two, config.largest);
            return span(vm, if (since) d.negative() else d);
        }
    }
    const d = try rounded(vm, a, b, config.largest, config.rounding);
    return span(vm, if (since) d.negative() else d);
}

fn comparable(vm: *VM, d: Duration, relative: ?Record, zoned: bool) Error!i128 {
    if (zoned) return (try advance(vm, relative.?, d, .constrain)).ns;
    var value = d.time(true);
    if (d.largest().index() < 3) {
        const r = relative orelse return vm.rangeError("Calendar comparison requires relativeTo");
        const day = r.dateTime().date;
        const later = try addDate(vm, r.calendar, day, d, 0, .constrain);
        value += (later.days() - day.days()) * cal.day_ns;
    }
    return checkTime(vm, value);
}

pub fn compareDuration(vm: *VM, left: Duration, right: Duration, options: V) Error!V {
    const relative = try fields.relative(vm, options);
    if (std.mem.eql(i128, &left.fields, &right.fields)) return V.zero;
    const zoned = relative != null and relative.?.kind == .ZonedDateTime and left.largest().larger(right.largest()).index() <= 3;
    const a = try comparable(vm, left, relative, zoned);
    const b = try comparable(vm, right, relative, zoned);
    return V.int(if (a < b) @as(i8, -1) else if (a == b) @as(i8, 0) else 1);
}

fn asDateTime(r: Record) Record {
    if (r.kind == .ZonedDateTime) return r;
    var result = r;
    result.kind = .PlainDateTime;
    return result;
}

pub fn total(vm: *VM, d: Duration, input: V) Error!V {
    if (!input.isObject() and !input.isString()) return vm.typeError("Expected a unit or options object");
    const o = if (input.isObject()) input else V.undef;
    const relative = try fields.relative(vm, o);
    const text = if (input.isString()) input.bytes() else (try opt.unitText(vm, o, "unit")) orelse return vm.rangeError("Missing unit");
    const u = try opt.toUnit(vm, text);
    if (relative) |r| {
        if (d.sign() == 0 and r.kind != .ZonedDateTime) return V.zero;
        const a = try asDateTime(r).checked(vm);
        const b = try advance(vm, a, d, .constrain);
        if (a.ns == b.ns and r.kind != .ZonedDateTime) return V.zero;
        if (u.index() < 3 or (u == .day and a.kind == .ZonedDateTime)) {
            const delta = try between(vm, a, b, u);
            const w = try window(vm, a, b, delta, u, 1);
            return V.num(w.total(b.ns));
        }
        return V.num(ratio(b.ns - a.ns, u.length()));
    }
    if (d.largest().index() < 3 or u.index() < 3) return vm.rangeError("Calendar totals require relativeTo");
    return V.num(ratio(d.time(true), u.length()));
}

pub fn roundDuration(vm: *VM, d: Duration, input: V) Error!V {
    if (!input.isObject() and !input.isString()) return vm.typeError("Expected a unit or options object");
    const o = if (input.isObject()) input else V.undef;
    const lg = try opt.unitText(vm, o, "largestUnit");
    const relative = try fields.relative(vm, o);
    const step = try opt.increment(vm, o);
    const mode = try opt.read(vm, o, "roundingMode", math.Mode.halfExpand);
    const sm = if (input.isString()) input.bytes() else try opt.unitText(vm, o, "smallestUnit");
    if (sm == null and lg == null) return vm.rangeError("A smallest or largest unit is required");
    const smallest = if (sm) |s| try opt.toUnit(vm, s) else Unit.nanosecond;
    const largest = if (lg != null and !eq(lg.?, "auto")) try opt.toUnit(vm, lg.?) else d.largest().larger(smallest);
    if (largest.index() > smallest.index()) return vm.rangeError("Invalid duration unit order");
    if (smallest.radix()) |radix| try opt.validateStep(vm, step, radix, false) else if (step > 1 and largest != smallest) return vm.rangeError("Date unit increments must use one unit");
    const rounding = opt.Rounding{ .unit = smallest, .step = step, .mode = mode };
    if (relative) |r| {
        if (d.sign() == 0 and r.kind != .ZonedDateTime) return span(vm, .{});
        const a = try asDateTime(r).checked(vm);
        const b = try advance(vm, a, d, .constrain);
        return span(vm, try rounded(vm, a, b, largest, rounding));
    }
    if (largest.index() < 3 or d.largest().index() < 3) return vm.rangeError("Calendar rounding requires relativeTo");
    const ns = try checkTime(vm, rounding.ns(d.time(true), false));
    return span(vm, Duration.balance(ns, largest));
}
