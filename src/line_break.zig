//! Unicode 17 default line break opportunities (UAX #14, revision 55).
//! Decode the text once, retaining context across successive boundaries.
//! Byte offsets index the internal string, while units are UTF-16 positions.
const std = @import("std");
const text = @import("text.zig");
const unicode = @import("unicode.zig");
const Class = @import("unicode/line_classes.zig").Line;
const Name = []const u8;

fn mandatory(c: Class) bool {
    return c == .BK or c == .CR or c == .LF or c == .NL;
}
fn alphabetic(c: Class) bool {
    return c == .AL or c == .HL;
}
fn ideographic(c: Class) bool {
    return c == .ID or c == .EB or c == .EM;
}
fn numericAffix(c: Class) bool {
    return c == .PR or c == .PO;
}
fn korean(c: Class) bool {
    return c == .JL or c == .JV or c == .JT or c == .H2 or c == .H3;
}
fn category(cp: u21, comptime cat: *const [2]u8) bool {
    return std.mem.eql(u8, &unicode.category(cp), cat);
}

pub fn complex(cp: u21) bool {
    return cp >= 0xe00 and Token.packedClass(cp) & 0x7f == @backingInt(Class.SA);
}

const Token = struct {
    cp: u21 = 0,
    cls: Class = .sot,
    east: bool = false,
    ends_joiner: bool = false,

    fn packedClass(cp: u21) u8 {
        const data = @embedFile("unicode/line.bin");
        var lo: usize = 0;
        var hi = data.len / 4;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            const end = std.mem.readInt(u32, data[mid * 4 ..][0..4], .little) & 0xffffff;
            if (cp <= end) hi = mid else lo = mid + 1;
        }
        return data[lo * 4 + 3];
    }
    fn read(cp: u21) Token {
        const byte = packedClass(cp);
        const raw: Class = @fromBackingInt(byte & 0x7f);
        const cls: Class = switch (raw) {
            .AI, .SG, .XX => .AL,
            .SA => if (category(cp, "Mn") or category(cp, "Mc")) .CM else .AL,
            .CJ => .NS,
            else => raw,
        };
        return .{ .cp = cp, .cls = cls, .east = byte & 0x80 != 0, .ends_joiner = raw == .ZWJ };
    }

    fn aksara(t: Token) bool {
        return t.cls == .AK or t.cls == .AS or t.cp == 0x25cc;
    }
    fn grouped(s: Name, i: *usize, units: *usize) Token {
        if (i.* == s.len) return .{ .cls = .eot };
        const cp = text.codePoint(s, i);
        units.* += if (cp > 0xffff) @as(usize, 2) else 1;
        var token = read(cp);
        // LB9 and LB10. Combining characters are transparent to later
        // rules, except the final joiner still suppresses a break at LB8a.
        if (mandatory(token.cls) or token.cls == .SP or token.cls == .ZW) return token;
        if (token.cls == .CM or token.cls == .ZWJ) {
            token.cls = .AL;
            token.cp = 'A';
            token.east = false;
        }
        while (i.* < s.len) {
            var j = i.*;
            const mark = read(text.codePoint(s, &j));
            if (mark.cls != .CM and mark.cls != .ZWJ) break;
            token.ends_joiner = mark.cls == .ZWJ;
            units.* += if (mark.cp > 0xffff) @as(usize, 2) else 1;
            i.* = j;
        }
        return token;
    }
};

const Ahead = struct {
    text_value: Name,
    at: usize = 0,
    fn next(a: *Ahead) Token {
        var ignored: usize = 0;
        return Token.grouped(a.text_value, &a.at, &ignored);
    }
};

pub const Boundary = struct { end: usize, units: usize, hard: bool };

