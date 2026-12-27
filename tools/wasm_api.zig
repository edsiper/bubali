//! Run the upstream JS API files unchanged. Each test gets a separate
//! shell process. Harness errors and timeouts are reported independently
//! from completed assertions.
const std = @import("std");
const Io = std.Io;
const A = std.mem.Allocator;
const Name = []const u8;
const print = std.debug.print;
fn less(_: void, x: Name, y: Name) bool {
    return std.mem.lessThan(u8, x, y);
}
const Counts = struct {
    total: usize = 0,
    failed: usize = 0,
    errors: usize = 0,
};
fn one(a: A, io: Io, root: Name, harness: Name, engine: Name, mode: ?Name, path: Name, counts: *Counts) !void {
    const file = try std.fs.path.join(a, &.{ root, path });
    const data = try Io.Dir.cwd().readFileAlloc(io, file, a, .limited(16 * 1024 * 1024));
    var argv: std.ArrayList(Name) = .empty;
    try argv.append(a, engine);
    if (mode) |arg| try argv.append(a, arg);
    try argv.appendSlice(a, &.{ "tools/wasm_api.js", "--", harness });
    var lines = std.mem.tokenizeAny(u8, data, "\r\n");
    const prefix = "// META: script=";
    const absolute = "/wasm/jsapi/";
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        const ref = std.mem.trim(u8, line[prefix.len..], " \t");
        const helper = if (std.mem.startsWith(u8, ref, absolute))
            try std.fs.path.join(a, &.{ root, ref[absolute.len..] })
        else
            try std.fs.path.join(a, &.{ std.fs.path.dirname(file) orelse ".", ref });
        try argv.append(a, helper);
    }
    try argv.append(a, file);
    const timeout: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(if (std.mem.eql(u8, path, "limits.any.js")) 3600 else 120) } };
    const result = try std.process.run(a, io, .{
        .argv = argv.items,
        .timeout = timeout.toDeadline(io),
        .stdout_limit = .limited(4 * 1024 * 1024),
        .stderr_limit = .limited(2 * 1024 * 1024),
    });
    if (!result.term.success()) {
        print("{f} {s} {s}\n", .{ result.term, result.stderr[0..@min(512, result.stderr.len)], result.stdout[0..@min(256, result.stdout.len)] });
        return error.ChildFailed;
    }
    var output = std.mem.tokenizeAny(u8, result.stdout, "\r\n");
    var finished = false;
    while (output.next()) |line| {
        if (!std.mem.startsWith(u8, line, "WPT ")) {
            print("{s} {s}\n", .{ path, line });
            continue;
        }
        if (finished) return error.DuplicateHarnessResult;
        finished = true;
        var words = std.mem.tokenizeScalar(u8, line[4..], ' ');
        const n = try std.fmt.parseInt(usize, words.next() orelse return error.BadResult, 10);
        const failed = try std.fmt.parseInt(usize, words.next() orelse return error.BadResult, 10);
        const status = try std.fmt.parseInt(usize, words.next() orelse return error.BadResult, 10);
        if (n == 0 or status != 0 or failed > n) return error.HarnessFailed;
        counts.total += n;
        counts.failed += failed;
        print("{s} {d}/{d}\n", .{ path, n - failed, n });
    }
    if (!finished) return error.NoCompletionCallback;
}
pub fn run(a: A, io: Io, exe: Name, args: []const Name) !u8 {
    if (args.len < 2) {
        print("Usage: zig build wasm-api -- /path/to/test/js-api /path/to/testharness.js [--engine=PATH|--rust=PATH] [--jit=MODE] [--filter=PART] [--exclude-limits]\n", .{});
        return 2;
    }
    const dir = try Io.Dir.cwd().openDir(io, args[0], .{ .iterate = true });
    defer dir.close(io);
    try Io.Dir.cwd().access(io, args[1], .{});
    var engine = exe;
    var filter: Name = "";
    var mode: ?Name = null;
    var limits = true;
    for (args[2..]) |arg| {
        if (std.mem.startsWith(u8, arg, "--engine=")) {
            engine = arg[9..];
        } else if (std.mem.startsWith(u8, arg, "--rust=")) {
            if (mode != null) return error.ConflictingModes;
            engine = arg[7..];
            mode = "--d8";
        } else if (std.mem.startsWith(u8, arg, "--filter=")) {
            filter = arg[9..];
        } else if (std.mem.startsWith(u8, arg, "--jit=")) {
            if (mode != null) return error.ConflictingModes;
            mode = arg;
        } else if (std.mem.eql(u8, arg, "--exclude-limits")) {
            limits = false;
        } else return error.InvalidOption;
    }
    var walker = try dir.walk(a);
    defer walker.deinit();
    var paths: std.ArrayList(Name) = .empty;
    while (try walker.next(io)) |item| {
        if (item.kind != .file or !std.mem.endsWith(u8, item.path, ".any.js") or std.mem.find(u8, item.path, filter) == null) continue;
        if (!limits and std.mem.eql(u8, item.path, "limits.any.js")) continue;
        try paths.append(a, try a.dupe(u8, item.path));
    }
    if (paths.items.len == 0) return error.NoTests;
    std.mem.sort(Name, paths.items, {}, less);
    var counts = Counts{};
    for (paths.items) |path| {
        var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer arena.deinit();
        one(arena.allocator(), io, args[0], args[1], engine, mode, path, &counts) catch |err| {
            counts.errors += 1;
            print("ERROR {s} {t}\n", .{ path, err });
        };
    }
    print("WebAssembly JS API {d}/{d} passed, {d} failed, {d} harness errors, {d} files\n", .{ counts.total - counts.failed, counts.total, counts.failed, counts.errors, paths.items.len });
    return if (counts.failed + counts.errors == 0) 0 else 1;
}
