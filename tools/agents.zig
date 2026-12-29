//! Test262 host agents. Each native thread owns a separate Bubali engine.
//! Messages contain shared block handles or copied strings, never JS values
//! from another engine's heap.
const std = @import("std");
const Io = std.Io;
const bubali = @import("bubali");
const VM = bubali.Engine;
const V = bubali.Value;
const Error = bubali.Error;
const a = std.heap.smp_allocator;

const Message = struct { block: *bubali.SharedBuffer, id: f64 };

pub const Counts = struct {
    native_entries: u64 = 0,
    optimized_entries: u64 = 0,
    interpreted_entries: u64 = 0,
    fallbacks: u64 = 0,
    deoptimizations: u64 = 0,
    loop_transfers: u64 = 0,
    pub fn add(c: *Counts, stats: anytype) void {
        inline for (@typeInfo(Counts).@"struct".field_names) |key| @field(c, key) += @field(stats, key);
    }
};

// Each agent has an independent host queue. A timer must run in a new
// task so that a self-rescheduling callback yields to Atomics timeouts
// after the current promise reactions finish.
const Timer = struct {
    deadline: i96,
    id: u32,
    realm: *bubali.Realm,
    callback: V,
    args: []V,

    fn order(_: void, lhs: Timer, rhs: Timer) std.math.Order {
        return if (lhs.deadline != rhs.deadline) std.math.order(lhs.deadline, rhs.deadline) else std.math.order(lhs.id, rhs.id);
    }

    fn release(t: Timer, vm: *VM) void {
        vm.release(t.callback);
        for (t.args) |v| vm.release(v);
        vm.a.free(t.args);
    }
};

pub const Events = struct {
    timers: std.PriorityQueue(Timer, void, Timer.order) = .empty,
    serial: u32 = 0,

    pub fn deinit(events: *Events, vm: *VM) void {
        for (events.timers.items) |timer| timer.release(vm);
        events.timers.deinit(vm.a);
    }

    fn setTimeout(events: *Events, vm: *VM, args: []const V) Error!V {
        const callback = arg(args, 0);
        if (!bubali.isCallable(callback)) return vm.typeError("Timer callback must be a function");
        const ms = try vm.number(arg(args, 1));
        const delay: i96 = if (ms > 0 and ms <= std.math.maxInt(i32)) @intFromFloat(@trunc(ms) * std.time.ns_per_ms) else 0;
        const extra = try vm.a.dupe(V, args[@min(args.len, 2)..]);
        errdefer vm.a.free(extra);
        try vm.retained.ensureUnusedCapacity(vm.a, 1 + extra.len);
        events.serial +%= 1;
        if (events.serial == 0) events.serial = 1;
        try events.timers.push(vm.a, .{
            .deadline = Io.Clock.awake.now(vm.clockIo()).nanoseconds + delay,
            .id = events.serial,
            .realm = vm.realm,
            .callback = callback,
            .args = extra,
        });
        vm.retained.appendAssumeCapacity(callback);
        vm.retained.appendSliceAssumeCapacity(extra);
        return V.int(events.serial);
    }

    pub fn pending(events: *const Events, vm: *VM) bool {
        return events.timers.items.len != 0 or vm.waiters.items.len != 0;
    }

    pub fn step(events: *Events, vm: *VM) Error!void {
        const io = vm.clockIo();
        const next = events.timers.peek() orelse return vm.waitForEvents(25);
        const remaining = next.deadline - Io.Clock.awake.now(io).nanoseconds;
        if (remaining > 0) {
            const ns = @min(remaining, 25 * std.time.ns_per_ms);
            if (vm.waiters.items.len != 0) return vm.waitForEvents(@intCast(@divFloor(ns + std.time.ns_per_ms - 1, std.time.ns_per_ms)));
            Io.sleep(io, .fromNanoseconds(ns), .awake) catch return error.ExecutionLimit;
            return;
        }
        const t = events.timers.pop().?;
        defer t.release(vm);
        try vm.safepoint();
        const prev = vm.enterRealm(t.realm);
        defer _ = vm.enterRealm(prev);
        _ = try vm.call(t.callback, V.undef, t.args);
        try vm.drainJobs();
    }
};

