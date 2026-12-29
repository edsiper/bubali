//! Randomized paired trials. Each engine gets a fresh process for each
//! case. The first engine in the table (d8 when supplied) is the result
//! oracle, independently of its shuffled execution position.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const print = std.debug.print;
const Suite = enum { startup, zig, rust, octane, libraries, load, wasm, guarded };
const Case = struct {
    suite: Suite,
    name: Str,
    signature: ?Str = null,
};
const Engine = struct { name: Str, path: Str, rust_shell: bool = false, flag: ?Str = null };
pub const Point = struct { ms: f64, calls: u64 };
pub const Timing = struct { signature: Str, warmed: f64, warmCalls: u64, times: []const Point };
pub const Record = struct {
    suite: Str,
    name: Str,
    trial: usize,
    planned: ?usize = null,
    position: usize,
    engine: Str,
    executable_copy: usize = 1,
    wall_ns: u64 = 0,
    cpu_us: ?u64 = null,
    rss_kib: ?usize = null,
    measurement: ?Timing = null,
    failure: ?Str = null,
    output: ?Str = null,

    pub fn signature(r: Record) ?Str {
        return if (r.measurement) |t| t.signature else r.output;
    }
};
const Options = struct {
    zig: Str,
    previous: ?Str = null,
    rust: ?Str = null,
    v8: ?Str = null,
    workloads: ?Str = null,
    octane: ?Str = null,
    libraries: ?Str = null,
    filter: ?Str = null,
    @"resume": ?Str = null,
    samples: usize = 7,
    trials: usize = 5,
    copies: usize = 1,
    startup: usize = 31,
    warmup: usize = 250,
    ms: usize = 100,
    seed: u64 = 4367,
    timeout: usize = 180,
    interpreter: bool = false,
    @"interpreter-only": bool = false,
    wasm: bool = false,
    cold: bool = false,
    allocations: bool = false,
    searches: bool = false,
    @"sparse-searches": bool = false,
    guarded: bool = false,
    @"rust-interpreter": bool = false,
    @"v8-jitless": bool = false,
};
const usage =
    \\zig build compare -Doptimize=fast -- [options] > results.jsonl
    \\  --previous=PATH       Include an earlier Zig build as a control
    \\  --v8=PATH             Include standalone d8 as the reference
    \\  --rust=PATH           Include Rust Bump with its --d8 host
    \\  --workloads=PATH      Add the Rust project workloads.js file
    \\  --octane=DIR          Add five standalone Octane programs
    \\  --libraries=DIR       Add third-party library workloads from benchmark-data
    \\  --cold                Also measure fresh library loads and first use
    \\  --wasm                Add six WebAssembly workloads with scalar checks
    \\  --allocations         Add three controls for the allocation workload
    \\  --searches            Add five dense Array search workloads
    \\  --sparse-searches     Add five sparse Array search workloads
    \\  --guarded             Add 35 focused JavaScript workloads
    \\  --interpreter         Also measure Zig with --jit=off
    \\  --interpreter-only    Disable JITs for all supplied engines, including --previous
    \\  --rust-interpreter    Also measure Rust with --no-jit
    \\  --v8-jitless          Also measure d8 with --jitless (JS only)
    \\  --filter=SUBSTRING    Match suite/name, including startup/print
    \\  --resume=FILE         Check and re-emit a complete prefix before continuing
    \\  --copies=N            Rotate each executable through PATH, PATH.2, ..., PATH.N
    \\  --samples=7 --trials=5 --startup=31 --warmup=250 --ms=100
    \\  --seed=4367 --timeout=180
    \\Warmup and sample durations are in milliseconds. Timeout is in seconds.
    \\
;

