//! Build a read-only pool of CLDR resources. The input directory contains
//! the extracted cldr-{core,bcp47,*-full} 49.0.0 npm archives without the
//! "cldr-" prefix. A second directory supplies CLDR 48 resources for the
//! optional d8 dialect. Equal strings and subtrees share the main pool.
//! Only Unicode data is included in the output. See src/unicode/CLDR-LICENSE.txt.
const std = @import("std");
const Io = std.Io;
const A = std.mem.Allocator;
const Json = std.json.Value;
const Name = []const u8;
const Map = std.StringHashMapUnmanaged(u32);
const eq = struct {
    fn f(x: Name, y: Name) bool {
        return std.mem.eql(u8, x, y);
    }
}.f;
const Pair = struct {
    key: Name,
    value: u32,
    fn before(_: void, l: Pair, r: Pair) bool {
        return std.mem.lessThan(u8, l.key, r.key);
    }
};
const Pairs = std.ArrayList(Pair);
const Table = struct {
    a: A,
    io: Io,
    root: Io.Dir,
    data: std.ArrayList(u8) = .empty,
    strings: Map = .empty,
    nodes: Map = .empty,

    fn read(t: *Table, a: A, path: Name) !Json {
        const data = try t.root.readFileAlloc(t.io, path, a, .limited(8 * 1024 * 1024));
        return std.json.parseFromSliceLeaky(Json, a, data, .{ .parse_numbers = false });
    }
    fn string(t: *Table, s: Name) !u32 {
        if (t.strings.get(s)) |i| return i;
        const at: u32 = @intCast(t.data.items.len);
        try t.strings.put(t.a, try t.a.dupe(u8, s), at);
        // The engine's internal representation encodes UTF-16 code units.
        var i: usize = 0;
        while (i < s.len) {
            if (s[i] < 0xf0) {
                if (s[i] == 0) return error.EmbeddedNull;
                try t.data.append(t.a, s[i]);
                i += 1;
            } else {
                const cp = try std.unicode.utf8Decode(s[i..][0..4]);
                const off = cp - 0x10000;
                for ([_]u21{ 0xd800 + (off >> 10), 0xdc00 + (off & 1023) }) |x| {
                    var buf: [3]u8 = undefined;
                    _ = try std.unicode.wtf8Encode(x, &buf);
                    try t.data.appendSlice(t.a, &buf);
                }
                i += 4;
            }
        }
        try t.data.append(t.a, 0);
        return at;
    }
    fn node(t: *Table, a: A, entries: []Pair) !u32 {
        std.mem.sortUnstable(Pair, entries, {}, Pair.before);
        const buf = try a.alloc(u8, 4 + 8 * entries.len);
        std.mem.writeInt(u32, buf[0..4], @intCast(entries.len), .little);
        for (entries, 0..) |entry, i| {
            if (i != 0 and eq(entries[i - 1].key, entry.key)) {
                std.debug.print("Duplicate field {s}\n", .{entry.key});
                return error.Duplicate;
            }
            std.mem.writeInt(u32, buf[4 + i * 8 ..][0..4], try t.string(entry.key), .little);
            std.mem.writeInt(u32, buf[8 + i * 8 ..][0..4], entry.value, .little);
        }
        if (t.nodes.get(buf)) |offset| return offset;
        const at: u32 = @intCast(t.data.items.len);
        try t.nodes.put(t.a, try t.a.dupe(u8, buf), at);
        try t.data.appendSlice(t.a, buf);
        return at;
    }
    fn encode(t: *Table, a: A, v: Json) anyerror!u32 {
        var fields: Pairs = .empty;
        switch (v) {
            .object => |o| {
                var it = o.iterator();
                while (it.next()) |entry| {
                    const key = entry.key_ptr.*;
                    if (eq(key, "_description") or eq(key, "_since") or eq(key, "_reason")) continue;
                    var sub = entry.value_ptr.*;
                    if (std.mem.startsWith(u8, key, "pluralRule-count-") and sub == .string)
                        sub.string = std.mem.trim(u8, std.mem.sliceTo(sub.string, '@'), " ");
                    try fields.append(a, .{ .key = key, .value = try t.encode(a, sub) });
                }
            },
            .array => |list| {
                for (list.items, 0..) |item, i| try fields.append(a, .{
                    .key = try std.fmt.allocPrint(a, "{d}", .{i}),
                    .value = try t.encode(a, item),
                });
            },
            .string, .number_string => |s| return (try t.string(s)) | 0x80000000,
            .bool => |b| return (try t.string(if (b) "true" else "false")) | 0x80000000,
            .null => return 0,
            else => unreachable,
        }
        return t.node(a, fields.items);
    }
    fn collect(t: *Table, a: A, top: *Pairs) ![]Json {
        var dir = try t.root.openDir(t.io, "bcp47/bcp47", .{ .iterate = true });
        defer dir.close(t.io);
        var it = dir.iterate();
        var keys: Pairs = .empty;
        var zones: Pairs = .empty;
        var files: std.ArrayList(Name) = .empty;
        while (try it.next(t.io)) |entry| if (std.mem.endsWith(u8, entry.name, ".json"))
            try files.append(a, try a.dupe(u8, entry.name));
        std.mem.sortUnstable(Name, files.items, {}, struct {
            fn before(_: void, x: Name, y: Name) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.before);
        for (files.items) |file| {
            const d = try t.read(a, try std.mem.concat(a, u8, &.{ "bcp47/bcp47/", file }));
            for (get(d, "keyword").object.values()) |obj| {
                var kv = obj.object.iterator();
                while (kv.next()) |entry| {
                    const key = entry.key_ptr.*;
                    const items = entry.value_ptr.*;
                    try keys.append(a, .{ .key = key, .value = try t.encode(a, items) });
                    if (!eq(key, "tz")) continue;
                    for (items.object.values()) |item| {
                        if (item != .object) continue;
                        const alias = item.object.get("_alias") orelse continue;
                        var ids = std.mem.tokenizeScalar(u8, alias.string, ' ');
                        const preferred = if (item.object.get("_iana")) |id| id.string else std.mem.sliceTo(alias.string, ' ');
                        const primary = if (eq(preferred, "Etc/UTC") or eq(preferred, "Etc/GMT")) "UTC" else preferred;
                        while (ids.next()) |id| try zones.append(a, .{ .key = id, .value = (try t.string(primary)) | 0x80000000 });
                    }
                }
            }
        }
        try top.append(a, .{ .key = "keywords", .value = try t.node(a, keys.items) });
        try top.append(a, .{ .key = "zoneIds", .value = try t.node(a, zones.items) });
        for ([_]Name{ "aliases", "calendarPreferenceData", "currencyData", "dayPeriods", "languageMatching", "likelySubtags", "metaZones", "numberingSystems", "ordinals", "parentLocales", "pluralRanges", "plurals", "territoryContainment", "timeData", "weekData" }) |file| {
            const d = try t.read(a, try std.mem.concat(a, u8, &.{ "core/supplemental/", file, ".json" }));
            const body = get(d, "supplemental");
            var iter = body.object.iterator();
            while (iter.next()) |field| {
                const key = field.key_ptr.*;
                if (eq(key, "version")) continue;
                try top.append(a, .{ .key = key, .value = try t.encode(a, field.value_ptr.*) });
            }
        }
        const scripts = get(try t.read(a, "core/scriptMetadata.json"), "scriptMetadata");
        var rtl: Pairs = .empty;
        var script_it = scripts.object.iterator();
        while (script_it.next()) |item| {
            const direction = get(item.value_ptr.*, "rtl").string;
            if (!eq(direction, "YES") and !eq(direction, "NO")) continue;
            try rtl.append(a, .{ .key = item.key_ptr.*, .value = (try t.string(if (eq(direction, "YES")) "rtl" else "ltr")) | 0x80000000 });
        }
        try top.append(a, .{ .key = "direction", .value = try t.node(a, rtl.items) });
        var defaults: Pairs = .empty;
        const content = get(try t.read(a, "core/defaultContent.json"), "defaultContent");
        for (content.array.items) |locale_id| {
            const id = locale_id.string;
            const short = id[0 .. std.mem.findScalarLast(u8, id, '-') orelse continue];
            try defaults.append(a, .{ .key = id, .value = (try t.string(short)) | 0x80000000 });
        }
        try top.append(a, .{ .key = "defaultContent", .value = try t.node(a, defaults.items) });
        return get(get(try t.read(a, "core/availableLocales.json"), "availableLocales"), "full").array.items;
    }
    fn locale(t: *Table, a: A, id: Name) !u32 {
        const File = struct { Name, Name, Name };
        const files = [_]File{
            .{ "numbers", "numbers", "numbers" },                                .{ "numbers", "currencies", "numbers.currencies" },
            .{ "misc", "listPatterns", "listPatterns" },                         .{ "units", "units", "units" },
            .{ "dates", "ca-gregorian", "dates.calendars.gregorian" },           .{ "dates", "timeZoneNames", "dates.timeZoneNames" },
            .{ "dates", "dateFields", "dates.fields" },                          .{ "localenames", "variants", "localeDisplayNames.variants" },
            .{ "localenames", "languages", "localeDisplayNames.languages" },     .{ "localenames", "scripts", "localeDisplayNames.scripts" },
            .{ "localenames", "territories", "localeDisplayNames.territories" }, .{ "localenames", "localeDisplayNames", "localeDisplayNames" },
        };
        var out: Pairs = .empty;
        for (files) |file| {
            const path = try std.mem.concat(a, u8, &.{ file[0], "-full/main/", id, "/", file[1], ".json" });
            const body = t.read(a, path) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            var data = get(get(body, "main"), id);
            var fields = std.mem.tokenizeScalar(u8, file[2], '.');
            while (fields.next()) |field| data = get(data, field);
            try out.append(a, .{ .key = file[1], .value = try t.encode(a, data) });
        }
        for ([_]Name{ "buddhist", "chinese", "coptic", "dangi", "ethiopic", "hebrew", "indian", "islamic", "japanese", "persian", "roc" }) |calendar| {
            const key = try std.mem.concat(a, u8, &.{ "ca-", calendar });
            const path = try std.mem.concat(a, u8, &.{ "cal-", calendar, "-full/main/", id, "/", key, ".json" });
            const body = t.read(a, path) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            const dates = get(get(get(body, "main"), id), "dates");
            const cal = get(get(dates, "calendars"), calendar);
            try out.append(a, .{ .key = key, .value = try t.encode(a, cal) });
        }
        if (out.items.len == 0) return error.MissingLocale;
        return t.node(a, out.items);
    }
};
fn get(v: Json, name: Name) Json {
    return v.object.get(name) orelse std.debug.panic("Missing field {s}", .{name});
}
pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 2 or args.len > 4) return error.MissingInput;
    var t = Table{ .a = a, .io = init.io, .root = try Io.Dir.cwd().openDir(init.io, args[1], .{}) };
    defer t.root.close(init.io);
    try t.data.appendSlice(a, &.{ 0, 0, 0, 0 });
    var top: Pairs = .empty;
    const locales = try t.collect(a, &top);
    var main_data: Pairs = .empty;
    var work = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer work.deinit();
    for (locales) |id| {
        _ = work.reset(.retain_capacity);
        try main_data.append(a, .{ .key = id.string, .value = try t.locale(work.allocator(), id.string) });
    }
    try top.append(a, .{ .key = "main", .value = try t.node(a, main_data.items) });
    const availability = try std.json.parseFromSliceLeaky(Json, a, try Io.Dir.cwd().readFileAlloc(init.io, "src/unicode/d8_locales.json", a, .limited(1024 * 1024)), .{});
    try top.append(a, .{ .key = "shellLanguages", .value = try t.encode(a, availability) });
    if (args.len >= 3) {
        const primary = t.root;
        t.root = try Io.Dir.cwd().openDir(init.io, args[2], .{});
        defer {
            t.root.close(init.io);
            t.root = primary;
        }
        const ids = get(get(try t.read(a, "core/availableLocales.json"), "availableLocales"), "full");
        const preferences = get(get(try t.read(a, "core/supplemental/timeData.json"), "supplemental"), "timeData");
        try top.append(a, .{ .key = "shellTimeData", .value = try t.encode(a, preferences) });
        var compat: Pairs = .empty;
        for (ids.array.items) |id| {
            // Omit old language bundles the slim reference ICU does not
            // ship. These locales use the full current data in normal mode.
            const lang = std.mem.sliceTo(id.string, '-');
            if (!eq(lang, "und") and (!get(availability, "NumberFormat").object.contains(lang) or get(availability, "root").object.contains(lang))) continue;
            _ = work.reset(.retain_capacity);
            const value = try t.locale(work.allocator(), id.string);
            try compat.append(a, .{ .key = id.string, .value = value });
        }
        try top.append(a, .{ .key = "shell", .value = try t.node(a, compat.items) });
    }
    const root = try t.node(a, top.items);
    std.mem.writeInt(u32, t.data.items[0..4], root, .little);
    try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = if (args.len == 4) args[3] else "src/unicode/cldr.bin", .data = t.data.items });
    std.debug.print("{d} locales, {d} strings, {d} unique nodes, {d} bytes\n", .{ locales.len, t.strings.count(), t.nodes.count(), t.data.items.len });
}
