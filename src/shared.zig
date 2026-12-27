//! SharedArrayBuffer data blocks and waiter lists. Each engine owns its
//! JavaScript wrappers. The only shared state is the reference-counted
//! backing allocation and a FIFO of waiters keyed by byte offset.
const std = @import("std");
const Io = std.Io;
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("value.zig").Value;
const mem = @import("heap.zig");
const promises = @import("promises.zig");
const eq = @import("text.zig").eq;
const never = std.math.maxInt(i96);

// An engine can wait on several unrelated data blocks. Allocate tickets
// under each block's lock so the receiving engine can merge the wakeups
// without requiring a second lock or touching the receiver's heap.
var next_notice: std.atomic.Value(u64) = .init(1);

pub const Block = struct {
    allocator: std.mem.Allocator,
    bytes: []align(8) u8,
    refs: std.atomic.Value(usize) = .init(1),
    size: std.atomic.Value(usize),
    growable: bool,
    mapped: bool = false,
    mutex: std.atomic.Mutex = .unlocked,
    first: ?*Waiter = null,
    last: ?*Waiter = null,
    // A notified async waiter has left the FIFO, but its promise remains
    // pending until the owner processes the wakeup. Both lists use the
    // same lock so inspectors on another worker see a single transition.
    pending: ?*Waiter = null,

    pub fn create(a: std.mem.Allocator, size: usize, max: ?usize) error{OutOfMemory}!*Block {
        if (@import("byte_storage.zig").supported and (max orelse size) >= @import("byte_storage.zig").threshold) {
            const block = try linear(a, size, max orelse size);
            block.growable = max != null;
            return block;
        }
        const self = try a.create(Block);
        errdefer a.destroy(self);
        const storage = try a.alignedAlloc(u8, .@"8", max orelse size);
        @memset(storage, 0);
        self.* = .{ .allocator = a, .bytes = storage, .size = .init(size), .growable = max != null };
        return self;
    }

    /// A shared linear memory must keep a stable address across growth.
    /// Reserve its maximum once. New pages remain demand-zero on Linux.
    pub fn linear(a: std.mem.Allocator, size: usize, max: usize) error{OutOfMemory}!*Block {
        if (comptime @import("builtin").os.tag == .linux) {
            if (max != 0) {
                const self = try a.create(Block);
                errdefer a.destroy(self);
                const bytes = std.posix.mmap(null, max, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0) catch return error.OutOfMemory;
                self.* = .{ .allocator = a, .bytes = bytes, .size = .init(size), .growable = true, .mapped = true };
                return self;
            }
        }
        return create(a, size, max);
    }

    pub fn retain(self: *Block) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *Block) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            std.debug.assert(self.first == null and self.pending == null);
            if (comptime @import("builtin").os.tag == .linux) {
                if (self.mapped) std.posix.munmap(@alignCast(self.bytes)) else self.allocator.free(self.bytes);
            } else self.allocator.free(self.bytes);
            self.allocator.destroy(self);
        }
    }

    pub fn grow(self: *Block, size: usize) bool {
        if (!self.growable or size > self.bytes.len) return false;
        var old = self.size.load(.seq_cst);
        while (size >= old) old = self.size.cmpxchgWeak(old, size, .seq_cst, .seq_cst) orelse return true;
        return false;
    }

    fn lock(self: *Block) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    fn register(self: *Block, w: *Waiter, width: usize, expected: u64, zero_timeout: bool) enum { unequal, timeout, queued } {
        self.lock();
        defer self.mutex.unlock();
        const value = read(self.bytes[w.offset..], width, true);
        if (value != expected) return .unequal;
        if (zero_timeout) return .timeout;
        w.prev = self.last;
        if (self.last) |last| last.next = w else self.first = w;
        self.last = w;
        w.queued = true;
        return .queued;
    }

    fn remove(self: *Block, w: *Waiter) void {
        if (!w.queued) return;
        if (w.prev) |prev| prev.next = w.next else self.first = w.next;
        if (w.next) |next| next.prev = w.prev else self.last = w.prev;
        w.queued = false;
    }

    pub fn notify(self: *Block, offset: usize, limit: usize, io: Io) usize {
        if (limit == 0) return 0;
        self.lock();
        defer self.mutex.unlock();
        const current = now(io);
        var total: usize = 0;
        var iter = self.first;
        while (iter) |w| {
            iter = w.next;
            if (w.offset != offset) continue;
            self.remove(w);
            // For waitAsync, expiration is a task on the waiting agent.
            // A notify can still win while that agent is executing JS.
            if (w.asynchronous or current < w.deadline) {
                w.notified = true;
                if (w.asynchronous) {
                    w.posted = current;
                    w.notice = next_notice.fetchAdd(1, .monotonic);
                    w.prev = null;
                    w.next = self.pending;
                    if (self.pending) |next| next.prev = w;
                    self.pending = w;
                }
                total += 1;
            }
            w.event.set(io);
            if (total == limit) break;
        }
        return total;
    }
};

