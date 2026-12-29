//! Reuse small, frequently allocated blocks on the command-line VM's
//! thread. The shared allocator can otherwise put successive batches
//! in different CPU queues. Workers can release transferred buffers.
//! Only the owner uses the cache and the shell joins workers before
//! this allocator goes away.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const parent = if (@import("builtin").is_test) std.testing.allocator else std.heap.smp_allocator;
const Cache = @This();

const Node = struct { next: ?*Node };
const first = std.math.log2(@sizeOf(Node));
const last = 14; // Up to 16 KiB per block.
const limit = 64 * 1024;
threadlocal var token: u8 = 0;

owner: *u8,
lists: [last - first + 1]?*Node = @splat(null),
retained: usize = 0,

pub fn init() Cache {
    return .{ .owner = &token };
}

pub fn allocator(self: *Cache) Allocator {
    return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
}

fn class(len: usize, alignment: Alignment) usize {
    // The free list occupies the block while cached. Request the full
    // class alignment so a later caller can use a stricter alignment.
    return @max(first, @bitSizeOf(usize) - @clz(len - 1), @backingInt(alignment));
}

fn size(i: usize) usize {
    return @as(usize, 1) << @intCast(i);
}

fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    const self: *Cache = @ptrCast(@alignCast(ctx));
    const i = class(len, alignment);
    if (i > last) return parent.rawAlloc(len, alignment, ra);
    const n = size(i);
    if (self.owner == &token) {
        const head = &self.lists[i - first];
        if (head.*) |node| {
            head.* = node.next;
            self.retained -= n;
            return @ptrCast(node);
        }
    }
    return parent.rawAlloc(n, .fromByteUnits(n), ra);
}

fn resize(_: *anyopaque, bytes: []u8, alignment: Alignment, len: usize, ra: usize) bool {
    const i = class(bytes.len, alignment);
    const j = class(len, alignment);
    if (i > last) return j > last and parent.rawResize(bytes, alignment, len, ra);
    return i == j;
}

fn remap(_: *anyopaque, bytes: []u8, alignment: Alignment, len: usize, ra: usize) ?[*]u8 {
    const i = class(bytes.len, alignment);
    const j = class(len, alignment);
    if (i > last) return if (j > last) parent.rawRemap(bytes, alignment, len, ra) else null;
    return if (i == j) bytes.ptr else null;
}

fn free(ctx: *anyopaque, bytes: []u8, alignment: Alignment, ra: usize) void {
    const self: *Cache = @ptrCast(@alignCast(ctx));
    const i = class(bytes.len, alignment);
    if (i > last) return parent.rawFree(bytes, alignment, ra);
    const n = size(i);
    if (self.owner == &token and self.retained + n <= limit) {
        const head = &self.lists[i - first];
        const node: *Node = @ptrCast(@alignCast(bytes.ptr));
        node.* = .{ .next = head.* };
        head.* = node;
        self.retained += n;
        return;
    }
    parent.rawFree(bytes.ptr[0..n], .fromByteUnits(n), ra);
}

pub fn deinit(self: *Cache) void {
    std.debug.assert(self.owner == &token);
    for (&self.lists, first..) |*head, i| {
        const n = size(i);
        while (head.*) |node| {
            head.* = node.next;
            const ptr: [*]u8 = @ptrCast(node);
            parent.rawFree(ptr[0..n], .fromByteUnits(n), @returnAddress());
        }
    }
    self.* = undefined;
}

test "CLI block reuse preserves the requested alignment and class on resize" {
    var cache = init();
    defer cache.deinit();
    const a = cache.allocator();
    const values = try a.alloc(u8, 43);
    const addr = @intFromPtr(values.ptr);
    try std.testing.expect(a.resize(values, 54));
    const resized = values.ptr[0..54];
    try std.testing.expect(!a.resize(resized, 65));
    a.free(resized);
    try std.testing.expectEqual(64, cache.retained);
    const aligned = try a.alignedAlloc(u8, .fromByteUnits(64), 1);
    defer a.free(aligned);
    try std.testing.expectEqual(addr, @intFromPtr(aligned.ptr));
    try std.testing.expectEqual(0, cache.retained);
    var block = try a.alloc(u8, 12);
    defer a.free(block);
    try std.testing.expect(a.remap(block, 32) == null);
    const old = block.ptr;
    block = a.remap(block, 15).?;
    try std.testing.expectEqual(old, block.ptr);
    const large_alignment = try a.alignedAlloc(u8, .fromByteUnits(32768), 17);
    a.free(large_alignment);
    try std.testing.expectEqual(0, cache.retained);
}

test "the CLI cache bounds retained bytes and releases shared buffers on other threads" {
    const n = comptime size(last);
    var cache = init();
    defer cache.deinit();
    const a = cache.allocator();
    const shared = try a.alloc(u8, 68);
    if (comptime @import("builtin").single_threaded) {
        a.free(shared);
    } else {
        const Job = struct {
            fn release(alloc_: Allocator, bytes: []u8) void {
                alloc_.free(bytes);
            }
        };
        const thread = std.Thread.spawn(.{}, Job.release, .{ a, shared }) catch |err| {
            a.free(shared);
            return err;
        };
        thread.join();
        try std.testing.expectEqual(0, cache.retained);
    }
    var blocks: [limit / n + 2][]u8 = undefined;
    for (&blocks) |*block| block.* = try a.alloc(u8, n);
    for (blocks) |block| a.free(block);
    try std.testing.expect(cache.retained <= limit and cache.retained > limit - n);
    const kept = cache.retained;
    const large = try a.alloc(u8, n + 1);
    try std.testing.expect(!a.resize(large, n));
    a.free(large);
    try std.testing.expectEqual(kept, cache.retained);
}
