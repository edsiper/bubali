//! Run standalone JavaScript shell checks in child processes. All input
//! programs are fixed before a run. A crash, timeout or reference failure
//! is a failed check. No dependency on a system JavaScript engine is needed
//! for a comparison between the interpreter and native tiers.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Name = []const u8;

fn run(a: Allocator, io: Io, argv: []const Name, cwd: std.process.Child.Cwd) !Name {
    return runEnv(a, io, argv, cwd, null);
}
fn runEnv(a: Allocator, io: Io, argv: []const Name, cwd: std.process.Child.Cwd, env: ?*const std.process.Environ.Map) !Name {
    const timeout: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(60) } };
    const result = try std.process.run(a, io, .{
        .argv = argv,
        .cwd = cwd,
        .environ_map = env,
        .timeout = timeout.toDeadline(io),
        .stdout_limit = .limited(32 * 1024 * 1024),
        .stderr_limit = .limited(2 * 1024 * 1024),
    });
    if (!result.term.success()) {
        const message = if (result.stderr.len != 0) result.stderr else result.stdout;
        std.debug.print("{f} {s}\n", .{ result.term, message[0..@min(400, message.len)] });
        return error.ChildFailed;
    }
    // d8 can print an uncaught exception from assertPromiseResult after the
    // main script completes, yet return zero. Check both diagnostic streams.
    if (argv.len >= 3) {
        const bootstrap = argv[argv.len - 2];
        const harness: ?Name = if (std.mem.eql(u8, bootstrap, "mjsunit.js") or std.mem.eql(u8, bootstrap, "test/mjsunit/mjsunit.js"))
            bootstrap
        else if (std.mem.eql(u8, bootstrap, "utils.js") and std.mem.eql(u8, argv[argv.len - 3], "assert.js"))
            "assert.js"
        else
            null;
        if (harness) |file| {
            for ([_]Name{ result.stdout, result.stderr }) |bytes| {
                if (std.mem.find(u8, bytes, "in Lite mode, skipping test.") != null) return error.HarnessSkipped;
                if (harnessFailure(bytes, file)) |message| {
                    std.debug.print("{s}\n", .{message[0..@min(400, message.len)]});
                    return error.AsyncAssertionFailed;
                }
            }
        }
    }
    return result.stdout;
}

// Match the shell's file:line: diagnostic header. Ordinary log messages,
// caught exceptions and stack frames containing the same name are allowed.
fn harnessFailure(bytes: Name, file: Name) ?Name {
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.index) |start| {
        const line = lines.next().?;
        if (!std.mem.startsWith(u8, line, file) or line.len <= file.len or line[file.len] != ':') continue;
        const rest = line[file.len + 1 ..];
        const digits = std.mem.findScalar(u8, rest, ':') orelse continue;
        if (digits == 0 or !std.mem.startsWith(u8, rest[digits..], ": ")) continue;
        for (rest[0..digits]) |c| {
            if (!std.ascii.isDigit(c)) break;
        } else return bytes[start..];
    }
    return null;
}

test "zero-exit async harness failures are detected after warnings" {
    const name = "test/mjsunit/mjsunit.js";
    const message = name ++ ":771: ReferenceError: helper is not defined\n  throw concatenateErrors(stack, e);";
    try std.testing.expectEqualStrings(message, harnessFailure("experimental features\n" ++ message, name).?);
    try std.testing.expect(harnessFailure("mjsunit.js:426: Failure: expected <2> found <1>", "mjsunit.js") != null);
    try std.testing.expect(harnessFailure("assert.js:9: Error: wrong", "assert.js") != null);
    try std.testing.expect(harnessFailure("Stack: MjsUnitAssertionError\n at fail (mjsunit.js:99:1)\nmjsunit.js:log: hi\nmjsunit.js:426:1\n", "mjsunit.js") == null);
}

fn compare(reference: Name, output: Name) bool {
    if (std.mem.eql(u8, reference, output)) return true;
    var i: usize = 0;
    while (i < @min(reference.len, output.len) and reference[i] == output[i]) i += 1;
    std.debug.print("First difference at byte {d} on line {d}\n", .{ i, 1 + std.mem.countScalar(u8, reference[0..i], '\n') });
    const start = if (std.mem.findScalarLast(u8, reference[0..i], '\n')) |k| k + 1 else 0;
    std.debug.print("expected {s}\nactual   {s}\n", .{ reference[start..@min(reference.len, i + 120)], output[start..@min(output.len, i + 120)] });
    return false;
}

