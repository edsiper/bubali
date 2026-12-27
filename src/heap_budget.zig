//! Accounting for storage owned by the tracing heap. Pool slots and external
//! backing stores are charged explicitly. Variable-sized payloads use the
//! allocator below so capacity changes and shared owners have one lifetime.
//! GC work lists and the pages containing free slots use the parent directly.
//! Temporary storage for the parser, the compilers and native operations has
//! a separate count, but has to fit under the same limit.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const Group = @import("limits.zig").Group;
const Budget = @This();

parent: Allocator,
/// With a group, only the part of its allowance that this engine holds now.
limit: usize,
used: usize = 0,
working: usize = 0,
next_gc: usize = 0,
denied: bool = false,
group: ?*Group = null,
/// Bytes requested since the engine last converted them into fuel.
unpaid: usize = 0,

/// JS data stops short of the limit so that a program can still be compiled
/// and run once the heap is full, for example to drop what filled it.
fn reserve(b: *const Budget) usize {
    return @min(16 * 1024, (if (b.group) |g| g.total_memory else b.limit) / 64);
}

/// Temporary storage that is always available. Even a heap filled to its
/// limit can then run small operations, such as those that empty it.
const free_working = 256 * 1024;

fn held(b: *const Budget) usize {
    return b.used + (b.working -| free_working);
}

const Use = enum { data, program, working };

fn room(b: *const Budget, use: Use) usize {
    return b.limit -| (if (use == .data) b.reserve() else 0) -| b.held() + if (use == .working) free_working -| b.working else 0;
}

/// Share the unused part of this budget with other engines.
pub fn join(b: *Budget, g: *Group) void {
    b.group = g;
    g.giveMemory(b.limit -| b.held());
    b.limit = @min(b.limit, b.held());
}

/// Called once everything charged here has been released.
pub fn leave(b: *Budget) void {
    std.debug.assert(b.used == 0 and b.working == 0);
    if (b.group) |g| g.giveMemory(b.limit);
    b.limit = 0;
}

/// A failed operation can leave its temporary storage behind until the next
/// safepoint. Take one early if that would hold up the next compilation.
pub fn crowded(b: *const Budget) bool {
    return b.working > free_working and b.working > b.limit / 4;
}

/// Bytes an idle arena may keep for the next operation.
pub fn retained(b: *const Budget, most: usize) usize {
    return @min(most, (if (b.group) |g| g.total_memory else b.limit) / 128);
}

