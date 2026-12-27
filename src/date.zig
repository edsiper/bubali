//! ECMAScript Date methods. Objects store an integral UTC millisecond value
//! or NaN. Local setters resolve wall time after all argument conversions.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const mem = @import("heap.zig");
const Object = mem.Object;
const Name = mem.Name;
const V = @import("value.zig").Value;
const text = @import("text.zig");
const eq = text.eq;
const b = @import("builtins.zig");
const arg = b.arg;
const ops = @import("operations.zig");
const cal = @import("calendar.zig");
const Zone = @import("timezone.zig").Zone;
const nan = text.nan;
const Fields = [7]f64;

pub fn install(vm: *VM) Error!void {
    const ctor = try vm.get(vm.realm.global, "Date");
    try b.methods(vm, ctor, .date_static, &.{ .{ "UTC", 7 }, .{ "now", 0 }, .{ "parse", 1 } });
    const proto = vm.proto(.date);
    try b.methods(vm, proto, .date, &.{
        .{ "toString", 0 },          .{ "valueOf", 0 },        .{ "getTime", 0 },            .{ "setTime", 1 },            .{ "getTimezoneOffset", 0 },
        .{ "toTemporalInstant", 0 }, .{ "toISOString", 0 },    .{ "toJSON", 1 },             .{ "toDateString", 0 },       .{ "toTimeString", 0 },
        .{ "toUTCString", 0 },       .{ "toLocaleString", 0 }, .{ "toLocaleDateString", 0 }, .{ "toLocaleTimeString", 0 }, .{ "getYear", 0 },
        .{ "setYear", 1 },
    });
    try vm.builtin(proto, "toGMTString", try vm.get(proto, "toUTCString"));
    const prim = vm.sym(.toPrimitive);
    try Object.from(proto).put(vm.a, prim.bytes(), .{
        .symbol = prim,
        .writable = false,
        .enumerable = false,
        .value = try b.native(vm, .date, "[Symbol.toPrimitive]", 1, V.undef),
    });
    inline for (.{ "", "UTC" }) |utc| {
        try b.methods(vm, proto, .date, &.{.{ "get" ++ utc ++ "Day", 0 }});
        inline for (.{ "FullYear", "Month", "Date", "Hours", "Minutes", "Seconds", "Milliseconds" }, 0..) |part, i| {
            try b.methods(vm, proto, .date, &.{
                .{ "get" ++ utc ++ part, 0 }, .{ "set" ++ utc ++ part, if (i < 3) 3 - i else 7 - i },
            });
        }
    }
}

fn now(vm: *VM) Error!f64 {
    return @floatFromInt(@as(i64, @intCast(@divFloor(try vm.wallClock(), std.time.ns_per_ms))));
}

fn clip(n: f64) f64 {
    if (!(@abs(n) <= cal.max_ms)) return nan;
    return @trunc(n) + 0.0;
}

fn number(n: i64) f64 {
    return @floatFromInt(n);
}

fn asInt(n: f64) i64 {
    return @intFromFloat(n);
}

fn toLocal(zone: Zone, utc: i64) i64 {
    return utc + zone.offset(@divFloor(utc, 1000)).seconds * 1000;
}

fn fromLocal(zone: Zone, value: i64) i64 {
    return zone.resolve(@divFloor(value, 1000), .compatible).? * 1000 + @mod(value, 1000);
}

fn splitFields(ms: i64) Fields {
    const dt = cal.DateTime.fromMillis(ms);
    const d = dt.date;
    const t = dt.time;
    return .{ number(d.year), number(d.month - 1), number(d.day), number(t.hour), number(t.minute), number(t.second), number(t.millisecond) };
}

fn compose(vm: *VM, f: Fields, local: bool, short: bool) f64 {
    for (f) |x| if (!std.math.isFinite(x)) return nan;
    if (@abs(f[0]) > 100_000_000 or @abs(f[1]) > 1_200_000_000) return nan;
    var year = asInt(f[0]);
    if (short and year >= 0 and year <= 99) year += 1900;
    const day = number(cal.dayNumber(year, asInt(f[1]) + 1, 1)) + @trunc(f[2]) - 1;
    const time = @trunc(f[3]) * 3600000 + @trunc(f[4]) * 60000 + @trunc(f[5]) * 1000 + @trunc(f[6]);
    const value = day * cal.day_ms + time;
    if (!(@abs(value) <= cal.max_ms + cal.day_ms * 2)) return nan;
    return clip(if (local) number(fromLocal(vm.zone(), asInt(value))) else value);
}