fn less(_: void, a: Name, b: Name) bool {
    return std.mem.lessThan(u8, a, b);
}

fn differential(a: Allocator, io: Io, exe: Name, options: []const Name) !u8 {
    const dir = try Io.Dir.cwd().openDir(io, "tests", .{ .iterate = true });
    defer dir.close(io);
    var files: std.ArrayList(Name) = .empty;
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".js"))
            try files.append(a, try std.mem.concat(a, u8, &.{ "tests/", entry.name }));
    }
    std.mem.sort(Name, files.items, {}, less);
    if (files.items.len == 0) return error.NoTests;
    const tiers = [_]Name{ "--jit=off", "--jit=baseline", "--jit=auto", "--jit-background", "--jit=optimized" };
    const shell = options.len == 2 and std.mem.eql(u8, options[1], "--d8");
    const other = options.len >= 2 and !shell;
    const rust = other and std.mem.startsWith(u8, options[1], "--rust=");
    const modes: []const Name = if (other) &.{"default"} else if (options.len == 0) tiers[1..] else &tiers;
    var pass: usize = 0;
    var checks: usize = 0;
    var lines: usize = 0;
    for (files.items) |file| {
        var reference = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer reference.deinit();
        const expected = run(reference.allocator(), io, if (options.len == 0) &.{ exe, tiers[0], file } else &.{ options[0], file }, .inherit) catch |err| {
            std.debug.print("FAIL {s} reference {t}\n", .{ file, err });
            checks += modes.len;
            continue;
        };
        if (expected.len == 0) return error.EmptyReference;
        const count = std.mem.countScalar(u8, expected, '\n');
        lines += count;
        for (modes) |mode| {
            checks += 1;
            var result = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer result.deinit();
            const output = run(result.allocator(), io, if (rust) &.{ options[1][7..], "--d8", file } else if (other) &.{ options[1], file } else if (shell) &.{ exe, "--d8", mode, file } else &.{ exe, mode, file }, .inherit) catch |err| {
                std.debug.print("FAIL {s} {s} {t}\n", .{ file, mode, err });
                continue;
            };
            if (compare(expected, output)) pass += 1 else std.debug.print("FAIL {s} {s}\n", .{ file, mode });
        }
        std.debug.print("{s} {d} reference lines\n", .{ file, count });
    }
    std.debug.print("Differential checks {d}/{d} passed across {d} files, {d} reference lines\n", .{ pass, checks, files.items.len, lines });
    return if (pass == checks) 0 else 1;
}

const Suite = enum { language, extra, compiler, optimizer, tier, runtime, modules, lowering, status, protectors, weakrefs, builtins, es, layouts, values, asynchronous, buffers, atomics, realms };

// The JavaScript and its assertions stay unchanged. Native syntax controls
// each engine's own tiers. Only d8 can select a particular V8 backend.
fn passFlag(which: Suite, flag: Name, d8: bool, rust: bool) !bool {
    if (std.mem.eql(u8, flag, "--allow-natives-syntax") or std.mem.eql(u8, flag, "--expose-gc")) return true;
    if (which == .lowering or which == .status) {
        for ([_]Name{ "--turbofan", "--maglev", "--turbolev", "--use-osr" }) |name| {
            if (std.mem.eql(u8, flag, name)) return d8;
        }
    } else if (which == .realms) {
        // The Rust shell enables ShadowRealm by default and has no flag.
        if (std.mem.eql(u8, flag, "--harmony-shadow-realm")) return !rust;
    } else if (which == .asynchronous) {
        if (std.mem.eql(u8, flag, "--async-stack-traces") or std.mem.eql(u8, flag, "--ignore-unhandled-promises")) return true;
    } else if (which == .es) {
        // In the release d8 binary this debug-only switch is read-only
        // and aborts before the JS has loaded. Omit it on every engine.
        if (std.mem.eql(u8, flag, "--enable-slow-asserts")) return false;
        if (std.mem.eql(u8, flag, "--noasync-stack-traces") or std.mem.eql(u8, flag, "--ignore-unhandled-promises")) return true;
    } else if (which == .weakrefs) {
        // The test programs request minor and major collections. Only
        // d8 accepts switches that configure the V8 collector itself.
        for ([_]Name{
            "--no-incremental-marking",             "--noincremental-marking",       "--no-single-generation", "--no-gc-global",
            "--handle-weak-ref-weakly-in-minor-gc", "--no-concurrent-recompilation", "--no-stress-flush-code", "--scavenger-chaos-mode",
            "--scavenger-chaos-mode-threshold=0",   "--no-scavenger-chaos-mode",     "--stress-compaction",
        }) |name| {
            if (std.mem.eql(u8, flag, name)) return d8;
        }
    } else if (which == .modules) {
        if (std.mem.eql(u8, flag, "--ignore-unhandled-promises")) return true;
        if (std.mem.eql(u8, flag, "--js-defer-import-eval") or std.mem.eql(u8, flag, "--js-source-phase-imports")) return true;
    }
    return error.UnsupportedTestFlag;
}

