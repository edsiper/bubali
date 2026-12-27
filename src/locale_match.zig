//! CLDR written-language matching. Exact lookups bypass the distance
//! calculation. For missing resources, compare maximized language, script
//! and region subtags using the ordered rules in UTS #35, part 1.
const std = @import("std");
const cldr = @import("cldr.zig");
const locale = @import("locale.zig");
const Base = locale.Base;
const Name = []const u8;
const eq = @import("text.zig").eq;
const A = std.mem.Allocator;
const rules = struct {
    fn data() cldr.Node {
        return cldr.table("languageMatching").get("written-new");
    }
    fn contains(parent: Name, child: Name) bool {
        if (eq(parent, child)) return true;
        if (parent.len == 0 or !std.ascii.isDigit(parent[0])) return false;
        const members = cldr.table("territoryContainment").get(parent).get("_contains");
        for (0..members.len()) |i| if (contains(members.at(i).str(), child)) return true;
        return false;
    }
    fn matches(pattern: Name, actual: Name) bool {
        if (eq(pattern, "*") or eq(pattern, actual)) return true;
        if (pattern.len == 0 or pattern[0] != '$') return false;
        const negate = pattern.len > 1 and pattern[1] == '!';
        const variables = data().get("matchVariables");
        var buf: [64]u8 = undefined;
        const key = if (negate) std.fmt.bufPrint(&buf, "${s}", .{pattern[2..]}) catch return false else pattern;
        var list = std.mem.tokenizeScalar(u8, variables.get(key).val("_value"), '+');
        while (list.next()) |member| if (contains(member, actual)) return !negate;
        return negate;
    }
    fn accepts(pattern: Name, base: Base) bool {
        var it = std.mem.tokenizeScalar(u8, pattern, '-');
        for ([_]Name{ base.lang, base.script, base.region }) |part| {
            const field = it.next() orelse return true;
            if (!matches(field, part)) return false;
        }
        return true;
    }
};
pub const threshold = 50;
pub const demotion = 6;
pub const Result = struct { name: Name, distance: u8 };
const Rule = struct { pattern: Name, cost: u8 };
const Table = struct {
    language: std.ArrayList(Rule) = .empty,
    script: std.ArrayList(Rule) = .empty,
    region: std.ArrayList(Rule) = .empty,
    fn make(a: A, want: Base) !Table {
        var t = Table{};
        const array = rules.data().get("languageMatch");
        // The compact CLDR format stores object keys lexicographically,
        // so address array elements by their decimal index in rule order.
        for (0..array.len()) |i| {
            var buf: [12]u8 = undefined;
            const key = std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable;
            const entry = array.get(key);
            const desired = entry.val("_desired");
            const supported = entry.val("_supported");
            const target = if (rules.accepts(desired, want)) supported else if (!eq(entry.val("_oneway"), "true") and rules.accepts(supported, want)) desired else continue;
            const where = switch (std.mem.countScalar(u8, target, '-')) {
                0 => &t.language,
                1 => &t.script,
                2 => &t.region,
                else => continue,
            };
            try where.append(a, .{ .pattern = target, .cost = @intCast(entry.get("_distance").integer(100)) });
        }
        return t;
    }
    fn cost(list: []const Rule, other: Base) u8 {
        for (list) |rule| if (rules.accepts(rule.pattern, other)) return rule.cost;
        return 100;
    }
};
fn parseBase(id: Name) Base {
    var parts = std.mem.tokenizeScalar(u8, id, '-');
    var b = Base{ .lang = parts.next() orelse return .{} };
    while (parts.next()) |part| {
        if (locale.script(part)) b.script = part else if (locale.region(part)) b.region = part;
    }
    return b;
}
fn priority(id: Name, normal: Base) u8 {
    const preference = rules.data().get("paradigmLocales").get("_locales");
    for (0..preference.len()) |i| if (eq(id, preference.at(i).str())) return 0;
    return if (eq(normal.lang, id)) 1 else 2;
}

/// A match depends on the three base subtags, never on the selected
/// extensions. Store only bounded key bytes and references into static
/// CLDR data. Neither a user string nor a realm needs to stay live.
pub const Cache = struct {
    const Entry = struct { key: [17]u8 = @splat(0), result: ?Result = null };
    const count = 128;
    entries: ?*[count]Entry = null,
    pub fn find(c: *Cache, permanent: A, scratch: A, base: Base) !?Result {
        var key: [17]u8 = @splat(0);
        const used = std.fmt.bufPrint(&key, "{s}-{s}-{s}", .{ base.lang, base.script, base.region }) catch return nearest(scratch, base);
        if (c.entries == null) {
            c.entries = try permanent.create([count]Entry);
            @memset(c.entries.?, .{});
        }
        const slot = &c.entries.?[std.hash.Wyhash.hash(0, used) % count];
        if (std.mem.eql(u8, &slot.key, &key)) return slot.result;
        const result = try nearest(scratch, base);
        slot.* = .{ .key = key, .result = result };
        return result;
    }
};
pub fn nearest(a: A, base: Base) !?Result {
    if (eq(base.lang, "und") and base.region.len == 0 and base.script.len == 0) return null;
    const desired = base.maximize();
    const table = try Table.make(a, desired);
    const available = cldr.table("main");
    var best: u8 = threshold;
    var name: Name = "";
    var rank: u8 = 255;
    for (0..available.len()) |i| {
        const id = available.key(i);
        const supported = parseBase(id);
        var distance = if (eq(desired.lang, supported.lang)) @as(u8, 0) else Table.cost(table.language.items, supported);
        if (distance > best or distance >= threshold) continue;
        const other = supported.maximize();
        if (!eq(desired.script, other.script)) distance +|= Table.cost(table.script.items, other);
        if (distance > best or distance >= threshold) continue;
        if (!eq(desired.region, other.region)) distance +|= Table.cost(table.region.items, other);
        if (distance > best or distance >= threshold) continue;
        const order = priority(id, supported);
        if (distance < best or order < rank) {
            best = distance;
            name = id;
            rank = order;
        }
    }
    if (name.len == 0) return null;
    return .{ .name = name, .distance = best };
}

test "CLDR directed languages and region groups" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const french = (try nearest(a, .{ .lang = "co" })).?;
    try std.testing.expectEqualStrings("fr", parseBase(french.name).lang);
    try std.testing.expectEqual(@as(u8, 20), french.distance);
    try std.testing.expect(rules.matches("$americas", "CR"));
    try std.testing.expect(rules.matches("$!americas", "IT"));
    try std.testing.expect(!rules.matches("$!americas", "US"));
    try std.testing.expect((try nearest(a, .{ .lang = "xx" })) == null);
}
