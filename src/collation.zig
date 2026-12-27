//! Unicode collation keys from DUCET. Compare each level independently,
//! ignoring zero weights. Contractions can span intervening combining
//! marks with lower canonical combining classes.
const std = @import("std");
const unicode = @import("unicode.zig");
const text = @import("text.zig");
const A = std.mem.Allocator;
const Name = []const u8;
const Weights = std.ArrayList(u32);
pub const appendScalar = text.append;
pub const LocaleTable = @import("intl_order.zig").Table;

pub const Options = struct {
    lang: Name = "",
    locale: Name = "",
    collation: Name = "default",
    sensitivity: enum { base, accent, case, variant } = .variant,
    search: bool = false,
    numeric: bool = false,
    upper_first: bool = false,
    lower_first: bool = false,
    ignore_punctuation: bool = false,
    shifted: bool = false,
    resolved: ?LocaleTable = null,
};
const Element = struct {
    primary: u32,
    secondary: u32,
    tertiary: u32,
    variable: bool = false,
    fn from(bits: u32) Element {
        return .{ .primary = bits & 65535, .secondary = (bits >> 16) & 511, .tertiary = (bits >> 25) & 63, .variable = bits >> 31 != 0 };
    }
};

fn read(data: Name, at: usize) u32 {
    return std.mem.readInt(u32, data[at..][0..4], .little);
}
fn lookup(cp: u21) ?u32 {
    const data = @embedFile("unicode/collation.bin");
    var lo: usize = 0;
    var hi = data.len / 8;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const code = read(data, mid * 8);
        if (code == cp) return read(data, mid * 8 + 4);
        if (cp < code) hi = mid else lo = mid + 1;
    }
    return null;
}
fn contraction(cps: [3]u32) ?u32 {
    const data = @embedFile("unicode/contractions.bin");
    var lo: usize = 0;
    var hi = data.len / 16;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const index = mid * 16;
        const key = [_]u32{ read(data, index), read(data, index + 4), read(data, index + 8) };
        switch (std.mem.order(u32, &cps, &key)) {
            .lt => hi = mid,
            .gt => lo = mid + 1,
            .eq => return read(data, index + 12),
        }
    }
    return null;
}
fn single(cp: u21) Element {
    const row = lookup(cp).?;
    return Element.from(read(@embedFile("unicode/weights.bin"), row & 0xffffff));
}
fn digit(cp: u21) ?u32 {
    if (cp < 128) return if (cp >= '0' and cp <= '9') cp - '0' else null;
    const cat = unicode.category(cp);
    if (cat[0] != 'N' or cat[1] != 'd') return null;
    const zero = single('0').primary;
    const p = single(cp).primary;
    return if (p >= zero and p < zero + 10) p - zero else null;
}

