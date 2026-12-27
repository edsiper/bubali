//! Default Unicode grapheme, word and sentence boundaries (UAX #29).
//! The cursor tracks significant preceding classes so runs of combining
//! marks, punctuation, or regional indicators need no backwards scans.
const std = @import("std");
const text = @import("text.zig");
pub const appendScalar = text.append;
pub const LineIterator = @import("line_break.zig").Iterator;
const unicode = @import("unicode.zig");
pub const words = @import("word_dictionary.zig");
const Break = @import("unicode/breaks.zig").Break;
const Name = []const u8;
pub const Mode = enum(u8) { grapheme, word, sentence };
const Properties = struct {
    class: Break,
    indic: Break,
    fn read(cp: u21, mode: Mode) Properties {
        const data = @embedFile("unicode/breaks.bin");
        var lo: usize = 0;
        var hi = data.len / 8;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            const end = std.mem.readInt(u32, data[mid * 8 ..][0..4], .little);
            if (cp <= end) hi = mid else lo = mid + 1;
        }
        return .{ .class = @fromBackingInt(data[lo * 8 + 4 + @backingInt(mode)]), .indic = @fromBackingInt(data[lo * 8 + 7]) };
    }
};
fn control(k: Break) bool {
    return k == .CR or k == .LF or k == .Control;
}
fn newline(k: Break) bool {
    return k == .CR or k == .LF or k == .Newline;
}
fn letter(k: Break) bool {
    return k == .ALetter or k == .Hebrew_Letter;
}
fn joiner(k: Break) bool {
    return k == .MidNumLet or k == .Single_Quote;
}
fn letterMid(k: Break) bool {
    return k == .MidLetter or joiner(k);
}
fn numericMid(k: Break) bool {
    return k == .MidNum or joiner(k);
}
fn wordBase(k: Break) bool {
    return letter(k) or k == .Numeric or k == .Katakana;
}
fn para(k: Break) bool {
    return k == .Sep or k == .CR or k == .LF;
}
fn term(k: Break) bool {
    return k == .ATerm or k == .STerm;
}
fn ignored(mode: Mode, k: Break) bool {
    return mode != .grapheme and (k == .Extend or k == .Format or (mode == .word and k == .ZWJ));
}
const Group = enum { other, cjk, hangul };
const Word = struct {
    class: Break,
    group: Group = .other,
    dict: bool = false,

    fn tailored(cp: u21, k: Break) Word {
        // Full stops still join numbers, but neither they nor colons
        // should join separate words in the shell's locale tailoring.
        switch (cp) {
            '.', 0xff0e => return .{ .class = .MidNum },
            ':', 0xfe55, 0xff1a => return .{ .class = .Other },
            0xac00...0xd7a3 => return .{ .class = .Other, .group = .hangul },
            else => {},
        }
        if (cp >= 0xe00) {
            if (words.kanaKanji(cp) or k == .Katakana) return .{ .class = if (k == .Katakana) k else .Other, .group = .cjk, .dict = true };
            if (@import("line_break.zig").complex(cp) and !ignored(.word, k)) return .{ .class = .ALetter, .dict = true };
        }
        return .{ .class = k };
    }
};
fn nextWord(rest: Name, intl: bool) Break {
    var i: usize = 0;
    while (i < rest.len) {
        const cp = text.codePoint(rest, &i);
        const raw = Properties.read(cp, .word).class;
        const k = if (intl) Word.tailored(cp, raw).class else raw;
        if (!ignored(.word, k)) return k;
    }
    return .Other;
}
fn lowerAhead(k: Break, rest: Name) bool {
    var current = k;
    var i: usize = 0;
    while (true) {
        switch (current) {
            .Lower => return true,
            .Upper, .OLetter, .ATerm, .STerm, .CR, .LF, .Sep => return false,
            else => {},
        }
        if (i == rest.len) return false;
        current = Properties.read(text.codePoint(rest, &i), .sentence).class;
    }
}

