//! Summarize paired trial JSONL without pooling operations from faster
//! processes. A workload must pass every process to enter a group ratio.
const std = @import("std");
const records = @import("bench_records.zig");
const Work = records.Work;
const asFloat = records.asFloat;
const median = records.median;
const repeats = @import("bench_repeats.zig");
const Str = []const u8;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const List = std.ArrayList(f64);
const Pair = struct {
    n: usize = 0,
    faster: usize = 0,
    ties: usize = 0,
    log_ratio: f64 = 0,
    rss_n: usize = 0,
    log_rss: f64 = 0,

    fn add(pair: *Pair, first: f64, second: f64, first_rss: f64, second_rss: f64) void {
        if (first == 0 or second == 0) return;
        pair.n += 1;
        pair.faster += @intFromBool(first < second);
        pair.ties += @intFromBool(first == second);
        pair.log_ratio += @log(first / second);
        if (first_rss != 0 and second_rss != 0) {
            pair.rss_n += 1;
            pair.log_rss += @log(first_rss / second_rss);
        }
    }
};

const Group = struct {
    name: Str,
    logs: []f64,
    wins: []usize,
    pairs: []Pair,
    total: usize = 0,
    n: usize = 0,
    fn init(a: Allocator, name: Str, len: usize) !Group {
        const self = Group{ .name = name, .logs = try a.alloc(f64, len), .wins = try a.alloc(usize, len), .pairs = try a.alloc(Pair, len * len) };
        @memset(self.logs, 0);
        @memset(self.wins, 0);
        @memset(self.pairs, .{});
        return self;
    }
    fn accepts(g: *const Group, key: Str) bool {
        if (g.name[g.name.len - 1] == '/') return std.mem.startsWith(u8, key, g.name);
        if (std.mem.eql(u8, g.name, "warm")) return std.mem.startsWith(u8, key, "libraries/") or std.mem.startsWith(u8, key, "octane/");
        if (std.mem.startsWith(u8, key, "startup/")) return false;
        if (std.mem.eql(u8, g.name, "all-except-startup")) return true;
        const sum = std.mem.eql(u8, key, "zig/sum") or std.mem.eql(u8, key, "rust/sumSquares");
        if (std.mem.eql(u8, g.name, "all-except-startup-and-sums")) return !sum;
        if (!std.mem.startsWith(u8, key, "zig/") and !std.mem.startsWith(u8, key, "rust/")) return false;
        if (std.mem.eql(u8, g.name, "micro")) return true;
        if (sum) return false;
        return std.mem.eql(u8, g.name, "micro-without-sums") or !std.mem.eql(u8, key, "zig/calls");
    }
    fn add(self: *Group, values: []const f64, memory: []const f64, complete: bool) void {
        self.total += 1;
        // Pairwise comparisons admit a case only when both engines in the
        // pair completed every trial and passed the same result checks.
        for (values, 0..) |v, i| for (i + 1..values.len) |j| {
            self.pairs[i * values.len + j].add(v, values[j], memory[i], memory[j]);
        };
        if (!complete) return;
        const lowest = std.mem.min(f64, values);
        for (values, 0..) |v, i| {
            self.wins[i] += @intFromBool(v == lowest);
            self.logs[i] += @log(v / values[0]);
        }
        self.n += 1;
    }
};

// A ratio of medians and a median of paired ratios answer different
// questions. Retain both, matching processes by trial ID even when the
// driver rotates the order or resumes an interrupted run.
fn pairedTrials(out: *Writer, a: Allocator, key: Str, w: *const Work, first: Str, second: Str) !void {
    var ratios: List = .empty;
    defer ratios.deinit(a);
    var wins: usize = 0;
    var ties: usize = 0;
    for (w.points.items) |p| {
        if (p.ns == 0 or !std.mem.eql(u8, p.name, first)) continue;
        for (w.points.items) |q| {
            if (q.trial != p.trial or q.ns == 0 or !std.mem.eql(u8, q.name, second)) continue;
            try ratios.append(a, p.ns / q.ns);
            wins += @intFromBool(p.ns < q.ns);
            ties += @intFromBool(p.ns == q.ns);
            break;
        }
    }
    const n = ratios.items.len;
    if (n != w.max_trial or n == 0) return;
    const middle = median(ratios.items);
    try out.print("{s}\t{s}\t{s}\t{d}\t{d}\t{d}\t{d}\t{d:.6}\t{d:.6}\t{d:.6}\n", .{
        key, first, second, n, wins, ties, n - wins - ties, middle, ratios.items[0], ratios.items[n - 1],
    });
}