pub const Key = struct {
    levels: [4]Weights = @splat(.empty),
    options: Options,
    was_variable: bool = false,
    a: A,

    fn push(k: *Key, level: usize, v: u32) !void {
        if (v != 0) try k.levels[level].append(k.a, v);
    }
    fn add(k: *Key, e: Element) !void {
        const opt = k.options;
        if (opt.shifted) {
            if (e.variable and e.primary != 0) {
                k.was_variable = true;
                return k.push(3, e.primary);
            }
            if (e.primary == 0 and k.was_variable) return;
            if (e.primary != 0) k.was_variable = false;
            // A continuation has a primary weight only. It shares the
            // quaternary weight of the preceding collation element.
            if (e.secondary != 0 or e.tertiary != 0) try k.push(3, 0xffff);
        }
        try k.push(0, e.primary);
        if (opt.sensitivity == .accent or opt.sensitivity == .variant) try k.push(1, e.secondary);
        const upper = e.tertiary >= 8 and e.tertiary <= 12 or e.tertiary == 0x1d;
        if (opt.sensitivity == .case and e.primary != 0) {
            try k.push(2, if (upper == opt.upper_first) 1 else 2);
        } else if (opt.sensitivity == .variant) {
            var weight = e.tertiary;
            if (opt.upper_first and weight != 0 and !upper) weight += 0x40;
            try k.push(2, weight);
        }
    }
    fn implicit(k: *Key, cp: u21) !void {
        const unified = unicode.has(cp, .Unified_Ideograph);
        const basic = (cp >= 0x4e00 and cp <= 0x9fff) or (cp >= 0xf900 and cp <= 0xfaff);
        var lead: u32 = if (!unified) 0xfbc0 else if (basic) 0xfb40 else 0xfb80;
        lead += cp >> 15;
        var trailing: u32 = cp & 0x7fff;
        const ranges = [_]struct { u21, u21, u21, u32 }{
            .{ 0x17000, 0x187ff, 0x17000, 0xfb00 }, .{ 0x18d00, 0x18d7f, 0x17000, 0xfb00 },
            .{ 0x18800, 0x18aff, 0x18800, 0xfb01 }, .{ 0x18d80, 0x18dff, 0x18800, 0xfb01 },
            .{ 0x1b170, 0x1b2ff, 0x1b170, 0xfb02 }, .{ 0x18b00, 0x18cff, 0x18b00, 0xfb03 },
        };
        for (ranges) |r| if (cp >= r[0] and cp <= r[1]) {
            lead = r[3];
            trailing = cp - r[2];
            break;
        };
        try k.add(.{ .primary = lead, .secondary = 0x20, .tertiary = 2 });
        try k.add(.{ .primary = 0x8000 | trailing, .secondary = 0, .tertiary = 0 });
    }
    fn numeric(k: *Key, points: []const u21) !usize {
        var n: usize = 0;
        var zeroes: usize = 0;
        while (n < points.len) : (n += 1) {
            const d = digit(points[n]) orelse break;
            if (d == 0 and n == zeroes) zeroes += 1;
        }
        try k.add(single('0'));
        try k.push(0, 0x10000 + @as(u32, @intCast(n - zeroes)));
        for (points[zeroes..n]) |cp| try k.push(0, 1 + digit(cp).?);
        return n;
    }

    fn emit(k: *Key, row: u32) !void {
        const data = @embedFile("unicode/weights.bin");
        const count = (row >> 24) & 127;
        const index = row & 0xffffff;
        for (0..count) |i| try k.add(Element.from(read(data, index + 4 * i)));
    }
    fn sequence(k: *Key, points: []u21) !usize {
        const cp = points[0];
        const row = lookup(cp) orelse {
            try k.implicit(cp);
            return 1;
        };
        if (row >> 31 == 0 or points.len == 1) {
            try k.emit(row);
            return 1;
        }
        if (points.len >= 3 and points[2] != 0) if (contraction(.{ cp, points[1], points[2] })) |triple| {
            try k.emit(triple);
            return 3;
        };
        if (contraction(.{ cp, points[1], 0 })) |pair| {
            var blocker: u8 = 0;
            for (points[2..], 2..) |mark, j| {
                const cls = unicode.combining(mark);
                if (cls == 0) break;
                if (j >= 3 and cls > blocker) if (contraction(.{ cp, points[1], mark })) |triple| {
                    try k.emit(triple);
                    @memmove(points[3 .. j + 1], points[2..j]);
                    return 3;
                };
                blocker = cls;
            }
            try k.emit(pair);
            return 2;
        }
        // Intervening combining marks can be skipped only when they
        // do not block canonical reordering with the matching character.
        var last = unicode.combining(points[1]);
        if (last != 0) for (points[2..], 2..) |mark, j| {
            const cls = unicode.combining(mark);
            if (cls == 0) break;
            if (cls > last) if (contraction(.{ cp, mark, 0 })) |pair| {
                try k.emit(pair);
                @memmove(points[2 .. j + 1], points[1..j]);
                return 2;
            };
            last = cls;
        };
        try k.emit(row);
        return 1;
    }
    pub fn make(a: A, input: Name, options: Options) !Key {
        var k = Key{ .a = a, .options = options };
        const points = (try unicode.decomposed(a, input, false)).items;
        if (options.resolved != null or options.lang.len != 0) {
            try @import("intl_order.zig").fill(&k, points);
            return k;
        }
        var i: usize = 0;
        while (i < points.len) {
            const cp = points[i];
            if (options.ignore_punctuation) {
                const cat = unicode.category(cp)[0];
                if (cat == 'P' or cat == 'Z' or text.isSpace(cp)) {
                    i += 1;
                    continue;
                }
            }
            if (options.numeric and digit(cp) != null) {
                i += try k.numeric(points[i..]);
                continue;
            }
            i += try k.sequence(points[i..]);
        }
        return k;
    }
    pub fn order(x: Key, y: Key) std.math.Order {
        for (x.levels, y.levels) |one, two| {
            const result = std.mem.order(u32, one.items, two.items);
            if (result != .eq) return result;
        }
        return .eq;
    }
};
test "Unicode collation levels, numeric runs, locale tailoring" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { Options, Name, Name, std.math.Order }{
        .{ .{}, "x2", "x10", .gt }, .{ .{ .numeric = true }, "x2", "x10", .lt },
        .{ .{ .sensitivity = .base }, "A", "á", .eq },
        .{ .{ .lang = "sv" }, "å", "z", .gt },
        .{ .{}, "a\u{301}", "á", .eq },
    }) |item| {
        const x = try Key.make(a, item[1], item[0]);
        const y = try Key.make(a, item[2], item[0]);
        try std.testing.expectEqual(item[3], x.order(y));
    }
}
