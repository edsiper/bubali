//! IANA identifier lookup and nanosecond-accurate wall clock conversions.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const Name = []const u8;
const cal = @import("calendar.zig");
const opt = @import("temporal_options.zig");
const iso = @import("temporal_iso.zig");
const math = @import("temporal_math.zig");
const second = math.second_ns;
const eq = @import("text.zig").eq;
pub const Zone = @import("timezone.zig").Zone;
const Allocator = std.mem.Allocator;
pub const utc: Zone = .{};

const Identifier = struct { id: Name, primary: Name };

pub const Database = struct {
    data: ?Name = null,
    loaded: std.StringHashMapUnmanaged(*const Zone) = .empty,

    pub fn source(db: *Database, vm: *VM) Name {
        if (!vm.options.permissions.time_zones) return "";
        if (db.data == null) db.data = std.Io.Dir.cwd().readFileAlloc(vm.clockIo(), "/usr/share/zoneinfo/tzdata.zi", vm.storage.allocator(), .limited(4 * 1024 * 1024)) catch "";
        return db.data.?;
    }

    pub fn lookup(db: *Database, vm: *VM, id: Name) ?Identifier {
        // tzcode's Factory is a placeholder for an unconfigured local
        // zone, not an IANA identifier available to ECMAScript.
        if (std.ascii.eqlIgnoreCase(id, "Factory") or std.ascii.eqlIgnoreCase(id, "Etc/Unknown")) return null;
        const src = db.source(vm);
        if (src.len == 0) return .{ .id = id, .primary = id };
        var lines = std.mem.tokenizeScalar(u8, src, '\n');
        while (lines.next()) |line| {
            if (line[0] != 'Z' and line[0] != 'L') continue;
            var fields = std.mem.tokenizeAny(u8, line, " \t");
            _ = fields.next();
            const primary = fields.next() orelse continue;
            const item = if (line[0] == 'L') fields.next() orelse continue else primary;
            if (!std.ascii.eqlIgnoreCase(item, id)) continue;
            const cldr = @import("cldr.zig").table("zoneIds").val(item);
            const name = if (cldr.len != 0) cldr else if (eq(primary, "Etc/GMT") or eq(primary, "Etc/UTC")) "UTC" else primary;
            return .{ .id = item, .primary = name };
        }
        return null;
    }

    fn save(db: *Database, vm: *VM, z: Zone) Error!*const Zone {
        const a = vm.storage.allocator();
        const entry = try a.create(Zone);
        entry.* = z;
        entry.id = try a.dupe(u8, z.id);
        entry.primary = try a.dupe(u8, z.canonical());
        entry.fallback.name = if (z.offsets.len == 0) entry.id else z.fallback.name;
        try db.loaded.put(a, entry.id, entry);
        return entry;
    }
};

pub fn formatOffset(a: Allocator, ns: i128, long: bool) Error!Name {
    const value = if (long) ns else math.Mode.halfExpand.round(ns, math.minute_ns, false);
    const seconds = @divFloor(@abs(value), second);
    const short = try std.fmt.allocPrint(a, "{c}{d:0>2}:{d:0>2}", .{ @as(u8, if (value < 0) '-' else '+'), seconds / 3600, seconds / 60 % 60 });
    if (seconds % 60 == 0) return short;
    return std.fmt.allocPrint(a, "{s}:{d:0>2}", .{ short, seconds % 60 });
}

