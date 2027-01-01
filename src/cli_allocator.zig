//! Memory for the command-line VM. Its thread takes small blocks from slabs
//! of one power-of-two size each, without locks or atomic operations. All
//! slabs come from one address range, so comparing an address tells whether
//! a block belongs here. Other threads use the shared allocator and can also
//! release any block. The shell joins them before this allocator goes away.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const parent = if (builtin.is_test) std.testing.allocator else std.heap.smp_allocator;
const Cli = @This();

const Node = struct { next: ?*Node };
const first = std.math.log2(@sizeOf(Node));
const last = 15; // Up to 32 KiB per block.
const classes = last - first + 1;
const slab_bytes = 64 * 1024;
// Slabs become accessible in steps, which then need one call each.
const step = 16;
const Slab = struct {
    /// Free blocks. Valid only during a release.
    free: u32 = 0,
    /// The next slab without physical memory.
    idle: u32 = none,
    /// Log of the block size, or zero while no size uses the slab.
    class: u32 = 0,

    fn isEmpty(slab: Slab) bool {
        return slab.class != 0 and slab.free == slab_bytes / size(slab.class);
    }
};
const none = std.math.maxInt(u32);

// The system allocator maps and unmaps blocks of this size. Keep a few,
// which then hold a whole power of two. Most are working memory of the
// compilers. Before the heap or the slabs grow, which can raise the peak,
// all but a small part goes back to the system.
const first_large = 16;
const last_large = 20;
const kept_limit = 256 * 1024;
const growth_limit = 128 * 1024;
const Large = struct { blocks: [8][*]u8 = undefined, count: u8 = 0 };

threadlocal var token: u8 = 0;

owner: *u8,
lists: [classes]?*Node = @splat(null),
/// The part of the newest slab that was never handed out.
next: [classes]usize = @splat(0),
end: [classes]usize = @splat(0),
/// Blocks released by other threads.
remote: [classes]?*Node = @splat(null),
/// The table of slabs is at the start of the range, before the slabs.
slabs: [*]Slab = undefined,
base: usize = 0,
bytes: usize = 0,
used: u32 = 0,
ready: u32 = 0,
idle: u32 = none,
large: [last_large - first_large + 1]Large = @splat(.{}),
kept: usize = 0,

/// Without a range, for instance under a tight limit on address space, every
/// request goes to the shared allocator.
pub fn init() Cli {
    var self: Cli = .{ .owner = &token };
    if (builtin.os.tag != .linux or @sizeOf(usize) != 8 or std.heap.pageSize() > slab_bytes) return self;
    for ([_]usize{ 64 << 30, 4 << 30, 256 << 20 }) |bytes| if (self.reserveRange(bytes)) break;
    return self;
}

fn reserveRange(self: *Cli, bytes: usize) bool {
    const count = bytes / slab_bytes;
    const table = std.mem.alignForward(usize, count * @sizeOf(Slab), slab_bytes);
    const total = table + bytes + slab_bytes;
    const range = std.posix.mmap(null, total, .{}, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true }, -1, 0) catch return false;
    const start = std.mem.alignForward(usize, @intFromPtr(range.ptr), slab_bytes);
    // Unmap the ends so that the rest starts and stops at a slab.
    const head = start - @intFromPtr(range.ptr);
    if (head != 0) _ = linux.munmap(range.ptr, head);
    if (head != slab_bytes) _ = linux.munmap(@ptrFromInt(start + table + bytes), slab_bytes - head);
    if (linux.mprotect(@ptrFromInt(start), table, .{ .READ = true, .WRITE = true }) != 0) {
        _ = linux.munmap(@ptrFromInt(start), table + bytes);
        return false;
    }
    // A huge page would commit many slabs at the first write to one.
    _ = linux.madvise(@ptrFromInt(start), table + bytes, linux.MADV.NOHUGEPAGE);
    self.slabs = @ptrFromInt(start);
    self.base = start + table;
    self.bytes = bytes;
    return true;
}

pub fn allocator(self: *Cli) Allocator {
    return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
}

// A block on a free list holds the link. Every block has the alignment of
// its class, so a later caller can ask for a stricter one.
inline fn class(len: usize, alignment: Alignment) usize {
    return @max(first, @bitSizeOf(usize) - @clz(len - 1), @backingInt(alignment));
}

inline fn size(i: usize) usize {
    return @as(usize, 1) << @intCast(i);
}