pub fn allocator(b: *Budget) Allocator {
    return .{ .ptr = b, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
}

/// The same storage and limit, including the part reserved for programs.
pub fn programAllocator(b: *Budget) Allocator {
    return .{ .ptr = b, .vtable = &.{ .alloc = allocProgram, .resize = resizeProgram, .remap = remapProgram, .free = free } };
}

/// Temporary storage. It dies with the operation, so it is not live heap.
pub fn workingAllocator(b: *Budget) Allocator {
    return .{ .ptr = b, .vtable = &.{ .alloc = allocWorking, .resize = resizeWorking, .remap = remapWorking, .free = freeWorking } };
}

pub fn check(b: *Budget, n: usize) Allocator.Error!void {
    return b.require(n, .data);
}

fn require(b: *Budget, n: usize, use: Use) Allocator.Error!void {
    if (n > b.room(use) and !b.extend(n, use)) {
        b.denied = true;
        // The next safe boundary can collect temporaries from the failed
        // operation, even if a single large request caused the refusal.
        b.next_gc = 0;
        return error.OutOfMemory;
    }
}

fn extend(b: *Budget, n: usize, use: Use) bool {
    const g = b.group orelse return false;
    // The reserve applies to the group. The part held here can be smaller.
    const other = if (use == .working) b.used else b.held() + (if (use == .data) b.reserve() else 0);
    const total = std.math.add(usize, other, if (use == .working) (b.working +| n) -| free_working else n) catch return false;
    const least = total -| b.limit;
    const got = g.takeMemory(least, @max(least, Group.memory_batch));
    b.limit += got;
    return got != 0 or least == 0;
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
    var available = b.room(.data);
    if (b.group) |g| {
        // Another engine may need what this collection released.
        if (available > 4 * Group.memory_batch) {
            const extra = available - Group.memory_batch;
            b.limit -= extra;
            g.giveMemory(extra);
        }
        available = b.room(.data) +| if (g.memory) |left| left.load(.monotonic) else 0;
    }
    b.next_gc = b.used + available / 2;
}

fn from(ctx: *anyopaque) *Budget {
    return @ptrCast(@alignCast(ctx));
}

fn count(b: *Budget, use: Use) *usize {
    return if (use == .working) &b.working else &b.used;
}

fn alloc(ctx: *anyopaque, n: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    return from(ctx).allocWithin(.data, n, alignment, ra);
}

fn allocProgram(ctx: *anyopaque, n: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    return from(ctx).allocWithin(.program, n, alignment, ra);
}

fn allocWorking(ctx: *anyopaque, n: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    return from(ctx).allocWithin(.working, n, alignment, ra);
}

fn allocWithin(b: *Budget, use: Use, n: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    b.require(n, use) catch return null;
    const p = b.parent.rawAlloc(n, alignment, ra) orelse return null;
    b.count(use).* += n;
    b.unpaid +|= n;
    return p;
}

fn resize(ctx: *anyopaque, old: []u8, alignment: Alignment, n: usize, ra: usize) bool {
    return from(ctx).resizeWithin(.data, old, alignment, n, ra);
}

fn resizeProgram(ctx: *anyopaque, old: []u8, alignment: Alignment, n: usize, ra: usize) bool {
    return from(ctx).resizeWithin(.program, old, alignment, n, ra);
}

fn resizeWorking(ctx: *anyopaque, old: []u8, alignment: Alignment, n: usize, ra: usize) bool {
    return from(ctx).resizeWithin(.working, old, alignment, n, ra);
}

fn fits(b: *Budget, use: Use, more: usize) bool {
    return more <= b.room(use) or b.extend(more, use);
}

fn resizeWithin(b: *Budget, use: Use, old: []u8, alignment: Alignment, n: usize, ra: usize) bool {
    if (!b.fits(use, n -| old.len)) return false;
    if (!b.parent.rawResize(old, alignment, n, ra)) return false;
    b.moved(use, old.len, n);
    return true;
}

fn moved(b: *Budget, use: Use, before: usize, after: usize) void {
    const total = b.count(use);
    total.* = total.* - before + after;
    b.unpaid +|= after -| before;
}

fn remap(ctx: *anyopaque, old: []u8, alignment: Alignment, n: usize, ra: usize) ?[*]u8 {
    return from(ctx).remapWithin(.data, old, alignment, n, ra);
}

fn remapProgram(ctx: *anyopaque, old: []u8, alignment: Alignment, n: usize, ra: usize) ?[*]u8 {
    return from(ctx).remapWithin(.program, old, alignment, n, ra);
}

fn remapWorking(ctx: *anyopaque, old: []u8, alignment: Alignment, n: usize, ra: usize) ?[*]u8 {
    return from(ctx).remapWithin(.working, old, alignment, n, ra);
}

fn remapWithin(b: *Budget, use: Use, old: []u8, alignment: Alignment, n: usize, ra: usize) ?[*]u8 {
    if (!b.fits(use, n -| old.len)) return null;
    const p = b.parent.rawRemap(old, alignment, n, ra) orelse blk: {
        // A moving realloc also replaces the old extent. Charging both
        // extents can spuriously fail even when the result fits.
        const dest = b.parent.rawAlloc(n, alignment, ra) orelse return null;
        const len = @min(n, old.len);
        @memcpy(dest[0..len], old[0..len]);
        b.parent.rawFree(old, alignment, ra);
        break :blk dest;
    };
    b.moved(use, old.len, n);
    return p;
}

fn free(ctx: *anyopaque, bytes: []u8, alignment: Alignment, ra: usize) void {
    const b = from(ctx);
    b.parent.rawFree(bytes, alignment, ra);
    b.release(bytes.len);
}

fn freeWorking(ctx: *anyopaque, bytes: []u8, alignment: Alignment, ra: usize) void {
    const b = from(ctx);
    b.parent.rawFree(bytes, alignment, ra);
    b.working -= bytes.len;
}
