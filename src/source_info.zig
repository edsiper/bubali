//! Immutable script source and lazy coordinates for structured stack traces.
//! The compiler uses byte offsets. CallSite positions use UTF-16 code units.
const std = @import("std");
const text = @import("text.zig");
const Loc = @import("lexer.zig").Loc;
const Allocator = std.mem.Allocator;
const Name = []const u8;
const Info = @This();
const stride = 1024;

source: Name = "",
url: Name = "",
origin: ?Name = null,
// Unlike a display name or a sourceURL comment, this is the creating
// script’s module resolution base. Nested generated functions share it.
referrer: ?Name = null,
dynamic: bool = false,
checkpoints: ?[]const Point = null,
hash: ?*const [64]u8 = null,

const Point = struct {
    byte: usize = 0,
    loc: Loc = .{},

    fn advance(p: *Point, source: Name, end: usize) void {
        while (p.byte < end) {
            const cp = text.read(source, &p.byte);
            const width: u32 = if (cp > 0xffff) 2 else 1;
            p.loc.offset += width;
            if (text.isLine(cp)) {
                if (cp != '\n' or p.byte < 2 or source[p.byte - 2] != '\r') p.loc.line += 1;
                p.loc.column = 1;
            } else p.loc.column += width;
        }
    }
};

pub fn location(s: *Info, a: Allocator, byte: usize) !Loc {
    const offset = @min(byte, s.source.len);
    const block = offset / stride;
    var p = Point{};
    if (block > 0) {
        if (s.checkpoints == null) {
            const table = try a.alloc(Point, s.source.len / stride);
            for (table, 1..) |*entry, i| {
                p.advance(s.source, i * stride);
                entry.* = p;
            }
            s.checkpoints = table;
        }
        p = s.checkpoints.?[block - 1];
    }
    p.advance(s.source, offset);
    // The Function constructor parses a parenthesized expression. The
    // public source text exposed by Function.toString excludes that pair.
    if (s.dynamic) {
        p.loc.offset += 1;
        if (p.loc.line == 1) p.loc.column += 1;
    }
    return p.loc;
}

pub fn checksum(s: *Info, a: Allocator) !Name {
    if (s.hash) |hash| return hash;
    var state = std.crypto.hash.sha2.Sha256.init(.{});
    if (s.dynamic) state.update("(");
    state.update(s.source);
    if (s.dynamic) state.update(")");
    const hash = try a.create([64]u8);
    hash.* = std.fmt.bytesToHex(state.finalResult(), .lower);
    s.hash = hash;
    return hash;
}

pub fn offsetOf(s: *const Info, body: Name) usize {
    const byte = @intFromPtr(body.ptr) -% @intFromPtr(s.source.ptr);
    return if (byte < s.source.len and body.len <= s.source.len - byte) byte else 0;
}

test "structured locations account for astral symbols, line breaks and split checkpoints" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var info = Info{ .source = @as([stride - 1]u8, @splat('a')) ++ "🙂\r\nΩ\u{2028}ß" };
    const before = try info.location(a, stride - 1);
    try std.testing.expectEqual(stride, before.column);
    const after = try info.location(a, stride + 3);
    try std.testing.expectEqual(stride + 2, after.column);
    const end = try info.location(a, info.source.len);
    try std.testing.expectEqual(stride + 6, end.offset);
    try std.testing.expectEqual(3, end.line);
    try std.testing.expectEqual(2, end.column);
    try std.testing.expectEqualStrings(try info.checksum(a), try info.checksum(a));
}
