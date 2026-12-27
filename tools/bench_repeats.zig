//! Compare complete benchmark runs. Match processes by file and trial
//! before comparing leaders, estimating paired ratios or pooling trials.
const std = @import("std");
const records = @import("bench_records.zig");
const Str = []const u8;
const Writer = std.Io.Writer;
const Allocator = std.mem.Allocator;

const Observation = struct {
    name: Str,
    metric: Str,
    runs: usize,
    engines: []const Str,
    trials: usize,
    // Run-major order, followed by engine and then trial ID. The process
    // ordering can rotate without changing a within-trial comparison.
    raw: []f64,
    medians: []f64,

    fn get(o: Observation, run: usize, id: usize) []f64 {
        const start = (run * o.engines.len + id) * o.trials;
        return o.raw[start..][0..o.trials];
    }

    fn leader(o: Observation, a: Allocator, out: *Writer) !void {
        const winners = try a.alloc(Str, o.runs);
        var minimum = std.math.inf(f64);
        var same = true;
        for (winners, 0..) |*winner, r| {
            const row = o.medians[r * o.engines.len ..][0..o.engines.len];
            const best = std.mem.findMin(f64, row);
            var second = std.math.inf(f64);
            for (row, 0..) |x, i| {
                if (i != best) second = @min(x, second);
            }
            minimum = @min(minimum, second / row[best]);
            winner.* = if (second == row[best]) "tie" else o.engines[best];
            if (!std.mem.eql(u8, winners[0], winner.*)) same = false;
        }
        try out.print("{s}\t{s}\t{s}\t{d:.6}", .{ o.name, o.metric, if (same) winners[0] else "varies", minimum });
        for (winners) |w| try out.print("\t{s}", .{w});
        try out.writeByte('\n');
    }

    fn pair(o: Observation, out: *Writer, first: usize, second: usize) !void {
        var runs = Count{};
        var trials = Count{};
        const width = o.engines.len;
        for (0..o.runs) |r| {
            runs.compare(o.medians[r * width + first], o.medians[r * width + second]);
            for (o.get(r, first), o.get(r, second)) |x, y| trials.compare(x, y);
        }
        try out.print("{s}\t{s}\t{s}\t{s}", .{ o.name, o.metric, o.engines[first], o.engines[second] });
        for ([_]Count{ runs, trials }) |c| try out.print("\t{d}\t{d}\t{d}", .{ c.first, c.equal, c.second });
        for (0..o.runs) |r| try out.print("\t{d:.6}", .{o.medians[r * width + first] / o.medians[r * width + second]});
        try out.writeByte('\n');
    }
};

const Count = struct {
    first: usize = 0,
    equal: usize = 0,
    second: usize = 0,
    fn compare(c: *Count, x: f64, y: f64) void {
        if (x < y) c.first += 1 else if (x == y) c.equal += 1 else c.second += 1;
    }
};

fn matchKeys(left: []const Str, right: []const Str) bool {
    if (left.len != right.len) return false;
    for (left, right) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    return true;
}

fn checkWork(runs: []const records.Run, key: Str) !void {
    const engines = runs[0].order;
    const base = runs[0].cases.get(key).?;
    const n = base.planned orelse return error.MissingTrialCount;
    const signature = base.signature orelse "";
    const samples = base.points.items[0].samples;
    // The parser already rejects repeated IDs and out-of-range trials.
    // Check completeness before allocating any storage based on the plan.
    for (runs) |run| {
        const w = run.cases.get(key).?;
        if (w.planned != n or w.failed != 0 or w.points.items.len % engines.len != 0 or w.points.items.len / engines.len != n) return error.IncompleteRun;
        if (!std.mem.eql(u8, w.signature orelse "", signature)) return error.DifferentOutput;
        for (w.points.items) |p| if (p.samples != samples) return error.DifferentSamples;
    }
}

fn collect(a: Allocator, runs: []const records.Run, key: Str, memory: bool) !?Observation {
    const engines = runs[0].order;
    const base = runs[0].cases.get(key).?;
    const n = base.planned.?;
    if (memory) for (runs) |r| {
        for (r.cases.get(key).?.points.items) |p| if ((p.rss orelse 0) == 0) return null;
    };
    const o = Observation{
        .name = key,
        .metric = if (memory) "RSS_KiB" else "ns/op",
        .runs = runs.len,
        .engines = engines,
        .trials = n,
        .raw = try a.alloc(f64, runs.len * base.points.items.len),
        .medians = try a.alloc(f64, runs.len * engines.len),
    };
    const temp = try a.alloc(f64, n);
    defer a.free(temp);
    for (runs, 0..) |run, r| {
        const w = run.cases.get(key).?;
        for (engines, 0..) |name, i| {
            const data = o.get(r, i);
            for (w.points.items) |p| {
                if (std.mem.eql(u8, name, p.name)) data[p.trial - 1] = if (memory) records.asFloat(p.rss.?) else p.ns;
            }
            @memcpy(temp, data);
            o.medians[r * engines.len + i] = records.median(temp);
        }
    }
    return o;
}

