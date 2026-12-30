//! Bytecode source positions for diagnostics, the profiler and Error stacks.
//! The compiler often emits several instructions at the same source token.
//! A seek starts at an absolute checkpoint and scans at most 127 changes.
//! Most changes move to another column of the same line, so only the signed
//! delta of the absolute offset needs to be encoded in that case.
const std = @import("std");
const Loc = @import("lexer.zig").Loc;
const Allocator = std.mem.Allocator;
const stride = 128;
const Block = struct { first: Loc, start: u32 };

pub const Positions = struct {
    // One program-arena allocation holds the checkpoints followed by
    // their byte-encoded deltas. The table retains a single base pointer.
    base: [*]const Block = &.{},
    count: u32 = 0,
    bytes: u32 = 0,

    pub fn changes(self: Positions) []const u8 {
        if (self.bytes == 0) return &.{};
        const start: [*]const u8 = @ptrCast(self.base + self.count);
        return start[0..self.bytes];
    }

    pub fn at(self: Positions, pc: usize) Loc {
        const slot = pc / stride;
        if (slot >= self.count) return .{};
        const delta = self.changes();
        const block = self.base[slot];
        const limit = if (slot + 1 == self.count) self.bytes else self.base[slot + 1].start;
        var cursor: usize = block.start;
        var loc = block.first;
        const index = pc % stride;
        while (cursor < limit) {
            const tag = delta[cursor];
            if ((tag & 0x7f) > index) break;
            cursor += 1;
            const offset = readDelta(delta, &cursor);
            loc.offset +%= offset;
            if (tag & 0x80 == 0) {
                loc.column +%= offset;
            } else {
                loc.line +%= readDelta(delta, &cursor);
                loc.column +%= readDelta(delta, &cursor);
            }
        }
        return loc;
    }

    fn readDelta(bytes: []const u8, cursor: *usize) u32 {
        var bits: u32 = 0;
        var shift: u5 = 0;
        while (true) {
            const b = bytes[cursor.*];
            cursor.* += 1;
            bits |= @as(u32, b & 127) << shift;
            if (b < 128) break;
            shift += 7;
        }
        return (bits >> 1) ^ (0 -% (bits & 1));
    }
};

pub const Builder = struct {
    blocks: std.ArrayList(Block) = .empty,
    changes: std.ArrayList(u8) = .empty,
    previous: Loc = .{},

    fn delta(self: *Builder, a: Allocator, difference: u32) !void {
        var bits = (difference << 1) ^ (0 -% (difference >> 31));
        while (bits >= 128) : (bits >>= 7) try self.changes.append(a, @as(u8, @truncate(bits)) | 128);
        try self.changes.append(a, @intCast(bits));
    }

    pub fn emit(self: *Builder, a: Allocator, pc: usize, loc: Loc) !void {
        const index: u8 = @intCast(pc % stride);
        const old = self.previous;
        if (index == 0) {
            if (self.changes.items.len > std.math.maxInt(u32)) return error.OutOfMemory;
            try self.blocks.append(a, .{ .first = loc, .start = @intCast(self.changes.items.len) });
        } else {
            const offset = loc.offset -% old.offset;
            const column = loc.column -% old.column;
            if (offset == 0 and column == 0 and loc.line == old.line) return;
            const compact = loc.line == old.line and column == offset;
            try self.changes.append(a, if (compact) index else index | 128);
            try self.delta(a, offset);
            if (!compact) {
                try self.delta(a, loc.line -% old.line);
                try self.delta(a, column);
            }
        }
        self.previous = loc;
    }

    pub fn finish(self: *const Builder, a: Allocator) !Positions {
        const n = self.blocks.items.len;
        const bytes = self.changes.items.len;
        if (n == 0) return .{};
        if (n > std.math.maxInt(u32) or bytes > std.math.maxInt(u32)) return error.OutOfMemory;
        if (n > (std.math.maxInt(usize) - bytes) / @sizeOf(Block)) return error.OutOfMemory;
        const data = try a.alignedAlloc(u8, .of(Block), n * @sizeOf(Block) + bytes);
        const ptr: [*]Block = @ptrCast(data.ptr);
        @memcpy(ptr[0..n], self.blocks.items);
        @memcpy(data[n * @sizeOf(Block) ..], self.changes.items);
        return .{ .base = ptr, .count = @intCast(n), .bytes = @intCast(bytes) };
    }
};

test "seek non-monotonic source positions including checkpoints, long lines and UTF-16 columns" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var builder = Builder{};
    var positions: [521]Loc = undefined;
    for (&positions, 0..) |*loc, i| {
        const n: u32 = @intCast(i);
        loc.* = switch (i % 9) {
            0 => .{ .line = n + 1, .offset = n * 17, .column = 189 },
            1 => .{ .line = n, .offset = (n - 1) * 17 + 18, .column = 207 },
            2 => .{ .line = n - 1, .offset = (n - 2) * 17 + 35, .column = 217 },
            3 => .{ .line = 1, .offset = 0xffffffff, .column = 0x80000000 },
            4 => .{ .line = 0x80000001, .offset = 0x70000000, .column = 1 },
            5 => .{ .line = 1, .offset = 11, .column = 4 },
            else => positions[i - 1],
        };
        try builder.emit(a, i, loc.*);
    }
    const table = try builder.finish(a);
    for (0..positions.len) |i| {
        const j = positions.len - i - 1;
        try std.testing.expectEqualDeep(positions[j], table.at(j));
    }
}
