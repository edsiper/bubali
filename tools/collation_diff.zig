//! Optional independent comparison against the ICU 79.1 reference library.
//! Only this external validation program links to ICU. Bubali uses Zig and
//! the checked-in data. See docs/testing.md for the exact command.
const std = @import("std");
const col = @import("collation");
const Name = []const u8;
const Allocator = std.mem.Allocator;
const Collator = opaque {};
const Normalizer = opaque {};
extern fn unorm2_getNFDInstance_79(error_code: *i32) ?*const Normalizer;
extern fn unorm2_normalize_79(n: *const Normalizer, src: [*]const u16, len: i32, dest: [*]u16, capacity: i32, error_code: *i32) i32;
extern fn ucol_open_79(locale: [*:0]const u8, err: *i32) ?*Collator;
extern fn ucol_close_79(c: *Collator) void;
extern fn ucol_setAttribute_79(c: *Collator, attribute: i32, value: i32, err: *i32) void;
extern fn ucol_getSortKey_79(c: *const Collator, source: [*]const u16, len: i32, buf: [*]u8, capacity: i32) i32;

const Point = struct {
    key: Name,
    text: Name,
    fn less(_: void, a: Point, b: Point) bool {
        return std.mem.lessThan(u8, a.key, b.key);
    }
};
const Sample = struct {
    a: Allocator,
    table: *Collator,
    normalizer: ?*const Normalizer,
    list: std.ArrayList(Point) = .empty,
    fn add(s: *Sample, cps: []const u21) !void {
        var text: std.ArrayList(u8) = .empty;
        var units: [128]u16 = undefined;
        var n: usize = 0;
        for (cps) |cp| {
            try col.appendScalar(&text, s.a, cp);
            if (cp < 65536) {
                units[n] = @intCast(cp);
                n += 1;
            } else {
                units[n] = @intCast(0xd800 + ((cp - 65536) >> 10));
                units[n + 1] = @intCast(0xdc00 + (cp & 1023));
                n += 2;
            }
        }
        // A collator's canonical-equivalence check can fast-path text
        // already in FCD. Optionally request full canonical decomposition
        // in the independent reference before looking up any weights.
        if (s.normalizer) |normalizer| {
            var normalized: [128]u16 = undefined;
            var status: i32 = 0;
            const count = unorm2_normalize_79(normalizer, &units, @intCast(n), &normalized, normalized.len, &status);
            if (status > 0 or count < 0) return error.NormalizationFailed;
            n = @intCast(count);
            @memcpy(units[0..n], normalized[0..n]);
        }
        var key: [512]u8 = undefined;
        const size = ucol_getSortKey_79(s.table, &units, @intCast(n), &key, key.len);
        if (size < 1 or size > key.len) return error.InvalidKey;
        try s.list.append(s.a, .{ .text = text.items, .key = try s.a.dupe(u8, key[0..@intCast(size)]) });
    }
    fn check(s: *Sample, o: col.Options, label: Name, mode: usize, stats: *Counts) !void {
        std.mem.sort(Point, s.list.items, {}, Point.less);
        var tmp: [2]std.heap.ArenaAllocator = @splat(.init(std.heap.smp_allocator));
        defer for (&tmp) |*arena| arena.deinit();
        var last: col.Key = undefined;
        var failures: usize = 0;
        for (s.list.items, 0..) |item, i| {
            const arena = &tmp[i & 1];
            _ = arena.reset(.retain_capacity);
            const next = try col.Key.make(arena.allocator(), item.text, o);
            if (i != 0) {
                const prev = s.list.items[i - 1];
                const expected = std.mem.order(u8, prev.key, item.key);
                const actual = last.order(next);
                stats.comparisons += 1;
                if (actual != expected) {
                    if (failures < 6) std.debug.print("FAIL {s} {d} {x} {x} expected {t} got {t}\n", .{ label, mode, prev.text, item.text, expected, actual });
                    failures += 1;
                }
            }
            last = next;
        }
        if (failures != 0) std.debug.print("MISMATCH {s} {d} {d}/{d}\n", .{ label, mode, failures, s.list.items.len - 1 });
        stats.failures += failures;
    }
};
const Counts = struct { comparisons: usize = 0, failures: usize = 0 };
const eq = struct {
    fn f(x: Name, y: Name) bool {
        return std.mem.eql(u8, x, y);
    }
}.f;