fn checkRuns(runs: []const records.Run) !void {
    if (runs.len < 2) return error.ExpectedRepeats;
    const engines = runs[0].order;
    if (engines.len < 2) return error.ExpectedEngines;
    for (runs[1..]) |r| {
        if (!matchKeys(engines, r.order)) return error.DifferentEngines;
        if (!matchKeys(runs[0].keys, r.keys)) return error.DifferentWorkloads;
    }
    for (runs[0].keys) |key| try checkWork(runs, key);
}

/// Combine complete runs with identical launch plans. The points keep
/// their process medians. Disjoint trial ranges prevent a zig process in
/// one file from being paired with a reference process in another.
pub fn pool(a: Allocator, runs: []const records.Run) !records.Run {
    try checkRuns(runs);
    var result = records.Run{ .cases = .empty, .keys = runs[0].keys, .order = runs[0].order };
    for (result.keys) |key| {
        const base = runs[0].cases.get(key).?;
        const width = base.planned.?;
        const trials = try std.math.mul(usize, runs.len, width);
        var work = records.Work{ .signature = base.signature, .planned = trials, .max_trial = trials };
        try work.points.ensureTotalCapacity(a, try std.math.mul(usize, runs.len, base.points.items.len));
        for (runs, 0..) |run, i| {
            for (run.cases.get(key).?.points.items) |point| {
                var p = point;
                p.trial += i * width;
                work.points.appendAssumeCapacity(p);
            }
        }
        try result.cases.put(a, key, work);
    }
    return result;
}

fn observations(a: Allocator, runs: []const records.Run) ![]const Observation {
    try checkRuns(runs);
    var rows: std.ArrayList(Observation) = .empty;
    for (runs[0].keys) |key| {
        for ([_]bool{ false, true }) |memory| {
            if (try collect(a, runs, key, memory)) |row| try rows.append(a, row);
        }
    }
    return rows.items;
}

pub fn compare(a: Allocator, runs: []const records.Run, out: *Writer) !void {
    const rows = try observations(a, runs);
    const engines = runs[0].order;
    try out.writeAll("workload\tmetric\tconsistent_leader\tnarrowest_runner_up_over_leader");
    for (0..runs.len) |i| try out.print("\tleader_{d}", .{i + 1});
    try out.writeByte('\n');
    for (rows) |o| try o.leader(a, out);

    try out.writeAll("\nworkload\tmetric\tA\tB\truns_A\truns_tied\truns_B\ttrials_A\ttrials_tied\ttrials_B");
    for (0..runs.len) |i| try out.print("\tA_over_B_{d}", .{i + 1});
    try out.writeByte('\n');
    for (rows) |o| for (0..engines.len) |i| {
        for (i + 1..engines.len) |j| try o.pair(out, i, j);
    };
}

// Return the one-based rank k for [x[k], x[n + 1 - k]]. Inverting
// the two-sided sign test leaves at most 2.5% in either tail. Work
// outwards from the mode with weights relative to C(n, floor(n/2))
// so large startup batches never have to represent 2**n.
fn medianRank(n: usize) ?usize {
    if (n < 6) return null;
    const mid = n / 2;
    const middle: f64 = if (n % 2 == 0) 0.5 else 1;
    var half = middle;
    var term: f64 = 1;
    var k = mid;
    while (k != 0) : (k -= 1) {
        term *= records.asFloat(k) / records.asFloat(n - k + 1);
        half += term;
    }
    var covered = middle;
    term = 1;
    k = mid;
    while (covered < 0.95 * half) : (k -= 1) {
        term *= records.asFloat(k) / records.asFloat(n - k + 1);
        covered += term;
    }
    return k;
}

