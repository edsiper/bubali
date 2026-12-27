//! A cursor into the UTF-16 tries used by Unicode's compact data files.
//! Storage is immutable little-endian words. A copied cursor provides a
//! checkpoint for longest matches and discontiguous collation elements.
const std = @import("std");

pub const Cursor = struct {
    data: []const u8,
    position: usize = 0,
    remaining: u8 = 0,

    fn take(c: *Cursor) u32 {
        const p = c.position;
        c.position += 2;
        return std.mem.readInt(u16, c.data[p..][0..2], .little);
    }
    fn long(c: *Cursor) u32 {
        const high = c.take();
        return (high << 16) | c.take();
    }
    fn encoded(c: *Cursor, u: u32, first: u32) u32 {
        if (u < first) return u;
        if (u == 0x7fff or u == 0xffff) return c.long();
        return ((u - first) << 16) | c.take();
    }
    fn intermediate(c: *Cursor, lead: u32) u32 {
        const top = lead >> 6;
        if (top <= 256) return top - 1;
        if (top == 511) return c.long();
        return ((top - 257) << 16) | c.take();
    }
    pub fn value(c: Cursor) ?u32 {
        if (c.remaining != 0) return null;
        var r = c;
        const tag = r.take();
        if (tag < 0x40) return null;
        if (tag >= 0x8000) return r.encoded(tag & 0x7fff, 0x4000);
        return r.intermediate(tag);
    }
    pub fn final(c: Cursor) bool {
        var r = c;
        return c.remaining == 0 and r.take() >= 0x8000;
    }

    fn branch(c: *Cursor, unit: u32, size: u32) bool {
        var count = size;
        // Binary subtrees end in small linear lists. In a list the last
        // edge continues in place, the others have a value or delta.
        while (count > 5) {
            const pivot = c.take();
            const lead = c.take();
            const delta = c.encoded(lead, 0xfc00);
            const left = count / 2;
            if (unit < pivot) {
                c.position += 2 * @as(usize, delta);
                count = left;
            } else count -= left;
        }
        while (count > 1) : (count -= 1) {
            const match = c.take() == unit;
            const lead = c.take();
            if (match and lead >= 0x8000) {
                c.position -= 2;
                return true;
            }
            const offset = c.encoded(lead & 0x7fff, 0x4000);
            if (match) {
                c.position += 2 * @as(usize, offset);
                return true;
            }
        }
        return c.take() == unit;
    }

    fn step(c: *Cursor, unit: u32) bool {
        if (c.remaining == 0) {
            const lead = c.take();
            if (lead >= 0x8000) return false;
            if (lead >= 0x40) _ = c.intermediate(lead);
            const node = lead & 63;
            if (node < 48) {
                const count = 1 + if (node == 0) c.take() else node;
                return c.branch(unit, count);
            }
            c.remaining = @intCast(node - 47);
        }
        c.remaining -= 1;
        return c.take() == unit;
    }
    pub fn advance(c: *Cursor, cp: u21) bool {
        var next = c.*;
        const matched = if (cp <= 0xffff) next.step(cp) else next.step(0xd800 + ((cp - 0x10000) >> 10)) and next.step(0xdc00 + (cp & 1023));
        if (matched) c.* = next;
        return matched;
    }
};

test "UTF-16 trie values, partial matches, and backtracking" {
    // a -> 7, ab -> 42, abc -> 0x12345678, z -> 8
    const words = [_]u16{ 1, 'a', 2, 'z', 0x8008, 0x230, 'b', 0xaf0, 'c', 0xffff, 0x1234, 0x5678 };
    var data: [words.len * 2]u8 = undefined;
    for (words, 0..) |w, i| std.mem.writeInt(u16, data[i * 2 ..][0..2], w, .little);
    var cursor = Cursor{ .data = &data };
    var z = cursor;
    try std.testing.expect(z.advance('z') and z.final() and z.value().? == 8);
    try std.testing.expect(cursor.advance('a') and !cursor.final() and cursor.value().? == 7);
    try std.testing.expect(!cursor.advance('z'));
    try std.testing.expect(cursor.advance('b') and cursor.value().? == 42);
    try std.testing.expect(cursor.advance('c') and cursor.value().? == 0x12345678);
    try std.testing.expect(!cursor.advance('d'));
}