inline fn owns(self: *const Cli, address: usize) bool {
    return address -% self.base < self.bytes;
}

// The number of bytes that the parent holds for a block above the slabs.
fn whole(i: usize, len: usize, alignment: Alignment) usize {
    return if (keepable(i, alignment)) size(i) else len;
}

// Ask for a page boundary in all cases, since a kept block can serve a
// stricter request than its first.
fn strict(alignment: Alignment) Alignment {
    return alignment.max(.fromByteUnits(4096));
}

fn keepable(i: usize, alignment: Alignment) bool {
    return i >= first_large and i <= last_large and @backingInt(alignment) <= 12;
}

fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    const self: *Cli = @ptrCast(@alignCast(ctx));
    const i = class(len, alignment);
    if (i > last) return self.allocLarge(i, len, alignment, ra);
    const n = size(i);
    if (self.owner != &token) return parent.rawAlloc(n, .fromByteUnits(n), ra);
    const k = i - first;
    if (self.lists[k]) |node| {
        self.lists[k] = node.next;
        return @ptrCast(node);
    }
    const at = self.next[k];
    if (at != self.end[k]) {
        self.next[k] = at + n;
        return @ptrFromInt(at);
    }
    return self.refill(k, n) orelse parent.rawAlloc(n, .fromByteUnits(n), ra);
}

noinline fn refill(self: *Cli, k: usize, n: usize) ?[*]u8 {
    if (@atomicLoad(?*Node, &self.remote[k], .monotonic) != null) {
        const node = @atomicRmw(?*Node, &self.remote[k], .Xchg, null, .acquire).?;
        self.lists[k] = node.next;
        return @ptrCast(node);
    }
    const index = self.takeSlab() orelse return null;
    self.slabs[index] = .{ .class = @intCast(k + first) };
    const at = self.base + @as(usize, index) * slab_bytes;
    self.next[k] = at + n;
    self.end[k] = at + slab_bytes;
    return @ptrFromInt(at);
}

fn takeSlab(self: *Cli) ?u32 {
    if (self.idle != none) {
        const index = self.idle;
        self.idle = self.slabs[index].idle;
        return index;
    }
    if (self.used == self.ready) {
        if (@as(usize, self.ready) * slab_bytes >= self.bytes) return null;
        const at = self.base + @as(usize, self.ready) * slab_bytes;
        if (linux.mprotect(@ptrFromInt(at), step * slab_bytes, .{ .READ = true, .WRITE = true }) != 0) return null;
        self.ready += step;
    }
    self.used += 1;
    self.releaseLarge(growth_limit);
    return self.used - 1;
}

noinline fn allocLarge(self: *Cli, i: usize, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    if (self.owner == &token and keepable(i, alignment)) {
        const kept = &self.large[i - first_large];
        if (kept.count != 0) {
            kept.count -= 1;
            self.kept -= size(i);
            return kept.blocks[kept.count];
        }
    }
    if (self.owner == &token and !keepable(i, alignment)) self.releaseLarge(growth_limit);
    return parent.rawAlloc(whole(i, len, alignment), strict(alignment), ra);
}

fn resize(_: *anyopaque, memory: []u8, alignment: Alignment, len: usize, ra: usize) bool {
    const i = class(memory.len, alignment);
    const j = class(len, alignment);
    if (i <= last or j <= last) return i == j;
    const before = whole(i, memory.len, alignment);
    const after = whole(j, len, alignment);
    if (before != after) return parent.rawResize(memory.ptr[0..before], strict(alignment), after, ra);
    shrink(memory, len);
    return true;
}

// A block that is rounded up keeps its address range. Return the pages past
// the new end, as the system allocator would.
fn shrink(memory: []u8, len: usize) void {
    if (builtin.os.tag != .linux or len >= memory.len) return;
    const page = std.heap.pageSize();
    const start = std.mem.alignForward(usize, @intFromPtr(memory.ptr) + len, page);
    const end = std.mem.alignForward(usize, @intFromPtr(memory.ptr) + memory.len, page);
    if (start < end) _ = linux.madvise(@ptrFromInt(start), end - start, linux.MADV.DONTNEED);
}

