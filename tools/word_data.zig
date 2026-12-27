//! Pack and verify each of the five exported Unicode word dictionaries.
//! Data notices and attribution are in src/unicode/ICU-LICENSE.txt.
const std = @import("std");
const Cursor = @import("unit_trie").Cursor;
const Name = []const u8;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const names = [_]Name{ "cj", "thai", "lao", "khmer", "burmese" };

fn load(a: Allocator, io: Io, dir: Io.Dir, lang: Name, ext: Name) !Name {
    const file = try std.mem.concat(a, u8, &.{ lang, "dict.", ext });
    return dir.readFileAlloc(io, file, a, .limited(16 * 1024 * 1024));
}
fn validate(dict: Name, raw: Name) !usize {
    const txt = if (std.mem.startsWith(u8, raw, "\xef\xbb\xbf")) raw[3..] else raw;
    var lines = std.mem.tokenizeAny(u8, txt, "\r\n");
    var count: usize = 0;
    while (lines.next()) |line| {
        const content = std.mem.trim(u8, line, " \t");
        if (content.len == 0 or content[0] == '#') continue;
        var pair = std.mem.tokenizeAny(u8, content, "\t ");
        const word = pair.next().?;
        const cost = if (pair.next()) |key| try std.fmt.parseInt(u32, key, 10) else 0;
        var trie = Cursor{ .data = dict };
        var chars = (try std.unicode.Utf8View.init(word)).iterator();
        var length: usize = 0;
        while (chars.nextCodepoint()) |cp| {
            if (!trie.advance(cp)) return error.MissingWord;
            length += 1;
        }
        if (length > 63) return error.EntryExceedsMatchBits;
        if (trie.value() != cost) return error.WrongWordCost;
        count += 1;
    }
    return count;
}
// gendict --uchars writes a standard ICU data header, an index
// directory and the little-endian UTF-16 trie. Keep only the latter.
fn shellTrie(data: Name) !Name {
    if (data.len < 24 or !std.mem.eql(u8, data[2..4], "\xda\x27") or data[8] != 0 or
        !std.mem.eql(u8, data[12..16], "Dict") or data[16] != 1) return error.InvalidDictionary;
    const header = std.mem.readInt(u16, data[0..2], .little);
    if (header < 24 or header > data.len - 24) return error.InvalidHeader;
    const body = data[header..];
    const start = std.mem.readInt(u32, body[0..4], .little);
    const end = std.mem.readInt(u32, body[4..8], .little);
    if (std.mem.readInt(u32, body[16..20], .little) != 1 or start < 24 or start >= end or end > body.len or
        ((end - start) & 1) != 0) return error.InvalidTrie;
    return body[start..end];
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    const shell = args.len == 3 and std.mem.eql(u8, args[2], "--d8");
    if (args.len != 2 and !shell) return error.ExpectedDictionaryDirectory;
    const dir = try Io.Dir.cwd().openDir(io, args[1], .{});
    defer dir.close(io);
    var result: std.ArrayList(u8) = .empty;
    const selected: []const Name = if (shell) &.{ "lao", "khmer" } else &names;
    try result.appendNTimes(a, 0, selected.len * 4);
    var total: usize = 0;
    for (selected, 0..) |lang, i| {
        const start = result.items.len;
        std.mem.writeInt(u32, result.items[i * 4 ..][0..4], @intCast(start), .little);
        if (shell) {
            try result.appendSlice(a, try shellTrie(try load(a, io, dir, lang, "dict")));
        } else {
            const data = try load(a, io, dir, lang, "toml");
            if (!std.mem.startsWith(u8, data, "trie_type = \"uchars\"")) return error.ExpectedUTF16;
            const at = std.mem.find(u8, data, "trie_data = [") orelse return error.NoTrie;
            var tokens = std.mem.tokenizeAny(u8, data[at + "trie_data = [".len ..], ", \r\n\t]");
            while (tokens.next()) |token| {
                const v = try std.fmt.parseInt(u16, token, 0);
                std.mem.writeInt(u16, try result.addManyAsArray(a, 2), v, .little);
            }
        }
        const count = try validate(result.items[start..], try load(a, io, dir, lang, "txt"));
        std.debug.print("{s} {d} words\n", .{ lang, count });
        total += count;
    }
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = if (shell) "src/unicode/words-d8.bin" else "src/unicode/words.bin", .data = result.items });
    std.debug.print("Verified {d} entries in {d} bytes\n", .{ total, result.items.len });
}