// Rust releases added the two module options independently. Probe once
// before running any tests. Only an explicit unknown option diagnostic
// permits relying on the older shell's defaults.
const ModuleFlags = struct {
    source: bool = true,
    deferred: bool = true,

    const source_flag = "--js-source-phase-imports";
    const deferred_flag = "--js-defer-import-eval";

    fn supports(a: Allocator, io: Io, exe: Name, flag: Name) !bool {
        const result = try std.process.run(a, io, .{
            .argv = &.{ exe, "--d8", flag, "-e", "print('enabled')" },
            .timeout = (Io.Timeout{ .duration = .{ .clock = .awake, .raw = .fromSeconds(10) } }).toDeadline(io),
        });
        defer a.free(result.stdout);
        defer a.free(result.stderr);
        if (result.term.success() and std.mem.eql(u8, std.mem.trim(u8, result.stdout, " \t\r\n"), "enabled")) return true;
        if (result.term == .exited and result.term.exited == 1 and unknown(result.stderr, flag)) return false;
        std.debug.print("Module option probe {s} {f} {s}\n", .{ flag, result.term, result.stderr[0..@min(400, result.stderr.len)] });
        return error.ModuleOptionProbeFailed;
    }
    fn unknown(message: Name, flag: Name) bool {
        const first = std.mem.sliceTo(message, '\n');
        const prefix = "Unknown option ";
        return std.mem.startsWith(u8, first, prefix) and std.mem.eql(u8, std.mem.trimEnd(u8, first[prefix.len..], "\r"), flag);
    }
    fn probe(a: Allocator, io: Io, exe: Name) !ModuleFlags {
        return .{ .source = try supports(a, io, exe, source_flag), .deferred = try supports(a, io, exe, deferred_flag) };
    }
    fn enabled(flags: ModuleFlags, name: Name) bool {
        if (std.mem.eql(u8, name, source_flag)) return flags.source;
        if (std.mem.eql(u8, name, deferred_flag)) return flags.deferred;
        return true;
    }
};

test "module flags are probed independently on a Rust shell" {
    const flags = ModuleFlags{ .deferred = false };
    try std.testing.expect(flags.enabled(ModuleFlags.source_flag));
    try std.testing.expect(!flags.enabled(ModuleFlags.deferred_flag));
    try std.testing.expect(flags.enabled("--allow-natives-syntax"));
    try std.testing.expect(ModuleFlags.unknown("Unknown option --js-defer-import-eval\nusage", ModuleFlags.deferred_flag));
    try std.testing.expect(!ModuleFlags.unknown("Unknown option --js-defer-import-eval\nusage", ModuleFlags.source_flag));
    try std.testing.expect(!ModuleFlags.unknown("Error: Unknown option --js-defer-import-eval", ModuleFlags.deferred_flag));
}

// One upstream file supplies both polarities of the same switch. d8
// rejects that command line before the test starts. Keep the last value
// without discarding the separate chaos threshold or touching JavaScript.
fn appendSuiteFlag(argv: *std.ArrayList(Name), a: Allocator, which: Suite, flag: Name) !void {
    const on = "--scavenger-chaos-mode";
    const off = "--no-scavenger-chaos-mode";
    if (which == .weakrefs and (std.mem.eql(u8, flag, on) or std.mem.eql(u8, flag, off))) {
        for (argv.items, 0..) |prev, i| {
            if (std.mem.eql(u8, prev, on) or std.mem.eql(u8, prev, off)) {
                _ = argv.orderedRemove(i);
                break;
            }
        }
    }
    try argv.append(a, flag);
}

