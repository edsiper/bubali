//! Parse trial records once and convert batches into per-process medians.
const std = @import("std");
const Record = @import("bench.zig").Record;
const Str = []const u8;
const Allocator = std.mem.Allocator;
pub const Metrics = struct {
    name: Str,
    trial: usize,
    ns: f64,
    samples: usize = 0,
    wall_ns: u64 = 0,
    rss: ?usize,
    cpu: ?u64,
};
pub const Work = struct {
    signature: ?Str = null,
    points: std.ArrayList(Metrics) = .empty,
    max_trial: usize = 0,
    planned: ?usize = null,
    failed: usize = 0,
};

fn rank(key: Str) usize {
    for ([_]Str{ "zig", "rust", "v8", "zig-off", "rust-off" }, 0..) |name, i| if (std.mem.eql(u8, key, name)) return i;
    return 5;
}
fn engineBefore(_: void, x: Str, y: Str) bool {
    if (rank(x) == rank(y)) return std.mem.lessThan(u8, x, y);
    return rank(x) < rank(y);
}

pub fn asFloat(x: anytype) f64 {
    return @floatFromInt(x);
}
pub fn median(items: []f64) f64 {
    std.mem.sort(f64, items, {}, std.sort.asc(f64));
    const i = items.len / 2;
    return if (items.len % 2 == 0) (items[i - 1] + items[i]) / 2 else items[i];
}
fn point(a: Allocator, w: *Work, r: Record) !void {
    if (r.trial == 0) return error.MissingTrial;
    if (r.planned) |total| {
        if (r.trial > total or (w.planned != null and w.planned.? != total) or w.max_trial > total) return error.InvalidTrialCount;
        w.planned = total;
    }
    if (w.planned) |total| if (r.trial > total) return error.InvalidTrialCount;
    w.max_trial = w.planned orelse @max(w.max_trial, r.trial);
    for (w.points.items) |p| if (p.trial == r.trial and std.mem.eql(u8, p.name, r.engine)) return error.DuplicateTrial;
    if (r.failure != null) {
        w.failed += 1;
        try w.points.append(a, .{ .name = r.engine, .trial = r.trial, .ns = 0, .rss = null, .cpu = null });
        return;
    }
    var ns = asFloat(r.wall_ns);
    const cold = std.mem.eql(u8, r.suite, "load");
    const startup = std.mem.eql(u8, r.suite, "startup");
    if (r.signature()) |signature| {
        if (signature.len == 0) return error.EmptySignature;
        if (w.signature) |s| if (!std.mem.eql(u8, s, signature)) return error.UncheckedMismatch;
        w.signature = signature;
    } else if (!startup) return error.MissingSignature;
    if (r.measurement) |m| {
        if (cold or startup) return error.UnexpectedTiming;
        if (m.times.len == 0) return error.MissingSamples;
        const samples = try a.alloc(f64, m.times.len);
        for (m.times, samples) |t, *s| {
            if (t.calls == 0 or !std.math.isFinite(t.ms) or t.ms <= 0) return error.InvalidTiming;
            s.* = t.ms * 1e6 / asFloat(t.calls);
        }
        ns = median(samples);
    } else if (!startup and !cold) return error.MissingTiming;
    if (ns <= 0 or !std.math.isFinite(ns)) return error.InvalidTiming;
    try w.points.append(a, .{ .name = r.engine, .trial = r.trial, .ns = ns, .wall_ns = r.wall_ns, .samples = if (r.measurement) |m| m.times.len else 0, .rss = r.rss_kib, .cpu = r.cpu_us });
}

pub const Run = struct {
    cases: std.StringHashMapUnmanaged(Work),
    order: []const Str,
    keys: []const Str,
};

pub fn parse(a: Allocator, text: Str) !Run {
    var cases: std.StringHashMapUnmanaged(Work) = .empty;
    var engines: std.StringArrayHashMapUnmanaged(void) = .empty;
    var keys: std.ArrayList(Str) = .empty;
    var rows = std.mem.tokenizeScalar(u8, text, '\n');
    while (rows.next()) |line| {
        const r = try std.json.parseFromSliceLeaky(Record, a, line, .{});
        const key = try std.mem.concat(a, u8, &.{ r.suite, "/", r.name });
        const entry = try cases.getOrPut(a, key);
        if (!entry.found_existing) {
            entry.value_ptr.* = .{};
            try keys.append(a, key);
        }
        try point(a, entry.value_ptr, r);
        try engines.put(a, r.engine, {});
    }
    if (cases.count() == 0) return error.EmptyResults;
    if (!engines.contains("zig")) return error.NoZig;
    const order = try a.dupe(Str, engines.keys());
    std.mem.sort(Str, order, {}, engineBefore);
    std.mem.sort(Str, keys.items, {}, struct {
        fn less(_: void, x: Str, y: Str) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    return .{ .cases = cases, .order = order, .keys = keys.items };
}
