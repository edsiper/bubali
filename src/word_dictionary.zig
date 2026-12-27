//! Dictionary refinement of a single candidate word or line. Interior
//! boundaries point back to positions in the original JS string. Latin
//! text at the ends of a run stays attached to its first and last words.
const std = @import("std");
const text = @import("text.zig");
const unicode = @import("unicode.zig");
const line = @import("line_break.zig");
const Cursor = @import("unit_trie.zig").Cursor;
const Name = []const u8;
const Allocator = std.mem.Allocator;
const Kind = enum(u8) {
    cj,
    thai,
    lao,
    khmer,
    burmese,
    fn root(k: Kind, d8: bool) Cursor {
        // The Chromium shell ships abridged Lao and Khmer lists.
        const abridged = d8 and (k == .lao or k == .khmer);
        const bytes: Name = if (abridged) @embedFile("unicode/words-d8.bin") else @embedFile("unicode/words.bin");
        const index: usize = if (abridged) @as(usize, @intFromBool(k == .khmer)) else @backingInt(k);
        const i = index * 4;
        return .{ .data = bytes, .position = std.mem.readInt(u32, bytes[i..][0..4], .little) };
    }
};
pub const Boundary = struct { end: usize, units: usize };
const Point = struct { cp: u21, after: Boundary };
const List = std.ArrayList(Boundary);

pub fn kanaKanji(cp: u21) bool {
    if (cp < 0x2e80) return false;
    const script = unicode.script(cp);
    return text.eq(script, "Hiragana") or text.eq(script, "Han") or text.eq(script, "Katakana");
}

fn kindOf(cp: u21, with_cjk: bool) ?Kind {
    if (cp < 0xe00) return null;
    if (with_cjk and (kanaKanji(cp) or switch (cp) {
        0x30fc, 0x3099, 0x309a, 0xff70, 0xff9e, 0xff9f => true,
        else => false,
    })) return .cj;
    if (!line.complex(cp)) return null;
    return switch (cp) {
        0xe00...0xe7f => .thai,
        0xe80...0xeff => .lao,
        0x1780...0x17ff => .khmer,
        0x1000...0x109f, 0xaa60...0xaa7f, 0xa9e0...0xa9ff => .burmese,
        else => null,
    };
}

fn katakana(cp: u21) bool {
    return (cp >= 0x30a1 and cp <= 0x30fe and cp != 0x30fb) or (cp >= 0xff66 and cp <= 0xff9f);
}

fn cjk(a: Allocator, points: []const Point, out: *List) !void {
    // Find the least costly path through all overlapping dictionary
    // matches. Unknown characters have a one-character fallback. A
    // run of Katakana can also be an unlisted transliteration.
    const Score = struct {
        cost: u64 = std.math.maxInt(u64),
        prev: usize = 0,
        fn offer(s: *@This(), prev: usize, cost: u64) void {
            if (cost < s.cost) s.* = .{ .cost = cost, .prev = prev };
        }
    };
    const n = points.len;
    const steps = try a.alloc(Score, n + 1);
    defer a.free(steps);
    @memset(steps, .{});
    steps[0].cost = 0;
    for (points, 0..) |point, i| {
        var trie = Kind.cj.root(false);
        const cost = steps[i].cost;
        var single = false;
        for (points[i..], i + 1..) |p, j| {
            if (!trie.advance(p.cp)) break;
            if (trie.value()) |weight| {
                if (j == i + 1) single = true;
                steps[j].offer(i, cost + weight);
            }
            if (trie.final()) break;
        }
        if (!single) steps[i + 1].offer(i, cost + 255);
        if (katakana(point.cp) and (i == 0 or !katakana(points[i - 1].cp))) {
            var end = i + 1;
            while (end < n and end - i < 20 and katakana(points[end].cp)) end += 1;
            const len = end - i;
            const costs = [_]u32{ 8192, 984, 408, 240, 204, 252, 300, 372, 480 };
            if (len < 20) steps[end].offer(i, cost + if (len < costs.len) costs[len] else @as(u32, 8192));
        }
    }
    const first = out.items.len;
    var pos = steps[n].prev;
    while (pos != 0) : (pos = steps[pos].prev) {
        const b = points[pos - 1].after;
        // A compatibility expansion must not invent positions inside
        // the original character.
        if (b.end != points[pos].after.end) try out.append(a, b);
    }
    std.mem.reverse(Boundary, out.items[first..]);
}

const Matches = struct {
    lengths: u64 = 0,
    prefix: usize = 0,
    fn pop(m: *Matches) ?usize {
        if (m.lengths == 0) return null;
        const len: u6 = @intCast(63 - @clz(m.lengths));
        m.lengths &= ~(@as(u64, 1) << len);
        return len;
    }
};

fn choose(candidates: []const Matches) usize {
    // Prefer the longest match followed by two words, or one reaching
    // the end. If this fails, retain a two-word interpretation.
    var first = candidates[0];
    var best = first.pop() orelse return 0;
    if (first.lengths == 0) return best;
    var len = best;
    while (true) {
        if (len == candidates.len) return len;
        var second = candidates[len];
        if (second.lengths != 0) best = len;
        while (second.pop()) |extra| {
            if (len + extra == candidates.len or candidates[len + extra].lengths != 0) return len;
        }
        len = first.pop() orelse return best;
    }
}

