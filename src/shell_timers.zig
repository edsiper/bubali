//! Most timers arrive in deadline and ID order. Keep that run in a deque,
//! and merge its front with the earliest out-of-order deadline. An interval
//! can reuse its ID on the heap without invalidating a binary search.
const std = @import("std");
const V = @import("value.zig").Value;
const rt = @import("vm.zig");
const Heap = @import("heap.zig").Heap;
const Allocator = std.mem.Allocator;

pub const Timer = struct {
    deadline: i96,
    interval_ms: ?u32,
    animation: bool = false,
    collect: bool = false,
    minor: bool = false,
    id: u32,
    realm: *rt.Realm,
    callback: V,
    args: []V,

    fn order(_: void, a: Timer, b: Timer) std.math.Order {
        return if (a.deadline == b.deadline) std.math.order(a.id, b.id) else std.math.order(a.deadline, b.deadline);
    }

    pub fn deinit(t: Timer, a: Allocator) void {
        a.free(t.args);
    }

    fn trace(t: *const Timer, heap: *Heap) !void {
        try heap.mark(t.callback);
        try heap.markAll(t.args);
    }
};

pub const Queue = struct {
    ordered: std.Deque(Timer) = .empty,
    priority: std.PriorityQueue(Timer, void, Timer.order) = .empty,
    canceled: usize = 0,

    pub fn deinit(q: *Queue, a: Allocator) void {
        var it = q.ordered.iterator();
        while (it.nextPtr()) |t| t.deinit(a);
        q.ordered.deinit(a);
        for (q.priority.items) |t| t.deinit(a);
        q.priority.deinit(a);
    }

    pub fn trace(q: *const Queue, heap: *Heap) !void {
        var it = q.ordered.iterator();
        while (it.nextPtr()) |t| try t.trace(heap);
        for (q.priority.items) |*t| try t.trace(heap);
    }

    pub fn capacity(q: *const Queue) usize {
        return q.ordered.buffer.len + q.priority.capacity();
    }

    pub fn count(q: *const Queue) usize {
        return q.ordered.len - q.canceled + q.priority.items.len;
    }

    pub fn push(q: *Queue, a: Allocator, timer: Timer) !void {
        std.debug.assert(!timer.callback.is(V.empty));
        if (q.ordered.backPtr()) |last| {
            if (timer.id <= last.id or timer.deadline < last.deadline) return q.priority.push(a, timer);
        }
        return q.ordered.pushBack(a, timer);
    }

    fn inOrder(q: *const Queue) bool {
        const first = q.ordered.frontPtr() orelse return false;
        const other = q.priority.peek() orelse return true;
        return Timer.order({}, first.*, other) != .gt;
    }

    pub fn peek(q: *const Queue) ?Timer {
        return if (q.inOrder()) q.ordered.front() else q.priority.peek();
    }

    pub fn pop(q: *Queue, a: Allocator) ?Timer {
        defer q.releaseEmpty(a);
        if (!q.inOrder()) return q.priority.pop();
        const t = q.ordered.popFront();
        if (q.canceled > 0) q.trim();
        return t;
    }

    // Keep storage for short chains. Release a large burst once its
    // last callback leaves the queue, even with other deadlines pending.
    fn releaseEmpty(q: *Queue, a: Allocator) void {
        const limit = 64 * 1024 / @sizeOf(Timer);
        if (q.ordered.len == 0 and q.ordered.buffer.len > limit) {
            q.ordered.deinit(a);
            q.ordered = .empty;
        }
        if (q.priority.items.len == 0 and q.priority.capacity() > limit) {
            q.priority.clearAndFree(a);
        }
    }

    fn find(q: *Queue, id: u32) ?*Timer {
        const first = q.ordered.frontPtr() orelse return null;
        if (id < first.id or id > q.ordered.backPtr().?.id) return null;
        // Consecutive IDs have a direct index. Gaps can appear after
        // compaction or when a timer took the priority queue instead.
        const offset = id - first.id;
        if (offset < q.ordered.len and q.ordered.atPtr(offset).id == id) return q.ordered.atPtr(offset);
        var lo: usize = 0;
        var hi = q.ordered.len;
        while (lo < hi) {
            const i = lo + (hi - lo) / 2;
            const t = q.ordered.atPtr(i);
            if (t.id == id) return t;
            if (t.id < id) lo = i + 1 else hi = i;
        }
        return null;
    }

    pub fn cancel(q: *Queue, a: Allocator, id: u32) void {
        defer q.releaseEmpty(a);
        if (q.find(id)) |timer| {
            if (!timer.callback.is(V.empty)) {
                timer.deinit(a);
                timer.callback = V.empty;
                timer.args = &.{};
                q.canceled += 1;
                q.trim();
                return;
            }
        }
        for (q.priority.items, 0..) |timer, i| if (timer.id == id) {
            q.priority.popIndex(i).deinit(a);
            return;
        };
    }

    // Canceled tasks keep their place until they reach an end. Compact
    // in place when at least half the entries would be skipped.
    fn trim(q: *Queue) void {
        const queue = &q.ordered;
        while (q.canceled > 0 and queue.frontPtr().?.callback.is(V.empty)) {
            _ = queue.popFront();
            q.canceled -= 1;
        }
        while (q.canceled > 0 and queue.backPtr().?.callback.is(V.empty)) {
            _ = queue.popBack();
            q.canceled -= 1;
        }
        if (q.canceled == 0 or q.canceled * 2 < queue.len) return;
        var it = queue.iterator();
        var out: usize = 0;
        while (it.nextPtr()) |t| {
            if (t.callback.is(V.empty)) continue;
            queue.atPtr(out).* = t.*;
            out += 1;
        }
        queue.len = out;
        q.canceled = 0;
    }
};

