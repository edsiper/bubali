//! Locale-dependent sort keys. The interchange format is ICU 79.1's
//! compact code point tries, UTF-16 context tries and CE32 weights. See
//! tools/locale_collation.zig and the data notices in unicode/ICU-LICENSE.txt.
const std = @import("std");
const unicode = @import("unicode.zig");
const col = @import("collation.zig");
const Cursor = @import("unit_trie.zig").Cursor;
const Name = []const u8;
const eq = @import("text.zig").eq;
const Key = col.Key;
const Error = std.mem.Allocator.Error;
const bytes = @embedFile("unicode/order.bin");
const entry_size = 80;
const header_size = 16;
const fallback = 0xc0;
const common = 0x0500;
const separator = 0x02000000;

fn word(comptime T: type, pos: usize) T {
    return std.mem.readInt(T, bytes[pos..][0..@sizeOf(T)], .little);
}

pub const Table = struct {
    pos: usize,
    pub fn item(i: usize) ?Table {
        if (i >= word(u32, 0)) return null;
        return .{ .pos = header_size + i * entry_size };
    }
    pub fn nameOf(t: Table) Name {
        return std.mem.sliceTo(bytes[t.pos..][0..24], 0);
    }
    pub fn custom(t: Table, cp: u21) bool {
        return t.at(cp) != fallback;
    }
    pub fn defaults(t: Table) u32 {
        return t.field(24);
    }
    fn field(t: Table, delta: usize) u32 {
        return word(u32, t.pos + delta);
    }
    fn lookup(name: Name) ?Table {
        var lo: usize = 0;
        var hi: usize = word(u32, 0);
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const pos = header_size + mid * entry_size;
            const key = std.mem.sliceTo(bytes[pos..][0..24], 0);
            switch (std.mem.order(u8, name, key)) {
                .lt => hi = mid,
                .gt => lo = mid + 1,
                .eq => return .{ .pos = pos },
            }
        }
        return null;
    }
    fn get(base: Name, co: Name) ?Table {
        var buf: [64]u8 = undefined;
        return lookup(std.fmt.bufPrint(&buf, "{s}_{s}", .{ base, co }) catch return null);
    }
    fn choose(opt: col.Options) Table {
        const lang = opt.lang;
        const choice = opt.collation;
        const co: Name = if (opt.search) "search" else if (eq(choice, "default")) "standard" else if (eq(choice, "phonebk")) "phonebook" else if (eq(choice, "trad")) "traditional" else if (eq(choice, "dict")) "dictionary" else choice;
        if (eq(co, "emoji") or eq(co, "eor")) return get("root", co).?;
        const id = opt.locale;
        var seg = std.mem.splitScalar(u8, id, '-');
        _ = seg.next();
        var script: Name = "";
        var region: Name = "";
        while (seg.next()) |part| {
            if (part.len == 1) break;
            if (part.len == 4) script = part;
            if (part.len == 2 or part.len == 3) region = part;
        }
        if (eq(lang, "en") and eq(region, "US") and std.mem.find(u8, id, "-va-posix") != null and eq(co, "standard"))
            return lookup("en_US_POSIX_standard").?;
        var buf: [40]u8 = undefined;
        for ([_]Name{ script, region }) |part| {
            if (part.len == 0) continue;
            const tag = std.fmt.bufPrint(&buf, "{s}_{s}", .{ lang, part }) catch continue;
            if (get(tag, co)) |t| return t;
        }
        if (eq(lang, "zh") and eq(co, "standard")) return get("zh", chineseDefault(script, region)).?;
        const base: Name = if (eq(lang, "nb") or eq(lang, "nn")) "no" else if (eq(lang, "yue")) "zh" else lang;
        if (get(base, co)) |t| return t;
        return if (opt.search) lookup("root_search").? else root;
    }

    fn index(t: Table, i: usize) u32 {
        return word(u16, t.field(32) + 2 * i);
    }
    fn at(t: Table, c: u21) u32 {
        if (t.field(36) == 0) return fallback;
        const cp: usize = c;
        const data = t.field(36);
        if (cp >= t.field(28)) return word(u32, data + (t.field(40) - 2) * 4);
        if (cp < 4096) return word(u32, data + 4 * (t.index(cp >> 6) + (cp & 63)));
        // Small trie: 7/5/5/4 bits. The third level may have an extra
        // word of high bits preceding each group of eight offsets.
        const middle = t.index(64 + (cp >> 14));
        const leaf = t.index(middle + ((cp >> 9) & 31));
        const part = (cp >> 4) & 31;
        const offset = if (leaf < 32768) t.index(leaf + part) else blk: {
            const base = (leaf & 32767) + 9 * (part >> 3);
            const i = part & 7;
            const upper = (t.index(base) >> @intCast(14 - i * 2)) & 3;
            break :blk (upper << 16) | t.index(base + 1 + i);
        };
        return word(u32, data + 4 * (offset + (cp & 15)));
    }
    fn ce32(t: Table, i: u32) u32 {
        return word(u32, t.field(48) + 4 * i);
    }
    fn ce(t: Table, i: u32) u64 {
        return word(u64, t.field(52) + 8 * i);
    }
    fn reorder(t: Table, p: u32) u32 {
        if (t.field(60) == 0 or p >= t.field(72) or p <= separator) return p;
        const lead: u32 = bytes[t.field(60) + (p >> 24)];
        if (lead != 0) return (lead << 24) | (p & 0xffffff);
        for (0..t.field(68)) |i| {
            const range = word(u32, t.field(64) + 4 * i);
            if (p >> 16 < range >> 16) return p +% (range << 24);
        }
        return p;
    }
};