pub fn find(vm: *VM, id: Name) Error!*const Zone {
    if (std.ascii.eqlIgnoreCase(id, "UTC")) return &utc;
    const db = &vm.zones;
    if (db.loaded.get(id)) |entry| return entry;
    if (iso.parseOffset(id, true)) |ns| {
        const key = try formatOffset(vm.temp(), ns, false);
        if (db.loaded.get(key)) |entry| return entry;
        return db.save(vm, .{ .id = key, .fallback = .{ .seconds = @intCast(@divTrunc(ns, second)) } });
    }
    if (id.len > 256 or !iso.validZoneName(id)) return vm.rangeError("Invalid time zone");
    if (!vm.options.permissions.time_zones) return vm.rangeError("Time zone data denied by the host");
    const key = db.lookup(vm, id) orelse return vm.rangeError("Unknown time zone");
    if (db.loaded.get(key.id)) |entry| return entry;
    const a = vm.storage.allocator();
    // Minimal zoneinfo packages may omit the link itself. Its target
    // has the same transition rules, but Temporal preserves the link ID.
    var z = Zone.load(a, vm.clockIo(), key.primary) orelse Zone.load(a, vm.clockIo(), key.id) orelse return vm.rangeError("Unknown time zone");
    z.id = key.id;
    z.primary = key.primary;
    return db.save(vm, z);
}

pub fn parse(vm: *VM, s: Name) Error!*const Zone {
    if (iso.validZoneName(s)) return find(vm, s);
    const p = iso.parse(s, .any) orelse return vm.rangeError("Invalid time zone string");
    if (p.zone) |id| return find(vm, id);
    if (p.z) return &utc;
    if (!p.offset_extended and p.offset != null) return find(vm, try formatOffset(vm.temp(), p.offset.?, false));
    return vm.rangeError("Missing or invalid time zone");
}

pub fn local(vm: *VM) *const Zone {
    _ = vm.zone();
    return &vm.local_zone.?;
}

pub fn offset(z: *const Zone, ns: i128) i128 {
    return z.offset(@intCast(@divFloor(ns, second))).seconds * second;
}

pub fn resolve(z: *const Zone, wall: i128, d: opt.Disambiguation) ?i128 {
    const result = z.resolve(@intCast(@divFloor(wall, second)), d) orelse return null;
    return @as(i128, result) * second + @mod(wall, second);
}

pub fn start(z: *const Zone, date: cal.Date) i128 {
    const wall = cal.day_ns * date.days();
    const ns = resolve(z, wall, .compatible).?;
    if (ns + offset(z, ns) == wall) return ns;
    // Midnight is in a gap. Return the transition itself, even for a
    // transition that started before the beginning of the calendar day.
    const transition = z.adjacent(@intCast(@divFloor(ns, second) + 1), false) orelse return ns;
    return @as(i128, transition) * second;
}

pub fn adjacent(z: *const Zone, ns: i128, later: bool) ?i128 {
    var t: i64 = @intCast(if (later) @divFloor(ns, second) else @divFloor(ns + second - 1, second));
    while (z.adjacent(t, later)) |candidate| {
        const next = @as(i128, candidate) * second;
        if (@abs(next) > cal.max_ns) return null;
        if (z.offset(candidate).seconds != z.offset(candidate - 1).seconds) return next;
        t = candidate;
    }
    return null;
}

pub const Settings = struct {
    disambiguation: opt.Disambiguation = .compatible,
    offset_mode: opt.Offset = .reject,
    overflow: opt.Overflow = .constrain,

    pub fn interpret(settings: Settings, vm: *VM, z: *const Zone, wall: i128, off: ?i128, match_minutes: bool) Error!i128 {
        if (@abs(wall) >= cal.max_ns + cal.day_ns) return vm.rangeError("Date outside Temporal range");
        if (off != null and settings.offset_mode != .ignore) {
            if (settings.offset_mode == .use) return wall - off.?;
            if (@abs(@divFloor(wall, cal.day_ns)) > 100_000_000) return vm.rangeError("Local date outside the supported range");
            for ([_]opt.Disambiguation{ .earlier, .later }) |dis| {
                const candidate = resolve(z, wall, dis).?;
                const actual = offset(z, candidate);
                if (candidate + actual != wall) continue;
                if (actual == off.? or (match_minutes and math.Mode.halfExpand.round(actual, math.minute_ns, false) == off.?)) return candidate;
            }
            if (settings.offset_mode == .reject) return vm.rangeError("Offset does not match time zone");
        }
        return resolve(z, wall, settings.disambiguation) orelse vm.rangeError("Ambiguous or missing local time");
    }
};
