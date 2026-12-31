//! Host side of the isolated runner. Each run starts one process, which gives
//! up its access to the system before it receives any source. The host keeps
//! every capability, the clock that ends the run, and the only file
//! descriptors. Everything the process sends is untrusted input.
//! The process itself is in sandbox_main.zig. See SECURITY.md.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const supported = builtin.os.tag == .linux and (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64);

pub const Level = enum(u8) {
    /// The JIT runs inside the process. Time and memory are cut from outside.
    isolated,
    /// No executable memory at all, and a finite fuel count.
    strict,
};

pub const Handler = struct {
    context: ?*anyopaque = null,
    /// Names a script may call. Others fail before reaching the callback.
    names: []const []const u8 = &.{},
    /// Runs in the host while the script waits. It must return by the
    /// request's deadline: this is host code, and nothing interrupts it. The
    /// argument is untrusted. An error reaches the script as an exception
    /// without details.
    call: *const fn (?*anyopaque, Allocator, Request) anyerror![]const u8,
};

pub const Request = struct {
    name: []const u8,
    argument: []const u8,
    /// On the awake clock. A reply after this moment is thrown away.
    deadline: Io.Timestamp,
};

pub const Options = struct {
    /// The bubali-sandbox executable.
    exe: []const u8,
    level: Level = .isolated,
    /// From the start of the process to its result, startup included.
    timeout_ms: u32 = 5000,
    cpu_seconds: u32 = 5,
    /// Address space beyond the program itself. Covers the heap, compiled
    /// code, stacks and anything else in the process.
    memory_bytes: usize = 256 * 1024 * 1024,
    /// The engine's own limit, which fails with a clear error first.
    heap_bytes: usize = 64 * 1024 * 1024,
    /// Null selects the level's default. Zero is unlimited, and only valid
    /// for the isolated level.
    fuel: ?u64 = null,
    workers: u32 = 0,
    eval: bool = false,
    wasm: bool = false,
    clock: enum { denied, system, fixed } = .denied,
    fixed_clock_ms: i64 = 0,
    /// The host draws the seed. The process has no entropy source.
    random: bool = false,
    max_output_bytes: usize = 1024 * 1024,
    /// Longest message in either direction, other than the source.
    max_message_bytes: u32 = 1024 * 1024,
    max_calls: u32 = 1000,
    handler: ?Handler = null,
};

pub const Outcome = enum {
    ok,
    /// An uncaught exception, a syntax error or an unhandled rejection.
    exception,
    fuel,
    memory,
    timeout,
    cpu_time,
    output_limit,
    call_limit,
    /// The process made a system call outside its list.
    forbidden_syscall,
    crashed,
    /// The process broke the message format. Treat it as compromised.
    protocol,
    /// A required layer was missing. No source was sent.
    setup,
};

/// What the process reported before it received the source.
pub const Layers = packed struct(u8) {
    seccomp: bool = false,
    landlock: bool = false,
    limits: bool = false,
    /// Best effort. Many systems deny user namespaces to ordinary users.
    namespaces: bool = false,
    /// Best effort. Depends on the processor and the kernel.
    speculation: bool = false,
    _: u3 = 0,

    pub fn complete(l: Layers) bool {
        return l.seccomp and l.landlock and l.limits;
    }
};

/// Apart from the outcomes decided by the host or the kernel, this repeats
/// what the process said. Never use it as proof that a script behaved.
pub const Result = struct {
    outcome: Outcome,
    layers: Layers = .{},
    stdout: []const u8 = "",
    stderr: []const u8 = "",
    message: []const u8 = "",
    signal: u32 = 0,
    calls: u32 = 0,
    peak_rss: usize = 0,
    elapsed_ns: u64 = 0,

    pub fn deinit(r: *Result, a: Allocator) void {
        a.free(r.stdout);
        a.free(r.stderr);
        a.free(r.message);
        r.* = undefined;
    }
};