fn possible(k: Kind, left: u21, right: u21) bool {
    return switch (k) {
        .thai => left != 0xe31 and (left < 0xe40 or left > 0xe44) and
            ((right >= 0xe01 and right <= 0xe2e) or (right >= 0xe40 and right <= 0xe44)),
        .lao => (left < 0xec0 or left > 0xec4) and
            ((right >= 0xe81 and right <= 0xeae) or (right >= 0xec0 and right <= 0xec4) or right == 0xedc or right == 0xedd),
        .khmer => left != 0x17d2 and right >= 0x1780 and right <= 0x17b3,
        .burmese => right >= 0x1000 and right <= 0x102a,
        .cj => unreachable,
    };
}
fn southeast(a: Allocator, k: Kind, d8: bool, points: []const Point, out: *List) !void {
    const n = points.len;
    if (n < 4) return;
    const candidates = try a.alloc(Matches, n);
    defer a.free(candidates);
    const root = k.root(d8);
    for (candidates, 0..) |*m, i| {
        m.* = .{};
        var trie = root;
        for (points[i..], 1..) |p, len| {
            if (!trie.advance(p.cp)) {
                // Count the first non-matching input character in the
                // probe length except in the Burmese dictionary.
                if (k != .burmese) m.prefix = len;
                break;
            }
            m.prefix = len;
            // The longest word in these four dictionaries has 33 letters.
            if (trie.value() != null) m.lengths |= @as(u64, 1) << @intCast(len);
            if (trie.final()) break;
        }
    }
    // With fewer entries in the shell's Khmer dictionary, short
    // matches more often belong to an unlisted compound.
    const abridged_khmer = d8 and k == .khmer;
    const root_limit: usize = if (abridged_khmer) 10 else 3;
    const prefix_limit: usize = if (abridged_khmer) 5 else 3;
    var start: usize = 0;
    while (start < n) {
        var end = start + choose(candidates[start..]);
        if (end < n and end - start < root_limit and candidates[end].lengths == 0 and
            (end == start or candidates[end].prefix < prefix_limit))
        {
            // Scan forward through an unknown run to a plausible word
            // start, folding short ambiguous prefixes into the run.
            end += 1;
            while (end < n and !(candidates[end].lengths != 0 and possible(k, points[end - 1].cp, points[end].cp))) end += 1;
        }
        while (end < n and unicode.category(points[end].cp)[0] == 'M') end += 1;
        if (end < n and k == .thai and candidates[end].lengths == 0) {
            if (points[end].cp == 0xe2f and points[end - 1].cp != 0xe2f and points[end - 1].cp != 0xe46) end += 1;
            if (end < n and points[end].cp == 0xe46 and points[end - 1].cp != 0xe46) end += 1;
        }
        if (end < n) try out.append(a, points[end - 1].after);
        start = end;
    }
}

fn needsNormalization(cp: u21) bool {
    return switch (cp) {
        0xff66...0xff9f, 0xf900...0xfaff, 0x2f800...0x2fa1f, 0x2e80...0x2fdf, 0x3300...0x33ff, 0x309f, 0x30ff => true,
        else => false,
    };
}

/// Append only breaks inside the candidate. In line mode, ideographic
/// breaks are already handled by the default UAX #14 iterator.
pub fn interior(a: Allocator, input: Name, with_cjk: bool, d8: bool, out: *List) !void {
    var points: std.ArrayList(Point) = .empty;
    defer points.deinit(a);
    var i: usize = 0;
    var units: usize = 0;
    while (i < input.len) {
        var after = i;
        const cp = text.codePoint(input, &after);
        const kind = kindOf(cp, with_cjk) orelse {
            i = after;
            units += if (cp <= 0xffff) @as(usize, 1) else 2;
            continue;
        };
        points.clearRetainingCapacity();
        while (i < input.len) {
            var j = i;
            const p = text.codePoint(input, &j);
            if (kindOf(p, with_cjk) != kind) break;
            units += if (p <= 0xffff) @as(usize, 1) else 2;
            var normalize = kind == .cj and needsNormalization(p);
            if (kind == .cj and j < input.len) {
                var peek = j;
                switch (text.codePoint(input, &peek)) {
                    0xff9e, 0xff9f, 0x3099, 0x309a => {
                        normalize = true;
                        j = peek;
                        units += 1;
                    },
                    else => {},
                }
            }
            const b = Boundary{ .end = j, .units = units };
            if (normalize) {
                var buf: [512]u8 = undefined;
                var scratch = std.heap.FixedBufferAllocator.init(&buf);
                const mapped = try unicode.normalize(scratch.allocator(), input[i..j], true, true);
                var pos: usize = 0;
                while (pos < mapped.len) try points.append(a, .{ .cp = text.codePoint(mapped, &pos), .after = b });
            } else try points.append(a, .{ .cp = p, .after = b });
            i = j;
        }
        if (points.items.len > 1) {
            if (kind == .cj) try cjk(a, points.items, out) else try southeast(a, kind, d8, points.items, out);
        }
    }
}
