//! Fixed-size allocation for the non-moving heap. Each aligned page has a
//! bump cursor and its own recycled slots. Full pages need no list links.
//! Each size keeps one empty page. The others return to a cache shared by
//! all sizes, which can give their physical memory back to the system.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const page_bytes = 32 * 1024;

/// Empty pages, most recently used last. Ownership stays with the engine so
/// the embedding allocator never observes a partially released allocation.
/// Reclaiming physical memory is advisory and leaves the addresses usable.
pub const Pages = struct {
    pub const Block = [page_bytes]u8;
    const Slot = *align(page_bytes) Block;
    a: Allocator,
    idle: std.ArrayList(Slot) = .empty,
    /// Pages come from progressively larger blocks. An aligned request to
    /// the system for each page costs several calls and a separate mapping.
    /// The tail of the newest block has not been touched.
    blocks: std.ArrayList([]align(page_bytes) u8) = .empty,
    fresh: []align(page_bytes) u8 = &.{},
    /// Every page obtained from the allocator, in use or idle.
    total: usize = 0,
    /// Ask for transparent huge pages once the heap is large. Only for
    /// hosts that permit this advice: the sandbox filter does not.
    huge: bool = false,
    /// The first pages in the list no longer have physical memory.
    released: usize = 0,
    /// The fewest idle resident pages at any time in the current window of
    /// major collections. No allocation phase in it needed these.
    low: usize = 0,
    cycles: u8 = 0,
    /// Lets the host's allocator give back memory on the same occasions.
    host: ?Host = null,

    pub const Host = struct { context: *anyopaque, release: *const fn (*anyopaque) void };

    /// Programs often repeat phases that last several collections. Faulting
    /// pages back in costs more than allocating from them, so a busy program
    /// only gives up memory after a long run without using it.
    const window = 16;
    const max_block = 32;
    const large_heap = 16 * 1024 * 1024 / page_bytes;
    const huge_page = 2 * 1024 * 1024;

    fn take(self: *Pages) !Slot {
        if (self.idle.pop()) |page| {
            self.released = @min(self.released, self.idle.items.len);
            self.low = @min(self.low, self.resident());
            return page;
        }
        // Returning any page must succeed during a sweep.
        try self.idle.ensureTotalCapacity(self.a, self.total + 1);
        if (self.fresh.len == 0) try self.grow();
        const page = self.fresh[0..page_bytes];
        self.fresh = @alignCast(self.fresh[page_bytes..]);
        self.total += 1;
        return page;
    }

    // At most double the heap, up to 1 MiB at a time. A host with little
    // memory left can still satisfy a request for a single page.
    noinline fn grow(self: *Pages) !void {
        try self.blocks.ensureUnusedCapacity(self.a, 1);
        if (builtin.os.tag == .linux and self.huge and self.total >= large_heap) {
            if (self.a.alignedAlloc(u8, .fromByteUnits(huge_page), huge_page)) |block| {
                // Advice only. The kernel can still use ordinary pages.
                _ = std.os.linux.madvise(block.ptr, block.len, std.os.linux.MADV.HUGEPAGE);
                self.blocks.appendAssumeCapacity(@alignCast(block));
                self.fresh = @alignCast(block);
                return;
            } else |_| {}
        }
        const count = std.math.clamp(self.total, 1, max_block);
        const alignment = comptime std.mem.Alignment.fromByteUnits(page_bytes);
        const block = self.a.alignedAlloc(u8, alignment, count * page_bytes) catch |err| retry: {
            if (count == 1) return err;
            break :retry try self.a.alignedAlloc(u8, alignment, page_bytes);
        };
        self.blocks.appendAssumeCapacity(block);
        self.fresh = block;
    }

    fn give(self: *Pages, page: Slot) void {
        self.idle.appendAssumeCapacity(page);
    }

    pub fn resident(self: *const Pages) usize {
        return self.idle.items.len - self.released;
    }

    /// Call after a major collection.
    pub fn decay(self: *Pages) void {
        self.cycles += 1;
        if (self.cycles < window) return;
        self.cycles = 0;
        self.release(self.low);
        self.low = self.resident();
        if (self.host) |host| host.release(host.context);
    }

    /// Release every idle page, for hosts with nothing left to run.
    pub fn trim(self: *Pages) void {
        self.release(self.resident());
        self.low = 0;
        self.cycles = 0;
        if (self.host) |host| host.release(host.context);
    }

    fn release(self: *Pages, wanted: usize) void {
        const count = @min(wanted, self.resident());
        // Avoid system calls for amounts that hardly change the footprint.
        if (count < 8 or builtin.os.tag != .linux or std.heap.pageSize() > page_bytes) return;
        const cold = self.idle.items[self.released..][0..count];
        std.mem.sortUnstable(Slot, cold, {}, struct {
            fn before(_: void, x: Slot, y: Slot) bool {
                return @intFromPtr(x) < @intFromPtr(y);
            }
        }.before);
        var start: usize = 0;
        while (start < count) {
            var end = start + 1;
            while (end < count and @intFromPtr(cold[end]) == @intFromPtr(cold[end - 1]) + page_bytes) end += 1;
            _ = std.os.linux.madvise(@ptrCast(cold[start]), (end - start) * page_bytes, std.os.linux.MADV.DONTNEED);
            start = end;
        }
        self.released += count;
    }

    pub fn deinit(self: *Pages) void {
        std.debug.assert(self.idle.items.len == self.total);
        comptime std.debug.assert(huge_page > max_block * page_bytes);
        for (self.blocks.items) |block| {
            // Free with the alignment of the request, which the size tells.
            if (block.len == huge_page) self.a.free(@as([]align(huge_page) u8, @alignCast(block))) else self.a.free(block);
        }
        self.blocks.deinit(self.a);
        self.idle.deinit(self.a);
        self.* = undefined;
    }
};