pub const Iterator = struct {
    at: usize = 0,
    units: usize = 0,
    prev: Token = .{},
    before: Token = .{},
    last_nonspace: Token = .{},
    before_nonspace: Class = .sot,
    numeric: bool = false,
    prior_numeric: bool = false,
    odd_ri: bool = false,
    finished: bool = false,
    intl: bool = false,

    pub fn next(it: *Iterator, s: Name) ?Boundary {
        if (it.finished or s.len == 0) return null;
        while (it.at < s.len) {
            var end = it.at;
            var units = it.units;
            var token = Token.grouped(s, &end, &units);
            // The shell uses normal line breaking for small kana.
            if (it.intl and token.cls == .NS and Token.packedClass(token.cp) & 0x7f == @backingInt(Class.CJ)) token.cls = .ID;
            const boundary = it.at != 0 and it.allowed(token, s[end..]);
            const result = Boundary{ .end = it.at, .units = it.units, .hard = mandatory(it.prev.cls) };
            it.advance(token);
            it.at = end;
            it.units = units;
            if (boundary) return result;
        }
        it.finished = true;
        return .{ .end = it.at, .units = it.units, .hard = mandatory(it.prev.cls) };
    }

    fn advance(it: *Iterator, t: Token) void {
        const c = t.cls;
        if (c != .SP) {
            it.last_nonspace = t;
            it.before_nonspace = it.prev.cls;
        }
        it.prior_numeric = it.numeric;
        it.numeric = c == .NU or ((c == .IS or c == .SY) and it.numeric);
        it.odd_ri = c == .RI and !it.odd_ri;
        it.before = it.prev;
        it.prev = t;
    }

    fn allowed(it: *const Iterator, t: Token, rest: Name) bool {
        const l = it.prev.cls;
        const r = t.cls;
        const before = it.before.cls;
        const nonspace = it.last_nonspace.cls;
        var ahead = Ahead{ .text_value = rest };
        // LB4–LB8a. Handle line endings and zero-width characters first.
        if (l == .CR and r == .LF) return false;
        if (mandatory(l)) return true;
        if (mandatory(r) or r == .SP or r == .ZW) return false;
        if (nonspace == .ZW) return true;
        if (it.prev.ends_joiner) return false;
        // LB11–LB14. Joiners, nonbreaking spaces and punctuation.
        if (l == .WJ or r == .WJ or l == .GL) return false;
        if (r == .GL and l != .SP and l != .BA and l != .HY and l != .HH) return false;
        if (r == .CL or r == .CP or r == .EX or r == .SY or nonspace == .OP) return false;
        // LB15a–LB18. The last non-space and the class on its left
        // distinguish open quotes from close quotes across a run of spaces.
        if (nonspace == .QU and category(it.last_nonspace.cp, "Pi")) switch (it.before_nonspace) {
            .sot, .BK, .CR, .LF, .NL, .OP, .QU, .GL, .SP, .ZW => return false,
            else => {},
        };
        if (r == .QU and category(t.cp, "Pf")) {
            var peek = ahead;
            switch (peek.next().cls) {
                .SP, .GL, .WJ, .CL, .QU, .CP, .EX, .IS, .SY, .BK, .CR, .LF, .NL, .ZW, .eot => return false,
                else => {},
            }
        }
        if (r == .IS) return l == .SP and ahead.next().cls == .NU;
        if ((nonspace == .CL or nonspace == .CP) and r == .NS) return false;
        if (nonspace == .B2 and r == .B2) return false;
        if (l == .SP) return true;
        // LB19–LB22. Contextual quotes, contingent breaks and hyphens.
        if (r == .QU and (!category(t.cp, "Pi") or !it.prev.east or !ahead.next().east)) return false;
        if (l == .QU and (!category(it.prev.cp, "Pf") or !t.east or !it.before.east)) return false;
        if (l == .CB or r == .CB) return true;
        if ((l == .HY or l == .HH) and alphabetic(r)) switch (before) {
            .sot, .BK, .CR, .LF, .NL, .SP, .ZW, .CB, .GL => return false,
            else => {},
        };
        if (r == .BA or r == .HH or r == .HY or r == .NS or l == .BB) return false;
        if (before == .HL and (l == .HY or l == .HH) and r != .HL) return false;
        if ((l == .SY and r == .HL) or r == .IN) return false;
        // LB23–LB25. Numeric expressions and affixes.
        if ((alphabetic(l) and r == .NU) or (l == .NU and alphabetic(r))) return false;
        if ((l == .PR and ideographic(r)) or (ideographic(l) and r == .PO)) return false;
        if ((numericAffix(l) and alphabetic(r)) or (alphabetic(l) and numericAffix(r))) return false;
        if (numericAffix(r) and (it.numeric or (it.prior_numeric and (l == .CL or l == .CP)))) return false;
        if (numericAffix(l) and r == .OP) {
            const k = ahead.next().cls;
            if (k == .NU or (k == .IS and ahead.next().cls == .NU)) return false;
        }
        if (r == .NU and (numericAffix(l) or l == .HY or l == .IS or it.numeric)) return false;
        // LB26–LB29. Hangul, alphabetic text, Brahmic syllables.
        if (l == .JL and (r == .JL or r == .JV or r == .H2 or r == .H3)) return false;
        if ((l == .JV or l == .H2) and (r == .JV or r == .JT)) return false;
        if ((l == .JT or l == .H3) and r == .JT) return false;
        if ((korean(l) and r == .PO) or (l == .PR and korean(r))) return false;
        if (alphabetic(l) and alphabetic(r)) return false;
        if (l == .AP and t.aksara()) return false;
        if (it.prev.aksara() and (r == .VF or r == .VI or (t.aksara() and ahead.next().cls == .VF))) return false;
        if (it.before.aksara() and l == .VI and (r == .AK or t.cp == 0x25cc)) return false;
        if (l == .IS and alphabetic(r)) return false;
        // LB30–LB31. Narrow parentheses, flags and emoji modifiers.
        if ((alphabetic(l) or l == .NU) and r == .OP and !t.east) return false;
        if (l == .CP and !it.prev.east and (alphabetic(r) or r == .NU)) return false;
        if (it.odd_ri and r == .RI) return false;
        if (r == .EM and (l == .EB or (unicode.has(it.prev.cp, .Extended_Pictographic) and category(it.prev.cp, "Cn")))) return false;
        return true;
    }
};
