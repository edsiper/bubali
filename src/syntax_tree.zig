//! Storage for syntax trees. Memory comes from the compilation arena, but a
//! finished function whose body is not needed can give its nodes back while
//! the rest of the program is still being parsed.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Tree = struct {
    a: Allocator,
    chunks: std.ArrayList([]align(alignment) u8) = .empty,
    current: usize = 0,
    used: usize = 0,

    const alignment = 16;
    const smallest: usize = 4 * 1024;
    const largest: usize = 64 * 1024;

    pub const Mark = struct { current: usize, used: usize };

    pub fn mark(self: *const Tree) Mark {
        return .{ .current = self.current, .used = self.used };
    }

    /// Everything allocated since the mark becomes invalid. The chunks stay
    /// here for the next functions.
    pub fn rewind(self: *Tree, m: Mark) void {
        self.current = m.current;
        self.used = m.used;
    }

    pub fn create(self: *Tree, comptime T: type) Allocator.Error!*T {
        return @ptrCast(@alignCast(try self.bytes(@sizeOf(T), @alignOf(T))));
    }

    pub fn dupe(self: *Tree, comptime T: type, items: []const T) Allocator.Error![]T {
        if (items.len == 0) return &.{};
        const raw = try self.bytes(@sizeOf(T) * items.len, @alignOf(T));
        const copy = @as([*]T, @ptrCast(@alignCast(raw)))[0..items.len];
        @memcpy(copy, items);
        return copy;
    }

    fn bytes(self: *Tree, len: usize, comptime wanted: usize) Allocator.Error![*]u8 {
        comptime std.debug.assert(wanted <= alignment);
        if (self.chunks.items.len != 0) {
            const chunk = self.chunks.items[self.current];
            const start = std.mem.alignForward(usize, self.used, wanted);
            if (start <= chunk.len and len <= chunk.len - start) {
                self.used = start + len;
                return chunk.ptr + start;
            }
        }
        return self.nextChunk(len);
    }

    noinline fn nextChunk(self: *Tree, len: usize) Allocator.Error![*]u8 {
        const count = self.chunks.items.len;
        const next = if (count == 0) 0 else self.current + 1;
        // Rewinding leaves chunks behind the cursor. One that is too small
        // for a long list stays available for the nodes after it.
        if (next == count or self.chunks.items[next].len < len) {
            const size = @max(len, if (count < 4) smallest else largest);
            try self.chunks.ensureUnusedCapacity(self.a, 1);
            self.chunks.insertAssumeCapacity(next, try self.a.alignedAlloc(u8, .fromByteUnits(alignment), size));
        }
        self.current = next;
        self.used = len;
        return self.chunks.items[next].ptr;
    }
};

test "rewinding reuses chunks and keeps what came before" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var tree = Tree{ .a = arena.allocator() };
    const kept = try tree.create(u64);
    kept.* = 42;
    const start = tree.mark();
    var chunks: usize = 0;
    for (0..20) |round| {
        for (0..3000) |i| (try tree.create([4]u64)).* = @splat(i);
        const long = try tree.dupe(u32, &(@as([30_000]u32, @splat(7))));
        try std.testing.expectEqual(7, long[long.len - 1]);
        const byte = try tree.dupe(u8, "x");
        const word = try tree.create(u64);
        word.* = 1;
        try std.testing.expectEqualStrings("x", byte);
        tree.rewind(start);
        if (round == 0) chunks = tree.chunks.items.len;
    }
    try std.testing.expectEqual(chunks, tree.chunks.items.len);
    try std.testing.expectEqual(42, kept.*);
    try std.testing.expectEqual(0, (try tree.dupe(u8, "")).len);
}