fn summarize(a: Allocator, text: Str, out: *Writer) !u8 {
    return summarizeRun(a, try records.parse(a, text), out);
}

fn summarizeRun(a: Allocator, run: records.Run, out: *Writer) !u8 {
    const count = run.order.len;
    const order = run.order;
    const names = [_]Str{ "zig/", "rust/", "micro", "micro-without-sums", "micro-without-sums-or-calls", "octane/", "libraries/", "load/", "wasm/", "startup/", "warm", "all-except-startup", "all-except-startup-and-sums" };
    var groups: [names.len]Group = undefined;
    for (&groups, names) |*g, name| g.* = try Group.init(a, name, count);

    try out.writeAll("workload\tengine\ttrials\tns/op\tMAD%\tRSS_KiB\tprocess_CPU_us\n");
    var bad: usize = 0;
    const values = try a.alloc(f64, count);
    const memory = try a.alloc(f64, count);
    for (run.keys) |key| {
        const w = run.cases.get(key).?;
        var complete = w.failed == 0;
        @memset(values, 0);
        @memset(memory, 0);
        for (order, 0..) |engine, i| {
            var times: List = .empty;
            var rss: List = .empty;
            var cpu: List = .empty;
            for (w.points.items) |p| {
                if (p.ns == 0 or !std.mem.eql(u8, p.name, engine)) continue;
                try times.append(a, p.ns);
                if (p.rss) |r| try rss.append(a, asFloat(r));
                if (p.cpu) |r| try cpu.append(a, asFloat(r));
            }
            if (times.items.len != w.max_trial) {
                try out.print("{s}\t{s}\t{d}/{d}\tFAIL\n", .{ key, engine, times.items.len, w.max_trial });
                complete = false;
                continue;
            }
            const ns = median(times.items);
            values[i] = ns;
            for (times.items) |*v| v.* = @abs(v.* - ns);
            try out.print("{s}\t{s}\t{d}\t{d:.2}\t{d:.2}\t", .{ key, engine, w.max_trial, ns, median(times.items) * 100 / ns });
            if (rss.items.len == w.max_trial) {
                memory[i] = median(rss.items);
                try out.print("{d:.0}", .{memory[i]});
            }
            try out.writeByte('\t');
            if (cpu.items.len != 0) try out.print("{d:.0}", .{median(cpu.items)});
            try out.writeByte('\n');
        }
        if (!complete) bad += 1;
        for (&groups) |*g| if (g.accepts(key)) g.add(values, memory, complete);
    }

    try out.writeAll("\ngroup\tengine\tcases\tlowest_median\tgeomean_time_over_zig\n");
    for (groups) |g| {
        if (g.n == 0) continue;
        for (order, 0..) |engine, i|
            try out.print("{s}\t{s}\t{d}\t{d}\t{d:.4}\n", .{ g.name, engine, g.n, g.wins[i], @exp(g.logs[i] / asFloat(g.n)) });
    }
    if (count > 1) {
        try out.writeAll("\ngroup\tfirst\tsecond\tshared\ttotal\tfirst_faster\tties\tsecond_faster\tgeomean_time_first_over_second\tRSS_cases\tgeomean_RSS_first_over_second\n");
        for (groups) |g| {
            if (g.total == 0) continue;
            for (order, 0..) |first, i| for (i + 1..count) |j| {
                const p = g.pairs[i * count + j];
                try out.print("{s}\t{s}\t{s}\t{d}\t{d}\t{d}\t{d}\t{d}\t", .{ g.name, first, order[j], p.n, g.total, p.faster, p.ties, p.n - p.ties - p.faster });
                if (p.n > 0) try out.print("{d:.4}", .{@exp(p.log_ratio / asFloat(p.n))});
                try out.print("\t{d}\t", .{p.rss_n});
                if (p.rss_n > 0) try out.print("{d:.4}", .{@exp(p.log_rss / asFloat(p.rss_n))});
                try out.writeByte('\n');
            };
        }
        try out.writeAll("\nworkload\tfirst\tsecond\tmatched\tfirst_faster\tties\tsecond_faster\tmedian_time_first_over_second\tmin_time_first_over_second\tmax_time_first_over_second\n");
        for (run.keys) |key| {
            const w = run.cases.getPtr(key).?;
            for (order, 0..) |first, i| for (order[i + 1 ..]) |second| {
                try pairedTrials(out, a, key, w, first, second);
            };
        }
    }
    if (bad > 0 and !@import("builtin").is_test) std.debug.print("{d} incomplete cases excluded from all-engine ratios. Pairwise rows use shared successes.\n", .{bad});
    return if (bad == 0) 0 else 1;
}
pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const paired = args.len > 1 and std.mem.eql(u8, args[1], "--paired");
    const pool = args.len > 1 and std.mem.eql(u8, args[1], "--pool");
    const multiple = pool or paired or (args.len > 1 and std.mem.eql(u8, args[1], "--repeat"));
    const noise = args.len > 1 and std.mem.eql(u8, args[1], "--sensitivity");
    if (if (multiple) args.len < 4 else if (noise) args.len != 3 else args.len != 2) {
        std.debug.print("Usage: zig build report -- results.jsonl\n       zig build report -- --repeat a.jsonl b.jsonl [...]\n       zig build report -- --paired a.jsonl b.jsonl [...]\n       zig build report -- --pool a.jsonl b.jsonl [...]\n       zig build report -- --sensitivity pinned.jsonl\n", .{});
        return 2;
    }
    var buf: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const status: u8 = if (noise) blk: {
        const input = try std.Io.Dir.cwd().readFileAlloc(init.io, args[2], a, .limited(128 * 1024 * 1024));
        const run = try records.parse(a, input);
        try repeats.sensitivity(a, run, &output.interface);
        break :blk 0;
    } else if (multiple) blk: {
        const runs = try a.alloc(records.Run, args.len - 2);
        for (runs, args[2..]) |*r, file| {
            const input = try std.Io.Dir.cwd().readFileAlloc(init.io, file, a, .limited(128 * 1024 * 1024));
            r.* = try records.parse(a, input);
        }
        if (pool) break :blk try summarizeRun(a, try repeats.pool(a, runs), &output.interface);
        if (paired) try repeats.paired(a, runs, &output.interface) else try repeats.compare(a, runs, &output.interface);
        break :blk 0;
    } else try summarize(a, try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], a, .limited(128 * 1024 * 1024)), &output.interface);
    try output.interface.flush();
    return status;
}