fn remap(_: *anyopaque, memory: []u8, alignment: Alignment, len: usize, ra: usize) ?[*]u8 {
    const i = class(memory.len, alignment);
    const j = class(len, alignment);
    if (i <= last or j <= last) return if (i == j) memory.ptr else null;
    const before = whole(i, memory.len, alignment);
    const after = whole(j, len, alignment);
    if (before != after) return parent.rawRemap(memory.ptr[0..before], strict(alignment), after, ra);
    shrink(memory, len);
    return memory.ptr;
}

fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ra: usize) void {
    const self: *Cli = @ptrCast(@alignCast(ctx));
    const i = class(memory.len, alignment);
    if (i > last) return self.freeLarge(i, memory, alignment, ra);
    if (!self.owns(@intFromPtr(memory.ptr))) {
        const n = size(i);
        return parent.rawFree(memory.ptr[0..n], .fromByteUnits(n), ra);
    }
    const node: *Node = @ptrCast(@alignCast(memory.ptr));
    const k = i - first;
    if (self.owner == &token) {
        node.next = self.lists[k];
        self.lists[k] = node;
        return;
    }
    var head = @atomicLoad(?*Node, &self.remote[k], .monotonic);
    while (true) {
        node.next = head;
        head = @cmpxchgWeak(?*Node, &self.remote[k], head, node, .release, .monotonic) orelse return;
    }
}

noinline fn freeLarge(self: *Cli, i: usize, memory: []u8, alignment: Alignment, ra: usize) void {
    if (self.owner == &token and keepable(i, alignment)) {
        const kept = &self.large[i - first_large];
        if (kept.count < kept.blocks.len and self.kept + size(i) <= kept_limit) {
            kept.blocks[kept.count] = memory.ptr;
            kept.count += 1;
            self.kept += size(i);
            return;
        }
    }
    parent.rawFree(memory.ptr[0..whole(i, memory.len, alignment)], strict(alignment), ra);
}

/// Return the memory of empty slabs and kept blocks to the system. Any size can use their
/// addresses again. This reads every free block, so call it rarely.
pub fn release(context: *anyopaque) void {
    const self: *Cli = @ptrCast(@alignCast(context));
    std.debug.assert(self.owner == &token);
    self.releaseLarge(0);
    for (self.slabs[0..self.used]) |*slab| slab.free = 0;
    for (&self.lists, &self.remote) |*list, *remote| {
        if (@atomicRmw(?*Node, remote, .Xchg, null, .acquire)) |head| {
            var tail = head;
            while (tail.next) |node| tail = node;
            tail.next = list.*;
            list.* = head;
        }
        var node = list.*;
        while (node) |block| : (node = block.next) self.slabOf(@intFromPtr(block)).free += 1;
    }
    // The part of the newest slab that was never handed out is free as well.
    for (self.next, self.end, first..) |next, end, i| {
        if (end != 0) self.slabOf(end - 1).free += @intCast((end - next) / size(i));
    }
    var empty: usize = 0;
    for (self.slabs[0..self.used]) |slab| empty += @intFromBool(slab.isEmpty());
    // Avoid system calls for amounts that hardly change the footprint.
    if (empty < 4) return;
    for (&self.lists, &self.next, &self.end) |*list, *next, *end| {
        var link: *?*Node = list;
        while (link.*) |block| {
            if (self.slabOf(@intFromPtr(block)).isEmpty()) link.* = block.next else link = &block.next;
        }
        if (end.* != 0 and self.slabOf(end.* - 1).isEmpty()) {
            next.* = 0;
            end.* = 0;
        }
    }
    // Put the lowest address first on the list of idle slabs.
    var stop = self.used;
    while (stop != 0) {
        var start = stop;
        while (start != 0 and self.slabs[start - 1].isEmpty()) {
            start -= 1;
            self.slabs[start] = .{ .idle = self.idle };
            self.idle = start;
        }
        if (start == stop) {
            stop -= 1;
            continue;
        }
        const at = self.base + @as(usize, start) * slab_bytes;
        _ = linux.madvise(@ptrFromInt(at), (stop - start) * slab_bytes, linux.MADV.DONTNEED);
        stop = start;
    }
}

inline fn slabOf(self: *const Cli, address: usize) *Slab {
    return &self.slabs[(address - self.base) / slab_bytes];
}

fn releaseLarge(self: *Cli, limit: usize) void {
    var i: usize = last_large;
    while (self.kept > limit) {
        const kept = &self.large[i - first_large];
        if (kept.count == 0) {
            i -= 1;
            continue;
        }
        kept.count -= 1;
        self.kept -= size(i);
        parent.rawFree(kept.blocks[kept.count][0..size(i)], strict(.@"1"), @returnAddress());
    }
}

