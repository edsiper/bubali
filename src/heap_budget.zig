//! Accounting for storage owned by the tracing heap. Pool slots and external
//! backing stores are charged explicitly. Variable-sized payloads use the
//! allocator below so capacity changes and shared owners have one lifetime.
//! GC work lists and the pages containing free slots use the parent directly.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const Budget = @This();

parent: Allocator,
limit: usize,
used: usize = 0,
next_gc: usize = 0,
denied: bool = false,

/// JS data stops short of the limit so that a program can still be compiled
/// and run once the heap is full, for example to drop what filled it.
fn reserve(b: *const Budget) usize {
    return @min(16 * 1024, b.limit / 64);
}

fn room(b: *const Budget) usize {
    return b.limit - b.reserve() -| b.used;
}

pub fn allocator(b: *Budget) Allocator {
    return .{ .ptr = b, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
}

/// The same storage and limit, including the part reserved for programs.
pub fn programAllocator(b: *Budget) Allocator {
    return .{ .ptr = b, .vtable = &.{ .alloc = allocProgram, .resize = resizeProgram, .remap = remapProgram, .free = free } };
}

pub fn check(b: *Budget, n: usize) Allocator.Error!void {
    return b.require(n, b.room());
}

fn require(b: *Budget, n: usize, available: usize) Allocator.Error!void {
    if (n > available) {
        b.denied = true;
        // The next safe boundary can collect temporaries from the failed
        // operation, even if a single large request caused the refusal.
        b.next_gc = 0;
        return error.OutOfMemory;
    }
}

pub fn charge(b: *Budget, n: usize) Allocator.Error!void {
    try b.check(n);
    b.used += n;
}

pub fn release(b: *Budget, n: usize) void {
    std.debug.assert(n <= b.used);
    b.used -= n;
}

// Collect at a safe boundary after using half of the remaining space.
// Never try to trace from inside an allocator or a partially built object.
pub fn schedule(b: *Budget) void {
    b.denied = false;
    b.next_gc = b.used + b.room() / 2;
}

fn alloc(ctx: *anyopaque, n: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    const b: *Budget = @ptrCast(@alignCast(ctx));
    return b.allocWithin(b.room(), n, alignment, ra);
}

fn allocProgram(ctx: *anyopaque, n: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    const b: *Budget = @ptrCast(@alignCast(ctx));
    return b.allocWithin(b.limit - b.used, n, alignment, ra);
}

fn allocWithin(b: *Budget, available: usize, n: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    b.require(n, available) catch return null;
    const p = b.parent.rawAlloc(n, alignment, ra) orelse return null;
    b.used += n;
    return p;
}

fn resize(ctx: *anyopaque, old: []u8, alignment: Alignment, n: usize, ra: usize) bool {
    const b: *Budget = @ptrCast(@alignCast(ctx));
    return b.resizeWithin(b.room(), old, alignment, n, ra);
}

fn resizeProgram(ctx: *anyopaque, old: []u8, alignment: Alignment, n: usize, ra: usize) bool {
    const b: *Budget = @ptrCast(@alignCast(ctx));
    return b.resizeWithin(b.limit - b.used, old, alignment, n, ra);
}

fn resizeWithin(b: *Budget, available: usize, old: []u8, alignment: Alignment, n: usize, ra: usize) bool {
    if (n -| old.len > available) return false;
    if (!b.parent.rawResize(old, alignment, n, ra)) return false;
    b.used = b.used - old.len + n;
    return true;
}

fn remap(ctx: *anyopaque, old: []u8, alignment: Alignment, n: usize, ra: usize) ?[*]u8 {
    const b: *Budget = @ptrCast(@alignCast(ctx));
    return b.remapWithin(b.room(), old, alignment, n, ra);
}

fn remapProgram(ctx: *anyopaque, old: []u8, alignment: Alignment, n: usize, ra: usize) ?[*]u8 {
    const b: *Budget = @ptrCast(@alignCast(ctx));
    return b.remapWithin(b.limit - b.used, old, alignment, n, ra);
}

fn remapWithin(b: *Budget, available: usize, old: []u8, alignment: Alignment, n: usize, ra: usize) ?[*]u8 {
    if (n -| old.len > available) return null;
    const p = b.parent.rawRemap(old, alignment, n, ra) orelse blk: {
        // A moving realloc also replaces the old extent. Charging both
        // extents can spuriously fail even when the result fits.
        const dest = b.parent.rawAlloc(n, alignment, ra) orelse return null;
        const len = @min(n, old.len);
        @memcpy(dest[0..len], old[0..len]);
        b.parent.rawFree(old, alignment, ra);
        break :blk dest;
    };
    b.used = b.used - old.len + n;
    return p;
}

fn free(ctx: *anyopaque, bytes: []u8, alignment: Alignment, ra: usize) void {
    const b: *Budget = @ptrCast(@alignCast(ctx));
    b.parent.rawFree(bytes, alignment, ra);
    b.release(bytes.len);
}