fn ptr(comptime T: type, data: []u8) *T {
    return @ptrCast(@alignCast(data.ptr));
}

pub fn read(data: []u8, width: usize, ordered: bool) u64 {
    return switch (width) {
        inline 1, 2, 4, 8 => |size| blk: {
            const T = switch (size) {
                1 => u8,
                2 => u16,
                4 => u32,
                8 => u64,
                else => unreachable,
            };
            const p = ptr(T, data);
            break :blk if (ordered) @atomicLoad(T, p, .seq_cst) else @atomicLoad(T, p, .monotonic);
        },
        else => unreachable,
    };
}

pub fn write(data: []u8, width: usize, value: u64) void {
    switch (width) {
        inline 1, 2, 4, 8 => |size| {
            const T = switch (size) {
                1 => u8,
                2 => u16,
                4 => u32,
                8 => u64,
                else => unreachable,
            };
            @atomicStore(T, ptr(T, data), @truncate(value), .monotonic);
        },
        else => unreachable,
    }
}

pub fn modify(data: []u8, width: usize, name: mem.Name, bits: u64, other: u64) u64 {
    switch (width) {
        inline 1, 2, 4, 8 => |size| {
            const T = switch (size) {
                1 => u8,
                2 => u16,
                4 => u32,
                8 => u64,
                else => unreachable,
            };
            const p = ptr(T, data);
            const x: T = @truncate(bits);
            if (eq(name, "store")) {
                @atomicStore(T, p, x, .seq_cst);
                return x;
            }
            if (eq(name, "compareExchange")) return @cmpxchgStrong(T, p, x, @truncate(other), .seq_cst, .seq_cst) orelse x;
            if (eq(name, "add")) return @atomicRmw(T, p, .Add, x, .seq_cst);
            if (eq(name, "sub")) return @atomicRmw(T, p, .Sub, x, .seq_cst);
            if (eq(name, "and")) return @atomicRmw(T, p, .And, x, .seq_cst);
            if (eq(name, "or")) return @atomicRmw(T, p, .Or, x, .seq_cst);
            if (eq(name, "xor")) return @atomicRmw(T, p, .Xor, x, .seq_cst);
            return @atomicRmw(T, p, .Xchg, x, .seq_cst);
        },
        else => unreachable,
    }
}

fn clock(vm: *VM) Io {
    return vm.options.io orelse Io.Threaded.global_single_threaded.io();
}
fn now(io: Io) i96 {
    return Io.Clock.awake.now(io).nanoseconds;
}
fn deadline(io: Io, ms: f64) i96 {
    if (std.math.isNan(ms) or ms >= 1e21) return never;
    const delta: i96 = @intFromFloat(@ceil(@max(0, ms) * 1e6));
    return now(io) +| delta;
}
fn timeout(ns: i96) Io.Timeout {
    return .{ .duration = .{ .clock = .awake, .raw = .fromNanoseconds(ns) } };
}

pub const Waiter = struct {
    block: *Block,
    offset: usize,
    deadline: i96,
    buffer: V,
    promise: V = V.undef,
    event: Io.Event = .unset,
    queued: bool = false,
    notified: bool = false,
    asynchronous: bool = false,
    notice: u64 = 0,
    posted: i96 = 0,
    prev: ?*Waiter = null,
    next: ?*Waiter = null,

    fn finish(w: *Waiter) bool {
        w.block.lock();
        defer w.block.mutex.unlock();
        if (w.asynchronous and w.notified) {
            if (w.prev) |prev| prev.next = w.next else w.block.pending = w.next;
            if (w.next) |next| next.prev = w.prev;
        } else w.block.remove(w);
        return w.notified;
    }

    fn blockUntil(w: *Waiter, vm: *VM) Error!bool {
        const io = clock(vm);
        while (!w.event.isSet()) {
            const left = w.deadline - now(io);
            if (left <= 0) break;
            if (vm.interrupted()) {
                _ = w.finish();
                return error.ExecutionLimit;
            }
            const delay = if (vm.options.interrupt == null) left else @min(left, 50 * std.time.ns_per_ms);
            w.event.waitTimeout(io, if (w.deadline == never and vm.options.interrupt == null) .none else timeout(delay)) catch |err| switch (err) {
                error.Timeout => continue,
                error.Canceled => {
                    _ = w.finish();
                    return error.ExecutionLimit;
                },
            };
        }
        return w.finish();
    }
};