const root = blk: {
    @setEvalBranchQuota(5000);
    break :blk Table.lookup("root_standard").?;
};

pub fn chineseDefault(script: Name, region: Name) Name {
    if (eq(script, "Hant") or (script.len == 0 and (eq(region, "TW") or eq(region, "HK") or eq(region, "MO")))) return "stroke";
    return "pinyin";
}

// Some contiguous ranges are stored outside the sparse code point trie.
fn mapping(t: Table, cp: u21) struct { Table, u32 } {
    if (cp >= 0x1100 and cp < 0x1200) {
        // With complex Jamo the export stores the modern leading,
        // vowel and trailing weights at the end of its CE32 vector.
        const index: ?u32 = switch (cp) {
            0x1100...0x1112 => cp - 0x1100,
            0x1161...0x1175 => 19 + cp - 0x1161,
            0x11a8...0x11c2 => 40 + cp - 0x11a8,
            else => null,
        };
        if (index) |n| if (t.at(0xac00) == 0xcc) return .{ t, word(u32, t.field(52) - 4 * (67 - n)) };
        return .{ root, word(u32, word(u32, 4) + (cp - 0x1100) * 4) };
    }
    if (t.pos != root.pos) {
        const local = t.at(cp);
        if (local != fallback) return .{ t, local };
    }
    return .{ root, root.at(cp) };
}

fn unassigned(cp: u21) u32 {
    const n: u32 = @as(u32, cp) + 1;
    return 0xfe000000 | ((4 + n / (18 * 254)) << 16) | ((2 + (n / 18) % 254) << 8) | (2 + (n % 18) * 14);
}

fn offsetPrimary(data: u64, cp: u21) u32 {
    const first: u32 = @truncate(data >> 32);
    const spec: u32 = @truncate(data);
    const delta = (@as(u32, cp) - (spec >> 8)) * (spec & 127);
    const steps = delta + ((first >> 8) & 255) - 2;
    const min: u32 = if (spec & 128 != 0) 4 else 2;
    const count: u32 = if (spec & 128 != 0) 251 else 254;
    const high = steps / 254 + ((first >> 16) & 255) - min;
    return ((first & 0xff000000) +% ((high / count) << 24)) | ((min + high % count) << 16) | ((2 + steps % 254) << 8);
}

const Entry = struct { code: u32, used: usize = 1 };