test "process medians have equal weight, including a two-sample process" {
    const input =
        \\{"suite":"zig","name":"test","trial":1,"position":1,"engine":"zig","measurement":{"signature":"1","warmed":1,"warmCalls":1,"times":[{"ms":1,"calls":10},{"ms":1,"calls":5}]}}
        \\{"suite":"zig","name":"test","trial":2,"position":1,"engine":"zig","measurement":{"signature":"1","warmed":1,"warmCalls":1,"times":[{"ms":3,"calls":10}]}}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var output: Writer.Allocating = .init(arena.allocator());
    try std.testing.expectEqual(0, try summarize(arena.allocator(), input, &output.writer));
    try std.testing.expect(std.mem.find(u8, output.written(), "225000.00\t33.33") != null);
}

test "one missing engine excludes only incomplete pairs" {
    const input =
        \\{"suite":"load","name":"front","trial":1,"planned":1,"position":1,"engine":"v8","wall_ns":500,"output":"result","rss_kib":200}
        \\{"suite":"load","name":"front","trial":1,"planned":1,"position":2,"engine":"rust","failure":"EngineFailed"}
        \\{"suite":"load","name":"front","trial":1,"planned":1,"position":3,"engine":"zig","wall_ns":1000,"output":"result","rss_kib":100}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var out: Writer.Allocating = .init(arena.allocator());
    try std.testing.expectEqual(1, try summarize(arena.allocator(), input, &out.writer));
    try std.testing.expect(std.mem.find(u8, out.written(), "load/\tzig\tv8\t1\t1\t0\t0\t1\t2.0000\t1\t0.5000") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "load/front\tzig\tv8\t1\t0\t0\t1\t2.000000") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "load/front\tzig\trust") == null);
    try std.testing.expect(std.mem.find(u8, out.written(), "load/\tzig\trust\t0\t1\t0\t0\t0\t\t0\t\n") != null);
}

