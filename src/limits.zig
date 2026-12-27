//! Host permissions, work metering and the allowance shared by an engine and
//! its workers. The engine checks all of these in process. They bound guest
//! JavaScript, but they do not contain a memory error in the engine itself.
//! That is the job of the process sandbox in sandbox.zig.
const std = @import("std");
const Atomic = std.atomic.Value;

/// Services that a guest can only reach because the host agreed to it.
/// Everything is allowed by default, for trusted scripts.
pub const Permissions = struct {
    pub const Clock = union(enum) {
        system,
        denied,
        /// Every reading is this number of milliseconds since the epoch.
        fixed: i64,
    };
    pub const Entropy = union(enum) {
        system,
        denied,
        /// Math.random becomes a deterministic sequence chosen by the host.
        seed: u64,
    };

    /// Compile strings: eval, the Function constructors, ShadowRealm and
    /// workers started from source text. The host's own eval is unaffected.
    eval: bool = true,
    clock: Clock = .system,
    entropy: Entropy = .system,
    /// Read time zone files from the system. UTC and fixed offsets always work.
    time_zones: bool = true,
    wasm: bool = true,
    shared_memory: bool = true,
    workers: bool = true,

    pub const none: Permissions = .{
        .eval = false,
        .clock = .denied,
        .entropy = .denied,
        .time_zones = false,
        .wasm = false,
        .shared_memory = false,
        .workers = false,
    };
};

/// Native loops charge one unit of fuel for this many units of work. A unit
/// is about one byte copied or one limb multiplied.
pub const work_per_fuel = 64;

/// Lets the lexer, compiler and matchers charge an engine they do not import.
pub const Meter = struct {
    engine: *anyopaque,
    charge: *const fn (*anyopaque, usize) error{ExecutionLimit}!void,

    pub fn work(m: Meter, units: usize) error{ExecutionLimit}!void {
        return m.charge(m.engine, units);
    }
};

/// What is left for the engine that started the first worker and all of its
/// descendants. The first engine owns the group and joins every worker
/// before it goes away.
pub const Group = struct {
    fuel: ?Atomic(u64),
    memory: ?Atomic(usize),
    workers: ?Atomic(u32),
    total_fuel: u64,
    total_memory: usize,

    /// Engines take fuel in batches to keep contention away from tick().
    pub const fuel_batch = 4096;
    pub const memory_batch = 256 * 1024;

    fn take(comptime T: type, left: *Atomic(T), least: T, most: T) T {
        var old = left.load(.monotonic);
        while (true) {
            if (old < least) return 0;
            const n = @min(old, most);
            old = left.cmpxchgWeak(old, old - n, .monotonic, .monotonic) orelse return n;
        }
    }

    pub fn takeFuel(g: *Group, most: u64) u64 {
        return take(u64, &g.fuel.?, 0, most);
    }

    pub fn giveFuel(g: *Group, n: u64) void {
        if (g.fuel) |*left| _ = left.fetchAdd(n, .monotonic);
    }

    /// Returns between least and most bytes, or zero if least does not fit.
    pub fn takeMemory(g: *Group, least: usize, most: usize) usize {
        return if (g.memory) |*left| take(usize, left, least, most) else most;
    }

    pub fn giveMemory(g: *Group, n: usize) void {
        if (g.memory) |*left| _ = left.fetchAdd(n, .monotonic);
    }

    pub fn takeWorker(g: *Group) bool {
        return if (g.workers) |*left| take(u32, left, 1, 1) == 1 else true;
    }
};

test "a group never hands out more than it holds" {
    const t = std.testing;
    var g = Group{ .fuel = .init(10), .memory = .init(100), .workers = .init(1), .total_fuel = 10, .total_memory = 100 };
    try t.expectEqual(4, g.takeFuel(4));
    try t.expectEqual(6, g.takeFuel(4096));
    try t.expectEqual(0, g.takeFuel(1));
    try t.expectEqual(0, g.takeMemory(101, 200));
    try t.expectEqual(100, g.takeMemory(1, 200));
    g.giveMemory(30);
    try t.expectEqual(30, g.takeMemory(30, 30));
    try t.expect(g.takeWorker());
    try t.expect(!g.takeWorker());
}