// A frame is a type, a little-endian u32 length and that many bytes.
pub const header_size = 5;
pub const ToHost = enum(u8) { ready = 1, out, err, call, done };
pub const ToGuest = enum(u8) { config = 1, source, reply };
pub const Done = enum(u8) { ok, exception, fuel, memory, setup };
pub const max_source = 64 * 1024 * 1024;

pub const Config = extern struct {
    memory: u64,
    heap: u64,
    fuel: u64,
    fixed_clock_ms: i64,
    seed: u64,
    cpu_seconds: u32,
    workers: u32,
    max_message: u32,
    level: u8,
    clock: u8,
    flags: Flags,
    _: u8 = 0,

    pub const Flags = packed struct(u8) { eval: bool, wasm: bool, random: bool, calls: bool, _: u4 = 0 };
};

pub fn header(kind: u8, len: u32) [header_size]u8 {
    var h: [header_size]u8 = undefined;
    h[0] = kind;
    std.mem.writeInt(u32, h[1..5], len, .little);
    return h;
}

const Session = struct {
    a: Allocator,
    o: *const Options,
    source: []const u8,
    in: std.ArrayList(u8) = .empty,
    out: std.ArrayList(u8) = .empty,
    sent: usize = 0,
    stdout: std.ArrayList(u8) = .empty,
    stderr: std.ArrayList(u8) = .empty,
    message: std.ArrayList(u8) = .empty,
    layers: Layers = .{},
    ready: bool = false,
    calls: u32 = 0,
    deadline: Io.Timestamp = .zero,

    fn send(s: *Session, kind: ToGuest, parts: []const []const u8) !void {
        var len: usize = 0;
        for (parts) |p| len += p.len;
        try s.out.appendSlice(s.a, &header(@backingInt(kind), @intCast(len)));
        for (parts) |p| try s.out.appendSlice(s.a, p);
    }

    fn output(s: *Session, to: *std.ArrayList(u8), bytes: []const u8) !?Outcome {
        const room = s.o.max_output_bytes - s.stdout.items.len - s.stderr.items.len;
        try to.appendSlice(s.a, bytes[0..@min(room, bytes.len)]);
        return if (bytes.len > room) .output_limit else null;
    }

    /// Handles all complete frames. Returns the outcome once there is one.
    fn receive(s: *Session) !?Outcome {
        var pos: usize = 0;
        // An incomplete frame can arrive one byte at a time.
        defer if (pos != 0) {
            const rest = s.in.items.len - pos;
            std.mem.copyForwards(u8, s.in.items[0..rest], s.in.items[pos..]);
            s.in.shrinkRetainingCapacity(rest);
        };
        while (s.in.items.len - pos >= header_size) {
            const bytes = s.in.items[pos..];
            const len = std.mem.readInt(u32, bytes[1..5], .little);
            if (len > s.o.max_message_bytes) return .protocol;
            if (bytes.len < header_size + @as(usize, len)) return null;
            pos += header_size + @as(usize, len);
            if (try s.frame(bytes[0], bytes[header_size..][0..len])) |outcome| return outcome;
        }
        return null;
    }

    fn frame(s: *Session, kind: u8, body: []const u8) !?Outcome {
        const tag = std.enums.fromInt(ToHost, kind) orelse return .protocol;
        if (!s.ready) switch (tag) {
            .ready => {
                if (body.len != 1) return .protocol;
                s.layers = @bitCast(body[0]);
                if (!s.layers.complete()) return .setup;
                s.ready = true;
                try s.send(.source, &.{s.source});
                return null;
            },
            .done => if (body.len == 0 or body[0] != @backingInt(Done.setup)) return .protocol,
            else => return .protocol,
        };
        switch (tag) {
            .ready => return .protocol,
            // The guest never sends empty output. An endless stream of it
            // would not reach the output limit.
            .out => return if (body.len == 0) .protocol else s.output(&s.stdout, body),
            .err => return if (body.len == 0) .protocol else s.output(&s.stderr, body),
            .call => {
                // The process waits for each reply. A second request before
                // the last reply was read is not something the guest does.
                if (s.sent != s.out.items.len or body.len == 0 or body.len < 1 + @as(usize, body[0])) return .protocol;
                const h = s.o.handler orelse return .protocol;
                if (s.calls == s.o.max_calls) return .call_limit;
                s.calls += 1;
                const name = body[1..][0..body[0]];
                for (h.names) |allowed| {
                    if (std.mem.eql(u8, name, allowed)) break;
                } else {
                    try s.send(.reply, &.{ "\x01", "Unknown host function" });
                    return null;
                }
                var arena = std.heap.ArenaAllocator.init(s.a);
                defer arena.deinit();
                const reply = h.call(h.context, arena.allocator(), .{ .name = name, .argument = body[1 + name.len ..], .deadline = s.deadline }) catch {
                    try s.send(.reply, &.{ "\x01", "Host function failed" });
                    return null;
                };
                if (reply.len >= s.o.max_message_bytes)
                    try s.send(.reply, &.{ "\x01", "Host reply too large" })
                else
                    try s.send(.reply, &.{ "\x00", reply });
                return null;
            },
            .done => {
                if (body.len == 0) return .protocol;
                const done = std.enums.fromInt(Done, body[0]) orelse return .protocol;
                // Setup is over once the source is out. This outcome promises
                // the caller that the script never left the host.
                if (s.ready and done == .setup) return .protocol;
                try s.message.appendSlice(s.a, body[1..]);
                return switch (done) {
                    .ok => .ok,
                    .exception => .exception,
                    .fuel => .fuel,
                    .memory => .memory,
                    .setup => .setup,
                };
            },
        }
    }
};

