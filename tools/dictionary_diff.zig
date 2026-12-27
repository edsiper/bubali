//! Compare Unicode word break dictionaries against an independent ICU
//! reference. The program checks UTF-16 offsets and rule status for each
//! entry, and for the entry followed by two randomly selected words.
const std = @import("std");
const seg = @import("segmentation");
const Name = []const u8;
const A = std.mem.Allocator;
const Iterator = opaque {};
extern fn ubrk_open_79(kind: i32, locale: [*:0]const u8, s: ?[*]const u16, len: i32, err: *i32) ?*Iterator;
extern fn ubrk_close_79(it: *Iterator) void;
extern fn ubrk_setText_79(it: *Iterator, s: [*]const u16, len: i32, err: *i32) void;
extern fn ubrk_next_79(it: *Iterator) i32;
extern fn ubrk_getRuleStatus_79(it: *Iterator) i32;
const Marker = struct { u32, u8 };

fn check(a: A, iter: *Iterator, s: Name, verbose: bool) !bool {
    var actual: std.ArrayList(Marker) = .empty;
    var expected: std.ArrayList(Marker) = .empty;
    var bytes: std.ArrayList(u8) = .empty;
    var input = (try std.unicode.Utf8View.init(s)).iterator();
    while (input.nextCodepoint()) |cp| try seg.appendScalar(&bytes, a, cp);
    const chars = try std.unicode.utf8ToUtf16LeAlloc(a, s);
    var err: i32 = 0;
    ubrk_setText_79(iter, chars.ptr, @intCast(chars.len), &err);
    if (err > 0) return error.InvalidText;
    while (true) {
        const end = ubrk_next_79(iter);
        if (end < 0) break;
        try expected.append(a, .{ @intCast(end), @intCast(@divTrunc(ubrk_getRuleStatus_79(iter), 100)) });
    }
    var start: usize = 0;
    var base: usize = 0;
    while (start < bytes.items.len) {
        const span = seg.nextIntl(bytes.items, start, .word);
        const status: u8 = switch (span.rule) {
            .none => 0,
            .number => 1,
            .letter => 2,
            .ideo => 4,
        };
        if (span.dictionary and span.units > 1) {
            var breaks: std.ArrayList(seg.words.Boundary) = .empty;
            try seg.words.interior(a, bytes.items[start..span.end], true, false, &breaks);
            for (breaks.items) |b| try actual.append(a, .{ @intCast(base + b.units), status });
        }
        base += span.units;
        try actual.append(a, .{ @intCast(base), status });
        start = span.end;
    }
    if (actual.items.len == expected.items.len) {
        for (actual.items, expected.items) |x, y| {
            if (!std.meta.eql(x, y)) break;
        } else return true;
    }
    if (verbose) std.debug.print("{s} Zig {any} ICU {any}\n", .{ s, actual.items, expected.items });
    return false;
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 2) return error.ExpectedDictionaryDirectory;
    const dir = try std.Io.Dir.cwd().openDir(init.io, args[1], .{});
    defer dir.close(init.io);
    var error_code: i32 = 0;
    const iter = ubrk_open_79(1, "en", null, 0, &error_code) orelse return error.NoIterator;
    defer ubrk_close_79(iter);
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    var total: usize = 0;
    var errors: usize = 0;
    for ([_]Name{ "cj", "thai", "lao", "khmer", "burmese" }) |name| {
        const mutations = args.len >= 3 and std.mem.eql(u8, "--mutate", args[2]);
        if (args.len >= 3 and !mutations and !std.mem.eql(u8, name, args[2])) continue;
        const filename = try std.mem.concat(a, u8, &.{ name, "dict.txt" });
        const data = try dir.readFileAlloc(init.io, filename, a, .limited(16 * 1024 * 1024));
        var lines = std.mem.tokenizeAny(u8, if (std.mem.startsWith(u8, data, "\xef\xbb\xbf")) data[3..] else data, "\r\n");
        var words: std.ArrayList(Name) = .empty;
        while (lines.next()) |line| {
            const content = std.mem.trim(u8, line, " \t");
            if (content.len == 0 or content[0] == '#') continue;
            var tokens = std.mem.tokenizeAny(u8, content, " \t");
            try words.append(a, tokens.next().?);
        }
        var gen = std.Random.DefaultPrng.init(0x1234);
        const rand = gen.random();
        for ([_]bool{ false, true }) |triple| {
            if (mutations and !triple) continue;
            var bad: usize = 0;
            const sample = words.items;
            for (sample) |w| {
                _ = scratch.reset(.retain_capacity);
                const mem = scratch.allocator();
                const sample_text = if (!triple) w else try std.mem.concat(mem, u8, &.{ w, words.items[rand.uintLessThan(usize, words.items.len)], words.items[rand.uintLessThan(usize, words.items.len)] });
                const s = if (!mutations) sample_text else blk: {
                    const other = words.items[rand.uintLessThan(usize, words.items.len)];
                    const pos = rand.uintLessThan(usize, sample_text.len);
                    var i = pos;
                    while (i != 0 and sample_text[i] & 0xc0 == 0x80) i -= 1;
                    const tail = i + try std.unicode.utf8ByteSequenceLength(sample_text[i]);
                    const end = try std.unicode.utf8ByteSequenceLength(other[0]);
                    break :blk try std.mem.concat(mem, u8, &.{ sample_text[0..i], other[0..end], sample_text[tail..] });
                };
                if (!try check(mem, iter, s, bad < 12)) bad += 1;
            }
            std.debug.print("{s} n={d} tests={d} diff={d}\n", .{ name, if (triple) @as(usize, 3) else 1, sample.len, bad });
            total += sample.len;
            errors += bad;
        }
    }
    std.debug.print("words={d} mismatches={d}\n", .{ total, errors });
    if (errors != 0) return error.Failed;
}
