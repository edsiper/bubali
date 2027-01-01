//! Run an external TC39 Test262 checkout. Test sources and harness files
//! are never linked into the engine. Each variant receives a fresh realm.
const std = @import("std");
const bubali = @import("bubali");
const Io = std.Io;
const Name = []const u8;
const Allocator = std.mem.Allocator;
const eq = struct {
    fn eql(a: Name, b: Name) bool {
        return std.mem.eql(u8, a, b);
    }
}.eql;

fn field(meta: Name, key: Name) Name {
    var lines = std.mem.tokenizeAny(u8, meta, "\r\n");
    while (lines.next()) |line| {
        const clean = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, clean, key) and clean.len > key.len and clean[key.len] == ':') {
            const value = std.mem.trim(u8, clean[key.len + 1 ..], " \t\r");
            if (value.len == 0) {
                // Flags and includes may be written as indented YAML sequences.
                const start = @intFromPtr(line.ptr) - @intFromPtr(meta.ptr) + line.len;
                var end = start;
                while (lines.next()) |next| {
                    const item = std.mem.trimStart(u8, next, " \t");
                    if (!std.mem.startsWith(u8, item, "- ")) break;
                    end = @intFromPtr(next.ptr) - @intFromPtr(meta.ptr) + next.len;
                }
                return meta[start..end];
            }
            if (value[0] != '[') return value;
            const pos = @intFromPtr(value.ptr) - @intFromPtr(meta.ptr) + 1;
            const close = std.mem.findScalarPos(u8, meta, pos, ']') orelse return "";
            return meta[pos..close];
        }
    }
    return "";
}

const external = @import("external262.zig");
const contains = external.contains;

const Test = struct {
    file: Name,
    source: Name,
    flags: Name,
    includes: Name,
    features: Name,
    phase: Name,
    expected: Name,
    strict: bool = false,

    fn parse(file: Name, src: Name) ?Test {
        const start = std.mem.find(u8, src, "/*---") orelse return null;
        const end = std.mem.findPos(u8, src, start + 5, "---*/") orelse return null;
        const meta = src[start + 5 .. end];
        const phase = field(meta, "phase");
        return .{
            .file = file,
            .source = src,
            .flags = field(meta, "flags"),
            .includes = field(meta, "includes"),
            .features = field(meta, "features"),
            .phase = phase,
            .expected = if (phase.len == 0) "" else field(meta, "type"),
        };
    }
};

fn gc(vm: *bubali.Engine, _: bubali.Value, _: []const bubali.Value) bubali.Error!bubali.Value {
    try vm.collect();
    return bubali.Value.undef;
}

fn clearKept(vm: *bubali.Engine, _: bubali.Value, _: []const bubali.Value) bubali.Error!bubali.Value {
    vm.clearKeptObjects();
    return bubali.Value.undef;
}

fn detach(vm: *bubali.Engine, _: bubali.Value, args: []const bubali.Value) bubali.Error!bubali.Value {
    try vm.detachArrayBuffer(if (args.len != 0) args[0] else bubali.Value.undef);
    return bubali.Value.undef;
}

fn evalScript(vm: *bubali.Engine, _: bubali.Value, args: []const bubali.Value) bubali.Error!bubali.Value {
    return vm.evalScript(if (args.len > 0) args[0] else bubali.Value.undef, if (vm.frame) |f| f.code.filename else "<script>");
}

fn newRealm(vm: *bubali.Engine, _: bubali.Value, _: []const bubali.Value) bubali.Error!bubali.Value {
    const realm = try vm.createRealm();
    const prev = vm.enterRealm(realm);
    defer _ = vm.enterRealm(prev);
    try installHost(vm);
    return vm.get(realm.global, "$262");
}

fn documentAll(_: *bubali.Engine, _: bubali.Value, args: []const bubali.Value) bubali.Error!bubali.Value {
    return if (args.len == 0 or (args[0].isString() and args[0].bytes().len == 0)) bubali.Value.nil else bubali.Value.undef;
}