test "only the last scavenger mode flag takes effect" {
    const a = std.testing.allocator;
    var argv: std.ArrayList(Name) = .empty;
    defer argv.deinit(a);
    for ([_]Name{ "d8", "--no-scavenger-chaos-mode", "--scavenger-chaos-mode-threshold=0", "--scavenger-chaos-mode" }) |arg|
        try appendSuiteFlag(&argv, a, .weakrefs, arg);
    try std.testing.expectEqual(3, argv.items.len);
    try std.testing.expectEqualStrings("--scavenger-chaos-mode-threshold=0", argv.items[1]);
    try std.testing.expectEqualStrings("--scavenger-chaos-mode", argv.items[2]);
    try appendSuiteFlag(&argv, a, .weakrefs, "--no-scavenger-chaos-mode");
    try std.testing.expectEqual(3, argv.items.len);
    try std.testing.expectEqualStrings("--no-scavenger-chaos-mode", argv.items[2]);
}

test "compiler manifests confine engine-specific switches and preserve native syntax" {
    for ([_]Suite{ .lowering, .status }) |which| {
        try std.testing.expect(try passFlag(which, "--turbofan", true, false));
        try std.testing.expect(!try passFlag(which, "--turbofan", false, false));
        try std.testing.expect(!try passFlag(which, "--turbolev", false, true));
        try std.testing.expect(try passFlag(which, "--allow-natives-syntax", false, true));
        try std.testing.expectError(error.UnsupportedTestFlag, passFlag(which, "--unknown", true, false));
    }
    try std.testing.expectError(error.UnsupportedTestFlag, passFlag(.runtime, "--turbofan", true, false));
    try std.testing.expect(try passFlag(.modules, "--js-source-phase-imports", false, true));
    try std.testing.expect(try passFlag(.modules, "--js-source-phase-imports", false, false));
    try std.testing.expect(try passFlag(.weakrefs, "--expose-gc", false, false));
    try std.testing.expect(try passFlag(.weakrefs, "--no-gc-global", true, false));
    try std.testing.expect(!try passFlag(.weakrefs, "--no-gc-global", false, false));
    try std.testing.expectError(error.UnsupportedTestFlag, passFlag(.weakrefs, "--unknown", true, false));
    try std.testing.expect(!try passFlag(.es, "--enable-slow-asserts", true, false));
    try std.testing.expect(try passFlag(.realms, "--harmony-shadow-realm", true, false));
    try std.testing.expect(!try passFlag(.realms, "--harmony-shadow-realm", false, true));
    try std.testing.expect(try passFlag(.asynchronous, "--async-stack-traces", false, false));
    try std.testing.expect(try passFlag(.asynchronous, "--ignore-unhandled-promises", false, true));
    try std.testing.expect(try passFlag(.es, "--noasync-stack-traces", false, false));
    try std.testing.expect(try passFlag(.es, "--ignore-unhandled-promises", false, true));
}