fn parameters(vm: *VM, args: []const V, local: bool) Error!f64 {
    var f = Fields{ nan, 0, 1, 0, 0, 0, 0 };
    for (args[0..@min(args.len, f.len)], 0..) |item, i| f[i] = try vm.number(item);
    return compose(vm, f, local, true);
}

fn isDate(v: V) bool {
    return v.isObject() and Object.from(v).data == .date;
}

pub fn construct(vm: *VM, args: []const V, target: V) Error!V {
    if (target.is(V.undef)) return format(vm, try now(vm), "toString");
    const value = switch (args.len) {
        0 => try now(vm),
        1 => if (isDate(args[0])) Object.from(args[0]).data.date else blk: {
            const primitive = try ops.primitive(vm, args[0], .default);
            break :blk if (primitive.isString()) parse(vm, primitive.bytes()) else clip(try vm.number(primitive));
        },
        else => try parameters(vm, args, true),
    };
    return vm.object(.date, .{ .date = value });
}

pub fn static(vm: *VM, name: Name, args: []const V) Error!V {
    if (eq(name, "UTC")) return V.num(try parameters(vm, args, false));
    if (eq(name, "now")) return V.num(try now(vm));
    return V.num(parse(vm, try vm.string(arg(args, 0))));
}

const Scanner = struct {
    s: Name,
    pos: usize = 0,
    fn peek(r: Scanner) u8 {
        return if (r.pos == r.s.len) 0 else r.s[r.pos];
    }
    fn take(r: *Scanner, c: u8) bool {
        if (r.peek() != c) return false;
        r.pos += 1;
        return true;
    }
    fn digits(r: *Scanner, count: usize) ?i64 {
        if (r.pos + count > r.s.len) return null;
        var n: i64 = 0;
        for (r.s[r.pos..][0..count]) |c| {
            if (!std.ascii.isDigit(c)) return null;
            n = n * 10 + (c - '0');
        }
        r.pos += count;
        return n;
    }
    fn field(r: *Scanner, legacy: bool) ?i64 {
        return r.digits(2) orelse if (legacy) r.digits(1) else null;
    }
    fn time(r: *Scanner, legacy: bool) ?cal.Time {
        const hour = r.field(legacy) orelse return null;
        if (!r.take(':')) return null;
        const minute = r.field(legacy) orelse return null;
        var second: i64 = 0;
        var ms: i64 = 0;
        if (r.take(':')) {
            second = r.field(legacy) orelse if (legacy) @as(i64, 0) else return null;
            if (r.take('.')) {
                if (!std.ascii.isDigit(r.peek())) return null;
                const start = r.pos;
                var factor: i64 = 100;
                while (std.ascii.isDigit(r.peek())) : (r.pos += 1) {
                    // ISO permits 24:00 only at the exact start of the next
                    // day. Check every digit before truncating to milliseconds.
                    if (!legacy and hour == 24 and r.peek() != '0') return null;
                    if (r.pos - start < 3) {
                        ms += (r.peek() - '0') * factor;
                        factor = @divTrunc(factor, 10);
                    }
                }
            }
        }
        if (hour > 24 or minute >= 60 or second >= 60 or (hour == 24 and minute + second + ms != 0)) return null;
        return .{ .hour = hour, .minute = minute, .second = second, .millisecond = ms };
    }
    fn offset(r: *Scanner) ?i64 {
        const neg = r.take('-');
        if (!neg and !r.take('+')) return null;
        const hh = r.digits(2) orelse return null;
        _ = r.take(':');
        const mm = r.digits(2) orelse return null;
        if (hh >= 24 or mm >= 60) return null;
        const delta = (hh * 60 + mm) * 60000;
        return if (neg) -delta else delta;
    }
    fn integer(r: *Scanner) ?i64 {
        if (!std.ascii.isDigit(r.peek())) return null;
        var value: i64 = 0;
        while (std.ascii.isDigit(r.peek())) : (r.pos += 1) {
            if (value > 1_000_000) return null;
            value = value * 10 + (r.peek() - '0');
        }
        return value;
    }
    // Legacy GMT+H, +HH, +HMM, +HHMM and +H:M offsets use minutes
    // only when three or more digits or a colon are present.
    fn legacyOffset(r: *Scanner) ?i64 {
        const negative = r.take('-');
        if (!negative and !r.take('+')) return null;
        const start = r.pos;
        var h = r.integer() orelse return null;
        var m: i64 = 0;
        const width = r.pos - start;
        if (r.take(':')) {
            if (width > 2) return null;
            m = r.integer() orelse return null;
            if (m >= 60) return null;
        } else if (width >= 3) {
            if (width > 4) return null;
            m = @mod(h, 100);
            h = @divFloor(h, 100);
        }
        const offset_ms = (h * 60 + m) * 60000;
        return if (negative) -offset_ms else offset_ms;
    }

    fn iso(r: *Scanner, vm: *VM) ?f64 {
        const neg = r.take('-');
        const extended = neg or r.take('+');
        var year = r.digits(if (extended) 6 else 4) orelse return null;
        if (neg) {
            if (year == 0) return nan;
            year = -year;
        }
        var month: i64 = 1;
        var day: i64 = 1;
        if (r.take('-')) {
            month = r.digits(2) orelse return null;
            if (r.take('-')) day = r.digits(2) orelse return null;
        }
        if (month < 1 or month > 12 or day < 1 or day > 31) return nan;
        const has_time = r.take('T') or r.take('t');
        const t = if (has_time) r.time(false) orelse return null else cal.Time{};
        const value = cal.dayNumber(year, month, day) * cal.day_ms + t.millis();
        // A zone suffix without a clock is a legacy date. In particular
        // it uses the browser rules for ambiguous years below 100.
        if (!has_time and !neg and (r.peek() == 'Z' or r.peek() == 'z')) return null;
        const utc = if (r.take('Z') or r.take('z')) value else if (r.pos < r.s.len and has_time) value - (r.offset() orelse return null) else if (has_time) fromLocal(vm.zone(), value) else value;
        if (r.pos != r.s.len) return null;
        return clip(number(utc));
    }
};