pub fn Pool(comptime T: type) type {
    return PoolWithMetadata(T, struct {});
}

/// Optional page-local state shares the lifetime of the page's slots.
/// A page acquired from the shared cache starts with fresh metadata.
pub fn PoolWithMetadata(comptime T: type, comptime Metadata: type) type {
    return struct {
        const Self = @This();
        const Free = struct { next: ?*Free };
        const bytes = page_bytes;
        const Header = struct {
            prev: ?*Page = null,
            next: ?*Page = null,
            free: ?*Free = null,
            used: usize = 0,
            holes: usize = 0,
            meta: Metadata = .{},

            // Each slot below the cursor is either live or on the free list.
            // Allocating and releasing a contiguous suffix only changes used.
            inline fn cursor(h: *const Header) usize {
                return h.used + h.holes;
            }
        };
        const capacity = (bytes - @sizeOf(Header)) / @sizeOf(T);
        pub const slots_per_page = capacity;
        pub const slot_bytes = @sizeOf(T);
        pub fn pageField(comptime name: []const u8) u32 {
            comptime std.debug.assert(@offsetOf(Page, "slots") == 0);
            return @offsetOf(Page, "info") + @offsetOf(Header, name);
        }
        const Page = struct {
            slots: [capacity]T align(bytes),
            info: Header,
        };
        comptime {
            std.debug.assert(@sizeOf(T) >= @sizeOf(Free) and @alignOf(T) >= @alignOf(Free));
            std.debug.assert(@sizeOf(Page) == bytes and @alignOf(Page) == bytes);
            std.debug.assert(capacity > 0);
        }
        available: ?*Page = null,
        spare: ?*Page = null,
        pages: usize = 0,
        budget: ?*@import("heap_budget.zig") = null,

        fn containing(item: *const T) *Page {
            return @ptrFromInt(@intFromPtr(item) & ~@as(usize, bytes - 1));
        }

        pub fn metadata(item: *const T) *Metadata {
            return &containing(item).info.meta;
        }

        fn push(self: *Self, page: *Page) void {
            page.info.prev = null;
            page.info.next = self.available;
            if (self.available) |head| head.info.prev = page;
            self.available = page;
        }
        fn unlink(self: *Self, page: *Page) void {
            const prev = page.info.prev;
            const next = page.info.next;
            if (prev) |p| p.info.next = next else self.available = next;
            if (next) |n| n.info.prev = prev;
        }

        // Keep page acquisition out of the common slot allocation path.
        noinline fn newPage(self: *Self, source: *Pages) !*Page {
            const p = @as(*Page, @ptrCast(try source.take()));
            p.info = .{};
            self.push(p);
            self.pages += 1;
            return p;
        }

        /// Two ordinary allocations on the current page. Keep the
        /// first and last slot, the boundaries between pages and all
        /// charged allocations on create(). There is no partial take.
        pub inline fn tryTwo(self: *Self) ?[2]*T {
            if (self.budget != null) return null;
            const page = self.available orelse return null;
            const h = &page.info;
            if (h.used == 0 or h.used + 2 >= capacity) return null;
            if (h.free) |node| {
                const next = node.next orelse return null;
                std.debug.assert(h.holes >= 2);
                h.free = next.next;
                h.holes -= 2;
                h.used += 2;
                return .{ @ptrCast(@alignCast(node)), @ptrCast(@alignCast(next)) };
            }
            std.debug.assert(h.holes == 0);
            const i = h.used;
            h.used = i + 2;
            return .{ &page.slots[i], &page.slots[i + 1] };
        }

        /// A successful probe stays valid until the next mutation
        /// of THIS pool. A caller can check two distinct pools and
        /// still fall back until both slots are known to be available.
        pub const Interior = struct {
            page: *Page,

            pub inline fn take(check: Interior) *T {
                const h = &check.page.info;
                std.debug.assert(h.used != 0 and h.used + 1 < capacity);
                h.used += 1;
                if (h.free) |node| {
                    h.free = node.next;
                    h.holes -= 1;
                    return @ptrCast(@alignCast(node));
                }
                std.debug.assert(h.free == null and h.holes == 0);
                return &check.page.slots[h.used - 1];
            }
        };

        pub inline fn interior(self: *const Self) ?Interior {
            if (self.budget != null) return null;
            const page = self.available orelse return null;
            const h = &page.info;
            if (h.used == 0 or h.used + 1 >= capacity) return null;
            return .{ .page = page };
        }

        pub inline fn create(self: *Self, source: *Pages) !*T {
            if (self.budget) |b| try b.charge(@sizeOf(T));
            errdefer if (self.budget) |b| b.release(@sizeOf(T));
            const page = self.available orelse try self.newPage(source);
            const h = &page.info;
            if (h.used == 0) self.spare = null;
            h.used += 1;
            if (h.used == capacity) self.unlink(page);
            if (h.free) |node| {
                h.free = node.next;
                h.holes -= 1;
                return @ptrCast(@alignCast(node));
            }
            std.debug.assert(h.holes == 0);
            return &page.slots[h.used - 1];
        }

        /// Reserve up to limit consecutive slots. A fragmented page with
        /// no tail can still satisfy a request with one recycled slot.
        /// Each returned slot has the same lifetime as a single create().
        pub fn createBatch(self: *Self, source: *Pages, limit: usize) ![]T {
            std.debug.assert(limit != 0);
            // Check the entire request before publishing the first slot.
            if (self.budget) |b| try b.check(limit *| @sizeOf(T));
            var page = self.available orelse try self.newPage(source);
            // A full cursor with holes can only return one slot per call.
            // Keep those holes for individual allocations if a contiguous
            // block is already resident. Use the pool's spare first, since
            // exactly one empty page may be on the available list.
            if (page.info.cursor() == capacity and limit >= 8) {
                if (self.spare) |spare| {
                    page = spare;
                } else if (source.resident() != 0) {
                    page = try self.newPage(source);
                }
            }
            const h = &page.info;
            if (h.cursor() == capacity) return @as(*[1]T, @ptrCast(try self.create(source)));
            const n = @min(capacity - h.cursor(), limit);
            if (self.budget) |b| b.used += n * @sizeOf(T);
            const start = h.cursor();
            if (h.used == 0) self.spare = null;
            h.used += n;
            if (h.used == capacity) self.unlink(page);
            return page.slots[start..h.cursor()];
        }

        pub fn destroy(self: *Self, source: *Pages, ptr: *T) void {
            _ = self.destroyBatch(source, ptr, {});
        }

        /// Return a slot, optionally reclaiming preceding slots in one
        /// step when the first object is at the bump cursor. Earlier slots
        /// may be free. The visitor reports the length of the suffix it
        /// owns and must prove ownership before reading slot contents.
        pub fn destroyBatch(self: *Self, source: *Pages, ptr: *T, visitor: anytype) usize {
            const address = @intFromPtr(ptr);
            const page = containing(ptr);
            const h = &page.info;
            std.debug.assert(h.used != 0 and (address - @intFromPtr(&page.slots)) % @sizeOf(T) == 0);
            if (h.used == capacity) self.push(page);
            var removed: usize = 1;
            if (@TypeOf(visitor) != void and &page.slots[h.cursor() - 1] == ptr) {
                const end = h.cursor();
                removed += visitor.takeSuffix(page.slots[end - h.used .. end - 1]);
                std.debug.assert(removed <= h.used);
                @memset(page.slots[end - removed .. end], undefined);
            } else {
                ptr.* = undefined;
                const node: *Free = @ptrCast(ptr);
                node.next = h.free;
                h.free = node;
                h.holes += 1;
            }
            h.used -= removed;
            if (self.budget) |b| b.release(removed * @sizeOf(T));
            if (h.used == 0) {
                if (self.spare != null) {
                    self.unlink(page);
                    source.give(@ptrCast(page));
                    self.pages -= 1;
                } else {
                    // Reopen the entire contiguous tail for the next batch.
                    h.holes = 0;
                    h.free = null;
                    self.spare = page;
                }
            }
            return removed;
        }

        pub fn deinit(self: *Self, source: *Pages) void {
            std.debug.assert(self.pages == @intFromBool(self.spare != null));
            if (self.spare) |page| source.give(@ptrCast(page));
            self.* = .{};
        }
    };
}

