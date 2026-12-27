//! Run with "zig run tools/unicode.zig -- /path/to/ucd" from the project root.
//! Inputs are the Unicode 17.0.0 UCD text files and emoji/emoji-data.txt.
//! The generated files are covered by src/unicode/LICENSE.txt.
const std = @import("std");
const Io = std.Io;
const Name = []const u8;
const Bytes = std.ArrayList(u8);
const Allocator = std.mem.Allocator;

// Keep in sync with the property enum in src/unicode.zig.
const properties = [_]Name{
    "ID_Start",                     "ID_Continue",             "Cased",                        "Case_Ignorable",          "Alphabetic",              "Uppercase",           "Lowercase",
    "White_Space",                  "Emoji",                   "Emoji_Presentation",           "Emoji_Modifier",          "Emoji_Modifier_Base",     "Emoji_Component",     "Extended_Pictographic",
    "Default_Ignorable_Code_Point", "Math",                    "Grapheme_Extend",              "Grapheme_Base",           "XID_Start",               "XID_Continue",        "Hex_Digit",
    "ASCII_Hex_Digit",              "Dash",                    "Diacritic",                    "Ideographic",             "Join_Control",            "Quotation_Mark",      "Radical",
    "Terminal_Punctuation",         "Unified_Ideograph",       "Variation_Selector",           "Soft_Dotted",             "Bidi_Control",            "Bidi_Mirrored",       "Changes_When_Casefolded",
    "Changes_When_Casemapped",      "Changes_When_Lowercased", "Changes_When_NFKC_Casefolded", "Changes_When_Titlecased", "Changes_When_Uppercased", "Deprecated",          "Extender",
    "IDS_Binary_Operator",          "IDS_Trinary_Operator",    "Logical_Order_Exception",      "Noncharacter_Code_Point", "Pattern_Syntax",          "Pattern_White_Space", "Regional_Indicator",
    "Sentence_Terminal",
};
const Info = struct {
    props: u32 = 0,
    props2: u32 = 0,
    scx: u32 = 0,
    category: u32 = 0,
    script: u32 = 0,
    lower: u32 = 0,
    upper: u32 = 0,
    fold: u32 = 0,
    decomp: u32 = 0,
    excluded: bool = false,
};
const Triple = struct {
    x: u32,
    y: u32,
    z: u32,
    fn less(_: void, a: Triple, b: Triple) bool {
        return a.x < b.x or (a.x == b.x and a.y < b.y);
    }
};
const Generator = struct {
    a: Allocator,
    io: Io,
    dir: Io.Dir,
    info: []Info,
    pool: Bytes = .empty,
    scripts: Bytes = .empty,
    extensions: Bytes = .empty,
    script_names: std.StringHashMapUnmanaged(u32) = .empty,
    composition: std.ArrayList(Triple) = .empty,

    fn read(g: *Generator, file: Name) !Name {
        return g.dir.readFileAlloc(g.io, file, g.a, .limited(8 * 1024 * 1024));
    }

    fn word(g: *Generator, dst: *Bytes, n: u32) !void {
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, n, .little);
        try dst.appendSlice(g.a, &buf);
    }

    fn triple(g: *Generator, dst: *Bytes, t: Triple) !void {
        try g.word(dst, t.x);
        try g.word(dst, t.y);
        try g.word(dst, t.z);
    }

    fn write(g: *Generator, comptime table: Name, data: Bytes) !void {
        try Io.Dir.cwd().writeFile(g.io, .{ .sub_path = "src/unicode/" ++ table ++ ".bin", .data = data.items });
    }

    fn hex(s: Name) !u32 {
        return std.fmt.parseInt(u32, s, 16);
    }

    fn lineFields(raw: Name, buf: []Name) usize {
        const line = std.mem.trim(u8, raw[0 .. std.mem.findScalar(u8, raw, '#') orelse raw.len], " \r\t");
        if (line.len == 0) return 0;
        var it = std.mem.splitScalar(u8, line, ';');
        var count: usize = 0;
        while (it.next()) |s| {
            if (count == buf.len) break;
            buf[count] = std.mem.trim(u8, s, " \t\r");
            count += 1;
        }
        return count;
    }

    fn ranges(g: *Generator, file: Name) !void {
        var lines = std.mem.splitScalar(u8, try g.read(file), '\n');
        var fields: [3]Name = undefined;
        while (lines.next()) |line| {
            if (lineFields(line, &fields) < 2) continue;
            var limits = std.mem.splitSequence(u8, fields[0], "..");
            const start = try hex(limits.next().?);
            const end = if (limits.next()) |s| try hex(s) else start;
            const items = g.info[start .. end + 1];
            if (std.mem.eql(u8, file, "Scripts.txt")) {
                const slot = try g.script_names.getOrPut(g.a, fields[1]);
                if (!slot.found_existing) {
                    slot.value_ptr.* = @intCast(g.scripts.items.len);
                    try g.scripts.appendSlice(g.a, fields[1]);
                    try g.scripts.append(g.a, 0);
                }
                for (items) |*entry| entry.script = slot.value_ptr.*;
            } else if (std.mem.eql(u8, file, "ScriptExtensions.txt")) {
                const off: u32 = @intCast(g.extensions.items.len);
                try g.extensions.appendSlice(g.a, fields[1]);
                try g.extensions.append(g.a, 0);
                for (items) |*entry| entry.scx = off;
            } else if (std.mem.eql(u8, fields[1], "Full_Composition_Exclusion")) {
                for (items) |*entry| entry.excluded = true;
            } else {
                for (properties, 0..) |prop, i| {
                    if (!std.mem.eql(u8, prop, fields[1])) continue;
                    for (items) |*entry| {
                        const bits = if (i < 32) &entry.props else &entry.props2;
                        bits.* |= @as(u32, 1) << @intCast(i % 32);
                    }
                    break;
                }
            }
        }
    }

    // A direct codepoint or a tagged reference into the shared expansion pool.
    fn mapping(g: *Generator, s: Name, cp: u32) !u32 {
        if (s.len == 0) return 0;
        if (std.mem.findScalar(u8, s, ' ') == null) {
            const n = try hex(s);
            return if (n == cp) 0 else n;
        }
        const offset: u32 = @intCast(g.pool.items.len);
        var seq = std.mem.tokenizeScalar(u8, s, ' ');
        while (seq.next()) |item| try g.word(&g.pool, try hex(item));
        const len: u32 = @intCast((g.pool.items.len - offset) / 4);
        return 0x80000000 | (offset << 5) | len;
    }

    fn unicodeData(g: *Generator) !void {
        var lines = std.mem.splitScalar(u8, try g.read("UnicodeData.txt"), '\n');
        var fields: [15]Name = undefined;
        var start: u32 = 0;
        while (lines.next()) |line| {
            if (lineFields(line, &fields) != fields.len) continue;
            const cp = try hex(fields[0]);
            const info = &g.info[cp];
            const ccc = try std.fmt.parseInt(u32, fields[3], 10);
            info.category = (ccc << 16) | @as(u32, fields[2][0]) << 8 | fields[2][1];
            if (std.mem.endsWith(u8, fields[1], ", First>")) start = cp;
            if (std.mem.endsWith(u8, fields[1], ", Last>")) {
                for (g.info[start..cp]) |*e| e.category = info.category;
            }
            info.upper = try g.mapping(fields[12], cp);
            info.lower = try g.mapping(fields[13], cp);
            const d = fields[5];
            if (d.len == 0) continue;
            const compat = d[0] == '<';
            const mapping_str = if (compat) d[std.mem.findScalar(u8, d, '>').? + 2 ..] else d;
            info.decomp = try g.mapping(mapping_str, cp);
            if (compat) {
                info.decomp |= 0x40000000;
            } else if (!info.excluded and std.mem.findScalar(u8, d, ' ') != null) {
                var seq = std.mem.tokenizeScalar(u8, d, ' ');
                const first = try hex(seq.next().?);
                const second = try hex(seq.next().?);
                try g.composition.append(g.a, .{ .x = first, .y = second, .z = cp });
            }
        }
        var special = std.mem.splitScalar(u8, try g.read("SpecialCasing.txt"), '\n');
        while (special.next()) |line| {
            if (lineFields(line, &fields) < 5 or fields[4].len > 0) continue;
            const cp = try hex(fields[0]);
            g.info[cp].lower = try g.mapping(fields[1], cp);
            g.info[cp].upper = try g.mapping(fields[3], cp);
        }
        var fold = std.mem.splitScalar(u8, try g.read("CaseFolding.txt"), '\n');
        while (fold.next()) |line| {
            if (lineFields(line, &fields) < 3 or (fields[1][0] != 'C' and fields[1][0] != 'S')) continue;
            g.info[try hex(fields[0])].fold = try hex(fields[2]);
        }
    }

    fn generate(g: *Generator) !void {
        try g.scripts.appendSlice(g.a, "Unknown\x00");
        try g.extensions.append(g.a, 0);
        for ([_]Name{ "ScriptExtensions.txt", "DerivedBinaryProperties.txt", "DerivedCoreProperties.txt", "DerivedNormalizationProps.txt", "PropList.txt", "Scripts.txt", "emoji/emoji-data.txt" }) |file| try g.ranges(file);
        try g.unicodeData();
        try g.write("sequences", g.pool);
        try g.write("scripts", g.scripts);
        try g.write("extensions", g.extensions);
        var aliases: Bytes = .empty;
        for ([_]Name{ "PropertyAliases.txt", "PropertyValueAliases.txt" }) |file| {
            var lines = std.mem.splitScalar(u8, try g.read(file), '\n');
            var fields: [6]Name = undefined;
            while (lines.next()) |line| {
                const n = lineFields(line, &fields);
                if (n < 2) continue;
                if (file[8] == 'A') {
                    for (properties) |prop| {
                        if (!std.mem.eql(u8, fields[1], prop)) continue;
                        try aliases.appendSlice(g.a, "bp;");
                        break;
                    } else continue;
                } else if (!std.mem.eql(u8, fields[0], "gc") and !std.mem.eql(u8, fields[0], "sc")) continue;
                for (fields[0..n]) |field| {
                    try aliases.appendSlice(g.a, field);
                    try aliases.append(g.a, ';');
                }
                try aliases.append(g.a, '\n');
            }
        }
        try g.write("aliases", aliases);
        var emoji: Bytes = .empty;
        for ([_]Name{ "emoji/emoji-sequences.txt", "emoji/emoji-zwj-sequences.txt" }) |file| {
            var lines = std.mem.splitScalar(u8, try g.read(file), '\n');
            var fields: [2]Name = undefined;
            while (lines.next()) |line| {
                if (lineFields(line, &fields) < 2) continue;
                try emoji.appendSlice(g.a, fields[1]);
                try emoji.append(g.a, ';');
                try emoji.appendSlice(g.a, fields[0]);
                try emoji.append(g.a, '\n');
            }
        }
        try g.write("emoji", emoji);
        inline for (.{ "fold", "upper" }) |field| {
            var entries: std.ArrayList(Triple) = .empty;
            for (g.info, 0..) |entry, i| {
                const val = @field(entry, field);
                if (val == 0 or val > 0x10ffff or (field[0] == 'u' and i > 127 and val < 128)) continue;
                try entries.append(g.a, .{ .x = val, .y = @intCast(i), .z = 0 });
            }
            std.mem.sort(Triple, entries.items, {}, Triple.less);
            var inv: Bytes = .empty;
            for (entries.items) |entry| {
                try g.word(&inv, entry.x);
                try g.word(&inv, entry.y);
            }
            try g.write(field ++ "_reverse", inv);
        }
        std.mem.sort(Triple, g.composition.items, {}, Triple.less);
        var pairs: Bytes = .empty;
        for (g.composition.items) |item| try g.triple(&pairs, item);
        try g.write("compose", pairs);
        inline for (.{ "props", "props2", "scx", "category", "script", "lower", "upper", "fold", "decomp" }) |field| {
            var list: Bytes = .empty;
            var i: u32 = 0;
            while (i < g.info.len) {
                const start = i;
                const v = @field(g.info[i], field);
                i += 1;
                while (i < g.info.len and @field(g.info[i], field) == v) i += 1;
                if (v != 0) try g.triple(&list, .{ .x = start, .y = i - 1, .z = v });
            }
            try g.write(field, list);
        }
    }
};

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 2) return error.ExpectedUcdDirectory;
    const dir = try Io.Dir.cwd().openDir(init.io, args[1], .{});
    defer dir.close(init.io);
    const info = try a.alloc(Info, 0x110000);
    @memset(info, .{});
    var generator = Generator{ .a = a, .dir = dir, .io = init.io, .info = info };
    try generator.generate();
}
