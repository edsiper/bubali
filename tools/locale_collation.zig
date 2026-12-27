//! Repack the CLDR collation exports from the Unicode ICU 79.1 data
//! release. No ICU code or build is needed. See src/unicode/ICU-LICENSE.txt.
const std = @import("std");
const Io = std.Io;
const Name = []const u8;
const A = std.mem.Allocator;
const Bytes = std.ArrayList(u8);
const entry_size = 80;
const header = 16;

fn field(raw: Name, key: Name) !Name {
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, key) or !std.mem.startsWith(u8, line[key.len..], " = ")) continue;
        const value = std.mem.trim(u8, line[key.len + 3 ..], " \r");
        if (value[0] != '[') return value;
        const rest = it.rest();
        return rest[0 .. std.mem.findScalar(u8, rest, ']') orelse return error.InvalidArray];
    }
    return error.MissingField;
}
fn number(text: Name) !u32 {
    return try std.fmt.parseInt(u32, text, 0);
}

fn write(out: *Bytes, offset: usize, value: usize) void {
    std.mem.writeInt(u32, out.items[offset..][0..4], @intCast(value), .little);
}
fn array(a: A, out: *Bytes, where: usize, raw: Name, name: Name, comptime T: type) !usize {
    const start = out.items.len;
    var it = std.mem.tokenizeAny(u8, try field(raw, name), ", \t\n\r");
    while (it.next()) |word| {
        const v: T = if (word[0] == '-') @bitCast(try std.fmt.parseInt(@Int(.signed, @bitSizeOf(T)), word, 0)) else try std.fmt.parseInt(T, word, 0);
        std.mem.writeInt(T, try out.addManyAsArray(a, @sizeOf(T)), v, .little);
    }
    write(out, where, start);
    return (out.items.len - start) / @sizeOf(T);
}
fn load(dir: Io.Dir, io: Io, a: A, base: Name, part: Name) !?Name {
    const file = try std.mem.concat(a, u8, &.{ base, "_", part, ".toml" });
    return dir.readFileAlloc(io, file, a, .limited(4 * 1024 * 1024)) catch |e| switch (e) {
        error.FileNotFound => null,
        else => return e,
    };
}
fn less(_: void, x: Name, y: Name) bool {
    return std.mem.lessThan(u8, x, y);
}

// The export includes modern Hangul search weights, but leaves the
// archaic conjoining forms outside the code point trie. In CLDR's Korean
// search rules each archaic form equals a sequence of up to three Jamo.
fn archaic(a: A, out: *Bytes, pos: usize, xml: Name) !void {
    const start = std.mem.find(u8, xml, "<collation type=\"search\"") orelse return error.NoSearchRules;
    const end = std.mem.findPos(u8, xml, start, "</collation>") orelse return error.NoSearchRules;
    var rows = std.mem.splitScalar(u8, xml[start..end], '\n');
    var rules: [256][4]u8 = @splat(@splat(0));
    var parts: [4]u8 = @splat(0);
    var written: usize = 0;
    while (rows.next()) |row| {
        const line = std.mem.trim(u8, std.mem.sliceTo(row, '#'), " \t\r");
        if (line.len == 0) continue;
        if (line[0] == '&') {
            parts = @splat(0);
            const seq = try std.unicode.utf8ToUtf16LeAlloc(a, line[1..]);
            if (seq.len == 0 or seq.len > 3) return error.InvalidJamoRule;
            parts[0] = @intCast(seq.len);
            for (seq, 1..) |cp, i| parts[i] = @intCast(std.mem.littleToNative(u16, cp) - 0x1100);
        } else if (line[0] == '=') {
            var names = std.mem.tokenizeScalar(u8, line, '=');
            while (names.next()) |alias| {
                const cp = try std.unicode.utf8Decode(alias);
                if (cp < 0x1100 or cp >= 0x1200 or parts[0] == 0) return error.InvalidJamoRule;
                if (rules[cp - 0x1100][0] != 0) return error.DuplicateJamo;
                rules[cp - 0x1100] = parts;
                written += 1;
            }
        }
    }
    if (written != 158) return error.IncompleteJamo;
    write(out, pos, out.items.len);
    try out.appendSlice(a, std.mem.asBytes(&rules));
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 3) return error.ExpectedCollationDirectoryAndKoreanXml;
    const dir = try Io.Dir.cwd().openDir(io, args[1], .{ .iterate = true });
    defer dir.close(io);
    var entries: std.ArrayList(Name) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |file| {
        if (file.kind != .file or !std.mem.endsWith(u8, file.name, "_meta.toml")) continue;
        try entries.append(a, try a.dupe(u8, file.name[0 .. file.name.len - 10]));
    }
    if (entries.items.len != 143) return error.UnexpectedInventory;
    std.mem.sort(Name, entries.items, {}, less);
    var out: Bytes = .empty;
    try out.appendNTimes(a, 0, header + entry_size * entries.items.len);
    write(&out, 0, entries.items.len);
    const jamo = (try load(dir, io, a, "root_standard", "jamo")) orelse return error.MissingJamo;
    if (try array(a, &out, 4, jamo, "ce32s", u32) != 256) return error.InvalidJamo;
    const prim = (try load(dir, io, a, "root_standard", "prim")) orelse return error.MissingPrimary;
    write(&out, 8, (try number(try field(prim, "numeric_primary"))) << 24);
    var groups = std.mem.tokenizeAny(u8, try field(prim, "last_primaries"), ", \t\r\n");
    _ = groups.next();
    write(&out, 12, (try number(groups.next().?)) << 16);
    for (entries.items, 0..) |base, i| {
        if (base.len > 23) return error.LongName;
        const pos = header + i * entry_size;
        @memcpy(out.items[pos..][0..base.len], base);
        const meta = (try load(dir, io, a, base, "meta")).?;
        write(&out, pos + 24, try number(try field(meta, "bits")));
        if (try load(dir, io, a, base, "data")) |raw| {
            if (try number(try field(raw, "type")) != 1 or try number(try field(raw, "valueWidth")) != 1) return error.InvalidTrie;
            write(&out, pos + 28, try number(try field(raw, "highStart")));
            if (try array(a, &out, pos + 32, raw, "index", u16) != try number(try field(raw, "indexLength"))) return error.InvalidIndex;
            const count = try array(a, &out, pos + 36, raw, "data_32", u32);
            if (count != try number(try field(raw, "dataLength"))) return error.InvalidData;
            write(&out, pos + 40, count);
            _ = try array(a, &out, pos + 44, raw, "contexts", u16);
            _ = try array(a, &out, pos + 48, raw, "ce32s", u32);
            _ = try array(a, &out, pos + 52, raw, "ces", u64);
        }
        if (std.mem.eql(u8, base, "ko_search")) try archaic(a, &out, pos + 76, try Io.Dir.cwd().readFileAlloc(io, args[2], a, .limited(1024 * 1024)));
        if (try load(dir, io, a, base, "dia")) |raw| {
            if (try array(a, &out, pos + 56, raw, "secondaries", u16) != 79) return error.InvalidDiacritics;
        }
        if (try load(dir, io, a, base, "reord")) |raw| {
            if (try array(a, &out, pos + 60, raw, "reorder_table", u8) != 256) return error.InvalidReordering;
            const count = try array(a, &out, pos + 64, raw, "reorder_ranges", u32);
            write(&out, pos + 68, count);
            write(&out, pos + 72, try number(try field(raw, "min_high_no_reorder")));
        }
    }
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = "src/unicode/order.bin", .data = out.items });
    std.debug.print("{d} collation tables in {d} bytes\n", .{ entries.items.len, out.items.len });
}
