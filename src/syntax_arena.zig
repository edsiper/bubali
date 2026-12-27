//! The arena behind parsing and compilation. An ordinary arena keeps every
//! outgrown copy of a list until the end, and compiling a large program grows
//! a few very long lists. Large blocks therefore go straight to the parent
//! allocator, which can free them and often extend them without a copy.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const SyntaxArena = @This();

arena: std.heap.ArenaAllocator,
blocks: ?*Block = null,

const large = 128 * 1024;
const header = 32;
const Block = struct { previous: ?*Block, next: ?*Block, len: usize };
comptime {
    std.debug.assert(@sizeOf(Block) <= header);
}
const block_alignment: Alignment = .fromByteUnits(header);

pub fn init(parent: Allocator) SyntaxArena {
    return .{ .arena = .init(parent) };
}

pub fn deinit(self: *SyntaxArena) void {
    self.releaseBlocks();
    self.arena.deinit();
}

/// Invalidates every allocation. Large blocks are never retained.
pub fn reset(self: *SyntaxArena, limit: usize) void {
    self.releaseBlocks();
    _ = self.arena.reset(.{ .retain_with_limit = limit });
}

fn releaseBlocks(self: *SyntaxArena) void {
    while (self.blocks) |block| self.release(block);
}

pub fn allocator(self: *SyntaxArena) Allocator {
    return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
}

fn isLarge(len: usize, alignment: Alignment) bool {
    return len >= large and alignment.compare(.lte, block_alignment);
}

fn whole(block: *Block) []u8 {
    return @as([*]u8, @ptrCast(block))[0 .. header + block.len];
}

fn owner(memory: []u8) *Block {
    return @ptrCast(@alignCast(memory.ptr - header));
}

fn link(self: *SyntaxArena, raw: [*]u8, len: usize) [*]u8 {
    const block: *Block = @ptrCast(@alignCast(raw));
    block.* = .{ .previous = null, .next = self.blocks, .len = len };
    if (self.blocks) |first| first.previous = block;
    self.blocks = block;
    return raw + header;
}

fn unlink(self: *SyntaxArena, block: *Block) void {
    if (block.previous) |previous| previous.next = block.next else self.blocks = block.next;
    if (block.next) |next| next.previous = block.previous;
}

fn release(self: *SyntaxArena, block: *Block) void {
    self.unlink(block);
    self.arena.child_allocator.rawFree(whole(block), block_alignment, @returnAddress());
}

fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    const self: *SyntaxArena = @ptrCast(@alignCast(ctx));
    if (!isLarge(len, alignment)) return self.arena.allocator().rawAlloc(len, alignment, ra);
    const total = std.math.add(usize, len, header) catch return null;
    return self.link(self.arena.child_allocator.rawAlloc(total, block_alignment, ra) orelse return null, len);
}

/// The size of an allocation tells where it lives, so an extension must
/// not cross the boundary in place.
fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, len: usize, ra: usize) bool {
    const self: *SyntaxArena = @ptrCast(@alignCast(ctx));
    const was_large = isLarge(memory.len, alignment);
    if (was_large != isLarge(len, alignment)) return false;
    if (!was_large) return self.arena.allocator().rawResize(memory, alignment, len, ra);
    const block = owner(memory);
    const total = std.math.add(usize, len, header) catch return false;
    if (!self.arena.child_allocator.rawResize(whole(block), block_alignment, total, ra)) return false;
    block.len = len;
    return true;
}

fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, len: usize, ra: usize) ?[*]u8 {
    const self: *SyntaxArena = @ptrCast(@alignCast(ctx));
    const was_large = isLarge(memory.len, alignment);
    if (was_large != isLarge(len, alignment)) return null;
    if (!was_large) return self.arena.allocator().rawRemap(memory, alignment, len, ra);
    const block = owner(memory);
    const total = std.math.add(usize, len, header) catch return null;
    self.unlink(block);
    const moved = self.arena.child_allocator.rawRemap(whole(block), block_alignment, total, ra) orelse {
        _ = self.link(@ptrCast(block), block.len);
        return null;
    };
    return self.link(moved, len);
}

fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ra: usize) void {
    const self: *SyntaxArena = @ptrCast(@alignCast(ctx));
    if (isLarge(memory.len, alignment)) return self.release(owner(memory));
    self.arena.allocator().rawFree(memory, alignment, ra);
}

test "large blocks grow, shrink and are returned one by one" {
    // The testing allocator reports leaks and wrong sizes.
    var arena = SyntaxArena.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (0..2) |_| {
        var lists: [3]std.ArrayList(u32) = @splat(.empty);
        for (0..150_000) |i| for (&lists, 0..) |*list, k| try list.append(a, @intCast(i * k));
        for (lists, 0..) |list, k| {
            for (list.items, 0..) |item, i| try std.testing.expectEqual(i * k, item);
        }
        lists[1].clearAndFree(a);
        try std.testing.expect(arena.blocks != null);
        lists[2].shrinkAndFree(a, 10);
        try std.testing.expectEqual(18, lists[2].items[9]);
        try std.testing.expectEqual(149_999 * 0, lists[0].items[149_999]);
        const aligned = try a.alignedAlloc(u8, .fromByteUnits(4096), large);
        try std.testing.expect(std.mem.isAligned(@intFromPtr(aligned.ptr), 4096));
        var nested = std.heap.ArenaAllocator.init(a);
        for (0..200) |_| _ = try nested.allocator().alloc(u8, 5000);
        nested.deinit();
        arena.reset(4096);
        try std.testing.expect(arena.blocks == null);
    }
}

test "a failed extension leaves the block in place" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    var arena = SyntaxArena.init(failing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const first = try a.alloc(u8, large);
    @memset(first, 3);
    try std.testing.expect(a.remap(first, large * 2) == null);
    try std.testing.expect(!a.resize(first, large * 2));
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, a.realloc(first, large * 3));
    try std.testing.expectEqual(3, first[large - 1]);
    a.free(first);
    try std.testing.expect(arena.blocks == null);
}