const Context = struct {
    raw: Break = .Other,
    prev: Break = .Other,
    prev2: Break = .Other,
    regional_odd: bool = false,
    emoji: bool = false,
    after_emoji_zwj: bool = false,
    indic: enum { none, consonant, linked } = .none,
    terminator: Break = .Other,
    spaces: bool = false,

    fn grapheme(c: Context, p: Properties, cp: u21) bool {
        const l = c.raw;
        const r = p.class;
        if (l == .CR and r == .LF) return false;
        if (control(l) or control(r)) return true;
        if (l == .L and (r == .L or r == .V or r == .LV or r == .LVT)) return false;
        if ((l == .LV or l == .V) and (r == .V or r == .T)) return false;
        if ((l == .LVT or l == .T) and r == .T) return false;
        if (r == .Extend or r == .ZWJ or r == .SpacingMark or l == .Prepend) return false;
        if (c.indic == .linked and p.indic == .Consonant) return false;
        if (c.after_emoji_zwj and unicode.has(cp, .Extended_Pictographic)) return false;
        return !(c.regional_odd and r == .Regional_Indicator);
    }
    fn word(c: Context, r: Break, cp: u21, rest: Name, intl: bool) bool {
        if (c.raw == .CR and r == .LF) return false;
        if (newline(c.raw) or newline(r)) return true;
        if (c.raw == .ZWJ and unicode.has(cp, .Extended_Pictographic)) return false;
        if (c.raw == .WSegSpace and r == .WSegSpace) return false;
        if (ignored(.word, r)) return false;
        const l = c.prev;
        if (letter(l) and letter(r)) return false;
        if (letter(l) and letterMid(r) and letter(nextWord(rest, intl))) return false;
        if (letter(c.prev2) and letterMid(l) and letter(r)) return false;
        if (l == .Hebrew_Letter and r == .Single_Quote) return false;
        if (l == .Hebrew_Letter and r == .Double_Quote and nextWord(rest, intl) == .Hebrew_Letter) return false;
        if (c.prev2 == .Hebrew_Letter and l == .Double_Quote and r == .Hebrew_Letter) return false;
        if ((l == .Numeric and (letter(r) or r == .Numeric)) or (letter(l) and r == .Numeric)) return false;
        if (c.prev2 == .Numeric and numericMid(l) and r == .Numeric) return false;
        if (l == .Numeric and numericMid(r) and nextWord(rest, intl) == .Numeric) return false;
        if (l == .Katakana and r == .Katakana) return false;
        if ((wordBase(l) or l == .ExtendNumLet) and r == .ExtendNumLet) return false;
        if (l == .ExtendNumLet and wordBase(r)) return false;
        return !(c.regional_odd and r == .Regional_Indicator);
    }
    fn sentence(c: Context, r: Break, rest: Name) bool {
        if (c.raw == .CR and r == .LF) return false;
        if (para(c.raw)) return true;
        if (ignored(.sentence, r)) return false;
        if (c.prev == .ATerm and r == .Numeric) return false;
        if ((c.prev2 == .Upper or c.prev2 == .Lower) and c.prev == .ATerm and r == .Upper) return false;
        if (!term(c.terminator)) return false;
        if (r == .SContinue or term(r) or r == .Sp or para(r) or (r == .Close and !c.spaces)) return false;
        if (c.terminator == .ATerm and lowerAhead(r, rest)) return false;
        return true;
    }
    fn advance(c: *Context, mode: Mode, p: Properties, cp: u21) void {
        const k = p.class;
        c.raw = k;
        if (ignored(mode, k)) return;
        c.regional_odd = k == .Regional_Indicator and !c.regional_odd;
        c.prev2 = c.prev;
        c.prev = k;
        switch (mode) {
            .grapheme => {
                c.after_emoji_zwj = c.emoji and k == .ZWJ;
                if (k != .Extend) c.emoji = unicode.has(cp, .Extended_Pictographic);
                c.indic = switch (p.indic) {
                    .Consonant => .consonant,
                    .Extend => c.indic,
                    .Linker => if (c.indic == .none) .none else .linked,
                    else => .none,
                };
            },
            .word => {},
            .sentence => {
                if (k == .Sp) c.spaces = true else if (k != .Close or c.spaces) {
                    c.terminator = k;
                    c.spaces = false;
                }
            },
        }
    }
};
pub const Span = struct { end: usize, units: usize, word_like: bool, dictionary: bool = false, rule: Status = .none };
pub fn nextIntl(s: Name, start: usize, mode: Mode) Span {
    return scan(s, start, mode, true);
}
pub fn next(s: Name, start: usize, mode: Mode) Span {
    return scan(s, start, mode, false);
}
fn scan(s: Name, start: usize, mode: Mode, comptime intl: bool) Span {
    var group: Group = .other;
    var dictionary = false;
    var c = Context{};
    var at = start;
    var units: usize = 0;
    var word_like = false;
    var rule: Status = if (mode == .sentence) .number else .none;
    while (at < s.len) {
        var after = at;
        const cp = text.codePoint(s, &after);
        var p = Properties.read(cp, mode);
        const w = if (intl and mode == .word) Word.tailored(cp, p.class) else Word{ .class = p.class };
        p.class = w.class;
        const chain = group != .other and group == w.group;
        if (at != start and switch (mode) {
            .grapheme => c.grapheme(p, cp),
            .word => !chain and c.word(p.class, cp, s[after..], intl),
            .sentence => c.sentence(p.class, s[after..]),
        }) break;
        if (intl) {
            const k = p.class;
            if (mode == .sentence) {
                if (term(k)) rule = .none else if (!ignored(mode, k) and !para(k) and k != .Close and k != .Sp) rule = .number;
            } else if (mode == .word) {
                if (k == .Numeric) rule = .number else if (k == .Katakana or (w.group == .cjk and (chain or text.eq(unicode.script(cp), "Hiragana"))) or
                    (cp >= 0x2e80 and unicode.has(cp, .Ideographic))) rule = .ideo else if (letter(k) or w.group == .hangul or (k == .ExtendNumLet and c.prev == .ExtendNumLet)) rule = .letter;
            }
        }
        c.advance(mode, p, cp);
        if (mode == .word) {
            dictionary = dictionary or w.dict;
            group = w.group;
            word_like = if (intl) rule != .none else word_like or wordBase(p.class) or unicode.has(cp, .Ideographic) or unicode.has(cp, .Alphabetic);
        }
        units += if (cp > 0xffff) @as(usize, 2) else 1;
        at = after;
    }
    return .{ .end = at, .units = units, .word_like = word_like, .dictionary = dictionary, .rule = rule };
}
test "UTF-16 spans preserve grapheme clusters and punctuation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]struct { Mode, Name, usize }{
        .{ .grapheme, "🇨🇷🇨🇦", 4 },
        .{ .grapheme, "e\u{301}!", 2 },
        .{ .grapheme, "👩‍💻 work", 5 },
        .{ .word, "can't wait", 5 },
        .{ .word, "1,234.5 km", 7 },
        .{ .sentence, "Go!  Wait.", 5 },
    }) |item| {
        const value = try text.fromUtf8(arena.allocator(), item[1]);
        try std.testing.expectEqual(item[2], next(value, 0, item[0]).units);
    }
}

/// Rule status exposed by the legacy V8 break iterator. Numeric and letter
/// runs can contain each other, so classify the last significant character.
pub const Status = enum { none, number, letter, ideo };