fn suite(a: Allocator, io: Io, exe: Name, args: []const Name, which: Suite) !u8 {
    if (args.len < 1) {
        std.debug.print("Usage: zig build mjsunit -- /path/to/mjsunit [--d8|other-engine|--rust=bump]\n", .{});
        return 2;
    }
    const dir = try Io.Dir.cwd().openDir(io, args[0], .{});
    defer dir.close(io);
    const rust = args.len == 2 and std.mem.startsWith(u8, args[1], "--rust=");
    const shell = args.len == 2 and std.mem.eql(u8, args[1], "--d8");
    const engine = try Io.Dir.cwd().realPathFileAlloc(io, if (args.len == 1 or shell) exe else if (rust) args[1][7..] else args[1], a);
    const module_flags = if (rust and which == .modules) try ModuleFlags.probe(a, io, engine) else ModuleFlags{};
    const manifest = switch (which) {
        .language => "tests/mjsunit-16.2.68.txt",
        .extra => "tests/mjsunit-extra-16.2.68.txt",
        .compiler => "tests/mjsunit-compiler-16.2.68.txt",
        .optimizer => "tests/mjsunit-optimizer-16.2.68.txt",
        .tier => "tests/mjsunit-tier-16.2.68.txt",
        .runtime => "tests/mjsunit-runtime-16.2.68.txt",
        .modules => "tests/mjsunit-modules-16.2.68.txt",
        .lowering => "tests/mjsunit-lowering-16.2.68.txt",
        .status => "tests/mjsunit-status-16.2.68.txt",
        .protectors => "tests/mjsunit-protectors-16.2.68.txt",
        .weakrefs => "tests/mjsunit-weakrefs-16.2.68.txt",
        .builtins => "tests/mjsunit-builtins-16.2.68.txt",
        .es => "tests/mjsunit-es-16.2.68.txt",
        .layouts => "tests/mjsunit-layouts-16.2.68.txt",
        .values => "tests/mjsunit-values-16.2.68.txt",
        .asynchronous => "tests/mjsunit-asynchronous-16.2.68.txt",
        .buffers => "tests/mjsunit-buffers-16.2.68.txt",
        .atomics => "tests/mjsunit-atomics-16.2.68.txt",
        .realms => "tests/mjsunit-realms-16.2.68.txt",
    };
    const bootstrap = switch (which) {
        .language, .compiler, .tier => "mjsunit.js",
        else => "test/mjsunit/mjsunit.js",
    };
    const list = try Io.Dir.cwd().readFileAlloc(io, manifest, a, .limited(1024 * 1024));
    try dir.access(io, bootstrap, .{});
    var paths = std.mem.tokenizeAny(u8, list, "\r\n");
    var pass: usize = 0;
    var total: usize = 0;
    while (paths.next()) |file| {
        try dir.access(io, file, .{});
        total += 1;
        var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer arena.deinit();
        const tmp = arena.allocator();
        var argv: std.ArrayList(Name) = .empty;
        try argv.append(tmp, engine);
        if (rust or shell) try argv.append(tmp, "--d8");
        if (which != .language and which != .extra) {
            const source = try dir.readFileAlloc(io, file, tmp, .limited(1024 * 1024));
            var lines = std.mem.tokenizeAny(u8, source, "\r\n");
            const prefix = "// Flags:";
            while (lines.next()) |line| {
                if (!std.mem.startsWith(u8, line, prefix)) continue;
                var flags = std.mem.tokenizeAny(u8, line[prefix.len..], " \t");
                while (flags.next()) |flag| {
                    if (try passFlag(which, flag, args.len == 2 and !rust and !shell, rust) and module_flags.enabled(flag)) try appendSuiteFlag(&argv, tmp, which, flag);
                }
            }
        }
        try argv.appendSlice(tmp, &.{ bootstrap, file });
        _ = run(tmp, io, argv.items, .{ .dir = dir }) catch |err| {
            std.debug.print("FAIL {s} {t}\n", .{ file, err });
            continue;
        };
        pass += 1;
    }
    if (total == 0) return error.NoTests;
    const suffix: Name = switch (which) {
        .language => "",
        .extra => "-extra",
        .compiler => "-compiler",
        .optimizer => "-optimizer",
        .tier => "-tier",
        .runtime => "-runtime",
        .modules => "-modules",
        .lowering => "-lowering",
        .status => "-status",
        .protectors => "-protectors",
        .weakrefs => "-weakrefs",
        .builtins => "-builtins",
        .es => "-es",
        .layouts => "-layouts",
        .values => "-values",
        .asynchronous => "-asynchronous",
        .buffers => "-buffers",
        .atomics => "-atomics",
        .realms => "-realms",
    };
    std.debug.print("mjsunit{s} {d}/{d} passed, {d} failed\n", .{ suffix, pass, total, total - pass });
    return if (pass == total) 0 else 1;
}