test "pages reuse released slots and return all but one empty page" {
    const Record = struct { fields: [16]u64 };
    const a = std.testing.allocator;
    var pages = Pages{ .a = a };
    defer pages.deinit();
    var pool = Pool(Record){};
    defer pool.deinit(&pages);
    var pointers: [800]*Record = undefined;
    for (&pointers, 0..) |*slot, i| {
        slot.* = try pool.create(&pages);
        slot.*.fields[0] = i;
    }
    const full = pool.pages;
    try std.testing.expect(full > 1);
    for (pointers, 0..) |v, i| if (i % 2 == 0) {
        pool.destroy(&pages, v);
    };
    for (&pointers, 0..) |*slot, i| if (i % 2 == 0) {
        slot.* = try pool.create(&pages);
        slot.*.fields[0] = i;
    };
    try std.testing.expect(pool.pages <= full + 1);
    for (pointers, 0..) |v, i| {
        try std.testing.expectEqual(i, v.fields[0]);
        pool.destroy(&pages, v);
    }
    try std.testing.expectEqual(1, pool.pages);
    pool.destroy(&pages, try pool.create(&pages));
}

test "batch slots survive fragmented pages and can be freed in any order" {
    const Record = struct { fields: [32]usize };
    const a = std.testing.allocator;
    var pages = Pages{ .a = a };
    defer pages.deinit();
    var pool = Pool(Record){};
    defer pool.deinit(&pages);
    const page = try pool.createBatch(&pages, 1000);
    const n = page.len;
    try std.testing.expect(n > 8 and n < 1000);
    for (page, 0..) |*v, i| v.fields[1] = i;
    pool.destroy(&pages, &page[3]);
    const one = try pool.createBatch(&pages, n);
    try std.testing.expectEqual(1, one.len);
    try std.testing.expect(&one[0] == &page[3]);
    one[0].fields[1] = 3;
    const more = try pool.createBatch(&pages, 5);
    pool.destroy(&pages, &more[1]);
    const tail = try pool.createBatch(&pages, 1000);
    try std.testing.expectEqual(n - 5, tail.len);
    for (tail) |*item| pool.destroy(&pages, item);
    for (page, 0..) |*item, i| {
        try std.testing.expectEqual(i, item.fields[1]);
        pool.destroy(&pages, item);
    }
    for (more, 0..) |*item, i| if (i != 1) {
        pool.destroy(&pages, item);
    };
    try std.testing.expectEqual(1, pool.pages);
    const again = try pool.createBatch(&pages, n);
    try std.testing.expectEqual(n, again.len);
    for (again) |*item| pool.destroy(&pages, item);
}