test "planned trials detect truncation and reject duplicate failures" {
    const row =
        \\{"suite":"startup","name":"print","trial":1,"planned":2,"position":1,"engine":"zig","wall_ns":500}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var out: Writer.Allocating = .init(arena.allocator());
    try std.testing.expectEqual(1, try summarize(arena.allocator(), row, &out.writer));
    try std.testing.expect(std.mem.find(u8, out.written(), "1/2\tFAIL") != null);
    const failure =
        \\{"suite":"startup","name":"print","trial":1,"planned":2,"position":1,"engine":"zig","failure":"timeout"}
    ;
    try std.testing.expectError(error.DuplicateTrial, summarize(arena.allocator(), failure ++ "\n" ++ row, &out.writer));
}

test "match by trial ID, preserve ties and skip incomplete pairs" {
    const input =
        \\{"suite":"startup","name":"print","trial":2,"planned":3,"position":1,"engine":"zig","wall_ns":900}
        \\{"suite":"startup","name":"print","trial":1,"planned":3,"position":1,"engine":"rust","wall_ns":100}
        \\{"suite":"startup","name":"print","trial":1,"planned":3,"position":2,"engine":"zig","wall_ns":50}
        \\{"suite":"startup","name":"print","trial":3,"planned":3,"position":1,"engine":"rust","wall_ns":200}
        \\{"suite":"startup","name":"print","trial":3,"planned":3,"position":2,"engine":"zig","wall_ns":200}
        \\{"suite":"startup","name":"print","trial":2,"planned":3,"position":2,"engine":"rust","wall_ns":300}
        \\{"suite":"startup","name":"print","trial":1,"planned":3,"position":3,"engine":"v8","wall_ns":100}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var out: Writer.Allocating = .init(arena.allocator());
    try std.testing.expectEqual(1, try summarize(arena.allocator(), input, &out.writer));
    const start = std.mem.find(u8, out.written(), "\nworkload\tfirst") orelse return error.MissingTrials;
    const pairs = out.written()[start..];
    try std.testing.expect(std.mem.endsWith(u8, pairs, "\nstartup/print\tzig\trust\t3\t1\t1\t1\t1.000000\t0.500000\t3.000000\n"));
    try std.testing.expect(std.mem.find(u8, pairs, "v8") == null);
}

test "microbenchmark sensitivity groups exclude only the named exact arithmetic loops" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const all = try Group.init(arena.allocator(), "micro", 0);
    const sums = try Group.init(arena.allocator(), "micro-without-sums", 0);
    const calls = try Group.init(arena.allocator(), "micro-without-sums-or-calls", 0);
    for ([_]Str{ "zig/sum", "rust/sumSquares" }) |key| {
        try std.testing.expect(all.accepts(key));
        try std.testing.expect(!sums.accepts(key));
        try std.testing.expect(!calls.accepts(key));
    }
    try std.testing.expect(all.accepts("zig/calls"));
    try std.testing.expect(sums.accepts("zig/calls"));
    try std.testing.expect(!calls.accepts("zig/calls"));
    try std.testing.expect(calls.accepts("rust/callbacks"));
    try std.testing.expect(calls.accepts("zig/recursive"));
    try std.testing.expect(!calls.accepts("libraries/acorn"));
}