pub const Pool = struct {
    events: Events = .{},
    counts: Counts = .{},
    io: Io,
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    stopped: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),
    workers: std.ArrayList(*Worker) = .empty,
    reports: std.ArrayList([]u8) = .empty,
    started: i96 = 0,

    pub fn deinit(pool: *Pool, vm: *VM) void {
        pool.events.deinit(vm);
        if (pool.workers.items.len > 0) {
            pool.mutex.lockUncancelable(pool.io);
            pool.stopped.store(true, .release);
            pool.cond.broadcast(pool.io);
            pool.mutex.unlock(pool.io);
            for (pool.workers.items) |worker| {
                worker.thread.join();
                pool.counts.add(worker.counts);
                for (worker.queue.items) |msg| msg.block.release();
                worker.queue.deinit(a);
                a.free(worker.source);
                a.destroy(worker);
            }
        }
        pool.workers.deinit(a);
        for (pool.reports.items) |r| a.free(r);
        pool.reports.deinit(a);
    }

    pub fn install(vm: *VM, host: V) Error!void {
        const agent = try common(vm, host);
        try method(vm, vm.globalObject(), "setTimeout", 2, setTimeout);
        try method(vm, agent, "start", 1, start);
        try method(vm, agent, "broadcast", 2, broadcast);
        try method(vm, agent, "getReport", 0, getReport);
    }

    fn from(vm: *VM) *Pool {
        return @ptrCast(@alignCast(vm.options.host_data.?));
    }

    fn setTimeout(vm: *VM, _: V, args: []const V) Error!V {
        return from(vm).events.setTimeout(vm, args);
    }

    fn start(vm: *VM, _: V, args: []const V) Error!V {
        const pool = from(vm);
        if (pool.workers.items.len == 0) pool.started = Io.Clock.awake.now(pool.io).nanoseconds;
        const source = try vm.valueText(a, arg(args, 0));
        errdefer a.free(source);
        const worker = try a.create(Worker);
        errdefer a.destroy(worker);
        worker.* = .{ .pool = pool, .source = source, .mode = vm.options.jit, .baseline_first = vm.options.baseline_first, .inline_counters = vm.options.inline_counters, .fuel = vm.options.fuel, .gc_interval = vm.options.gc_interval };
        try pool.workers.ensureUnusedCapacity(a, 1);
        worker.thread = std.Thread.spawn(.{ .stack_size = 16 * 1024 * 1024 }, Worker.entry, .{worker}) catch return vm.typeError("Cannot start agent");
        pool.workers.appendAssumeCapacity(worker);
        return V.undef;
    }

    fn broadcast(vm: *VM, _: V, args: []const V) Error!V {
        const pool = from(vm);
        const block = try vm.shareBuffer(arg(args, 0));
        defer block.release();
        const id = if (args.len > 1) try vm.number(args[1]) else 0;
        pool.mutex.lockUncancelable(pool.io);
        defer pool.mutex.unlock(pool.io);
        for (pool.workers.items) |w| {
            try w.queue.append(a, .{ .block = block, .id = id });
            block.retain();
        }
        pool.cond.broadcast(pool.io);
        return V.undef;
    }

    fn getReport(vm: *VM, _: V, _: []const V) Error!V {
        const pool = from(vm);
        if (pool.failed.load(.acquire)) return vm.typeError("Agent execution failed");
        if (pool.started != 0 and Io.Clock.awake.now(pool.io).nanoseconds - pool.started > 30 * std.time.ns_per_s) return error.ExecutionLimit;
        pool.mutex.lockUncancelable(pool.io);
        defer pool.mutex.unlock(pool.io);
        if (pool.reports.items.len == 0) return V.nil;
        const report = pool.reports.orderedRemove(0);
        defer a.free(report);
        return vm.str(report);
    }
};