test "batches prefer resident blocks to scattered slots and respect the budget" {
    const Record = struct { words: [16]u64 };
    const a = std.testing.allocator;
    var pages = Pages{ .a = a };
    defer pages.deinit();
    var budget = @import("heap_budget.zig"){ .parent = a, .limit = 4 * page_bytes };
    var pool = Pool(Record){ .budget = &budget };
    defer pool.deinit(&pages);
    const first = try pool.createBatch(&pages, 512);
    const n = first.len;
    const second = try pool.createBatch(&pages, n);
    const third = try pool.createBatch(&pages, n);
    for (second) |*item| pool.destroy(&pages, item);
    for (third) |*item| pool.destroy(&pages, item);
    pool.destroy(&pages, &first[3]);
    try std.testing.expectEqual(1, pages.resident());
    try std.testing.expectError(error.OutOfMemory, pool.createBatch(&pages, 4 * n));
    try std.testing.expectEqual((n - 1) * @sizeOf(Record), budget.used);

    const spare = try pool.createBatch(&pages, n);
    try std.testing.expectEqual(n, spare.len);
    try std.testing.expect(spare.ptr == second.ptr);
    const idle = try pool.createBatch(&pages, n);
    try std.testing.expectEqual(n, idle.len);
    try std.testing.expect(idle.ptr == third.ptr);
    try std.testing.expect(&first[3] == try pool.create(&pages));
    try std.testing.expectEqual(3, pages.total);
    try std.testing.expectEqual(3 * n * @sizeOf(Record), budget.used);
    for (first) |*item| pool.destroy(&pages, item);
    for (spare) |*item| pool.destroy(&pages, item);
    for (idle) |*item| pool.destroy(&pages, item);
    try std.testing.expectEqual(0, budget.used);
}