test "timer order survives split deadlines, wrapped IDs and holes in the deque" {
    const a = std.testing.allocator;
    var realm: rt.Realm = undefined;
    var q = Queue{};
    defer q.deinit(a);
    var expected: std.PriorityQueue(Timer, void, Timer.order) = .empty;
    defer expected.deinit(a);
    for (0..6) |batch| {
        for (0..192) |i| {
            const id: u32 = @truncate(@as(u64, std.math.maxInt(u32)) - 100 + batch * 192 + i);
            const timer = Timer{
                .deadline = @intCast(batch * 192 + if (i % 5 == 0) i / 2 else i),
                .id = id,
                .callback = V.int(id),
                .args = &.{},
                .interval_ms = null,
                .realm = &realm,
            };
            try q.push(a, timer);
            if (i % 4 == 0 or i == 191) try expected.push(a, timer);
        }
        for (0..191) |i| {
            if (i % 4 == 0) continue;
            const id: u32 = @truncate(@as(u64, std.math.maxInt(u32)) - 100 + batch * 192 + i);
            q.cancel(a, id);
            q.cancel(a, id);
        }
        try std.testing.expectEqual(expected.count(), q.count());
        // Leave a suffix, so appending to this queue eventually wraps.
        while (expected.count() > (if (batch < 5) @as(usize, 24) else 0)) {
            const next = expected.pop().?;
            try std.testing.expectEqual(next.id, q.peek().?.id);
            try std.testing.expectEqual(next.id, q.pop(a).?.id);
        }
    }
    try std.testing.expect(q.peek() == null);
    try std.testing.expectEqual(0, q.canceled);
}

test "timer queues release large empty buffers independently" {
    const a = std.testing.allocator;
    var realm: rt.Realm = undefined;
    var q = Queue{};
    defer q.deinit(a);
    for (0..4096) |i| {
        try q.push(a, .{
            .id = @intCast(i + 1),
            .deadline = if (i % 2 == 0) 2 else 1,
            .callback = V.yes,
            .args = &.{},
            .interval_ms = null,
            .realm = &realm,
        });
    }
    for (0..2048) |_| try std.testing.expectEqual(1, q.pop(a).?.deadline);
    try std.testing.expectEqual(0, q.priority.capacity());
    for (0..2048) |i| q.cancel(a, @intCast(i * 2 + 1));
    try std.testing.expectEqual(0, q.count());
    try std.testing.expectEqual(0, q.capacity());
}