fn options(args: []const Str) !Options {
    if (args.len < 2) return error.MissingEngine;
    var o = Options{ .zig = args[1] };
    outer: for (args[2..]) |arg| {
        inline for (@typeInfo(Options).@"struct".field_names) |key| {
            if (@FieldType(Options, key) == bool) {
                if (std.mem.eql(u8, arg, "--" ++ key)) {
                    @field(o, key) = true;
                    continue :outer;
                }
                continue;
            }
            const prefix = "--" ++ key ++ "=";
            if (std.mem.startsWith(u8, arg, prefix)) {
                const value = arg[prefix.len..];
                if (value.len == 0) return error.EmptyValue;
                const T = @TypeOf(@field(o, key));
                @field(o, key) = if (T == Str or T == ?Str) value else try std.fmt.parseUnsigned(T, value, 10);
                continue :outer;
            }
        }
        print("Unknown option {s}\n", .{arg});
        return error.InvalidOption;
    }
    if (o.samples == 0 or o.ms == 0 or o.timeout == 0 or o.copies == 0 or (o.trials == 0 and o.startup == 0)) return error.InvalidCount;
    if (o.cold and o.libraries == null) return error.MissingLibraries;
    if (o.@"rust-interpreter" and o.rust == null) return error.MissingRust;
    if (o.@"v8-jitless" and o.v8 == null) return error.MissingV8;
    if (o.@"interpreter-only" and (o.interpreter or o.@"v8-jitless" or o.@"rust-interpreter")) return error.ConflictingModes;
    if (o.wasm and (o.@"v8-jitless" or (o.@"interpreter-only" and o.v8 != null))) return error.JitlessWithWasm;
    return o;
}

fn names(a: Allocator, list: *std.ArrayList(Case), o: Options, suite: Suite, keys: Str) !void {
    var it = std.mem.tokenizeScalar(u8, keys, ' ');
    while (it.next()) |key| {
        if (o.filter) |part| {
            const full = try std.mem.concat(a, u8, &.{ @tagName(suite), "/", key });
            defer a.free(full);
            if (std.mem.find(u8, full, part) == null) continue;
        }
        try list.append(a, .{ .suite = suite, .name = key });
    }
}

// Use wait4 statistics on Linux. Drain both pipes concurrently and apply
// a single absolute deadline even if the child keeps writing diagnostics.
fn measureProcess(a: Allocator, io: Io, argv: []const Str, seconds: usize, record: *Record) !Str {
    const result = try @import("child.zig").run(a, io, argv, null, seconds);
    record.wall_ns = result.elapsed;
    const status = result.status;
    const stats = result.usage;
    if (stats.getMaxRss()) |bytes| record.rss_kib = bytes / 1024;
    if (@import("builtin").os.tag == .linux) if (stats.rusage) |ru| {
        record.cpu_us = @intCast((ru.utime.sec + ru.stime.sec) * 1000000 + ru.utime.usec + ru.stime.usec);
    };
    if (!status.success()) {
        const message = result.diagnostic();
        print("{f} {s}\n", .{ status, message[0..@min(message.len, 320)] });
        return error.EngineFailed;
    }
    return std.mem.trim(u8, result.stdout, " \t\r\n");
}

// Different copies of the same executable can have different page cache
// placement. The caller stages the copies before timing. Rotate once per
// paired trial, independently of the shuffle and any resumed prefix.
fn copyIndex(trial: usize, copies: usize) usize {
    return (trial - 1) % copies + 1;
}

fn executable(a: Allocator, path: Str, copy: usize) !Str {
    if (copy == 1) return path;
    return std.fmt.allocPrint(a, "{s}.{d}", .{ path, copy });
}