/// Run one script in a process of its own. Blocks the calling thread, which
/// must outlive the call: the process dies with the thread that started it.
pub fn run(a: Allocator, io: Io, o: Options, source: []const u8) !Result {
    return start(a, io, o, source);
}

fn start(a: Allocator, io: Io, o: Options, source: []const u8) !Result {
    if (!supported) return error.Unsupported;
    if (source.len > max_source) return error.SourceTooLarge;
    const fuel = o.fuel orelse switch (o.level) {
        .isolated => 0,
        .strict => @import("vm.zig").Options.untrusted.fuel,
    };
    // Zero would mean unlimited further down.
    if (o.timeout_ms == 0 or o.cpu_seconds == 0 or o.memory_bytes == 0 or o.heap_bytes == 0 or o.max_message_bytes < 1024) return error.InvalidLimits;
    if (o.level == .strict and fuel == 0) return error.InvalidLimits;
    if (o.handler) |h| for (h.names) |name| if (name.len == 0 or name.len > 255) return error.InvalidName;

    const began = Io.Clock.awake.now(io).nanoseconds;
    var s = Session{ .a = a, .o = &o, .source = source };
    defer s.in.deinit(a);
    defer s.out.deinit(a);
    errdefer {
        s.stdout.deinit(a);
        s.stderr.deinit(a);
        s.message.deinit(a);
    }
    var config = Config{
        .memory = o.memory_bytes,
        .heap = o.heap_bytes,
        .fuel = fuel,
        .fixed_clock_ms = o.fixed_clock_ms,
        .seed = 0,
        .cpu_seconds = o.cpu_seconds,
        .workers = o.workers,
        .max_message = o.max_message_bytes,
        .level = @backingInt(o.level),
        .clock = @intCast(@backingInt(o.clock)),
        .flags = .{ .eval = o.eval, .wasm = o.wasm, .random = o.random, .calls = o.handler != null },
    };
    if (o.random) try io.randomSecure(std.mem.asBytes(&config.seed));
    try s.send(.config, &.{std.mem.asBytes(&config)});

    var empty = std.process.Environ.Map.init(a);
    defer empty.deinit();
    var child = try std.process.spawn(io, .{
        .argv = &.{ o.exe, "--guest" },
        .environ_map = &empty,
        .cwd = .{ .path = "/" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .request_resource_usage_statistics = true,
    });
    var reaped = false;
    defer if (!reaped) {
        _ = end(&child, io) catch {};
    };
    const to = child.stdin.?.handle;
    const from = child.stdout.?.handle;
    for ([_]i32{ to, from }) |fd| {
        const flags = linux.fcntl(fd, linux.F.GETFL, 0);
        const nonblock: u32 = @bitCast(linux.O{ .NONBLOCK = true });
        if (linux.errno(flags) != .SUCCESS or linux.errno(linux.fcntl(fd, linux.F.SETFL, flags | nonblock)) != .SUCCESS) return error.Unexpected;
    }

    const deadline = began + @as(i96, o.timeout_ms) * std.time.ns_per_ms;
    s.deadline = .{ .nanoseconds = deadline };
    var buffer: [64 * 1024]u8 = undefined;
    const outcome: ?Outcome = loop: while (true) {
        const left = deadline - Io.Clock.awake.now(io).nanoseconds;
        if (left <= 0) break .timeout;
        var fds = [_]linux.pollfd{
            .{ .fd = from, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = if (s.sent < s.out.items.len) to else -1, .events = linux.POLL.OUT, .revents = 0 },
        };
        const wait: linux.timespec = .{ .sec = @intCast(@divTrunc(left, std.time.ns_per_s)), .nsec = @intCast(@mod(left, std.time.ns_per_s)) };
        var remaining = wait;
        switch (linux.errno(linux.ppoll(&fds, fds.len, &remaining, null))) {
            .SUCCESS, .INTR => {},
            else => return error.Unexpected,
        }
        if (fds[1].revents & (linux.POLL.ERR | linux.POLL.HUP) != 0) {
            // It no longer reads. Its last words may still be in the pipe.
            s.sent = s.out.items.len;
        } else if (fds[1].revents & linux.POLL.OUT != 0) {
            const rest = s.out.items[s.sent..];
            const n = writeQuietly(to, rest);
            switch (linux.errno(n)) {
                .SUCCESS => s.sent += n,
                .AGAIN, .INTR => {},
                .PIPE => s.sent = s.out.items.len,
                else => return error.Unexpected,
            }
            if (s.sent == s.out.items.len) {
                s.out.clearRetainingCapacity();
                s.sent = 0;
            }
        }
        if (fds[0].revents != 0) {
            const n = linux.read(from, &buffer, buffer.len);
            switch (linux.errno(n)) {
                .SUCCESS => {},
                .AGAIN, .INTR => continue,
                else => return error.Unexpected,
            }
            if (n == 0) break null;
            try s.in.appendSlice(a, buffer[0..n]);
            if (try s.receive()) |outcome| break :loop outcome;
        }
    };
    // After end of file the process is already exiting, and keeps its own
    // status. In every other case it has nothing left to do.
    reaped = true;
    const term = try end(&child, io);
    var result = Result{ .outcome = outcome orelse .crashed, .layers = s.layers, .calls = s.calls };
    if (outcome == null) switch (term) {
        .signal => |sig| {
            result.signal = @intCast(@backingInt(sig));
            result.outcome = switch (sig) {
                .SYS => .forbidden_syscall,
                .XCPU => .cpu_time,
                else => .crashed,
            };
        },
        else => {},
    };
    result.peak_rss = child.resource_usage_statistics.getMaxRss() orelse 0;
    result.elapsed_ns = @intCast(Io.Clock.awake.now(io).nanoseconds - began);
    result.stdout = try s.stdout.toOwnedSlice(a);
    errdefer a.free(result.stdout);
    result.stderr = try s.stderr.toOwnedSlice(a);
    errdefer a.free(result.stderr);
    result.message = try s.message.toOwnedSlice(a);
    return result;
}

/// Kill and reap the process. A canceled task must do this as well: the wait
/// would otherwise return at once, and leave a zombie without its number.
fn end(child: *std.process.Child, io: Io) !std.process.Child.Term {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    // Unlike Child.kill, this signal cannot be handled or delayed.
    _ = linux.kill(child.id.?, .KILL);
    return child.wait(io);
}

/// The process may exit at any time. Writing to it then must not send the
/// host a signal, whatever the host does with SIGPIPE.
fn writeQuietly(fd: i32, bytes: []const u8) usize {
    var set = std.posix.sigemptyset();
    std.posix.sigaddset(&set, .PIPE);
    var old: std.posix.sigset_t = undefined;
    std.posix.sigprocmask(linux.SIG.BLOCK, &set, &old);
    defer std.posix.sigprocmask(linux.SIG.SETMASK, &old, null);
    // One that was already waiting belongs to the host.
    var pending = std.posix.sigemptyset();
    _ = linux.syscall2(.rt_sigpending, @intFromPtr(&pending), linux.NSIG / 8);
    const n = linux.write(fd, bytes.ptr, bytes.len);
    if (linux.errno(n) == .PIPE and !std.posix.sigismember(&pending, .PIPE)) {
        // Take back the signal that this write raised, if any.
        const now = linux.timespec{ .sec = 0, .nsec = 0 };
        _ = linux.syscall4(.rt_sigtimedwait, @intFromPtr(&set), 0, @intFromPtr(&now), linux.NSIG / 8);
    }
    return n;
}

/// A copy that is safe to show in a terminal or a log. Control characters
/// other than line feeds and tabs, and bytes outside UTF-8, become \xNN.
pub fn printable(a: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < bytes.len) {
        const n = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 0;
        const cp: ?u21 = if (n == 0 or n > bytes.len - i) null else std.unicode.utf8Decode(bytes[i..][0..n]) catch null;
        const good = if (cp) |c| switch (c) {
            '\n', '\t' => true,
            0...8, 11...31, 127...159 => false,
            // Marks that reorder the text around them.
            0x200e, 0x200f, 0x202a...0x202e, 0x2066...0x2069 => false,
            else => true,
        } else false;
        const len: usize = if (cp == null) 1 else n;
        if (good) try out.appendSlice(a, bytes[i..][0..len]) else for (bytes[i..][0..len]) |b| try out.print(a, "\\x{x:0>2}", .{b});
        i += len;
    }
    return out.toOwnedSlice(a);
}

