//! Execute a benchmark or test with bounded output, a wall-clock deadline,
//! and optional seekable input. The caller owns the result buffers.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;

pub const Result = struct {
    status: std.process.Child.Term,
    usage: std.process.Child.ResourceUsageStatistics,
    elapsed: u64,
    stdout: Str,
    stderr: Str,

    pub fn diagnostic(self: Result) Str {
        const msg = std.mem.trim(u8, self.stderr, " \r\n\t");
        return if (msg.len > 0) msg else std.mem.trim(u8, self.stdout, " \t\r\n");
    }
};

fn scriptInput(io: Io, bytes: Str) !Io.File {
    if (@import("builtin").os.tag != .linux) return error.ScriptInputRequiresLinux;
    const f: Io.File = .{ .handle = try std.posix.memfd_createZ("js-input", std.os.linux.MFD.CLOEXEC), .flags = .{ .nonblocking = false } };
    errdefer f.close(io);
    try f.writePositionalAll(io, bytes, 0);
    return f;
}

pub fn run(a: std.mem.Allocator, io: Io, argv: []const Str, input: ?Str, seconds: usize) !Result {
    const source = if (input) |src| try scriptInput(io, src) else null;
    defer if (source) |file| file.close(io);
    const timeout: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(@intCast(seconds)) } };
    const deadline = timeout.toDeadline(io);
    const start = Io.Clock.awake.now(io);
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = if (source) |file| .{ .file = file } else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .request_resource_usage_statistics = true,
    });
    defer child.kill(io);
    var buffers: Io.File.MultiReader.Buffer(2) = undefined;
    var streams: Io.File.MultiReader = undefined;
    streams.init(a, io, buffers.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer streams.deinit();
    const out = streams.reader(0);
    const err = streams.reader(1);
    while (streams.fill(1024, deadline)) |_| {
        if (out.buffered().len + err.buffered().len > 1024 * 1024) return error.OutputTooLong;
    } else |e| switch (e) {
        error.EndOfStream => {},
        else => return e,
    }
    try streams.checkAnyError();
    const status = try child.wait(io);
    const elapsed: u64 = @intCast(Io.Clock.awake.now(io).nanoseconds - start.nanoseconds);
    const stdout = try streams.toOwnedSlice(0);
    errdefer a.free(stdout);
    return .{ .status = status, .usage = child.resource_usage_statistics, .elapsed = elapsed, .stdout = stdout, .stderr = try streams.toOwnedSlice(1) };
}