/// The pinned suite specifies a small set of environment and CLI overrides.
/// Restrict those directives to the flags and variables used by this release.
fn intl(init: std.process.Init, exe: Name, args: []const Name) !u8 {
    if (args.len < 1 or args.len > 2) {
        std.debug.print("Usage: zig build v8-intl -- /path/to/intl [--d8|--v8=d8|--rust=bump|--engine=exe]\n", .{});
        return 2;
    }
    const a = init.arena.allocator();
    const io = init.io;
    const dir = try Io.Dir.cwd().openDir(io, args[0], .{});
    defer dir.close(io);
    var external = exe;
    var v8 = false;
    var rust = false;
    const d8 = args.len == 2 and std.mem.eql(u8, args[1], "--d8");
    if (args.len == 2 and !d8) {
        v8 = std.mem.startsWith(u8, args[1], "--v8=");
        rust = std.mem.startsWith(u8, args[1], "--rust=");
        if (!v8 and !rust and !std.mem.startsWith(u8, args[1], "--engine=")) return error.BadEngine;
        external = args[1][std.mem.findScalar(u8, args[1], '=').? + 1 ..];
    }
    const engine = try Io.Dir.cwd().realPathFileAlloc(io, external, a);
    const list = try Io.Dir.cwd().readFileAlloc(io, "tests/intl-16.2.68.txt", a, .limited(1024 * 1024));
    for ([_]Name{ "assert.js", "utils.js" }) |file| try dir.access(io, file, .{});
    var paths = std.mem.tokenizeAny(u8, list, "\r\n");
    var pass: usize = 0;
    var total: usize = 0;
    while (paths.next()) |file| {
        var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer arena.deinit();
        const gpa = arena.allocator();
        const source = try dir.readFileAlloc(io, file, gpa, .limited(16 * 1024 * 1024));
        var env = try init.environ_map.clone(gpa);
        _ = env.swapRemove("LC_ALL");
        _ = env.swapRemove("LC_MESSAGES");
        try env.put("TZ", "UTC");
        try env.put("LANG", "en_US.UTF-8");
        var argv: std.ArrayList(Name) = .empty;
        try argv.append(gpa, engine);
        if (rust or d8) try argv.append(gpa, "--d8");
        var lines = std.mem.tokenizeAny(u8, source, "\r\n");
        const flags = "// Flags:";
        const environment = "// Environment Variables:";
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, flags)) {
                var it = std.mem.tokenizeAny(u8, line[flags.len..], " \t");
                while (it.next()) |raw| {
                    const flag = try std.mem.replaceOwned(u8, gpa, raw, "\"", "");
                    const common = std.mem.eql(u8, flag, "--expose-gc");
                    const shell = std.mem.startsWith(u8, flag, "--icu-locale=") or std.mem.startsWith(u8, flag, "--icu-datetime-compat-lang=") or std.mem.eql(u8, flag, "--use-icu4x-normalizer");
                    const proposal = std.mem.eql(u8, flag, "--harmony-intl-locale-info-func") or std.mem.eql(u8, flag, "--harmony_intl_best_fit_matcher") or std.mem.eql(u8, flag, "--harmony-intl-best-fit-matcher");
                    if (!shell and !proposal and !common) return error.UnrecognizedFlag;
                    if (common or shell or (proposal and (v8 or rust or (d8 and std.mem.find(u8, flag, "matcher") != null)))) try argv.append(gpa, flag);
                }
            } else if (std.mem.startsWith(u8, line, environment)) {
                var it = std.mem.tokenizeAny(u8, line[environment.len..], " \t");
                while (it.next()) |pair| {
                    const sep = std.mem.findScalar(u8, pair, '=') orelse return error.BadEnvironment;
                    const key = pair[0..sep];
                    for ([_]Name{ "LC_ALL", "LC_MESSAGES", "LANG", "TZ" }) |name| {
                        if (std.mem.eql(u8, name, key)) break;
                    } else return error.BadEnvironment;
                    try env.put(key, pair[sep + 1 ..]);
                }
            }
        }
        try argv.appendSlice(gpa, &.{ "assert.js", "utils.js", file });
        total += 1;
        _ = runEnv(gpa, io, argv.items, .{ .dir = dir }, &env) catch |err| {
            std.debug.print("FAIL {s} {t}\n", .{ file, err });
            continue;
        };
        pass += 1;
    }
    if (total == 0) return error.NoTests;
    std.debug.print("V8 Intl {d}/{d} passed, {d} failed\n", .{ pass, total, total - pass });
    return if (pass == total) 0 else 1;
}

fn fixtureFlags(name: Name, variant: usize) []const Name {
    if (std.mem.eql(u8, name, "tiering-hints")) return switch (variant) {
        1 => &.{ "--efficiency-mode", "--no-battery-saver-mode" },
        2 => &.{ "--no-efficiency-mode", "--battery-saver-mode" },
        else => &.{},
    };
    if (std.mem.eql(u8, name, "stack-host")) return switch (variant) {
        1 => &.{"--experimental-stack-trace-frames"},
        2 => &.{"--builtins-in-stack-traces"},
        else => &.{},
    };
    return &.{};
}

test "fixture switches are isolated to the selected shell case and variant" {
    try std.testing.expectEqual(0, fixtureFlags("dates", 1).len);
    try std.testing.expectEqual(0, fixtureFlags("tiering-hints", 0).len);
    try std.testing.expectEqualStrings("--no-battery-saver-mode", fixtureFlags("tiering-hints", 1)[1]);
    try std.testing.expectEqualStrings("--builtins-in-stack-traces", fixtureFlags("stack-host", 2)[0]);
}