fn run(a: Allocator, io: Io, o: Options, engine: Engine, case: Case, record: *Record) !void {
    var argv: std.ArrayList(Str) = .empty;
    try argv.append(a, try executable(a, engine.path, record.executable_copy));
    // Rust provides performance.now() and the d8 host in this mode.
    if (engine.rust_shell) try argv.append(a, "--d8");
    if (engine.flag) |flag| try argv.append(a, flag);
    switch (case.suite) {
        .startup => {
            try argv.appendSlice(a, &.{ "-e", "print(6 * 7)" });
            const result = try measureProcess(a, io, argv.items, o.timeout, record);
            if (!std.mem.eql(u8, result, "42")) return error.InvalidStartupOutput;
            return;
        },
        .zig => try argv.append(a, if (std.mem.startsWith(u8, case.name, "allocation-"))
            "benchmarks/allocations.js"
        else if (std.mem.startsWith(u8, case.name, "search-"))
            "benchmarks/searches.js"
        else
            "benchmarks/run.js"),
        .guarded => try argv.append(a, "benchmarks/guarded.js"),
        .wasm => try argv.append(a, "benchmarks/wasm.js"),
        .rust => try argv.append(a, o.workloads.?),
        .libraries, .load => {
            try argv.append(a, "benchmarks/host.js");
            const files: []const Str = if (std.mem.eql(u8, case.name, "acorn")) &.{ "acorn", "acorn-source" } else if (std.mem.eql(u8, case.name, "react")) &.{ "react", "render" } else if (std.mem.eql(u8, case.name, "prettier")) &.{ "prettier2", "parser-babel" } else &.{case.name};
            for (files) |file| try argv.append(a, try std.fmt.allocPrint(a, "{s}/{s}.js", .{ o.libraries.?, file }));
            try argv.append(a, "benchmarks/libraries.js");
            if (case.suite == .load) {
                try argv.appendSlice(a, &.{ "benchmarks/load.js", "--", "libraries", case.name });
                const answer = try measureProcess(a, io, argv.items, o.timeout, record);
                if (answer.len == 0 or answer.len > 4096 or std.mem.findScalar(u8, answer, '\n') != null) return error.InvalidOutput;
                record.output = answer;
                return;
            }
        },
        .octane => {
            try argv.append(a, try std.fs.path.join(a, &.{ o.octane.?, "base.js" }));
            try argv.append(a, try std.fmt.allocPrint(a, "{s}/{s}.js", .{ o.octane.?, case.name }));
        },
    }
    // Guard probes share the Zig workload interface and alternating inputs.
    const protocol = if (case.suite == .guarded) "zig" else @tagName(case.suite);
    try argv.appendSlice(a, &.{ "benchmarks/measure.js", "--", protocol, case.name });
    for ([_]usize{ o.warmup, o.ms, o.samples }) |n| try argv.append(a, try std.fmt.allocPrint(a, "{d}", .{n}));
    if (case.suite == .wasm) {
        const path = try std.fmt.allocPrint(a, "benchmarks/wasm/{s}.wasm", .{case.name});
        const module = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(4096));
        try argv.append(a, try std.fmt.allocPrint(a, "{x}", .{module}));
    }
    const text = try measureProcess(a, io, argv.items, o.timeout, record);
    const timing = std.json.parseFromSliceLeaky(Timing, a, text, .{}) catch |e| {
        print("Invalid response {s}\n", .{text[0..@min(text.len, 320)]});
        return e;
    };
    try validateTiming(timing, o.samples);
    record.measurement = timing;
}

fn validateTiming(timing: Timing, samples: usize) !void {
    if (timing.signature.len == 0 or timing.warmCalls == 0 or timing.times.len != samples or timing.warmed < 0 or !std.math.isFinite(timing.warmed)) return error.InvalidMeasurement;
    for (timing.times) |point| if (point.calls == 0 or point.ms <= 0 or !std.math.isFinite(point.ms)) return error.InvalidSample;
}

// Resume only at an engine-group boundary. Replaying the shuffles with
// the original seed reproduces each engine position and reference digest.
fn restore(a: Allocator, line: Str, want: Record, samples: usize) !Record {
    const got = try std.json.parseFromSliceLeaky(Record, a, line, .{});
    if (!std.mem.eql(u8, want.suite, got.suite) or !std.mem.eql(u8, want.name, got.name) or
        !std.mem.eql(u8, want.engine, got.engine) or got.trial != want.trial or
        got.position != want.position or got.planned != want.planned or
        got.executable_copy != want.executable_copy) return error.ScheduleMismatch;
    if (got.failure != null or got.wall_ns == 0) return error.InvalidPrefix;
    if (std.mem.eql(u8, got.suite, "startup")) {
        if (got.measurement != null or got.output != null) return error.InvalidStartupOutput;
    } else if (std.mem.eql(u8, got.suite, "load")) {
        if (got.measurement != null or got.output == null or got.output.?.len == 0) return error.InvalidLoadOutput;
    } else {
        if (got.output != null) return error.InvalidMeasurement;
        try validateTiming(got.measurement orelse return error.InvalidMeasurement, samples);
    }
    return got;
}