test "warm combines libraries and Octane, and cold starts stay separate" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const warm = try Group.init(arena.allocator(), "warm", 0);
    const all = try Group.init(arena.allocator(), "all-except-startup", 0);
    const filtered = try Group.init(arena.allocator(), "all-except-startup-and-sums", 0);
    for ([_]Str{ "libraries/marked", "octane/raytrace" }) |key| try std.testing.expect(warm.accepts(key));
    for ([_]Str{ "load/marked", "zig/sum", "rust/sumSquares", "guarded/sum-array" }) |key| {
        try std.testing.expect(!warm.accepts(key));
        try std.testing.expect(all.accepts(key));
    }
    try std.testing.expect(filtered.accepts("guarded/sum-array"));
    try std.testing.expect(filtered.accepts("load/marked"));
    try std.testing.expect(!filtered.accepts("zig/sum"));
    try std.testing.expect(!filtered.accepts("rust/sumSquares"));
    for ([_]Group{ warm, all, filtered }) |g| try std.testing.expect(!g.accepts("startup/print"));
}

test "repeats preserve order by trial ID, ties and rank reversals" {
    const left =
        \\{"suite":"load","name":"case","engine":"zig","trial":2,"position":2,"planned":2,"wall_ns":40,"output":"x","rss_kib":200}
        \\{"suite":"load","name":"case","engine":"v8","trial":1,"position":2,"planned":2,"wall_ns":25,"output":"x","rss_kib":100}
        \\{"suite":"load","name":"case","engine":"zig","trial":1,"position":1,"planned":2,"wall_ns":10,"output":"x","rss_kib":200}
        \\{"suite":"load","name":"case","engine":"v8","trial":2,"position":1,"planned":2,"wall_ns":75,"output":"x","rss_kib":100}
    ;
    const right =
        \\{"suite":"load","name":"case","engine":"v8","trial":1,"position":1,"planned":2,"wall_ns":10,"output":"x","rss_kib":100}
        \\{"suite":"load","name":"case","engine":"zig","trial":1,"position":2,"planned":2,"wall_ns":10,"output":"x","rss_kib":200}
        \\{"suite":"load","name":"case","engine":"v8","trial":2,"position":2,"planned":2,"wall_ns":30,"output":"x","rss_kib":100}
        \\{"suite":"load","name":"case","engine":"zig","trial":2,"position":1,"planned":2,"wall_ns":70,"output":"x","rss_kib":200}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: Writer.Allocating = .init(a);
    const runs = [_]records.Run{ try records.parse(a, left), try records.parse(a, right) };
    try repeats.compare(a, &runs, &out.writer);
    try std.testing.expect(std.mem.find(u8, out.written(), "load/case\tns/op\tvaries\t2.000000\tzig\tv8") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "load/case\tRSS_KiB\tv8\t2.000000\tv8\tv8") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "ns/op\tzig\tv8\t1\t0\t1\t2\t1\t1\t0.500000\t2.000000") != null);
    const merged = try repeats.pool(a, &runs);
    var pooled: Writer.Allocating = .init(a);
    try std.testing.expectEqual(0, try summarizeRun(a, merged, &pooled.writer));
    try std.testing.expect(std.mem.find(u8, pooled.written(), "load/case\tzig\t4\t25.00\t") != null);
    try std.testing.expect(std.mem.find(u8, pooled.written(), "load/case\tzig\tv8\t4\t2\t1\t1\t0.766667\t") != null);
    var pairs: Writer.Allocating = .init(a);
    try repeats.paired(a, &runs, &pairs.writer);
    // Pair by trial even when the two engines launch in opposite order.
    // Four pairs have no finite distribution-free 95% interval.
    try std.testing.expect(std.mem.find(u8, pairs.written(), "load/case\tns/op\tzig\tv8\t4\t25.000000000\t27.500000000\t0.909090909\t0.766666667\t\t\t2\t1\t1\n") != null);
    var longer: Writer.Allocating = .init(a);
    try repeats.paired(a, &.{ runs[0], runs[1], runs[0] }, &longer.writer);
    try std.testing.expect(std.mem.find(u8, longer.written(), "0.533333333\t0.400000000\t2.333333333\t4\t1\t1\n") != null);
}