/// Bounds how many runs an embedder has at once, and how many callers wait.
/// Each run is limited on its own, so this bounds the total as well.
pub const Pool = struct {
    permits: Io.Semaphore,
    callers: std.atomic.Value(u32) = .init(0),
    max_callers: u32,

    pub fn init(max_running: u32, max_waiting: u32) Pool {
        std.debug.assert(max_running != 0);
        return .{ .permits = .{ .permits = max_running }, .max_callers = max_running +| max_waiting };
    }

    /// Like sandbox.run, but fails with Overloaded rather than queue more
    /// than the maximum. The timeout starts once the process does.
    pub fn run(p: *Pool, a: Allocator, io: Io, o: Options, source: []const u8) !Result {
        if (p.callers.fetchAdd(1, .acquire) >= p.max_callers) {
            _ = p.callers.fetchSub(1, .release);
            return error.Overloaded;
        }
        defer _ = p.callers.fetchSub(1, .release);
        try p.permits.wait(io);
        defer p.permits.post(io);
        return start(a, io, o, source);
    }
};

test "the host rejects malformed, early, oversized and unexpected frames" {
    const t = std.testing;
    const H = struct {
        fn call(_: ?*anyopaque, _: Allocator, request: Request) anyerror![]const u8 {
            return request.argument;
        }
    };
    const o = Options{ .exe = "", .max_message_bytes = 1024, .max_output_bytes = 4, .max_calls = 1, .handler = .{ .names = &.{"echo"}, .call = H.call } };
    const ready = "\x01\x01\x00\x00\x00\x07";
    const cases = [_]struct { []const u8, ?Outcome }{
        .{ "\x01\x01\x00", null },
        .{ ready, null },
        .{ ready ++ ready, .protocol },
        .{ "\x01\x01\x00\x00\x00\x03", .setup },
        .{ "\x01\x02\x00\x00\x00\x07\x07", .protocol },
        .{ "\x02\x01\x00\x00\x00a", .protocol },
        .{ "\x05\x01\x00\x00\x00\x00", .protocol },
        .{ "\x05\x03\x00\x00\x00\x04no", .setup },
        .{ "\x00\x00\x00\x00\x00", .protocol },
        .{ "\xff\x00\x00\x00\x00", .protocol },
        .{ ready ++ "\x02\x01\x04\x00\x00", .protocol },
        .{ ready ++ "\x02\xff\xff\xff\xff", .protocol },
        .{ ready ++ "\x02\x04\x00\x00\x00abcd", null },
        .{ ready ++ "\x02\x03\x00\x00\x00abc\x03\x02\x00\x00\x00de", .output_limit },
        .{ ready ++ "\x05\x00\x00\x00\x00", .protocol },
        .{ ready ++ "\x05\x01\x00\x00\x00\x09", .protocol },
        .{ ready ++ "\x05\x01\x00\x00\x00\x00", .ok },
        .{ ready ++ "\x05\x01\x00\x00\x00\x04", .protocol },
    };
    for (cases) |c| {
        var s = Session{ .a = t.allocator, .o = &o, .source = "" };
        defer inline for (.{ &s.in, &s.out, &s.stdout, &s.stderr, &s.message }) |list| list.deinit(t.allocator);
        try s.in.appendSlice(t.allocator, c[0]);
        try t.expectEqual(c[1], try s.receive());
        try t.expect(s.stdout.items.len + s.stderr.items.len <= 4);
    }
    var s = Session{ .a = t.allocator, .o = &o, .source = "", .ready = true };
    defer inline for (.{ &s.in, &s.out, &s.stdout, &s.stderr, &s.message }) |list| list.deinit(t.allocator);
    // The name's length exceeds the frame.
    try t.expectEqual(Outcome.protocol, (try s.frame(4, "\x09echo")).?);
    try t.expectEqual(null, try s.frame(4, "\x04echohi"));
    try t.expectEqualStrings("\x03\x03\x00\x00\x00\x00hi", s.out.items);
    try t.expectEqual(Outcome.protocol, (try s.frame(4, "\x04echo")).?);
    s.sent = s.out.items.len;
    try t.expectEqual(Outcome.call_limit, (try s.frame(4, "\x04echo")).?);
}