fn monthNumber(word: Name) ?i64 {
    if (word.len < 3) return null;
    for (cal.months, 1..) |m, i| if (std.ascii.eqlIgnoreCase(m, word[0..3])) return @intCast(i);
    return null;
}

fn zoneOffset(word: Name) ?i64 {
    const zones = [_]struct { Name, i64 }{
        .{ "ut", 0 },   .{ "utc", 0 },  .{ "gmt", 0 },  .{ "z", 0 },
        .{ "est", -5 }, .{ "edt", -4 }, .{ "cst", -6 }, .{ "cdt", -5 },
        .{ "mst", -7 }, .{ "mdt", -6 }, .{ "pst", -8 }, .{ "pdt", -7 },
    };
    for (zones) |z| if (std.ascii.eqlIgnoreCase(z[0], word)) return z[1] * 3600000;
    return null;
}

// Locale dates can include a narrow no-break space before the period.
fn space(r: *Scanner) bool {
    if (r.pos >= r.s.len) return false;
    var i = r.pos;
    if (!text.isSpace(text.read(r.s, &i))) return false;
    r.pos = i;
    return true;
}

fn parse(vm: *VM, source: Name) f64 {
    const input = source[0 .. std.mem.findScalar(u8, source, 0) orelse source.len];
    var iso = Scanner{ .s = input };
    if (iso.iso(vm)) |value| return value;
    // Legacy dates are a sequence of fields. A named month is independent
    // of the numeric fields, and the year can follow the clock and zone.
    var r = Scanner{ .s = text.trim(input, true, true) };
    var named: ?i64 = null;
    var nums: [3]i64 = .{ 1, 1, 1 };
    var count: usize = 0;
    var long_year = false;
    var clock: ?cal.Time = null;
    var offset: ?i64 = null;
    var meridiem: ?i64 = null;
    while (r.pos < r.s.len) {
        if (space(&r)) continue;
        if (r.take('(')) {
            var depth: usize = 1;
            while (depth > 0 and r.pos < r.s.len) {
                if (r.take('(')) depth += 1 else if (r.take(')')) depth -= 1 else r.pos += 1;
            }
            continue;
        }
        const c = r.peek();
        const start = r.pos;
        const seen = count != 0 or clock != null;
        if (c == '+' or c == '-') {
            if (clock != null or offset == 0) {
                offset = r.legacyOffset() orelse return nan;
                continue;
            }
            r.pos += 1;
            // toUTCString and toString use a signed year before the time.
            if (c == '-' and named != null and count == 1 and std.ascii.isDigit(r.peek())) {
                const magnitude = r.integer() orelse return nan;
                if (r.pos - start < 5) return nan;
                nums[1] = -magnitude;
                long_year = true;
                count = 2;
            } else if (seen) return nan;
            continue;
        }
        if (std.ascii.isDigit(c)) {
            const n = r.integer() orelse return nan;
            if (r.peek() == ':') {
                if (clock != null) return nan;
                r.pos = start;
                clock = r.time(true) orelse return nan;
                if (r.pos != r.s.len and !space(&r)) switch (r.peek()) {
                    '+', '-', 'Z', 'z' => {},
                    else => return nan,
                };
            } else {
                if (count >= 3) return nan;
                if (count == 1 and named != null) long_year = r.pos - start >= 4;
                nums[count] = n;
                count += 1;
                _ = r.take('-');
            }
            continue;
        }
        if (c >= 'A') {
            while (r.peek() >= 'A') {
                var next = r.pos;
                if (text.isSpace(text.read(r.s, &next))) break;
                r.pos = next;
            }
            const word = r.s[start..r.pos];
            if (monthNumber(word)) |month| {
                named = month;
                _ = r.take('-');
            } else if (clock != null and (std.ascii.eqlIgnoreCase(word, "am") or std.ascii.eqlIgnoreCase(word, "pm"))) {
                meridiem = if (std.ascii.toLower(word[0]) == 'p') 12 else 0;
            } else if (seen) {
                offset = zoneOffset(word) orelse return nan;
            } else if (std.ascii.isDigit(r.peek())) return nan;
            continue;
        }
        if (c == ')' and seen) return nan;
        r.pos += 1;
    }
    if (count == 0) return nan;
    var time = clock orelse cal.Time{};
    if (meridiem) |half| {
        if (time.hour > 12) return nan;
        time.hour = @mod(time.hour, 12) + half;
    }
    const first_year = nums[0] == 0 or nums[0] > 31;
    var year = if (first_year) nums[0] else if (named != null) nums[1] else nums[2];
    const month = named orelse if (first_year) nums[1] else nums[0];
    const day = if (named != null) nums[@intFromBool(first_year)] else if (first_year) nums[2] else nums[1];
    if (!long_year and year >= 0 and year < 100) year += if (year < 50) @as(i64, 2000) else 1900;
    if (@abs(year) > 300000 or month < 1 or month > 12 or day < 1 or day > 31) return nan;
    const value = cal.dayNumber(year, month, day) * cal.day_ms + time.millis();
    return clip(number(if (offset) |o| value - o else fromLocal(vm.zone(), value)));
}