fn context(t: Table, ce32: u32, points: []u21, i: usize) Entry {
    const base = t.field(44) + 2 * (ce32 >> 13);
    const default = (@as(u32, word(u16, base)) << 16) | word(u16, base + 2);
    var cursor = Cursor{ .data = bytes, .position = base + 4 };
    var match = Entry{ .code = default };
    if (ce32 & 15 == 8) {
        var j = i;
        while (j > 0) {
            j -= 1;
            if (!cursor.advance(points[j])) break;
            if (cursor.value()) |v| match.code = v;
            if (cursor.final()) break;
        }
        return match;
    }
    // A contraction can continue beyond lower, non-blocking combining
    // marks. Keep those marks after the matched sequence in canonical order.
    const discontiguous = ce32 & 0x400 != 0;
    var indexes: [128]usize = undefined;
    var count: usize = 0;
    var skipped: u8 = 0;
    var gap = false;
    for (points[i + 1 ..], i + 1..) |cp, at| {
        const ccc = if (discontiguous) unicode.combining(cp) else 0;
        if (skipped != 0 and ccc == 0) break;
        if ((skipped == 0 or skipped < ccc) and cursor.advance(cp)) {
            if (count == indexes.len) break;
            indexes[count] = at;
            count += 1;
            if (cursor.value()) |v| match = .{ .code = v, .used = 1 + count };
            if (cursor.final()) break;
            skipped = 0;
        } else {
            if (ccc == 0) break;
            gap = true;
            skipped = ccc;
        }
    }
    if (gap) for (indexes[0 .. match.used - 1], i + 1..) |from, to| {
        if (from == to) continue;
        const value = points[from];
        std.mem.copyBackwards(u21, points[to + 1 .. from + 1], points[to..from]);
        points[to] = value;
    };
    return match;
}

