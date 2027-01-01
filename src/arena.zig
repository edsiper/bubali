//! An arena for one thread. The standard arena supports concurrent use, so
//! each allocation there performs locked instructions. An engine and its
//! compilers run on a single thread. Growth and retention match the
//! standard arena.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const Arena = @This();

child_allocator: Allocator,
state: State,

pub const State = struct {
    current: ?*Node = null,

    pub const init: State = .{};

    pub fn promote(state: State, child: Allocator) Arena {
        return .{ .child_allocator = child, .state = state };
    }
};

const Node = struct {
    previous: ?*Node,
    /// Size of the block including this header.
    size: usize,
    /// Offset of the free space from the start of the block.
    used: usize,

    fn block(node: *Node) []u8 {
        return @as([*]u8, @ptrCast(node))[0..node.size];
    }
};

pub const Reset = union(enum) { free_all, retain_capacity, retain_with_limit: usize };

pub fn init(child: Allocator) Arena {
    return State.init.promote(child);
}

pub fn deinit(arena: Arena) void {
    var next = arena.state.current;
    while (next) |node| {
        next = node.previous;
        arena.child_allocator.rawFree(node.block(), .of(Node), @returnAddress());
    }
}

pub fn allocator(arena: *Arena) Allocator {
    return .{ .ptr = arena, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
}

/// Bytes available in all blocks without their headers.
pub fn queryCapacity(arena: Arena) usize {
    var total: usize = 0;
    var next = arena.state.current;
    while (next) |node| : (next = node.previous) total += node.size - @sizeOf(Node);
    return total;
}

/// Invalidates every allocation and keeps one block for the capacity used so
/// far. Returns false if that block could not be allocated. The arena is
/// then empty and remains usable.
pub fn reset(arena: *Arena, mode: Reset) bool {
    const keep = switch (mode) {
        .free_all => 0,
        .retain_capacity => arena.queryCapacity(),
        .retain_with_limit => |limit| @min(limit, arena.queryCapacity()),
    };
    if (keep == 0) {
        arena.deinit();
        arena.state = .init;
        return true;
    }
    const size = @sizeOf(Node) + keep;
    const newest = arena.state.current.?;
    if (newest.previous == null and newest.size == size) {
        newest.used = @sizeOf(Node);
        return true;
    }
    // The first block is the last one in the list.
    var node = newest;
    while (node.previous) |previous| {
        arena.child_allocator.rawFree(node.block(), .of(Node), @returnAddress());
        node = previous;
    }
    arena.state.current = node;
    node.used = @sizeOf(Node);
    if (node.size == size) return true;
    if (arena.child_allocator.rawResize(node.block(), .of(Node), size, @returnAddress())) {
        node.size = size;
        return true;
    }
    arena.child_allocator.rawFree(node.block(), .of(Node), @returnAddress());
    arena.state.current = null;
    const raw = arena.child_allocator.rawAlloc(size, .of(Node), @returnAddress()) orelse return false;
    const fresh: *Node = @ptrCast(@alignCast(raw));
    fresh.* = .{ .previous = null, .size = size, .used = @sizeOf(Node) };
    arena.state.current = fresh;
    return true;
}

fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, _: usize) ?[*]u8 {
    const arena: *Arena = @ptrCast(@alignCast(ctx));
    if (arena.state.current) |node| {
        const base = @intFromPtr(node);
        const at = alignment.forward(base + node.used) - base;
        if (at <= node.size and len <= node.size - at) {
            node.used = at + len;
            return @as([*]u8, @ptrCast(node)) + at;
        }
    }
    return arena.grow(len, alignment);
}