fn installHost(vm: *bubali.Engine) bubali.Error!void {
    const obj = try vm.object(.object, .ordinary);
    try vm.builtin(vm.realm.global, "$262", obj);
    try vm.builtin(obj, "global", vm.realm.global);
    try vm.builtin(obj, "gc", try vm.hostFunction("gc", 0, gc));
    try vm.builtin(obj, "clearKeptObjects", try vm.hostFunction("clearKeptObjects", 0, clearKept));
    try vm.builtin(obj, "IsHTMLDDA", try vm.htmlDDA(documentAll));
    try @import("agents.zig").Pool.install(vm, obj);
    try vm.builtin(obj, "AbstractModuleSource", try vm.moduleSourceConstructor());
    _ = try vm.registerModuleSource("<module source>", "ModuleSource");
    try vm.builtin(obj, "createRealm", try vm.hostFunction("createRealm", 0, newRealm));
    try vm.builtin(obj, "evalScript", try vm.hostFunction("evalScript", 1, evalScript));
    try vm.builtin(obj, "detachArrayBuffer", try vm.hostFunction("detachArrayBuffer", 1, detach));
}

const Runner = struct {
    io: Io,
    harness: Io.Dir,
    test_dir: Io.Dir,
    storage: Allocator,
    cache: std.StringHashMapUnmanaged(Name) = .empty,
    jit: bubali.JitMode = .auto,
    verbose: bool = false,
    fuel: u64 = 5_000_000,
    gc_interval: usize = 0,
    inline_counters: bool = true,
    time_zone: ?Name = null,
    out: *Io.Writer,
    tested: usize = 0,
    pass: usize = 0,
    skipped_files: usize = 0,
    harness_errors: usize = 0,
    runtime_errors: usize = 0,
    parse_errors: usize = 0,
    timeouts: usize = 0,
    counts: @import("agents.zig").Counts = .{},
    require_native: bool = false,
    baseline_first: bool = false,
    background: bool = false,
    crashes: usize = 0,
    other: ?external.Options = null,

    fn include(self: *Runner, vm: *bubali.Engine, path: Name) !void {
        if (!external.validInclude(path)) return error.InvalidInclude;
        const src = self.cache.get(path) orelse blk: {
            const data = try self.harness.readFileAlloc(self.io, path, self.storage, .limited(8 * 1024 * 1024));
            const key = try self.storage.dupe(u8, path);
            try self.cache.put(self.storage, key, data);
            break :blk data;
        };
        _ = try vm.eval(src, path);
    }

    fn prepare(self: *Runner, vm: *bubali.Engine, t: Test) !void {
        try installHost(vm);
        if (contains(t.flags, "raw")) return;
        try self.include(vm, "sta.js");
        try self.include(vm, "assert.js");
        if (contains(t.flags, "async")) try self.include(vm, "doneprintHandle.js");
        var includes = std.mem.tokenizeAny(u8, t.includes, ", \t\r\n");
        while (includes.next()) |path| if (!eq(path, "-")) try self.include(vm, std.mem.trim(u8, path, "'\""));
    }

    fn matches(vm: *bubali.Engine, expected: Name) bool {
        const value = vm.exception;
        if (!value.isObject()) return false;
        const ctor = vm.get(value, "constructor") catch return false;
        const actual = vm.get(vm.globalObject(), expected) catch return false;
        return actual.isObject() and actual.is(ctor);
    }

    fn report(self: *Runner, t: Test, reason: Name, detail: Name) !void {
        const stop = std.mem.findScalar(u8, detail, '\n') orelse detail.len;
        try self.out.print("FAIL {s} [{s}] {s} {s}\n", .{ t.file, if (t.strict) "strict" else "default", reason, detail[0..@min(stop, 240)] });
    }

    fn run(self: *Runner, t: Test) !void {
        if (self.verbose) {
            try self.out.print("RUN {s} [{s}]\n", .{ t.file, if (t.strict) "strict" else "default" });
            try self.out.flush();
        }
        self.tested += 1;
        const a = std.heap.smp_allocator;
        if (self.other) |target| {
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            if (try external.run(arena.allocator(), self.io, target, t)) |f| {
                switch (f.category) {
                    .parse, .preflight => self.parse_errors += 1,
                    .timeout => self.timeouts += 1,
                    .crash => self.crashes += 1,
                    else => self.runtime_errors += 1,
                }
                return self.report(t, @tagName(f.category), f.detail);
            }
            self.pass += 1;
            return;
        }
        var output = Io.Writer.Allocating.init(a);
        defer output.deinit();
        var agents = @import("agents.zig").Pool{ .io = self.io };
        var vm = try bubali.Engine.init(a, .{ .time_zone = self.time_zone, .host_data = &agents, .can_block = !contains(t.flags, "CanBlockIsFalse"), .jit = self.jit, .baseline_first = self.baseline_first, .jit_background = if (self.background) .on else .off, .inline_counters = self.inline_counters, .output = &output.writer, .io = self.io, .fuel = self.fuel, .gc_interval = self.gc_interval, .module_dir = self.test_dir });
        defer vm.deinit();
        defer {
            agents.deinit(&vm);
            agents.counts.add(vm.stats);
            self.counts.add(agents.counts);
            if (self.jit != .off and (agents.counts.interpreted_entries != 0 or agents.counts.fallbacks != 0))
                self.out.print("FALLBACK {s} [{s}] interpreter_entries={d} fallbacks={d}\n", .{
                    t.file, if (t.strict) "strict" else "default", agents.counts.interpreted_entries, agents.counts.fallbacks,
                }) catch {};
        }
        const parse_only = eq(t.phase, "parse") or eq(t.phase, "early");
        if (!parse_only) self.prepare(&vm, t) catch |err| {
            self.harness_errors += 1;
            return self.report(t, "harness", if (vm.diagnostic.message.len > 0) vm.diagnostic.message else @errorName(err));
        };
        const module = contains(t.flags, "module");
        const src = if (t.strict) try std.mem.concat(vm.temp(), u8, &.{ "\"use strict\";\n", t.source }) else t.source;
        const code = (if (module) vm.compileModule(src, t.file) else vm.compile(src, t.file)) catch |err| {
            if (parse_only and eq(t.expected, @errorName(err))) {
                self.pass += 1;
                return;
            }
            self.parse_errors += 1;
            return self.report(t, "parse", vm.diagnostic.message);
        };
        if (parse_only) {
            self.parse_errors += 1;
            return self.report(t, "expected parse error", t.expected);
        }
        vm.fuel = self.fuel;
        if (module) {
            vm.linkModule(code) catch |err| {
                if (err == error.Exception and eq(t.phase, "resolution") and vm.exception.isObject()) {
                    if (matches(&vm, t.expected)) {
                        self.pass += 1;
                        return;
                    }
                }
                self.runtime_errors += 1;
                const detail = if (err == error.Exception) vm.valueText(vm.temp(), vm.exception) catch "Uncaught exception" else @errorName(err);
                return self.report(t, "resolution", detail);
            };
            if (eq(t.phase, "resolution")) {
                self.runtime_errors += 1;
                return self.report(t, "expected resolution error", t.expected);
            }
        }
        _ = vm.run(code) catch |err| {
            if (err == error.ExecutionLimit) self.timeouts += 1;
            if (err == error.Exception and eq(t.phase, "runtime") and vm.exception.isObject()) {
                if (matches(&vm, t.expected)) {
                    self.pass += 1;
                    return;
                }
            }
            self.runtime_errors += 1;
            const detail = if (err == error.Exception) vm.valueText(vm.temp(), vm.exception) catch "Uncaught exception" else @errorName(err);
            return self.report(t, "runtime", detail);
        };
        if (contains(t.flags, "async") or module) {
            const start = Io.Clock.awake.now(self.io);
            while (agents.events.pending(&vm) and std.mem.find(u8, output.written(), "Test262:AsyncTest") == null) {
                if (Io.Clock.awake.now(self.io).nanoseconds - start.nanoseconds > 30 * std.time.ns_per_s) break;
                agents.events.step(&vm) catch |err| {
                    self.runtime_errors += 1;
                    return self.report(t, "async", @errorName(err));
                };
            }
        }
        if (module and code.module.?.state == .waiting) {
            self.runtime_errors += 1;
            return self.report(t, "runtime", "Unsettled module evaluation");
        }
        if (t.expected.len > 0) {
            self.runtime_errors += 1;
            return self.report(t, "expected runtime error", t.expected);
        }
        if (contains(t.flags, "async") and !external.completed(output.written())) {
            self.runtime_errors += 1;
            return self.report(t, "async", output.written());
        }
        self.pass += 1;
    }

    fn file(self: *Runner, dir: Io.Dir, path: Name) !void {
        const a = std.heap.smp_allocator;
        const src = try dir.readFileAlloc(self.io, path, a, .limited(64 * 1024 * 1024));
        defer a.free(src);
        var t = Test.parse(path, src) orelse {
            self.skipped_files += 1;
            return;
        };
        if (contains(t.flags, "module")) return self.run(t);
        if (!contains(t.flags, "onlyStrict")) try self.run(t);
        if (!contains(t.flags, "noStrict") and !contains(t.flags, "raw")) {
            t.strict = true;
            try self.run(t);
        }
    }
};