const Runner = struct {
    a: Allocator,
    io: Io,
    o: Options,
    engines: []const Engine,
    rng: std.Random,
    failed: usize = 0,
    total: usize = 0,
    prefix: Str = "",
    reused: usize = 0,

    fn trial(self: *Runner, case: *Case, index: usize) !void {
        var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const order = try a.alloc(usize, self.engines.len);
        const records = try a.alloc(Record, self.engines.len);
        for (order, 0..) |*x, i| x.* = i;
        self.rng.shuffle(usize, order);
        const replay = self.prefix.len != 0;
        for (order, 1..) |id, pos| {
            const engine = self.engines[id];
            const r = &records[id];
            r.* = .{ .suite = @tagName(case.suite), .name = case.name, .trial = index, .planned = if (case.suite == .startup) self.o.startup else self.o.trials, .engine = engine.name, .position = pos };
            r.executable_copy = copyIndex(index, self.o.copies);
            if (replay) {
                const end = std.mem.findScalar(u8, self.prefix, '\n') orelse return error.PartialGroup;
                r.* = try restore(a, self.prefix[0..end], r.*, self.o.samples);
                self.prefix = self.prefix[end + 1 ..];
                self.reused += 1;
                continue;
            }
            run(a, self.io, self.o, engine, case.*, r) catch |err| {
                r.failure = @errorName(err);
            };
        }
        if (case.suite != .startup) {
            if (records[0].signature()) |signature| if (case.signature == null) {
                case.signature = try self.a.dupe(u8, signature);
            };
            for (records) |*r| {
                if (r.signature()) |signature| {
                    if (case.signature == null) r.failure = "MissingReference" else if (!std.mem.eql(u8, signature, case.signature.?)) r.failure = "ChecksumMismatch";
                }
            }
        }
        for (order) |id| {
            const r = records[id];
            self.total += 1;
            if (r.failure) |why| {
                if (replay) return error.InvalidPrefix;
                self.failed += 1;
                print("FAIL {s}/{s} {s} trial {d}: {s}\n", .{ r.suite, r.name, r.engine, index, why });
            }
            try Io.File.stdout().writeStreamingAll(self.io, try std.json.Stringify.valueAlloc(a, r, .{}));
            try Io.File.stdout().writeStreamingAll(self.io, "\n");
        }
    }
};