fn format(vm: *VM, value: f64, name: Name) Error!V {
    const iso = eq(name, "toISOString");
    if (!std.math.isFinite(value)) return if (iso) vm.rangeError("Invalid time value") else vm.str("Invalid Date");
    const n = asInt(value);
    const utc = iso or eq(name, "toUTCString");
    const a = vm.temp();
    const ticks = if (utc) n else toLocal(vm.zone(), n);
    const dt = cal.DateTime.fromMillis(ticks);
    const d = dt.date;
    const t = dt.time;
    const hhmmss = try std.fmt.allocPrint(a, "{d:0>2}:{d:0>2}:{d:0>2}", .{ @abs(t.hour), @abs(t.minute), @abs(t.second) });
    if (iso) return vm.str(try std.fmt.allocPrint(a, "{s}-{d:0>2}-{d:0>2}T{s}.{d:0>3}Z", .{
        try cal.yearString(a, d.year), @abs(d.month), @abs(d.day), hhmmss, @abs(t.millisecond),
    }));
    const weekday = cal.weekdays[@intCast(cal.weekday(d.days()))];
    const month = cal.months[@intCast(d.month - 1)];
    const year = try std.fmt.allocPrint(a, "{s}{d:0>4}", .{ if (d.year < 0) "-" else "", @abs(d.year) });
    if (utc) return vm.str(try std.fmt.allocPrint(a, "{s}, {d:0>2} {s} {s} {s} GMT", .{ weekday, @abs(d.day), month, year, hhmmss }));

    const date = try std.fmt.allocPrint(a, "{s} {s} {d:0>2} {s}", .{ weekday, month, @abs(d.day), year });
    if (eq(name, "toDateString")) return vm.str(date);
    const zone = vm.zone().offset(@divFloor(n, 1000));
    const minutes = @abs(zone.seconds) / 60;
    const display = if (eq(vm.options.locale, "en-US") and eq(vm.zone().id, "UTC")) zone.display() else try @import("intl_datetime.zig").localZoneName(vm, n);
    const time = try std.fmt.allocPrint(a, "{s} GMT{s}{d:0>2}{d:0>2} ({s})", .{ hhmmss, if (zone.seconds < 0) "-" else "+", minutes / 60, minutes % 60, display });
    return vm.str(if (eq(name, "toTimeString")) time else try std.mem.concat(a, u8, &.{ date, " ", time }));
}