fn testOne(t: col.LocaleTable, mode: usize, all: bool, nfd: bool, stats: *Counts) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const name = t.nameOf();
    const split = std.mem.findScalarLast(u8, name, '_').?;
    const base = name[0..split];
    const co = name[split + 1 ..];
    const root = eq(base, "root");
    const icu_locale = try std.fmt.allocPrintSentinel(a, "{s}@collation={s}", .{ if (root) "root" else base, co }, 0);
    var status: i32 = 0;
    const collator = ucol_open_79(icu_locale.ptr, &status) orelse return error.ReferenceUnavailable;
    defer ucol_close_79(collator);
    const local = try a.dupe(u8, if (root) "und" else if (eq(base, "en_US_POSIX")) "en-US-u-va-posix" else base);
    std.mem.replaceScalar(u8, local, '_', '-');
    const options = col.Options{
        .lang = std.mem.sliceTo(local, '-'),
        .locale = local,
        .collation = if (eq(co, "standard")) "default" else co,
        .search = eq(co, "search"),
        .sensitivity = switch (mode) {
            1 => .base,
            2 => .accent,
            3, 5 => .case,
            else => .variant,
        },
        .ignore_punctuation = t.defaults() & 0x100 != 0 or mode == 6,
        .upper_first = (t.defaults() & 0x400 != 0 and mode != 7) or mode == 4 or mode == 5,
        .lower_first = mode == 7,
        .numeric = mode == 6,
    };
    ucol_setAttribute_79(collator, 1, if (options.ignore_punctuation) 20 else 21, &status);
    ucol_setAttribute_79(collator, 2, if (options.upper_first) 25 else if (options.lower_first) 24 else 16, &status);
    ucol_setAttribute_79(collator, 3, if (options.sensitivity == .case) 17 else 16, &status);
    ucol_setAttribute_79(collator, 4, 17, &status);
    ucol_setAttribute_79(collator, 5, switch (options.sensitivity) {
        .base, .case => 0,
        .accent => 1,
        .variant => 2,
    }, &status);
    ucol_setAttribute_79(collator, 7, if (options.numeric) 17 else 16, &status);
    if (status > 0) return error.BadAttribute;
    const normalizer = if (nfd) unorm2_getNFDInstance_79(&status) orelse return error.MissingNFD else null;
    var s = Sample{ .a = a, .table = collator, .normalizer = normalizer };
    try s.add(&.{});
    for (0..0x110000) |n| {
        if (n >= 0xd800 and n <= 0xdfff) continue;
        const cp: u21 = @intCast(n);
        // Full root, each tailoring, Latin and the start of each block.
        const hangul = (eq(base, "ko") or eq(name, "root_search")) and
            ((cp >= 0x1100 and cp < 0x1200) or (cp >= 0xac00 and cp <= 0xd7a3));
        if (cp < 1024 or cp % 256 == 0 or hangul or (all and mode == 0 and (if (root) eq(co, "standard") else cp < 0xac00 or cp > 0xd7a3) and t.custom(cp))) try s.add(&.{cp});
    }
    const sequence = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-.#";
    for (sequence) |x| {
        for (sequence) |y| try s.add(&.{ x, y });
        for (0x300..0x370) |n| try s.add(&.{ x, @intCast(n) });
    }
    const common = [_]u21{ 0x300, 0x301, 0x302, 0x303, 0x307, 0x308, 0x323, 0x335 };
    for ([_]u21{ 'a', 'I', 'o', 'e', 'u', 'n', 'l', 0x3b1, 0x3042, 0x30a2, 0x1100 }) |x| {
        for (common) |y| for (common) |z| try s.add(&.{ x, y, z });
    }
    for (0x1f300..0x1f650) |cp| {
        try s.add(&.{@intCast(cp)});
        try s.add(&.{ @intCast(cp), 0x1f3fb });
    }
    for ([_]u21{ 0x1f468, 0x1f469, 0x1f9d1 }) |x| for (0x1f400..0x1f700) |y| try s.add(&.{ x, 0x200d, @intCast(y) });
    try s.check(options, name, mode, stats);
}

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var stats = Counts{};
    var all = false;
    var nfd = false;
    var modes: usize = 1;
    var filter: Name = "";
    for (args[1..]) |arg| {
        if (eq(arg, "--all")) all = true else if (eq(arg, "--nfd")) nfd = true else if (eq(arg, "--options")) modes = 8 else filter = arg;
    }
    var n: usize = 0;
    var tables: usize = 0;
    while (col.LocaleTable.item(n)) |t| : (n += 1) {
        if (!std.mem.startsWith(u8, t.nameOf(), filter)) continue;
        for (0..modes) |mode| try testOne(t, mode, all, nfd, &stats);
        tables += 1;
    }
    std.debug.print("ICU tables={d} modes={d} nfd={any} comparisons={d} mismatches={d}\n", .{ tables, modes, nfd, stats.comparisons, stats.failures });
    return if (tables != 0 and stats.failures == 0) 0 else 1;
}