pub fn deinit(self: *Cli) void {
    std.debug.assert(self.owner == &token);
    self.releaseLarge(0);
    if (self.bytes != 0) {
        const start = @intFromPtr(self.slabs);
        _ = linux.munmap(@ptrFromInt(start), self.base + self.bytes - start);
    }
    self.* = undefined;
}

test "blocks keep their size, alignment and contents" {
    var cli = init();
    defer cli.deinit();
    const a = cli.allocator();
    const values = try a.alloc(u8, 43);
    const address = @intFromPtr(values.ptr);
    try std.testing.expect(a.resize(values, 54));
    const resized = values.ptr[0..54];
    try std.testing.expect(!a.resize(resized, 65));
    a.free(resized);
    // The same block can satisfy a stricter request.
    const aligned = try a.alignedAlloc(u8, .fromByteUnits(64), 1);
    defer a.free(aligned);
    try std.testing.expectEqual(address, @intFromPtr(aligned.ptr));
    var block = try a.alloc(u8, 12);
    defer a.free(block);
    try std.testing.expect(a.remap(block, 32) == null);
    const old = block.ptr;
    block = a.remap(block, 15).?;
    try std.testing.expectEqual(old, block.ptr);
    for ([_]usize{ 1, 8, 4096, 32768, 65536 }) |alignment| {
        inline for (.{ 17, 33000, 70000, 1 << 20, 3 << 20 }) |len| {
            const raw = a.rawAlloc(len, .fromByteUnits(alignment), 0).?;
            try std.testing.expect(std.mem.isAligned(@intFromPtr(raw), alignment));
            @memset(raw[0..len], 5);
            a.rawFree(raw[0..len], .fromByteUnits(alignment), 0);
        }
    }
    var list: std.ArrayList(u32) = .empty;
    defer list.deinit(a);
    for (0..600_000) |i| try list.append(a, @intCast(i));
    for (list.items, 0..) |v, i| try std.testing.expectEqual(i, v);
}

test "a limited number of large blocks stays mapped until the heap grows" {
    var cli = init();
    defer cli.deinit();
    const a = cli.allocator();
    var blocks: [12][]u8 = undefined;
    for (&blocks) |*block| block.* = try a.alloc(u8, 100_000);
    for (blocks) |block| a.free(block);
    try std.testing.expectEqual(kept_limit, cli.kept);
    const again = try a.alloc(u8, 130_000);
    try std.testing.expectEqual(kept_limit - size(17), cli.kept);
    try std.testing.expectEqual(blocks[1].ptr, again.ptr);
    a.free(again);
    try std.testing.expectEqual(kept_limit, cli.kept);
    // Pages of the heap ask for more than the alignment of a page.
    const pages = try a.alignedAlloc(u8, .fromByteUnits(32768), 1 << 20);
    defer a.free(pages);
    try std.testing.expectEqual(growth_limit, cli.kept);
    release(&cli);
    try std.testing.expectEqual(0, cli.kept);
}

test "shrinking a rounded block returns its tail to the system" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var cli = init();
    defer cli.deinit();
    const a = cli.allocator();
    var block = try a.alloc(u8, 2 * slab_bytes);
    defer a.free(block);
    @memset(block, 3);
    try std.testing.expect(resident(@intFromPtr(block.ptr) + slab_bytes) != 0);
    try std.testing.expect(a.resize(block, slab_bytes + 1));
    block = block[0 .. slab_bytes + 1];
    try std.testing.expect(resident(@intFromPtr(block.ptr) + slab_bytes) <= 1);
    for (block) |byte| try std.testing.expectEqual(3, byte);
    try std.testing.expect(a.resize(block, 2 * slab_bytes));
    block.len = 2 * slab_bytes;
    @memset(block, 4);
    block = a.remap(block, slab_bytes + 9).?;
    for (block) |byte| try std.testing.expectEqual(4, byte);
}

// Count the resident pages of a slab.
fn resident(address: usize) usize {
    var pages: [slab_bytes / 4096]u8 = undefined;
    std.debug.assert(linux.mincore(@ptrFromInt(address), slab_bytes, &pages) == 0);
    var n: usize = 0;
    for (pages[0 .. slab_bytes / std.heap.pageSize()]) |page| n += page & 1;
    return n;
}