test "suffix release stops at surviving and recycled slots" {
    const Record = struct { id: usize, other: usize };
    const Range = struct {
        limit: usize,
        calls: usize = 0,
        pub fn takeSuffix(self: *@This(), items: []Record) usize {
            var count: usize = 0;
            while (count < items.len) : (count += 1) {
                self.calls += 1;
                if (@intFromPtr(&items[items.len - count - 1]) < self.limit) break;
            }
            return count;
        }
    };
    const a = std.testing.allocator;
    var pages = Pages{ .a = a };
    defer pages.deinit();
    var pool = Pool(Record){};
    defer pool.deinit(&pages);
    const block = try pool.createBatch(&pages, 10000);
    const last = block.len - 1;
    for (block, 0..) |*item, i| item.* = .{ .id = i, .other = i * 2 };
    var range = Range{ .limit = @intFromPtr(&block[9]) };
    // This release is in the middle of a full page. A batch must not
    // be inferred from the addresses alone.
    try std.testing.expectEqual(1, pool.destroyBatch(&pages, &block[7], &range));
    try std.testing.expectEqual(0, range.calls);
    try std.testing.expectEqual(block.len - 9, pool.destroyBatch(&pages, &block[last], &range));
    try std.testing.expectEqual(block.len - 9, range.calls);
    try std.testing.expectEqual(8, block[8].id);
    const suffix = try pool.createBatch(&pages, 10000);
    try std.testing.expect(&suffix[0] == &block[9]);
    try std.testing.expectEqual(block.len - 9, suffix.len);
    const recycled = try pool.create(&pages);
    try std.testing.expect(recycled == &block[7]);
    recycled.* = .{ .id = 42, .other = 42 };
    try std.testing.expectEqual(8, block[8].id);
    try std.testing.expectEqual(42, block[7].id);
    const another = try pool.createBatch(&pages, 22);
    range.limit = 0;
    try std.testing.expectEqual(22, pool.destroyBatch(&pages, &another[21], &range));
    try std.testing.expectEqual(block.len, pool.destroyBatch(&pages, &block[last], &range));
    try std.testing.expectEqual(1, pool.pages);
}