pub fn invoke(vm: *VM, name: Name, this: V, args: []const V) Error!V {
    const first = arg(args, 0);
    if (eq(name, "[Symbol.toPrimitive]")) {
        if (!this.isObject() or !first.isString()) return vm.typeError("Invalid Date primitive hint");
        const hint = first.bytes();
        if (eq(hint, "string") or eq(hint, "default")) return ops.ordinaryPrimitive(vm, this, .string);
        if (eq(hint, "number")) return ops.ordinaryPrimitive(vm, this, .number);
        return vm.typeError("Invalid Date primitive hint");
    }
    if (eq(name, "toJSON")) {
        const obj = try @import("objects.zig").box(vm, this);
        const v = try ops.primitive(vm, obj, .number);
        if (v.isNumber() and !std.math.isFinite(v.asNum())) return V.nil;
        return vm.call(try vm.get(obj, "toISOString"), obj, &.{});
    }
    if (!isDate(this)) {
        if (vm.options.dialect.d8) {
            if (eq(name, "valueOf") or (std.mem.startsWith(u8, name, "get") and !eq(name, "getYear"))) return vm.typeError("this is not a Date object.");
            return @import("diagnostics.zig").receiver(vm, "Date", name, this);
        }
        return vm.typeError(try std.mem.concat(vm.temp(), u8, &.{ "Method Date.prototype.", name, " called on incompatible receiver ", try vm.describe(this) }));
    }
    const ptr = &Object.from(this).data.date;
    const value = ptr.*;
    if (eq(name, "valueOf") or eq(name, "getTime")) return V.num(value);
    if (eq(name, "toTemporalInstant")) {
        if (!std.math.isFinite(value)) return vm.rangeError("Invalid time value");
        return (@import("temporal_types.zig").Record{ .kind = .Instant, .ns = @as(i128, asInt(value)) * 1_000_000 }).create(vm);
    }
    if (eq(name, "setTime")) {
        ptr.* = clip(try vm.number(first));
        return V.num(ptr.*);
    }
    if (std.mem.startsWith(u8, name, "toLocale")) return @import("intl_datetime.zig").dateLocale(vm, value, name, args);
    if (std.mem.startsWith(u8, name, "to")) return format(vm, value, name);
    const valid = std.math.isFinite(value);
    const get = name[0] == 'g';
    if (get and !valid) return V.nan;
    const local = !std.mem.startsWith(u8, name[3..], "UTC");
    const part = name[if (local) @as(usize, 3) else 6..];
    const ms = if (valid) asInt(value) else 0;
    const time = if (local and valid) toLocal(vm.zone(), ms) else ms;
    if (eq(part, "TimezoneOffset")) return V.num(number(ms - time) / 60000);
    if (eq(part, "Day")) return V.int(cal.weekday(@divFloor(time, cal.day_ms)));
    const short = eq(part, "Year");
    const index: usize = if (short) 0 else for ([_]Name{ "FullYear", "Month", "Date", "Hours", "Minutes", "Seconds", "Milliseconds" }, 0..) |item, i| {
        if (eq(item, part)) break i;
    } else unreachable;
    var f = splitFields(time);
    if (get) return V.num(if (short) f[0] - 1900 else f[index]);
    const count = if (short) @as(usize, 1) else (if (index < 3) @as(usize, 3) else 7) - index;
    for (0..@min(count, @max(args.len, 1))) |i| f[index + i] = try vm.number(arg(args, i));
    if (!valid and index != 0) return V.nan;
    ptr.* = compose(vm, f, local, short);
    return V.num(ptr.*);
}