test "empty slabs return to the system and serve another size" {
    var cli = init();
    defer cli.deinit();
    if (cli.bytes == 0) return error.SkipZigTest;
    const a = cli.allocator();
    var small: [20_000]*[48]u8 = undefined;
    for (&small, 0..) |*slot, i| {
        slot.* = try a.create([48]u8);
        @memset(slot.*, @truncate(i));
    }
    const slabs = cli.used;
    const kept: usize = 7_000;
    for (small, 0..) |block, i| if (i != kept) a.destroy(block);
    const empty = std.mem.alignBackward(usize, @intFromPtr(small[2000]), slab_bytes);
    try std.testing.expect(resident(empty) != 0);
    release(&cli);
    // Only the slab with the remaining block keeps its memory.
    try std.testing.expectEqual(0, resident(empty));
    for (small[kept]) |byte| try std.testing.expectEqual(@as(u8, @truncate(kept)), byte);
    var idle: usize = 0;
    var at = cli.idle;
    while (at != none) : (at = cli.slabs[at].idle) idle += 1;
    try std.testing.expectEqual(slabs - 1, idle);
    // Other sizes reuse the addresses without growing the range.
    var other: [60][]u8 = undefined;
    for (&other, 0..) |*slot, i| {
        slot.* = try a.alloc(u8, 9000);
        @memset(slot.*, @truncate(i));
    }
    try std.testing.expectEqual(slabs, cli.used);
    for (other, 0..) |block, i| {
        for (block) |byte| try std.testing.expectEqual(@as(u8, @truncate(i)), byte);
        a.free(block);
    }
    for (&small, 0..) |*slot, i| if (i != kept) {
        slot.* = try a.create([48]u8);
        try std.testing.expect(slot.* != small[kept]);
    };
    for (small) |block| a.destroy(block);
    release(&cli);
}

test "random requests never overlap across releases" {
    var cli = init();
    defer cli.deinit();
    const a = cli.allocator();
    var random = std.Random.DefaultPrng.init(91);
    const r = random.random();
    var live: [700][]u8 = @splat(&.{});
    var tags: [live.len]u8 = undefined;
    for (0..60_000) |round| {
        const i = r.uintLessThan(usize, live.len);
        for (live[i]) |byte| try std.testing.expectEqual(tags[i], byte);
        if (live[i].len != 0) a.free(live[i]);
        const phase = round / 10_000 % 2 == 0;
        const len = if (phase) r.uintLessThan(usize, 300) else if (r.uintLessThan(u8, 20) == 0) r.uintLessThan(usize, 9000) else 0;
        live[i] = try a.alloc(u8, len);
        tags[i] = @truncate(round);
        @memset(live[i], tags[i]);
        if (round % 5000 == 0) release(&cli);
    }
    for (live) |block| a.free(block);
}

test "other threads can allocate and release blocks" {
    if (builtin.single_threaded) return;
    var cli = init();
    defer cli.deinit();
    const a = cli.allocator();
    var mine: [3000][]u8 = undefined;
    for (&mine) |*block| block.* = try a.alloc(u8, 68);
    var theirs: [300][]u8 = undefined;
    const Job = struct {
        fn run(other: Allocator, blocks: [][]u8, out: [][]u8) void {
            for (blocks) |block| other.free(block);
            for (out, 0..) |*block, i| block.* = other.alloc(u8, 20 + i * 300) catch unreachable;
        }
    };
    const thread = try std.Thread.spawn(.{}, Job.run, .{ a, &mine, &theirs });
    thread.join();
    const used = cli.used;
    // The blocks came back to this thread, either for reuse or release.
    for (mine[0..1500]) |*block| block.* = try a.alloc(u8, 68);
    try std.testing.expectEqual(used, cli.used);
    for (mine[0..1500]) |block| a.free(block);
    for (theirs) |block| {
        if (block.len <= size(last)) try std.testing.expect(!cli.owns(@intFromPtr(block.ptr)));
        a.free(block);
    }
    release(&cli);
}

test "every request still succeeds without an address range" {
    var cli = Cli{ .owner = &token };
    defer cli.deinit();
    const a = cli.allocator();
    for ([_]usize{ 1, 100, 32768, 40_000, 1 << 21 }) |len| {
        const block = try a.alloc(u8, len);
        @memset(block, 1);
        a.free(block);
    }
    release(&cli);
}