fn selectEngines(a: Allocator, o: Options) ![]Engine {
    var engines: std.ArrayList(Engine) = .empty;
    defer engines.deinit(a);
    if (o.@"interpreter-only") {
        if (o.v8) |path| try engines.append(a, .{ .name = "v8-off", .path = path, .flag = "--jitless" });
        try engines.append(a, .{ .name = "zig-off", .path = o.zig, .flag = "--jit=off" });
        if (o.previous) |path| try engines.append(a, .{ .name = "zig-previous-off", .path = path, .flag = "--jit=off" });
        if (o.rust) |path| try engines.append(a, .{ .name = "rust-off", .path = path, .rust_shell = true, .flag = "--no-jit" });
    } else {
        if (o.v8) |path| try engines.append(a, .{ .name = "v8", .path = path });
        try engines.append(a, .{ .name = "zig", .path = o.zig });
        if (o.previous) |path| try engines.append(a, .{ .name = "zig-previous", .path = path });
        if (o.rust) |path| try engines.append(a, .{ .name = "rust", .path = path, .rust_shell = true });
        if (o.interpreter) try engines.append(a, .{ .name = "zig-off", .path = o.zig, .flag = "--jit=off" });
        if (o.@"rust-interpreter") try engines.append(a, .{ .name = "rust-off", .path = o.rust.?, .rust_shell = true, .flag = "--no-jit" });
        if (o.@"v8-jitless") try engines.append(a, .{ .name = "v8-off", .path = o.v8.?, .flag = "--jitless" });
    }
    return engines.toOwnedSlice(a);
}

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len == 3 and std.mem.eql(u8, args[2], "--help")) {
        print("{s}", .{usage});
        return 0;
    }
    const o = options(args) catch |err| {
        print("{t}\n{s}", .{ err, usage });
        return 2;
    };
    var prng = std.Random.DefaultPrng.init(o.seed);
    const engines = try selectEngines(a, o);
    var runner = Runner{ .a = a, .io = init.io, .o = o, .engines = engines, .rng = prng.random() };
    if (o.@"resume") |path| {
        runner.prefix = try Io.Dir.cwd().readFileAlloc(init.io, path, a, .limited(128 * 1024 * 1024));
        if (runner.prefix.len == 0 or runner.prefix[runner.prefix.len - 1] != '\n') return error.InvalidPrefix;
    }
    var startup: std.ArrayList(Case) = .empty;
    try names(a, &startup, o, .startup, "print");
    for (startup.items) |*case| for (0..o.startup) |i| try runner.trial(case, i + 1);
    var list: std.ArrayList(Case) = .empty;
    try names(a, &list, o, .zig, "sum calls bitwise branch properties dense-read f64-dot i32-write allocation recursive map map-mixed string regexp json");
    if (o.allocations) try names(a, &list, o, .zig, "allocation-indexed allocation-fractional allocation-live");
    if (o.searches) try names(a, &list, o, .zig, "search-number search-identity search-holes search-string search-short");
    if (o.@"sparse-searches") try names(a, &list, o, .zig, "search-sparse-forward search-sparse-reverse search-sparse-nan search-sparse-getter search-sparse-tail");
    if (o.guarded) {
        try names(a, &list, o, .guarded, "record-spread record-assign record-attrs record-freeze sum-array sum-integers sum-floats sum-set");
        try names(a, &list, o, .guarded, "array-moves iterators array-copy view-copy text-fold word-fold array-wrapper");
        try names(a, &list, o, .guarded, "math-map math-reduce math-call math-forward field-read field-write ref-write");
        try names(a, &list, o, .guarded, "construct typed-getters gaps predicates keyed literal-keys column-read");
        try names(a, &list, o, .guarded, "typed-fields typed-transfer integer-join word-offsets dictionary lexical");
    }
    if (o.workloads != null) try names(a, &list, o, .rust, "sumSquares branches bitwise recursion denseArray typedArray objects callbacks maps strings json regexp bigint");
    const programs = "acorn lodash marked pako mustache handlebars react prettier typescript babel";
    if (o.libraries != null) try names(a, &list, o, .libraries, programs);
    if (o.cold) try names(a, &list, o, .load, programs);
    if (o.wasm) try names(a, &list, o, .wasm, "integer oscillator stencil simd recursion interop");
    if (o.octane != null) try names(a, &list, o, .octane, "richards deltablue raytrace navier-stokes splay");
    for (0..o.trials) |i| {
        runner.rng.shuffle(Case, list.items);
        for (list.items) |*case| {
            print("Trial {d}/{d} {t}/{s}\n", .{ i + 1, o.trials, case.suite, case.name });
            try runner.trial(case, i + 1);
        }
    }
    if (runner.prefix.len != 0) return error.TrailingMeasurements;
    if (runner.total == 0) return error.NoWorkloads;
    if (runner.reused != 0) print("{d} prior measurements verified and retained\n", .{runner.reused});
    print("{d}/{d} checked processes passed\n", .{ runner.total - runner.failed, runner.total });
    return if (runner.failed == 0) 0 else 1;
}