test "idle pages move between sizes and only unused ones are released" {
    const Small = struct { fields: [4]usize };
    const Large = struct { fields: [64]usize };
    const a = std.testing.allocator;
    var pages = Pages{ .a = a };
    defer pages.deinit();
    var small = Pool(Small){};
    defer small.deinit(&pages);
    var large = Pool(Large){};
    defer large.deinit(&pages);
    var items: std.ArrayList(*Large) = .empty;
    defer items.deinit(a);
    for (0..3) |round| {
        for (0..2000) |i| {
            const item = try large.create(&pages);
            item.fields[63] = i;
            try items.append(a, item);
        }
        for (items.items, 0..) |item, i| {
            try std.testing.expectEqual(i, item.fields[63]);
            large.destroy(&pages, item);
        }
        items.clearRetainingCapacity();
        // Repeated phases keep the pages, except for the one that the
        // pool itself holds.
        for (0..3) |_| pages.decay();
        try std.testing.expectEqual(pages.idle.items.len, pages.resident());
        try std.testing.expect(round == 0 or pages.total < 70);
    }
    const total = pages.total;
    // The first window includes the phases above. Nothing allocates in the next.
    for (0..2 * Pages.window) |_| pages.decay();
    if (builtin.os.tag == .linux and std.heap.pageSize() <= page_bytes) try std.testing.expectEqual(0, pages.resident());
    var rows: std.ArrayList(*Small) = .empty;
    defer rows.deinit(a);
    for (0..4000) |i| {
        const item = try small.create(&pages);
        item.fields = @splat(i);
        try rows.append(a, item);
    }
    try std.testing.expectEqual(total, pages.total);
    for (rows.items, 0..) |item, i| {
        try std.testing.expectEqual(@as([4]usize, @splat(i)), item.fields);
        small.destroy(&pages, item);
    }
}

test "pages come from growing blocks and fall back to a single page" {
    var fail = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var pages = Pages{ .a = fail.allocator() };
    defer pages.deinit();
    var taken: [9]Pages.Slot = undefined;
    for (taken[0..4]) |*page| page.* = try pages.take();
    // One, one and two pages. The next block would hold four.
    try std.testing.expectEqual(3, pages.blocks.items.len);
    try std.testing.expectEqual(0, pages.fresh.len);
    try pages.blocks.ensureTotalCapacity(pages.a, 16);
    try pages.idle.ensureTotalCapacity(pages.a, 16);
    fail.fail_index = fail.alloc_index;
    try std.testing.expectError(error.OutOfMemory, pages.take());
    try std.testing.expectEqual(4, pages.total);
    fail.fail_index = std.math.maxInt(usize);
    for (taken[4..]) |*page| page.* = try pages.take();
    try std.testing.expectEqual(5, pages.blocks.items.len);
    for (taken, 0..) |page, i| {
        try std.testing.expect(std.mem.isAligned(@intFromPtr(page), page_bytes));
        for (taken[0..i]) |other| try std.testing.expect(other != page);
        pages.give(page);
    }
    try std.testing.expectEqual(9, pages.total);
}

test "a large heap grows by aligned huge pages where the host permits it" {
    const a = std.testing.allocator;
    var pages = Pages{ .a = a, .huge = true };
    defer pages.deinit();
    var taken: [Pages.large_heap + 65]Pages.Slot = undefined;
    for (&taken) |*page| page.* = try pages.take();
    var huge: usize = 0;
    for (pages.blocks.items) |block| {
        if (block.len == Pages.huge_page and std.mem.isAligned(@intFromPtr(block.ptr), Pages.huge_page)) huge += 1;
    }
    try std.testing.expect(if (builtin.os.tag == .linux) huge != 0 else huge == 0);
    for (taken) |page| {
        page[0] = 1;
        pages.give(page);
    }
    // Idle memory inside such a block can still be returned and reused.
    pages.trim();
    const again = try pages.take();
    if (builtin.os.tag == .linux and std.heap.pageSize() <= page_bytes) try std.testing.expectEqual(0, again[0]);
    pages.give(again);
}

test "the host's allocator is asked for memory when pages are trimmed or decay" {
    const Count = struct {
        fn add(context: *anyopaque) void {
            const n: *usize = @ptrCast(@alignCast(context));
            n.* += 1;
        }
    };
    var calls: usize = 0;
    var pages = Pages{ .a = std.testing.allocator, .host = .{ .context = &calls, .release = Count.add } };
    defer pages.deinit();
    pages.trim();
    try std.testing.expectEqual(1, calls);
    for (0..Pages.window) |_| pages.decay();
    try std.testing.expectEqual(2, calls);
}