const Builder = struct {
    table: Table,
    key: *Key,
    points: []u21,
    reversed: bool,
    segment: usize = 0,
    ignored: bool = false,

    fn push(b: *Builder, level: usize, weight: u32) Error!void {
        if (weight != 0) try b.key.levels[level].append(b.key.a, weight);
    }
    fn endSegment(b: *Builder) void {
        const current = b.key.levels[1].items;
        if (b.reversed) std.mem.reverse(u32, current[b.segment..]);
        b.segment = current.len;
    }
    fn add(b: *Builder, primary: u32, secondary: u32, tertiary: u32) Error!void {
        const opt = b.key.options;
        if (opt.ignore_punctuation) {
            if (primary != 0) b.ignored = primary > separator and primary < word(u32, 12);
            if (b.ignored) return;
        }
        if (primary == separator and b.reversed) b.endSegment();
        try b.push(0, b.table.reorder(primary));
        if (opt.sensitivity == .accent or opt.sensitivity == .variant) try b.push(1, secondary);
        if (primary == separator) b.segment = b.key.levels[1].items.len;
        if (opt.sensitivity == .case and primary != 0 and tertiary & 0xff3f != 0) {
            const group = (tertiary >> 14) & 3;
            try b.push(2, if (opt.upper_first) 4 - group else 1 + group);
        }
        if (opt.sensitivity == .variant) {
            const mask: u32 = if (opt.lower_first or opt.upper_first) 0xff3f else 0x3f3f;
            var weight = tertiary & mask;
            if (opt.upper_first and weight > 0x100) {
                weight = if (secondary != 0) weight ^ 0xc000 else weight + 0x4000;
            }
            try b.push(2, weight);
        }
    }

    fn expand(b: *Builder, t: Table, i: usize, code: u32) Error!usize {
        if (code & 255 < 192) {
            try b.add(code & 0xffff0000, code & 0xff00, (code & 255) << 8);
            return 1;
        }
        const cp = b.points[i];
        const start = code >> 13;
        const len = (code >> 8) & 31;
        switch (code & 15) {
            0 => return b.expand(root, i, root.at(cp)),
            1 => try b.add(code & 0xffffff00, common, common),
            2 => try b.add(0, code >> 16, code & 0xff00),
            4 => {
                try b.add(code & 0xff000000, common, (code >> 8) & 0xff00);
                try b.add(0, code & 0xff00, common);
            },
            5 => for (0..len) |j| {
                _ = try b.expand(t, i, t.ce32(start + @as(u32, @intCast(j))));
            },
            6 => for (0..len) |j| {
                const ce = t.ce(start + @as(u32, @intCast(j)));
                try b.add(@truncate(ce >> 32), @as(u16, @truncate(ce >> 16)), @as(u16, @truncate(ce)));
            },
            8, 9 => {
                const match = context(t, code, b.points, i);
                const more = try b.expand(t, i, match.code);
                return match.used + more - 1;
            },
            10 => return b.expand(t, i, t.ce32(start)),
            14 => try b.add(offsetPrimary(t.ce(start), cp), common, common),
            15 => try b.add(unassigned(cp), common, common),
            // Alphabetic Hangul decomposes to Jamo during NFD. Surrogates
            // use the unassigned range, and U+0000 has a simple mapping.
            else => unreachable,
        }
        return 1;
    }

    fn digit(t: Table, cp: u21) ?u32 {
        _, const code = mapping(t, cp);
        return if (code & 255 == 0xca) (code >> 8) & 15 else null;
    }
    fn numeric(b: *Builder, first: usize) Error!usize {
        var end = first + 1;
        while (end < b.points.len and digit(b.table, b.points[end]) != null) end += 1;
        var i = first;
        while (i < end) {
            while (i + 1 < end and digit(b.table, b.points[i]).? == 0) i += 1;
            const count = @min(254, end - i);
            // Compare by significant digit count and then lexicographically
            // within the numeric group. Never convert the run to a Number.
            try b.add(word(u32, 8), common, common);
            try b.push(0, @intCast(count));
            for (b.points[i..][0..count]) |cp| try b.push(0, 1 + digit(b.table, cp).?);
            i += count;
        }
        return end - first;
    }

    fn write(b: *Builder) Error!void {
        const t = b.table;
        const dia = if (t.field(56) == 0) root.field(56) else t.field(56);
        var i: usize = 0;
        while (i < b.points.len) {
            const cp = b.points[i];
            if (cp >= 0x300 and cp < 0x34f) {
                // Lithuanian dot above disappears before grave, acute
                // and tilde. The other diacritics use the secondary table.
                if (t.field(24) & 0x40 != 0 and cp == 0x307 and i + 1 < b.points.len) {
                    switch (b.points[i + 1]) {
                        0x300, 0x301, 0x303 => {
                            i += 1;
                            continue;
                        },
                        else => {},
                    }
                }
                const weight = word(u16, dia + (cp - 0x300) * 2);
                if (weight != 0) try b.add(0, weight, common);
                i += 1;
                continue;
            }
            if (cp >= 0x1100 and cp < 0x1200 and t.field(76) != 0) {
                const rule = bytes[t.field(76)..][4 * (cp - 0x1100) ..][0..4];
                if (rule[0] != 0) {
                    for (rule[1..][0..rule[0]]) |letter| {
                        const src, const element = mapping(t, 0x1100 + @as(u21, letter));
                        _ = try b.expand(src, i, element);
                    }
                    i += 1;
                    continue;
                }
            }
            const source, const code = mapping(t, cp);
            if (b.key.options.numeric and code & 255 == 0xca) {
                i += try b.numeric(i);
            } else i += try b.expand(source, i, code);
        }
        b.endSegment();
    }
};