test "every engine in a trial rotates to the same executable copy" {
    const t = std.testing;
    try t.expectError(error.InvalidCount, options(&.{ "bench", "bubali", "--copies=0" }));
    const o = try options(&.{ "bench", "bubali", "--copies=3" });
    try t.expectEqualStrings("bubali", try executable(t.allocator, o.zig, copyIndex(4, o.copies)));
    const path = try executable(t.allocator, "bin/d8", copyIndex(5, o.copies));
    defer t.allocator.free(path);
    try t.expectEqualStrings("bin/d8.2", path);
    try t.expectEqual(1, copyIndex(41, 1));
}

test "continuation accepts only the specified schedule and sample count" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const expected = Record{ .suite = "zig", .name = "calls", .engine = "zig", .trial = 1, .position = 1, .planned = 4 };
    var row = expected;
    row.wall_ns = 1000;
    row.measurement = .{ .signature = "result", .warmed = 1, .warmCalls = 3, .times = &.{.{ .ms = 0.1, .calls = 1 }} };
    const line = try std.json.Stringify.valueAlloc(a, row, .{});
    try std.testing.expectEqualStrings("result", (try restore(a, line, expected, 1)).signature().?);
    try std.testing.expectError(error.InvalidMeasurement, restore(a, line, expected, 2));
    var other = expected;
    other.executable_copy = 2;
    try std.testing.expectError(error.ScheduleMismatch, restore(a, line, other, 1));
    other = expected;
    other.position = 2;
    try std.testing.expectError(error.ScheduleMismatch, restore(a, line, other, 1));
    other = expected;
    other.trial = 2;
    try std.testing.expectError(error.ScheduleMismatch, restore(a, line, other, 1));
    row.failure = "ChecksumMismatch";
    try std.testing.expectError(error.InvalidPrefix, restore(a, try std.json.Stringify.valueAlloc(a, row, .{}), expected, 1));
}

test "interpreter-only keeps d8 as the reference and disables every supplied JIT" {
    const o = try options(&.{ "runner", "now", "--v8=d8", "--previous=old", "--rust=rs", "--interpreter-only" });
    const engines = try selectEngines(std.testing.allocator, o);
    defer std.testing.allocator.free(engines);
    try std.testing.expectEqual(4, engines.len);
    for (engines, [_]Str{ "v8-off", "zig-off", "zig-previous-off", "rust-off" }, [_]Str{ "d8", "now", "old", "rs" }, [_]Str{ "--jitless", "--jit=off", "--jit=off", "--no-jit" }) |e, name, path, flag| {
        try std.testing.expectEqualStrings(name, e.name);
        try std.testing.expectEqualStrings(path, e.path);
        try std.testing.expectEqualStrings(flag, e.flag.?);
        try std.testing.expectEqual(std.mem.eql(u8, path, "rs"), e.rust_shell);
    }
    try std.testing.expectError(error.JitlessWithWasm, options(&.{ "runner", "now", "--v8=d8", "--wasm", "--interpreter-only" }));
    try std.testing.expectError(error.ConflictingModes, options(&.{ "runner", "now", "--interpreter", "--interpreter-only" }));
}

test "guard probes and previous engines are opt-in and independently filterable" {
    const opts = try options(&.{ "runner", "current", "--previous=older", "--guarded", "--filter=guarded/sum-" });
    try std.testing.expectEqualStrings("older", opts.previous.?);
    try std.testing.expect(opts.guarded);
    const a = std.testing.allocator;
    var list: std.ArrayList(Case) = .empty;
    defer list.deinit(a);
    try names(a, &list, opts, .guarded, "sum-set record-freeze");
    try names(a, &list, opts, .zig, "sum-set");
    try std.testing.expectEqual(1, list.items.len);
    try std.testing.expectEqualStrings("sum-set", list.items[0].name);
    const regular = try options(&.{ "runner", "engine" });
    try std.testing.expect(!regular.guarded and regular.previous == null);
    try std.testing.expect(!regular.@"sparse-searches");
    const sparse = try options(&.{ "runner", "engine", "--sparse-searches" });
    try std.testing.expect(sparse.@"sparse-searches" and !sparse.searches);
}