test "random frames in random pieces always end in an outcome or a wait" {
    const t = std.testing;
    const H = struct {
        fn call(_: ?*anyopaque, _: Allocator, request: Request) anyerror![]const u8 {
            return if (request.argument.len % 3 == 0) error.No else request.argument;
        }
    };
    const o = Options{ .exe = "", .max_message_bytes = 1024, .max_output_bytes = 3000, .max_calls = 20, .handler = .{ .names = &.{ "a", "bc" }, .call = H.call } };
    var prng = std.Random.DefaultPrng.init(3);
    const r = prng.random();
    for (0..20000) |round| {
        var s = Session{ .a = t.allocator, .o = &o, .source = "x", .ready = round % 4 != 0 };
        defer inline for (.{ &s.in, &s.out, &s.stdout, &s.stderr, &s.message }) |list| list.deinit(t.allocator);
        var bytes: [400]u8 = undefined;
        r.bytes(&bytes);
        // Mostly valid headers, so that the bodies get read too.
        var at: usize = 0;
        while (at + 40 < bytes.len and r.uintLessThan(u8, 12) != 0) {
            const len = r.uintLessThan(u8, 30);
            bytes[at..][0..header_size].* = header(r.intRangeAtMost(u8, 1, 5), len);
            if (r.boolean()) bytes[at + header_size ..][0..2].* = "\x01a".*;
            at += header_size + len;
        }
        var i: usize = 0;
        const outcome = while (i < bytes.len) {
            const n = @min(bytes.len - i, r.intRangeAtMost(usize, 1, 60));
            try s.in.appendSlice(t.allocator, bytes[i..][0..n]);
            i += n;
            if (try s.receive()) |x| break x;
            if (r.boolean()) s.sent = s.out.items.len;
        } else null;
        try t.expect(s.stdout.items.len + s.stderr.items.len <= o.max_output_bytes and s.calls <= o.max_calls);
        if (outcome == .setup) try t.expect(!s.ready);
    }
}