/// Developer-shell inspection uses the underlying byte address, so a
/// subarray and a separately cloned wrapper agree on the same location.
pub fn countWaiters(vm: *VM, value: V, index: V, pending: bool) Error!V {
    const view = try @import("typed_arrays.zig").validate(vm, value);
    if (view.kind != .int32 and view.kind != .bigint64) return vm.typeError("Expected Int32Array or BigInt64Array");
    const block = view.backing().block orelse return vm.typeError("Expected shared typed array");
    const i = try @import("buffers.zig").index(vm, index);
    if (i >= view.length()) return vm.rangeError("Invalid atomic index");
    const address = view.offset + i * view.kind.size();
    block.lock();
    defer block.mutex.unlock();
    var iter = if (pending) block.pending else block.first;
    var count: usize = 0;
    while (iter) |w| : (iter = w.next) {
        if (w.offset == address) count += 1;
    }
    return V.int(count);
}

pub fn wait(vm: *VM, view: mem.View, index: usize, bits: u64, ms: f64, asynchronous: bool) Error!V {
    if (!asynchronous and (!vm.options.can_block or !vm.allow_atomics_wait)) return vm.typeError("Atomics.wait cannot be called in this context");
    const block = view.backing().block.?;
    const width = view.kind.size();
    const io = clock(vm);
    var local: Waiter = undefined;
    const w = if (asynchronous) try vm.a.create(Waiter) else &local;
    var retained = false;
    defer if (asynchronous and !retained) vm.a.destroy(w);
    w.* = .{ .block = block, .offset = view.offset + index * width, .buffer = view.buffer, .deadline = deadline(io, ms), .asynchronous = asynchronous };
    const result = if (asynchronous) try vm.object(.object, .ordinary) else V.undef;
    const state = block.register(w, width, bits, ms <= 0);
    errdefer _ = w.finish();
    if (!asynchronous) return vm.str(switch (state) {
        .unequal => "not-equal",
        .timeout => "timed-out",
        .queued => if (try w.blockUntil(vm)) "ok" else "timed-out",
    });
    try vm.put(result, "async", V.boolean(state == .queued));
    if (state == .queued) {
        w.promise = try promises.pending(vm);
        try vm.put(result, "value", w.promise);
        try vm.waiters.append(vm.a, w);
        retained = true;
    } else try vm.put(result, "value", try vm.str(if (state == .unequal) "not-equal" else "timed-out"));
    return result;
}

fn laterNotice(_: void, a: *Waiter, b: *Waiter) bool {
    return a.notice > b.notice;
}

fn settle(vm: *VM, w: *Waiter) Error!void {
    const ok = w.finish();
    defer vm.a.destroy(w);
    try promises.resolve(vm, w.promise, try vm.str(if (ok) "ok" else "timed-out"), false);
}

/// Deliver one host task. Notifications are batched in notify order, even
/// across blocks. Each timer is a separate task so its reactions can still
/// notify another queued waiter before the next timeout runs.
pub fn poll(vm: *VM, next_task: ?i96) Error!bool {
    const items = vm.waiters.items;
    var end = items.len;
    var earliest: ?usize = null;
    var posted: i96 = never;
    var i: usize = 0;
    while (i < end) {
        const w = items[i];
        // isSet acquires the ticket published by notify. No other thread
        // writes the ticket once this waiter leaves the block's FIFO.
        if (w.event.isSet()) {
            posted = @min(posted, w.posted);
            end -= 1;
            std.mem.swap(*Waiter, &items[end], &items[i]);
        } else {
            if (w.deadline < (if (earliest) |j| items[j].deadline else never)) earliest = i;
            i += 1;
        }
    }
    // The first notification posts one task for every ready waiter. A
    // previously posted shell task still runs before that whole batch.
    if (next_task) |due| if (due < posted) return false;
    if (end != items.len) {
        std.mem.sortUnstable(*Waiter, items[end..], {}, laterNotice);
        while (vm.waiters.items.len > end) try settle(vm, vm.waiters.pop().?);
        return true;
    }
    const index = earliest orelse return false;
    if (items[index].deadline > now(clock(vm))) return false;
    try settle(vm, vm.waiters.swapRemove(index));
    return true;
}

pub fn hasDeadline(vm: *VM) bool {
    for (vm.waiters.items) |w| if (w.deadline != never) return true;
    return false;
}

pub fn waitForEvents(vm: *VM, max_ms: u32) Error!void {
    if (vm.waiters.items.len == 0) return;
    const io = clock(vm);
    var w = vm.waiters.items[0];
    if (w.event.isSet()) return;
    for (vm.waiters.items[1..]) |other| {
        if (other.event.isSet()) return;
        if (other.deadline < w.deadline) w = other;
    }
    const left = w.deadline - now(io);
    const max = if (vm.waiters.items.len == 1) max_ms else @min(max_ms, 5);
    if (left > 0 and max > 0) w.event.waitTimeout(io, timeout(@min(left, @as(i96, max) * std.time.ns_per_ms))) catch {};
}

pub fn shutdown(vm: *VM) void {
    for (vm.waiters.items) |w| {
        _ = w.finish();
        vm.a.destroy(w);
    }
    vm.waiters.deinit(vm.a);
}