/// Reproduce the d8 cases in the Rust project's tests/differential.rs.
/// Keep both the observed source path and the time zone identical.
fn rustCorpus(init: std.process.Init, exe: Name, inputs: []const Name) !u8 {
    const extended = inputs.len != 0 and std.mem.eql(u8, inputs[inputs.len - 1], "--extended");
    const args = inputs[0 .. inputs.len - @intFromBool(extended)];
    if (args.len < 2 or args.len > 3 or (extended and args.len != 3)) {
        std.debug.print("Usage: zig build rust-fixtures -- RUST_PROJECT D8 [--d8|--rust=BUMP] [--extended]\n", .{});
        return 2;
    }
    const a = init.arena.allocator();
    const io = init.io;
    const dir = try Io.Dir.cwd().openDir(io, args[0], .{});
    defer dir.close(io);
    const d8_mode = args.len == 3;
    const rust = d8_mode and std.mem.startsWith(u8, args[2], "--rust=");
    if (d8_mode and !rust and !std.mem.eql(u8, args[2], "--d8")) return error.BadEngine;
    const shells = [_]Name{
        try Io.Dir.cwd().realPathFileAlloc(io, args[1], a),
        try Io.Dir.cwd().realPathFileAlloc(io, if (rust) args[2][7..] else exe, a),
    };
    const common = [_]Name{
        "json",          "math",   "intl",        "linear-regexp", "base64",  "d8-compat", "d8-repl", "number-storage",
        "continuations", "stack",  "async-stack", "operators",     "numbers", "binary",    "jobs",    "async-generators",
        "reflection",    "regexp", "dates",
    };
    const extra = [_]Name{
        "generator-scopes", "console",         "diagnostics",    "surface",       "sort",          "stack-proxy",
        "async-hooks",      "promise-species", "wasm-streaming", "fast-api",      "tiering-hints", "element-storage",
        "field-storage",    "coverage",        "stack-host",     "stack-offsets", "object-loops",  "bigint",
    };
    const cases: []const Name = if (extended) &(common ++ extra) else &common;
    const zones = [_]Name{ "UTC", "America/Costa_Rica", "America/New_York", "Europe/London", "Asia/Tokyo" };
    var pass: usize = 0;
    var total: usize = 0;
    var reference_lines: usize = 0;
    for (cases) |name| {
        const script = try std.fmt.allocPrint(a, "tests/js/{s}.js", .{name});
        try dir.access(io, script, .{});
        const date = std.mem.eql(u8, name, "dates");
        const count: usize = if (date) zones.len else if (std.mem.eql(u8, name, "tiering-hints") or std.mem.eql(u8, name, "stack-host")) 3 else 1;
        next: for (0..count) |variant| {
            const zone = if (date) zones[variant] else "UTC";
            const flags = fixtureFlags(name, variant);
            const label = if (flags.len == 0) zone else try std.mem.join(a, " ", &.{ zone, try std.mem.join(a, " ", flags) });
            total += 1;
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const gpa = arena.allocator();
            var env = try init.environ_map.clone(gpa);
            try env.put("TZ", zone);
            var expected: Name = "";
            for (shells, 0..) |shell, i| {
                var argv: std.ArrayList(Name) = .empty;
                try argv.append(gpa, shell);
                if (d8_mode and i == 1) try argv.append(gpa, "--d8");
                for ([_]Name{ "d8-repl", "number-storage", "reflection", "element-storage", "field-storage", "generator-scopes", "coverage", "tiering-hints" }) |native| {
                    if (std.mem.eql(u8, name, native)) try argv.append(gpa, "--allow-natives-syntax");
                }
                if (std.mem.eql(u8, name, "surface")) {
                    if (i == 0) try argv.append(gpa, "--harmony-shadow-realm");
                    if (i == 0 or !rust) try argv.append(gpa, "--expose-gc");
                    try argv.append(gpa, "--js-immutable-arraybuffer");
                }
                if (std.mem.eql(u8, name, "fast-api")) try argv.appendSlice(gpa, &.{ "--expose-fast-api", "--turbo-fast-api-calls", "--no-turbolev", "--allow-natives-syntax" });
                if (std.mem.eql(u8, name, "async-hooks")) try argv.append(gpa, "--expose-async-hooks");
                if (std.mem.eql(u8, name, "wasm-streaming")) try argv.append(gpa, "--wasm-test-streaming");
                try argv.appendSlice(gpa, flags);
                if (std.mem.eql(u8, name, "linear-regexp")) {
                    try argv.appendSlice(gpa, &.{ "--enable-experimental-regexp-engine", "--experimental-regexp-engine-capture-group-opt" });
                }
                try argv.append(gpa, script);
                const output = runEnv(gpa, io, argv.items, .{ .dir = dir }, &env) catch |err| {
                    std.debug.print("FAIL {s} [{s}] {s} {t}\n", .{ script, label, if (i == 0) "reference" else "candidate", err });
                    continue :next;
                };
                if (i == 0) {
                    if (output.len == 0) return error.EmptyReference;
                    expected = output;
                    reference_lines += std.mem.countScalar(u8, output, '\n');
                } else if (compare(expected, output)) {
                    pass += 1;
                } else std.debug.print("FAIL {s} [{s}] output\n", .{ script, label });
            }
        }
    }
    std.debug.print("Rust JS fixtures {d}/{d} passed across {d} files, {d} reference lines\n", .{ pass, total, cases.len, reference_lines });
    return if (pass == total) 0 else 1;
}

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len >= 3 and std.mem.eql(u8, args[1], "rust-fixtures")) return rustCorpus(init, args[2], args[3..]);
    if (args.len >= 3 and std.mem.eql(u8, args[1], "v8-intl")) return intl(init, args[2], args[3..]);
    if (args.len >= 3 and std.mem.eql(u8, args[1], "wasm-api")) return @import("wasm_api.zig").run(a, init.io, args[2], args[3..]);
    if (args.len < 3 or args.len > 5) {
        std.debug.print("Usage: check-js differential BUBALI [REFERENCE [CANDIDATE]]\n       check-js mjsunit BUBALI DIRECTORY [CANDIDATE]\n", .{});
        return 2;
    }
    if (std.mem.eql(u8, args[1], "differential")) return differential(a, init.io, args[2], args[3..]);
    if (std.mem.eql(u8, args[1], "mjsunit")) return suite(a, init.io, args[2], args[3..], .language);
    if (std.mem.eql(u8, args[1], "mjsunit-extra")) return suite(a, init.io, args[2], args[3..], .extra);
    if (std.mem.eql(u8, args[1], "mjsunit-compiler")) return suite(a, init.io, args[2], args[3..], .compiler);
    if (std.mem.eql(u8, args[1], "mjsunit-runtime")) return suite(a, init.io, args[2], args[3..], .runtime);
    if (std.mem.eql(u8, args[1], "mjsunit-lowering")) return suite(a, init.io, args[2], args[3..], .lowering);
    if (std.mem.eql(u8, args[1], "mjsunit-layouts")) return suite(a, init.io, args[2], args[3..], .layouts);
    if (std.mem.eql(u8, args[1], "mjsunit-values")) return suite(a, init.io, args[2], args[3..], .values);
    if (std.mem.eql(u8, args[1], "mjsunit-asynchronous")) return suite(a, init.io, args[2], args[3..], .asynchronous);
    if (std.mem.eql(u8, args[1], "mjsunit-buffers")) return suite(a, init.io, args[2], args[3..], .buffers);
    if (std.mem.eql(u8, args[1], "mjsunit-atomics")) return suite(a, init.io, args[2], args[3..], .atomics);
    if (std.mem.eql(u8, args[1], "mjsunit-realms")) return suite(a, init.io, args[2], args[3..], .realms);
    if (std.mem.eql(u8, args[1], "mjsunit-es")) return suite(a, init.io, args[2], args[3..], .es);
    if (std.mem.eql(u8, args[1], "mjsunit-builtins")) return suite(a, init.io, args[2], args[3..], .builtins);
    if (std.mem.eql(u8, args[1], "mjsunit-weakrefs")) return suite(a, init.io, args[2], args[3..], .weakrefs);
    if (std.mem.eql(u8, args[1], "mjsunit-protectors")) return suite(a, init.io, args[2], args[3..], .protectors);
    if (std.mem.eql(u8, args[1], "mjsunit-status")) return suite(a, init.io, args[2], args[3..], .status);
    if (std.mem.eql(u8, args[1], "mjsunit-modules")) return suite(a, init.io, args[2], args[3..], .modules);
    if (std.mem.eql(u8, args[1], "mjsunit-optimizer")) return suite(a, init.io, args[2], args[3..], .optimizer);
    if (std.mem.eql(u8, args[1], "mjsunit-tier")) return suite(a, init.io, args[2], args[3..], .tier);
    return error.InvalidCommand;
}