// State stores no borrowed locale strings. The final table and flags are
// sufficient once all Unicode extension keywords have been resolved.
pub const Prepared = struct {
    pos: u32 = 0,
    sensitivity: @FieldType(col.Options, "sensitivity") = .variant,
    numeric: bool = false,
    upper_first: bool = false,
    lower_first: bool = false,
    ignore_punctuation: bool = false,

    pub fn init(opt: col.Options) Prepared {
        return .{
            .pos = @intCast(Table.choose(opt).pos),
            .sensitivity = opt.sensitivity,
            .numeric = opt.numeric,
            .upper_first = opt.upper_first,
            .lower_first = opt.lower_first,
            .ignore_punctuation = opt.ignore_punctuation,
        };
    }

    pub fn options(p: Prepared) col.Options {
        std.debug.assert(p.pos >= header_size);
        return .{
            .resolved = .{ .pos = p.pos },
            .sensitivity = p.sensitivity,
            .numeric = p.numeric,
            .upper_first = p.upper_first,
            .lower_first = p.lower_first,
            .ignore_punctuation = p.ignore_punctuation,
        };
    }

    // Match Builder.expand for one context-independent, non-ignorable
    // collation element. Reordering still comes from the selected locale.
    fn primary(p: Prepared, c: u8) ?u32 {
        const table = Table{ .pos = p.pos };
        const src, var code = mapping(table, c);
        if (code & 255 == 0xca and !p.numeric) code = src.ce32(code >> 13);
        const value = if (code & 255 < 192) code & 0xffff0000 else if (code & 255 == 0xc1) code & 0xffffff00 else return null;
        if (value == 0 or (p.ignore_punctuation and value > separator and value < word(u32, 12))) return null;
        return table.reorder(value);
    }

    pub fn asciiOrder(p: Prepared, a: Name, b: Name) ?std.math.Order {
        // An accented or combining character beyond the common prefix
        // could participate in a contraction with the previous letter.
        var bits: u8 = 0;
        for (a) |c| bits |= c;
        for (b) |c| bits |= c;
        if (bits >= 128) return null;
        const n = @min(a.len, b.len);
        for (a[0..n], b[0..n]) |x, y| {
            const left = p.primary(x) orelse return null;
            if (x == y) continue;
            const right = p.primary(y) orelse return null;
            // Different characters with equal primary weights require
            // subsequent positions and possibly secondary or case levels.
            if (left == right) return null;
            return std.math.order(left, right);
        }
        if (a.len > n) _ = p.primary(a[n]) orelse return null;
        if (b.len > n) _ = p.primary(b[n]) orelse return null;
        return std.math.order(a.len, b.len);
    }
};

pub fn fill(key: *Key, points: []u21) Error!void {
    const table = key.options.resolved orelse Table.choose(key.options);
    var b = Builder{ .table = table, .key = key, .points = points, .reversed = table.field(24) & 0x80 != 0 };
    try b.write();
}

test "simple collation comparisons agree with full sort keys for every locale table" {
    var checked: usize = 0;
    var i: usize = 0;
    var buf: [6144]u8 = undefined;
    var seed: u32 = 402;
    while (Table.item(i)) |table| : (i += 1) {
        for (0..128) |j| {
            const p = Prepared{
                .pos = @intCast(table.pos),
                .sensitivity = @fromBackingInt(@intCast(@as(u2, @truncate(j)))),
                .upper_first = j % 3 == 0,
                .lower_first = j % 3 == 1,
                .numeric = j % 7 == 0,
                .ignore_punctuation = j % 5 == 0,
            };
            var a: [5]u8 = undefined;
            var b: [5]u8 = undefined;
            for (&a, &b) |*left, *right| {
                seed = seed *% 1664525 +% 1013904223;
                left.* = @intCast((seed >> 18) & 127);
                right.* = @intCast((seed >> 10) & 127);
            }
            const shared = j % 4;
            @memcpy(b[0..shared], a[0..shared]);
            a[shared] = @intCast(j);
            const x = a[0..if (j % 9 == 0) shared else 5];
            const y = b[0..if (j % 11 == 0) shared else 5];
            const fast = p.asciiOrder(x, y) orelse continue;
            var stack = std.heap.FixedBufferAllocator.init(&buf);
            const left = try Key.make(stack.allocator(), x, p.options());
            const right = try Key.make(stack.allocator(), y, p.options());
            try std.testing.expectEqual(left.order(right), fast);
            checked += 1;
        }
    }
    try std.testing.expect(i > 50 and checked > i * 35);
}