test "text for a terminal has no control sequences" {
    const t = std.testing;
    const s = try printable(t.allocator, "é\t\x1b[2J\r\n\xff\xc2\x9b\u{202e}ok\xe2");
    defer t.allocator.free(s);
    try t.expectEqualStrings("é\t\\x1b[2J\\x0d\n\\xff\\xc2\\x9b\\xe2\\x80\\xaeok\\xe2", s);
}

test "writing to a process that is gone raises no signal" {
    const t = std.testing;
    // The default action would end this test.
    const default = std.posix.Sigaction{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
    var old: std.posix.Sigaction = undefined;
    std.posix.sigaction(.PIPE, &default, &old);
    defer std.posix.sigaction(.PIPE, &old, null);
    var fds: [2]i32 = undefined;
    try t.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })));
    defer _ = linux.close(fds[1]);
    try t.expectEqual(5, writeQuietly(fds[1], "hello"));
    _ = linux.close(fds[0]);
    for (0..3) |_| try t.expectEqual(.PIPE, linux.errno(writeQuietly(fds[1], "x")));
}

test "fuzzed messages end in an outcome or a wait" {
    const Target = struct {
        fn call(_: ?*anyopaque, _: Allocator, request: Request) anyerror![]const u8 {
            return if (request.argument.len % 3 == 0) error.No else request.argument;
        }
        fn one(_: void, smith: *std.testing.Smith) !void {
            const t = std.testing;
            const o = Options{ .exe = "", .max_message_bytes = 64, .max_output_bytes = 100, .max_calls = 3, .handler = .{ .names = &.{ "a", "bc" }, .call = call } };
            var s = Session{ .a = t.allocator, .o = &o, .source = "x" };
            defer inline for (.{ &s.in, &s.out, &s.stdout, &s.stderr, &s.message }) |list| list.deinit(t.allocator);
            var had_source = false;
            const outcome = while (!smith.eos()) {
                var piece: [80]u8 = undefined;
                try s.in.appendSlice(t.allocator, piece[0..smith.slice(&piece)]);
                if (try s.receive()) |x| break x;
                // Only an incomplete message may remain.
                try t.expect(s.in.items.len < header_size + o.max_message_bytes);
                had_source = had_source or s.ready;
                if (smith.value(bool)) s.sent = s.out.items.len;
            } else null;
            try t.expect(s.stdout.items.len + s.stderr.items.len <= o.max_output_bytes and s.calls <= o.max_calls);
            if (outcome == .setup) try t.expect(!had_source);
        }
    };
    const ready = "\x01\x01\x00\x00\x00\x07";
    try std.testing.fuzz({}, Target.one, .{ .corpus = &.{ ready, ready ++ "\x04\x03\x00\x00\x00\x01ahi", ready ++ "\x05\x01\x00\x00\x00\x00" } });
}
