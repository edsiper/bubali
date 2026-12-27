//! Opt-in instrumentation. The code and heap can disappear before the
//! report is requested. Copy labels and keep only counters in VM storage.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const Name = []const u8;
pub const Entry = struct {
    filename: Name,
    name: Name,
    line: u32,
    self_ns: u64 = 0,
    total_ns: u64 = 0,
    calls: u64 = 0,
    native: u64 = 0,
    helpers: [std.meta.tags(bc.Op).len]u64 = @splat(0),
    fn before(_: void, x: *Entry, y: *Entry) bool {
        return x.self_ns > y.self_ns;
    }
};
pub const Sample = struct {
    parent: ?*Sample,
    start: std.Io.Timestamp,
    nested: u64 = 0,
    row: *Entry,
    pub fn begin(self: *Sample, vm: *rt.Engine, code: *bc.Code) !void {
        if (code.profile == null) {
            const a = vm.storage.allocator();
            const row = try a.create(Entry);
            var line: u32 = 0;
            for (0..code.insts.len) |pc| if (code.positions.at(pc).line != 0) {
                line = code.positions.at(pc).line;
                break;
            };
            row.* = .{ .name = try a.dupe(u8, code.name), .filename = try a.dupe(u8, code.filename), .line = line };
            try vm.profiles.append(a, row);
            code.profile = row;
        }
        self.* = .{ .parent = vm.sample, .start = std.Io.Clock.awake.now(vm.clockIo()), .row = code.profile.? };
        vm.sample = self;
        self.row.calls += 1;
    }
    pub fn end(self: *Sample, vm: *rt.Engine) void {
        const ns: u64 = @intCast(std.Io.Clock.awake.now(vm.clockIo()).nanoseconds - self.start.nanoseconds);
        self.row.total_ns += ns;
        self.row.self_ns += ns -| self.nested;
        if (self.parent) |outer| outer.nested += ns;
        vm.sample = self.parent;
    }
};
pub fn write(rows: []*Entry, out: *std.Io.Writer) !void {
    std.mem.sort(*Entry, rows, {}, Entry.before);
    for (rows) |r| {
        try out.print("[profile] self_us={d} total_us={d} frames={d} native={d} {s}:{d} {s}", .{
            r.self_ns / 1000, r.total_ns / 1000, r.calls, r.native, r.filename, r.line, if (r.name.len == 0) "<anonymous>" else r.name,
        });
        for (r.helpers, 0..) |c, i| if (c != 0) {
            const op: bc.Op = @fromBackingInt(@as(u8, @intCast(i)));
            try out.print(" {t}={d}", .{ op, c });
        };
        try out.writeByte('\n');
    }
}

pub const Collections = struct {
    const Totals = struct {
        count: u64 = 0,
        roots_ns: u64 = 0,
        trace_ns: u64 = 0,
        sweep_ns: u64 = 0,
        max_ns: u64 = 0,
        peak: usize = 0,
        freed: usize = 0,

        fn writeReport(t: Totals, name: Name, out: *std.Io.Writer) !void {
            const total = t.roots_ns + t.trace_ns + t.sweep_ns;
            try out.print("[gc] {s} count={d} total_us={d} longest_us={d} roots_us={d} trace_us={d} sweep_us={d} peak_objects={d} reclaimed={d}\n", .{
                name, t.count, total / 1000, t.max_ns / 1000, t.roots_ns / 1000, t.trace_ns / 1000, t.sweep_ns / 1000, t.peak, t.freed,
            });
        }
    };
    minor: Totals = .{},
    major: Totals = .{},
    pub fn writeReport(c: Collections, out: *std.Io.Writer) !void {
        try c.minor.writeReport("minor", out);
        try c.major.writeReport("major", out);
    }
    pub const Timer = struct {
        sum: *Totals,
        io: std.Io,
        start: i96,
        prev: i96,
        peak: usize,
        pub fn init(vm: *rt.Engine, young: bool) ?Timer {
            if (!vm.options.gc_stats) return null;
            const io = vm.clockIo();
            const now = std.Io.Clock.awake.now(io).nanoseconds;
            return .{ .sum = if (young) &vm.gc_profile.minor else &vm.gc_profile.major, .io = io, .start = now, .prev = now, .peak = vm.heap.live };
        }
        pub fn finish(t: *Timer, comptime field: Name) void {
            const current = std.Io.Clock.awake.now(t.io).nanoseconds;
            @field(t.sum, field) += @intCast(current - t.prev);
            t.prev = current;
        }
        pub fn complete(t: *Timer, vm: *rt.Engine) void {
            t.finish("sweep_ns");
            const elapsed: u64 = @intCast(t.prev - t.start);
            t.sum.max_ns = @max(t.sum.max_ns, elapsed);
            t.sum.peak = @max(t.sum.peak, t.peak);
            t.sum.freed += t.peak - vm.heap.live;
            t.sum.count += 1;
            // Charge the collection separately from the mutator's self time.
            if (vm.sample) |sample| sample.nested += elapsed;
        }
    };
};