// A single observation is one process median. Match processes by run
// and trial before sorting any samples. The ratio of engine medians and
// the median of within-trial ratios answer different questions.
fn pooledPair(o: Observation, a: Allocator, out: *Writer, first: usize, second: usize) !void {
    const n = o.trials * o.runs;
    const x = try a.alloc(f64, n);
    defer a.free(x);
    const y = try a.alloc(f64, n);
    defer a.free(y);
    const ratios = try a.alloc(f64, n);
    defer a.free(ratios);
    for (0..o.runs) |r| {
        const start = r * o.trials;
        @memcpy(x[start..][0..o.trials], o.get(r, first));
        @memcpy(y[start..][0..o.trials], o.get(r, second));
    }
    var wins = Count{};
    for (x, y, ratios) |left, right, *ratio| {
        ratio.* = left / right;
        wins.compare(left, right);
    }
    const m1 = records.median(x);
    const m2 = records.median(y);
    const matched = records.median(ratios);
    try out.print("{s}\t{s}\t{s}\t{s}\t{d}\t{d:.9}\t{d:.9}\t{d:.9}\t{d:.9}\t", .{
        o.name, o.metric, o.engines[first], o.engines[second], n, m1, m2, m1 / m2, matched,
    });
    if (medianRank(n)) |k| {
        try out.print("{d:.9}\t{d:.9}", .{ ratios[k - 1], ratios[n - k] });
    } else try out.writeByte('\t');
    try out.print("\t{d}\t{d}\t{d}\n", .{ wins.first, wins.equal, wins.second });
}

pub fn paired(a: Allocator, runs: []const records.Run, out: *Writer) !void {
    const rows = try observations(a, runs);
    try out.writeAll("workload\tmetric\tA\tB\tpairs\tmedian_A\tmedian_B\tA_over_B\tpaired_median\tpaired_low_95\tpaired_high_95\twins_A\ttied\twins_B\n");
    for (rows) |row| {
        for (0..row.engines.len) |i| {
            for (i + 1..row.engines.len) |j| try pooledPair(row, a, out, i, j);
        }
    }
}

test "paired rank intervals cover even and odd trial counts and very large startup sets" {
    try std.testing.expect(medianRank(5) == null);
    try std.testing.expectEqual(1, medianRank(6).?);
    try std.testing.expectEqual(2, medianRank(9).?);
    try std.testing.expectEqual(11, medianRank(33).?);
    try std.testing.expectEqual(495, medianRank(1053).?);
    try std.testing.expectEqual(956, medianRank(2000).?);
}

fn lowest(engines: []const Str, values: []const f64) Str {
    const i = std.mem.findMin(f64, values);
    for (values, 0..) |v, j| if (i != j and values[i] == v) return "tie";
    return engines[i];
}

/// Compare warm trials from a single-CPU run with a subset that excludes
/// a matched round whenever any engine took over 1.2 times its CPU time.
/// All medians in the subset use exactly the same set of trial numbers.
pub fn sensitivity(a: Allocator, run: records.Run, out: *Writer) !void {
    const engines = run.order;
    if (engines.len < 2) return error.ExpectedEngines;
    try out.writeAll("workload\ttrials\tretained\tall_leader\tretained_leader");
    for (engines) |e| try out.print("\t{s}_flagged\t{s}_ns\t{s}_retained_ns", .{ e, e, e });
    try out.writeByte('\n');
    const subset = try a.alloc(f64, engines.len);
    const flagged = try a.alloc(usize, engines.len);
    for (run.keys) |key| {
        if (std.mem.startsWith(u8, key, "startup/") or std.mem.startsWith(u8, key, "load/")) continue;
        const o = (try collect(a, &.{run}, key, false)).?;
        const keep = try a.alloc(bool, o.trials);
        @memset(keep, true);
        @memset(flagged, 0);
        for (run.cases.get(key).?.points.items) |p| {
            const cpu = p.cpu orelse return error.MissingCPUTime;
            if (cpu == 0 or p.wall_ns == 0) return error.MissingCPUTime;
            if (@as(u128, p.wall_ns) > @as(u128, cpu) * 1200) {
                keep[p.trial - 1] = false;
                for (engines, 0..) |id, i| {
                    if (std.mem.eql(u8, id, p.name)) flagged[i] += 1;
                }
            }
        }
        const count = std.mem.countScalar(bool, keep, true);
        if (count != 0) {
            const times = try a.alloc(f64, count);
            for (0..engines.len) |i| {
                var n: usize = 0;
                for (o.get(0, i), keep) |v, include| {
                    if (!include) continue;
                    times[n] = v;
                    n += 1;
                }
                subset[i] = records.median(times);
            }
        }
        try out.print("{s}\t{d}\t{d}\t{s}\t{s}", .{ key, o.trials, count, lowest(engines, o.medians), if (count == 0) "none" else lowest(engines, subset) });
        for (0..engines.len) |i| {
            try out.print("\t{d}\t{d:.6}\t", .{ flagged[i], o.medians[i] });
            if (count != 0) try out.print("{d:.6}", .{subset[i]});
        }
        try out.writeByte('\n');
    }
}