fn less(_: void, x: Name, y: Name) bool {
    return std.mem.lessThan(u8, x, y);
}

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 2) {
        std.debug.print("Usage: zig build test262 -- PATH_TO_CHECKOUT [subtree ...] [--jit=auto|off|baseline|optimized] [--require-native] [--baseline-first] [--jit-background] [--no-inline-counters] [--limit=N] [--skip=N] [--shard=I/N] [--exclude=PATH] [--fuel=N] [--gc-interval=N] [--verbose] [--rust=PATH | --v8=PATH --adapter=DIR [--proposals]] [--timeout=SECONDS]\n", .{});
        return 2;
    }
    const io = init.io;
    const root = try Io.Dir.cwd().openDir(io, args[1], .{});
    defer root.close(io);
    const test_dir = try root.openDir(io, "test", .{ .iterate = true });
    defer test_dir.close(io);
    const harness = try root.openDir(io, "harness", .{});
    defer harness.close(io);
    var buf: [16384]u8 = undefined;
    var file_writer = Io.File.stdout().writerStreaming(io, &buf);
    const out = &file_writer.interface;
    var runner = Runner{ .time_zone = init.environ_map.get("TZ"), .io = io, .harness = harness, .test_dir = test_dir, .storage = a, .out = out };
    var filters: std.ArrayList(Name) = .empty;
    var limit: usize = std.math.maxInt(usize);
    var skip: usize = 0;
    var shard: usize = 1;
    var shard_count: usize = 1;
    var exclusions: std.ArrayList(Name) = .empty;
    var adapter: ?Name = null;
    var timeout: usize = 45;
    var proposals = false;
    var engine_flags = false;
    for (args[2..]) |opt| {
        if (std.mem.startsWith(u8, opt, "--jit=") or std.mem.startsWith(u8, opt, "--gc-interval=") or std.mem.startsWith(u8, opt, "--fuel=")) engine_flags = true;
        if (eq(opt, "--no-inline-counters")) {
            runner.inline_counters = false;
            engine_flags = true;
        } else if (eq(opt, "--jit-background")) {
            runner.background = true;
        } else if (eq(opt, "--baseline-first")) {
            runner.baseline_first = true;
            engine_flags = true;
        } else if (eq(opt, "--require-native")) {
            runner.require_native = true;
            engine_flags = true;
        } else if (eq(opt, "--verbose")) runner.verbose = true else if (std.mem.startsWith(u8, opt, "--v8=") or std.mem.startsWith(u8, opt, "--rust=")) {
            if (runner.other != null) return error.ChooseOneEngine;
            const v8 = std.mem.startsWith(u8, opt, "--v8=");
            const path = opt[if (v8) @as(usize, 5) else 7..];
            if (path.len == 0) return error.EmptyExecutable;
            runner.other = .{ .exe = path, .kind = if (v8) .v8 else .rust, .root = try Io.Dir.cwd().realPathFileAlloc(io, args[1], a) };
        } else if (std.mem.startsWith(u8, opt, "--adapter=")) adapter = opt[10..] else if (std.mem.startsWith(u8, opt, "--timeout=")) timeout = try std.fmt.parseUnsigned(usize, opt[10..], 10) else if (eq(opt, "--proposals")) proposals = true else if (std.mem.startsWith(u8, opt, "--shard=")) {
            var parts = std.mem.splitScalar(u8, opt[8..], '/');
            shard = try std.fmt.parseInt(usize, parts.next() orelse return error.BadShard, 10);
            shard_count = try std.fmt.parseInt(usize, parts.next() orelse return error.BadShard, 10);
            if (parts.next() != null or shard == 0 or shard > shard_count) return error.BadShard;
        } else if (std.mem.startsWith(u8, opt, "--exclude=")) try exclusions.append(a, std.mem.trimEnd(u8, opt[10..], "/")) else if (std.mem.startsWith(u8, opt, "--limit=")) limit = try std.fmt.parseInt(usize, opt[8..], 10) else if (std.mem.startsWith(u8, opt, "--skip=")) skip = try std.fmt.parseInt(usize, opt[7..], 10) else if (std.mem.startsWith(u8, opt, "--gc-interval=")) runner.gc_interval = try std.fmt.parseInt(usize, opt[14..], 10) else if (std.mem.startsWith(u8, opt, "--fuel=")) runner.fuel = try std.fmt.parseInt(u64, opt[7..], 10) else if (std.mem.startsWith(u8, opt, "--jit=")) {
            const mode = opt[6..];
            runner.jit = if (eq(mode, "off")) .off else if (eq(mode, "baseline")) .baseline else if (eq(mode, "optimized")) .optimized else if (eq(mode, "auto")) .auto else return error.BadMode;
        } else if (std.mem.startsWith(u8, opt, "--")) return error.UnknownArgument else try filters.append(a, std.mem.trimEnd(u8, opt, "/"));
    }
    if (runner.require_native and runner.jit == .off) return error.NativeJitRequired;
    if (runner.other) |*o| {
        if (engine_flags or timeout == 0) return error.InvalidExternalOptions;
        if (o.kind == .v8) {
            o.adapter = try Io.Dir.cwd().realPathFileAlloc(io, adapter orelse return error.MissingV8Adapter, a);
            o.proposals = proposals;
            const d = try Io.Dir.cwd().openDir(io, o.adapter.?, .{});
            defer d.close(io);
            for ([_]Name{ "harness-adapt.js", "harness-agent.js", "harness-ishtmldda.js", "harness-abstractmodulesource.js", "detachArrayBuffer.js" }) |file| try d.access(io, file, .{});
        } else if (proposals or adapter != null) return error.UnexpectedV8Option;
        o.seconds = timeout;
    } else if (proposals or adapter != null or timeout != 45) return error.InvalidInternalOptions;
    var paths: std.ArrayList(Name) = .empty;
    var walker = try test_dir.walk(a);
    defer walker.deinit();
    walk: while (try walker.next(io)) |entry| {
        for (exclusions.items) |path| if (eq(path, entry.path) or (std.mem.startsWith(u8, entry.path, path) and entry.path.len > path.len and entry.path[path.len] == '/')) continue :walk;
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".js") or std.mem.endsWith(u8, entry.path, "_FIXTURE.js")) continue;
        if (filters.items.len != 0) {
            for (filters.items) |prefix| {
                if (eq(entry.path, prefix) or (std.mem.startsWith(u8, entry.path, prefix) and entry.path.len > prefix.len and entry.path[prefix.len] == '/')) break;
            } else continue;
        }
        try paths.append(a, try a.dupe(u8, entry.path));
    }
    std.mem.sort(Name, paths.items, {}, less);
    const selected = paths.items[@min(skip, paths.items.len)..@min(paths.items.len, skip +| limit)];
    if (selected.len == 0) {
        std.debug.print("No matching tests\n", .{});
        return 2;
    }
    var files: usize = 0;
    for (selected, 0..) |path, i| {
        if (i % shard_count != shard - 1) continue;
        try runner.file(test_dir, path);
        files += 1;
    }
    if (runner.other) |o| try out.print("Test262 files={d} skipped_files={d} variants={d} pass={d} fail={d} parse={d} runtime={d} crash={d} timeout={d} engine={t} proposals={any}\n", .{
        files,                 runner.skipped_files, runner.tested,   runner.pass, runner.tested - runner.pass, runner.parse_errors,
        runner.runtime_errors, runner.crashes,       runner.timeouts, o.kind,      o.proposals,
    }) else try out.print("Test262 files={d} skipped_files={d} variants={d} pass={d} fail={d} parse={d} runtime={d} harness={d} fuel_exhausted={d} jit={t} native_entries={d} optimized_entries={d} interpreter_entries={d} fallbacks={d} osr={d} deopts={d}\n", .{
        files,                             runner.skipped_files,    runner.tested,                runner.pass,                   runner.tested - runner.pass,  runner.parse_errors,
        runner.runtime_errors,             runner.harness_errors,   runner.timeouts,              runner.jit,                    runner.counts.native_entries, runner.counts.optimized_entries,
        runner.counts.interpreted_entries, runner.counts.fallbacks, runner.counts.loop_transfers, runner.counts.deoptimizations,
    });
    try out.flush();
    if (runner.require_native and (runner.counts.fallbacks != 0 or runner.counts.interpreted_entries != 0)) return 1;
    return if (runner.tested > 0 and runner.tested == runner.pass) 0 else 1;
}