noinline fn grow(arena: *Arena, len: usize, alignment: Alignment) ?[*]u8 {
    const overhead = @sizeOf(Node) + alignment.toByteUnits() + 16;
    var previous: usize = 0;
    if (arena.state.current) |node| {
        previous = node.size - @sizeOf(Node);
        const base = @intFromPtr(node);
        const at = alignment.forward(base + node.used) - base;
        const size = std.math.add(usize, at, len) catch return null;
        if (arena.child_allocator.rawResize(node.block(), .of(Node), size, @returnAddress())) {
            node.size = size;
            node.used = size;
            return @as([*]u8, @ptrCast(node)) + at;
        }
    }
    const minimum = std.math.add(usize, len, previous + overhead) catch return null;
    const size = std.math.add(usize, minimum, minimum / 2) catch return null;
    const raw = arena.child_allocator.rawAlloc(size, .of(Node), @returnAddress()) orelse return null;
    const node: *Node = @ptrCast(@alignCast(raw));
    const at = alignment.forward(@intFromPtr(raw) + @sizeOf(Node)) - @intFromPtr(raw);
    node.* = .{ .previous = arena.state.current, .size = size, .used = at + len };
    arena.state.current = node;
    return raw + at;
}

fn resize(ctx: *anyopaque, memory: []u8, _: Alignment, len: usize, _: usize) bool {
    const arena: *Arena = @ptrCast(@alignCast(ctx));
    const node = arena.state.current.?;
    const start = @intFromPtr(memory.ptr) -% @intFromPtr(node);
    // Only the most recent allocation can grow.
    if (start +% memory.len != node.used) return len <= memory.len;
    if (len > node.size - start) return false;
    node.used = start + len;
    return true;
}

fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, len: usize, ra: usize) ?[*]u8 {
    return if (resize(ctx, memory, alignment, len, ra)) memory.ptr else null;
}

fn free(ctx: *anyopaque, memory: []u8, _: Alignment, _: usize) void {
    const arena: *Arena = @ptrCast(@alignCast(ctx));
    const node = arena.state.current.?;
    const start = @intFromPtr(memory.ptr) -% @intFromPtr(node);
    if (start +% memory.len == node.used) node.used = start;
}

test "a single-thread arena aligns, extends and reclaims the last allocation" {
    var arena = Arena.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = try a.alloc(u8, 3);
    @memset(first, 7);
    const wide = try a.alignedAlloc(u8, .fromByteUnits(256), 5);
    try std.testing.expect(std.mem.isAligned(@intFromPtr(wide.ptr), 256));
    try std.testing.expect(!a.resize(first, 4));
    try std.testing.expect(a.resize(wide, 2));
    const next = try a.alloc(u8, 1);
    try std.testing.expectEqual(@intFromPtr(wide.ptr) + 2, @intFromPtr(next.ptr));
    a.free(next);
    try std.testing.expectEqual(next.ptr, (try a.alloc(u8, 1)).ptr);
    var list: std.ArrayList(usize) = .empty;
    for (0..20_000) |i| {
        try list.append(a, i);
        if (i % 97 == 0) _ = try a.alloc(u8, i % 61 + 1);
    }
    for (list.items, 0..) |value, i| try std.testing.expectEqual(i, value);
    try std.testing.expectEqualSlices(u8, &.{ 7, 7, 7 }, first);
}

test "resetting a single-thread arena bounds its retained block" {
    var arena = Arena.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]usize{ 4096, 64, 1 << 20 }) |limit| {
        for (1..60) |i| @memset(try a.alloc(u8, i * 37), 1);
        try std.testing.expect(arena.reset(.{ .retain_with_limit = limit }));
        try std.testing.expect(arena.queryCapacity() <= limit);
        try std.testing.expect(arena.state.current.?.previous == null);
    }
    try std.testing.expect(arena.reset(.retain_capacity));
    try std.testing.expect(arena.reset(.free_all));
    try std.testing.expectEqual(0, arena.queryCapacity());
}

test "a single-thread arena survives failed growth and a failed reset" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    var arena = Arena.init(failing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const kept = try a.alloc(u8, 10);
    @memset(kept, 9);
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 10_000));
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, std.math.maxInt(usize) - 8));
    try std.testing.expectEqual(9, kept[9]);
    try std.testing.expect(!arena.reset(.{ .retain_with_limit = 20 }));
    try std.testing.expectEqual(0, arena.queryCapacity());
    failing.fail_index = std.math.maxInt(usize);
    _ = try a.alloc(u8, 10);
}