const Worker = struct {
    events: Events = .{},
    thread: std.Thread = undefined,
    pool: *Pool,
    queue: std.ArrayList(Message) = .empty,
    source: []u8,
    left: bool = false,
    mode: bubali.JitMode,
    baseline_first: bool,
    inline_counters: bool,
    fuel: u64,
    gc_interval: usize,
    counts: Counts = .{},

    fn from(vm: *VM) *Worker {
        return @ptrCast(@alignCast(vm.options.host_data.?));
    }

    fn entry(worker: *Worker) void {
        worker.run() catch |err| {
            if (!worker.pool.stopped.load(.acquire)) {
                std.debug.print("Test262 agent failed ({t})\n", .{err});
                worker.pool.failed.store(true, .release);
            }
        };
    }

    fn run(worker: *Worker) Error!void {
        var vm = try VM.init(a, .{
            .io = worker.pool.io,
            .host_data = worker,
            .interrupt = &worker.pool.stopped,
            .jit = worker.mode,
            .baseline_first = worker.baseline_first,
            .inline_counters = worker.inline_counters,
            .fuel = worker.fuel,
            .gc_interval = worker.gc_interval,
        });
        defer vm.deinit();
        defer worker.counts.add(vm.stats);
        defer worker.events.deinit(&vm);
        const host = try vm.object(.object, .ordinary);
        try vm.builtin(vm.globalObject(), "$262", host);
        const agent = try common(&vm, host);
        try method(&vm, vm.globalObject(), "setTimeout", 2, setTimeout);
        try method(&vm, agent, "receiveBroadcast", 1, receive);
        try method(&vm, agent, "report", 1, report);
        try method(&vm, agent, "leaving", 0, leaving);
        _ = vm.eval(worker.source, "<agent>") catch |err| {
            if (!vm.interrupted()) std.debug.print("Agent error: {s}\n", .{if (err == error.Exception) vm.valueText(vm.temp(), vm.exception) catch "" else vm.diagnostic.message});
            return err;
        };
        while (!worker.left and !vm.interrupted() and worker.events.pending(&vm)) try worker.events.step(&vm);
    }

    fn setTimeout(vm: *VM, _: V, args: []const V) Error!V {
        return from(vm).events.setTimeout(vm, args);
    }

    fn receive(vm: *VM, _: V, args: []const V) Error!V {
        const worker = from(vm);
        const pool = worker.pool;
        const msg = blk: {
            pool.mutex.lockUncancelable(pool.io);
            defer pool.mutex.unlock(pool.io);
            while (worker.queue.items.len == 0) {
                if (vm.interrupted()) return error.ExecutionLimit;
                pool.cond.waitUncancelable(pool.io, &pool.mutex);
            }
            break :blk worker.queue.orderedRemove(0);
        };
        defer msg.block.release();
        const value = try vm.importSharedBuffer(msg.block);
        _ = try vm.call(arg(args, 0), V.undef, &.{ value, V.num(msg.id) });
        return V.undef;
    }

    fn report(vm: *VM, _: V, args: []const V) Error!V {
        const pool = from(vm).pool;
        const copy = try a.dupe(u8, try vm.string(arg(args, 0)));
        errdefer a.free(copy);
        pool.mutex.lockUncancelable(pool.io);
        defer pool.mutex.unlock(pool.io);
        try pool.reports.append(a, copy);
        return V.undef;
    }
    fn leaving(vm: *VM, _: V, _: []const V) Error!V {
        from(vm).left = true;
        return V.undef;
    }
};

fn arg(args: []const V, i: usize) V {
    return if (args.len > i) args[i] else V.undef;
}

fn method(vm: *VM, obj: V, name: []const u8, len: u32, callback: bubali.HostFunction) Error!void {
    try vm.builtin(obj, name, try vm.hostFunction(name, len, callback));
}

fn common(vm: *VM, host: V) Error!V {
    const agent = try vm.object(.object, .ordinary);
    try vm.builtin(host, "agent", agent);
    try method(vm, agent, "monotonicNow", 0, monotonic);
    try method(vm, agent, "sleep", 1, sleep);
    return agent;
}

fn monotonic(vm: *VM, _: V, _: []const V) Error!V {
    return V.num(@as(f64, @floatFromInt(Io.Clock.awake.now(vm.clockIo()).nanoseconds)) / 1e6);
}

fn sleep(vm: *VM, _: V, args: []const V) Error!V {
    const ms = @min(30000, @max(0, try vm.number(arg(args, 0))));
    Io.sleep(vm.clockIo(), .fromNanoseconds(@intFromFloat(@ceil(ms * 1e6))), .awake) catch return error.ExecutionLimit;
    return V.undef;
}