test "repeats reject partial runs and different inputs before writing any output" {
    const ok =
        \\{"suite":"load","name":"case","engine":"zig","trial":1,"position":1,"planned":1,"wall_ns":10,"output":"x"}
        \\{"suite":"load","name":"case","engine":"rust","trial":1,"position":2,"planned":1,"wall_ns":10,"output":"x"}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: Writer.Allocating = .init(a);
    const original = try records.parse(a, ok);
    for ([_]struct { Str, Str, anyerror }{
        .{ "case", "other", error.DifferentWorkloads },
        .{ "rust", "v8", error.DifferentEngines },
        .{ "\"x\"", "\"y\"", error.DifferentOutput },
        .{ "\"planned\":1", "\"planned\":2", error.IncompleteRun },
    }) |c| {
        const edited = try std.mem.replaceOwned(u8, a, ok, c[0], c[1]);
        const runs = [_]records.Run{ original, try records.parse(a, edited) };
        try std.testing.expectError(c[2], repeats.compare(a, &runs, &out.writer));
        try std.testing.expectError(c[2], repeats.paired(a, &runs, &out.writer));
        try std.testing.expectError(c[2], repeats.pool(a, &runs));
    }
    try std.testing.expectEqual(0, out.written().len);
    try repeats.compare(a, &.{ original, original }, &out.writer);
    try std.testing.expect(std.mem.find(u8, out.written(), "ns/op\ttie\t1.000000\ttie\ttie") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "RSS_KiB") == null);
}

test "contention sensitivity drops whole rounds and retains an exact threshold" {
    const input =
        \\{"suite":"rust","name":"case","engine":"zig","trial":1,"position":1,"planned":2,"cpu_us":100,"wall_ns":120000,"measurement":{"signature":"r","warmed":1,"warmCalls":1,"times":[{"ms":0.005,"calls":1}]}}
        \\{"suite":"rust","name":"case","engine":"v8","trial":1,"position":2,"planned":2,"cpu_us":100,"wall_ns":100000,"measurement":{"signature":"r","warmed":1,"warmCalls":1,"times":[{"ms":0.01,"calls":1}]}}
        \\{"suite":"rust","name":"case","engine":"v8","trial":2,"position":1,"planned":2,"cpu_us":100,"wall_ns":100000,"measurement":{"signature":"r","warmed":1,"warmCalls":1,"times":[{"ms":0.004,"calls":1}]}}
        \\{"suite":"rust","name":"case","engine":"zig","trial":2,"position":2,"planned":2,"cpu_us":100,"wall_ns":120001,"measurement":{"signature":"r","warmed":1,"warmCalls":1,"times":[{"ms":0.02,"calls":1}]}}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: Writer.Allocating = .init(a);
    const run = try records.parse(a, input);
    try repeats.sensitivity(a, run, &out.writer);
    try std.testing.expect(std.mem.find(u8, out.written(), "rust/case\t2\t1\tv8\tzig\t1\t12500.000000\t5000.000000\t0\t7000.000000\t10000.000000") != null);
    const none = try std.mem.replaceOwned(u8, a, input, "120000", "120001");
    try repeats.sensitivity(a, try records.parse(a, none), &out.writer);
    try std.testing.expect(std.mem.find(u8, out.written(), "rust/case\t2\t0\tv8\tnone\t2\t12500.000000\t\t0\t7000.000000\t\n") != null);
}
