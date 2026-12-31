//! bubali-sandbox: the command line for sandbox.zig and, with --guest, the
//! isolated process. The guest closes what it inherited, applies its limits,
//! drops its access to the system, and only then asks for the source.
const std = @import("std");
const builtin = @import("builtin");
const bubali = @import("bubali");
const sandbox = bubali.sandbox;
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
/// Test builds can act as a process under the control of an attacker.
const probes = @import("sandbox_options").probes;

comptime {
    if (builtin.mode == .fast or builtin.mode == .small) @compileError("The sandbox requires runtime safety checks. Build it with -Doptimize=safe.");
    if (!sandbox.supported) @compileError("The sandbox requires Linux on x86-64 or AArch64");
}

// The guest cannot open its own executable to print a trace, and must not
// continue after a failed check.
pub const std_options: std.Options = .{ .enable_segfault_handler = false, .signal_stack_size = null };
pub const panic = std.debug.FullPanic(struct {
    fn call(message: []const u8, address: ?usize) noreturn {
        if (is_guest) @trap();
        std.debug.defaultPanic(message, address);
    }
}.call);
var is_guest = false;

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and std.mem.eql(u8, args[1], "--guest")) {
        is_guest = true;
        guest(init.io);
    }
    if (probes and args.len == 2 and std.mem.eql(u8, args[1], "--layers")) return @import("sandbox_probes.zig").withoutFilter();
    return host(init, args[1..]);
}

// ---- Guest ----

const Channel = struct {
    max_message: u32 = 1024,
    interface: std.Io.Writer,
    kind: sandbox.ToHost,

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const c: *Channel = @alignCast(@fieldParentPtr("interface", w));
        c.write(w.buffered());
        w.end = 0;
        for (data[0 .. data.len - 1]) |part| c.write(part);
        for (0..splat) |_| c.write(data[data.len - 1]);
        return std.Io.Writer.countSplat(data, splat);
    }

    fn write(c: *Channel, bytes: []const u8) void {
        var rest = bytes;
        while (rest.len != 0) {
            const n = @min(rest.len, c.max_message);
            send(c.kind, &.{rest[0..n]});
            rest = rest[n..];
        }
    }
};

fn writeAll(bytes: []const u8) void {
    var rest = bytes;
    while (rest.len != 0) {
        const n = linux.write(1, rest.ptr, rest.len);
        switch (linux.errno(n)) {
            .SUCCESS => rest = rest[n..],
            .INTR => {},
            else => linux.exit_group(3),
        }
    }
}

fn send(kind: sandbox.ToHost, parts: []const []const u8) void {
    var len: usize = 0;
    for (parts) |p| len += p.len;
    writeAll(&sandbox.header(@backingInt(kind), @intCast(len)));
    for (parts) |p| writeAll(p);
}

/// End of input means that the host has gone.
fn readAll(bytes: []u8) void {
    var rest = bytes;
    while (rest.len != 0) {
        const n = linux.read(0, rest.ptr, rest.len);
        switch (linux.errno(n)) {
            .SUCCESS => if (n == 0) linux.exit_group(3) else {
                rest = rest[n..];
            },
            .INTR => {},
            else => linux.exit_group(3),
        }
    }
}

fn expect(kind: sandbox.ToGuest) usize {
    var h: [sandbox.header_size]u8 = undefined;
    readAll(&h);
    if (h[0] != @backingInt(kind)) linux.exit_group(3);
    return std.mem.readInt(u32, h[1..5], .little);
}

fn finish(kind: sandbox.Done, message: []const u8) noreturn {
    send(.done, &.{ &.{@backingInt(kind)}, message[0..@min(message.len, 1000)] });
    linux.exit_group(0);
}

fn setupFailed(what: []const u8) noreturn {
    finish(.setup, what);
}

var out_buffer: [16 * 1024]u8 = undefined;
var out: Channel = .{ .kind = .out, .interface = .{ .buffer = &out_buffer, .vtable = &.{ .drain = Channel.drain } } };
var err_buffer: [1024]u8 = undefined;
var err_out: Channel = .{ .kind = .err, .interface = .{ .buffer = &err_buffer, .vtable = &.{ .drain = Channel.drain } } };

fn guest(io: std.Io) noreturn {
    var config: sandbox.Config = undefined;
    if (expect(.config) != @sizeOf(sandbox.Config)) linux.exit_group(3);
    readAll(std.mem.asBytes(&config));
    const strict = config.level != @backingInt(sandbox.Level.isolated);
    const layers = lockdown(&config, strict, true);
    send(.ready, &.{&.{@as(u8, @bitCast(layers))}});

    const a = std.heap.smp_allocator;
    const len = expect(.source);
    if (len > sandbox.max_source) linux.exit_group(3);
    const source = a.alloc(u8, len) catch finish(.memory, "OutOfMemory");
    readAll(source);
    if (probes) @import("sandbox_probes.zig").run(source);
    out.max_message = config.max_message;
    err_out.max_message = config.max_message;
    execute(a, io, &config, strict, source) catch |err| finish(switch (err) {
        error.OutOfMemory, error.MemoryLimit => .memory,
        error.ExecutionLimit => .fuel,
        else => .exception,
    }, @errorName(err));
    finish(.ok, "");
}

fn flush() void {
    out.interface.flush() catch {};
    err_out.interface.flush() catch {};
}

fn execute(a: Allocator, io: std.Io, config: *const sandbox.Config, strict: bool, source: []const u8) !void {
    defer flush();
    var options = bubali.Options.untrusted;
    options.io = io;
    options.output = &out.interface;
    options.error_output = &err_out.interface;
    options.jit = if (strict) .off else .auto;
    options.fuel = config.fuel;
    options.max_heap_bytes = config.heap;
    options.max_workers = config.workers;
    options.track_rejections = true;
    // Collect all the time, to find values that the collector cannot see.
    if (probes and std.mem.startsWith(u8, source, "//gc\n")) options.gc_interval = 7;
    options.permissions = .{
        .eval = config.flags.eval,
        .clock = switch (config.clock) {
            1 => .system,
            2 => .{ .fixed = config.fixed_clock_ms },
            else => .denied,
        },
        .entropy = if (config.flags.random) .{ .seed = config.seed } else .denied,
        .time_zones = false,
        .wasm = config.flags.wasm,
        .shared_memory = config.workers != 0,
        .workers = config.workers != 0,
    };
    var vm = try bubali.Engine.init(a, options);
    var shell = bubali.Shell{ .started = std.Io.Clock.awake.now(io), .restricted = true };
    try shell.install(&vm);
    if (config.flags.calls) {
        const object = try vm.object(.object, .ordinary);
        try vm.builtin(vm.globalObject(), "host", object);
        try vm.builtin(object, "call", try vm.hostFunction("call", 2, hostCall));
    }
    runScript(&vm, &shell, source) catch |err| {
        flush();
        if (err != error.Exception) return err;
        const text = vm.valueText(a, if (vm.errorStack().isString()) vm.errorStack() else vm.exception) catch "Uncaught exception";
        finish(.exception, text);
    };
    // The process ends here. Freeing the realm first would only take time.
}

fn runScript(vm: *bubali.Engine, shell: *bubali.Shell, source: []const u8) bubali.Error!void {
    const code = vm.compile(source, "script.js") catch |err| {
        if (vm.diagnostic.message.len == 0) return err;
        flush();
        const d = vm.diagnostic;
        const text = std.fmt.allocPrint(vm.a, "script.js:{d}:{d}: {t}: {s}", .{ d.loc.line, d.loc.column, err, d.message }) catch "SyntaxError";
        finish(switch (err) {
            error.OutOfMemory, error.MemoryLimit => .memory,
            error.ExecutionLimit => .fuel,
            else => .exception,
        }, text);
    };
    _ = try vm.run(code);
    try shell.runEvents(vm);
    if (vm.takeUnhandledRejection()) |reason| {
        vm.exception = reason;
        return error.Exception;
    }
}

/// host.call(name, text) returns the text produced by the host.
fn hostCall(vm: *bubali.Engine, _: bubali.Value, args: []const bubali.Value) bubali.Error!bubali.Value {
    if (args.len == 0) return vm.typeError("Expected a host function name");
    const name = try vm.string(args[0]);
    const text = if (args.len > 1) try vm.string(args[1]) else "";
    if (name.len > 255) return vm.typeError("Unknown host function");
    if (1 + name.len + text.len > out.max_message) return vm.rangeError("Host message too large");
    flush();
    send(.call, &.{ &.{@as(u8, @intCast(name.len))}, name, text });
    const len = expect(.reply);
    if (len == 0) linux.exit_group(3);
    const reply = try vm.temp().alloc(u8, len);
    readAll(reply);
    // The host may send any bytes. Strings hold well-formed text.
    const value = try bubali.fromUtf8(vm.temp(), reply[1..]);
    if (reply[0] != 0) return vm.typeError(value);
    return vm.str(value);
}

// ---- Isolation ----

fn ok(result: usize) bool {
    return linux.errno(result) == .SUCCESS;
}

/// The filter is only left out to test the layers behind it.
pub fn lockdown(config: *const sandbox.Config, strict: bool, filtered: bool) sandbox.Layers {
    var layers = sandbox.Layers{};
    // Descriptors that the host forgot to mark close-on-exec.
    if (!ok(linux.close_range(3, std.math.maxInt(i32), .{ .UNSHARE = false, .CLOEXEC = false }))) setupFailed("close_range");
    if (!ok(linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(linux.SIG.KILL), 0, 0, 0))) setupFailed("parent death signal");
    // Best effort: with too little memory in the machine, this process goes
    // before the host does. Once it is not dumpable, the file is root's.
    const oom = linux.open("/proc/self/oom_score_adj", .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
    if (ok(oom)) {
        _ = linux.write(@intCast(oom), "1000", 4);
        _ = linux.close(@intCast(oom));
    }
    if (!ok(linux.prctl(@backingInt(linux.PR.SET_DUMPABLE), 0, 0, 0, 0))) setupFailed("dumpable");
    if (!ok(linux.prctl(@backingInt(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0))) setupFailed("no_new_privs");
    reserveStack();
    const thread_bytes = 20 * 1024 * 1024;
    const memory = programSize() +| config.memory +| @as(u64, config.workers) * thread_bytes;
    limit(.AS, memory, memory);
    limit(.CPU, config.cpu_seconds, @as(u64, config.cpu_seconds) + 1);
    limit(.FSIZE, 0, 0);
    limit(.CORE, 0, 0);
    limit(.MEMLOCK, 0, 0);
    if (config.workers == 0) limit(.NPROC, 0, 0);
    // Without a network, IPC objects or host name in common with the host.
    // The system call list below already denies their use.
    const C = linux.CLONE;
    layers.namespaces = ok(linux.unshare(C.NEWUSER | C.NEWNET | C.NEWIPC | C.NEWUTS));
    // In a user namespace of its own, only this process's threads count. The
    // slack is for threads that were joined but have not quite exited.
    // Without one the limit would count everything the user runs.
    if (config.workers != 0 and layers.namespaces) {
        const threads = 2 * @as(u64, config.workers) + 4;
        limit(.NPROC, threads, threads);
    }
    dropCapabilities();
    layers.speculation = restrictSpeculation(strict);
    if (!landlock()) setupFailed("landlock");
    layers.landlock = true;
    limit(.NOFILE, 3, 3);
    layers.limits = true;
    if (filtered and !filter(!strict, config.workers != 0)) setupFailed("seccomp");
    layers.seccomp = filtered;
    return layers;
}

/// The kernel charges stack growth to the address space, and ends a process
/// whose stack cannot grow. Take all of it at once, in place of the size that
/// the host happened to use. Untouched pages take no memory.
fn reserveStack() void {
    const size = 8 * 1024 * 1024;
    limit(.STACK, size, size);
    var now: linux.rlimit = undefined;
    if (!ok(linux.prlimit(0, .STACK, null, &now)) or now.cur < size) setupFailed("stack size");
    // Arguments and environment are above this frame, and both are tiny.
    const page: *volatile u8 = @ptrFromInt(@frameAddress() - (size - 256 * 1024));
    page.* = 0;
}

/// A new user namespace starts with every capability inside it, and a host
/// that runs as root passes on its own.
fn dropCapabilities() void {
    const header = extern struct { version: u32, pid: i32 }{ .version = 0x20080522, .pid = 0 };
    const none: [6]u32 = @splat(0);
    if (!ok(linux.syscall2(.capset, @intFromPtr(&header), @intFromPtr(&none)))) setupFailed("capabilities");
}

/// Processor mitigations against reading memory by misprediction. Kernels
/// and processors differ in what they let a process choose.
fn restrictSpeculation(strict: bool) bool {
    const force_disable = 1 << 3;
    const store_bypass = 0;
    const indirect_branch = 1;
    const set = @backingInt(linux.PR.SET_SPECULATION_CTRL);
    const indirect = ok(linux.prctl(set, indirect_branch, force_disable, 0, 0));
    const store = !strict or ok(linux.prctl(set, store_bypass, force_disable, 0, 0));
    return indirect and store;
}

fn limit(resource: linux.rlimit_resource, soft: u64, hard: u64) void {
    // The host may already run under a lower hard limit.
    var old: linux.rlimit = undefined;
    if (!ok(linux.prlimit(0, resource, null, &old))) setupFailed("resource limits");
    const max = @min(hard, old.max);
    if (!ok(linux.prlimit(0, resource, &.{ .cur = @min(soft, max), .max = max }, null))) setupFailed("resource limits");
}

/// Address space in use by the executable, its data tables and stack.
fn programSize() u64 {
    const fd = linux.open("/proc/self/statm", .{ .CLOEXEC = true }, 0);
    if (!ok(fd)) setupFailed("/proc/self/statm");
    defer _ = linux.close(@intCast(fd));
    var buf: [128]u8 = undefined;
    const n = linux.read(@intCast(fd), &buf, buf.len);
    if (!ok(n)) setupFailed("/proc/self/statm");
    var words = std.mem.tokenizeScalar(u8, buf[0..n], ' ');
    const pages = std.fmt.parseInt(u64, words.next() orelse "", 10) catch setupFailed("/proc/self/statm");
    return pages * std.heap.pageSize();
}

/// Handle every access right that this kernel knows and allow none.
fn landlock() bool {
    const Attr = extern struct { fs: u64, net: u64, scoped: u64 };
    const version = linux.syscall3(.landlock_create_ruleset, 0, 0, 1);
    if (!ok(version) or version == 0) return false;
    const attr = Attr{
        .fs = switch (version) {
            1 => (1 << 13) - 1,
            2 => (1 << 14) - 1,
            3, 4 => (1 << 15) - 1,
            else => (1 << 16) - 1,
        },
        .net = 0b11,
        .scoped = 0b11,
    };
    const size: usize = switch (version) {
        1...3 => 8,
        4, 5 => 16,
        else => 24,
    };
    const fd = linux.syscall3(.landlock_create_ruleset, @intFromPtr(&attr), size, 0);
    if (!ok(fd)) return false;
    defer _ = linux.close(@intCast(fd));
    return ok(linux.syscall2(.landlock_restrict_self, fd, 0));
}

const Filter = extern struct { code: u16, jt: u8, jf: u8, k: u32 };

/// Classic BPF over struct seccomp_data. Anything not listed ends the process.
const Program = struct {
    items: [200]Filter = undefined,
    len: u16 = 0,

    const arg0 = 16;
    const allow = linux.SECCOMP.RET.ALLOW;
    const kill = linux.SECCOMP.RET.KILL_PROCESS;

    fn add(p: *Program, code: u16, k: u32, jt: u8, jf: u8) void {
        p.items[p.len] = .{ .code = code, .jt = jt, .jf = jf, .k = k };
        p.len += 1;
    }
    fn load(p: *Program, offset: u32) void {
        p.add(0x20, offset, 0, 0);
    }
    fn ret(p: *Program, action: u32) void {
        p.add(0x06, action, 0, 0);
    }
    /// End the process unless the loaded word equals k.
    fn require(p: *Program, k: u32) void {
        p.add(0x15, k, 1, 0);
        p.ret(kill);
    }
    fn number(p: *Program) void {
        p.load(0);
    }
    fn any(p: *Program, call: linux.SYS) void {
        p.add(0x15, @intCast(@backingInt(call)), 0, 1);
        p.ret(allow);
    }
    /// Start of a rule with conditions. Close it with end().
    fn begin(p: *Program, call: linux.SYS) u16 {
        p.add(0x15, @intCast(@backingInt(call)), 0, 0);
        return p.len - 1;
    }
    fn end(p: *Program, start: u16) void {
        p.ret(allow);
        p.items[start].jf = @intCast(p.len - start - 1);
    }
    /// Both halves of a 64-bit argument.
    fn argument(p: *Program, index: u32, k: u32) void {
        p.load(arg0 + 8 * index + 4);
        p.require(0);
        p.load(arg0 + 8 * index);
        p.require(k);
    }
    /// End the process if the loaded word has any of these bits.
    fn without(p: *Program, bits: u32) void {
        p.add(0x45, bits, 0, 1);
        p.ret(kill);
    }
};

/// AUDIT_ARCH_*: the ELF machine number, 64-bit and little-endian.
const audit_arch: u32 = 0xc0000000 | @as(u32, switch (builtin.cpu.arch) {
    .x86_64 => 62,
    .aarch64 => 183,
    else => unreachable,
});

fn filter(jit: bool, threads: bool) bool {
    const read_exec = 1 | 4;
    const private = 0x02;
    const anonymous = 0x20;
    var p = Program{};
    p.load(4);
    p.require(audit_arch);
    p.number();
    for ([_]linux.SYS{
        .munmap, .sched_yield, .rt_sigreturn, .rt_sigprocmask, .exit, .exit_group,
    }) |call| p.any(call);
    var rule = p.begin(.futex);
    // Waiting and waking. Robust, priority and requeue operations have a
    // history of kernel bugs, and nothing here uses them.
    p.load(Program.arg0 + 8);
    p.add(0x54, ~@as(u32, 128 | 256), 0, 0);
    p.add(0x15, 0, 4, 0);
    p.add(0x15, 1, 3, 0);
    p.add(0x15, 9, 2, 0);
    p.require(10);
    p.end(rule);
    // The processor count, and nothing about other processes.
    rule = p.begin(.sched_getaffinity);
    p.argument(0, 0);
    p.end(rule);
    rule = p.begin(.madvise);
    p.argument(2, linux.MADV.DONTNEED);
    p.end(rule);
    rule = p.begin(.mremap);
    p.argument(3, 1);
    p.end(rule);
    // Negative clock numbers stand for devices and other processes.
    for ([_]linux.SYS{ .clock_gettime, .clock_nanosleep }) |call| {
        rule = p.begin(call);
        p.load(Program.arg0);
        p.add(0x25, 11, 0, 1);
        p.ret(Program.kill);
        p.end(rule);
    }
    rule = p.begin(.read);
    p.argument(0, 0);
    p.end(rule);
    rule = p.begin(.write);
    p.argument(0, 1);
    p.end(rule);
    // No mapping starts out executable, and none has a file behind it.
    rule = p.begin(.mmap);
    p.load(Program.arg0 + 8 * 2);
    p.without(~@as(u32, 1 | 2));
    p.load(Program.arg0 + 8 * 3);
    p.require(private | anonymous);
    p.end(rule);
    // Compiled code goes from writable to executable, never both at once.
    // The strict level cannot make memory executable.
    rule = p.begin(.mprotect);
    p.load(Program.arg0 + 8 * 2);
    if (jit) {
        p.add(0x15, read_exec, 0, 1);
        p.ret(Program.allow);
    }
    p.without(~@as(u32, 1 | 2));
    p.end(rule);
    if (threads) {
        const C = linux.CLONE;
        rule = p.begin(.clone);
        p.argument(0, C.THREAD | C.DETACHED | C.VM | C.FS | C.FILES | C.PARENT_SETTID | C.CHILD_CLEARTID | C.SIGHAND | C.SYSVSEM | C.SETTLS);
        p.end(rule);
        // Cancelling a blocked thread. No process but this one.
        rule = p.begin(.tgkill);
        p.argument(0, @intCast(linux.getpid()));
        p.end(rule);
    }
    p.ret(Program.kill);
    const program = extern struct { len: u16, filter: [*]const Filter }{ .len = p.len, .filter = &p.items };
    // Every thread, should the runtime ever start one before this point.
    return linux.seccomp(linux.SECCOMP.SET_MODE_FILTER, linux.SECCOMP.FILTER_FLAG.TSYNC, &program) == 0;
}

// ---- Command line ----

const usage =
    \\Usage: bubali-sandbox [options] FILE
    \\Run one untrusted script in a process without access to the system.
    \\FILE may be - for standard input.
    \\
    \\  --level=isolated|strict  strict turns the JIT off and limits fuel
    \\  --timeout-ms=N       Wall-clock limit, startup included (5000)
    \\  --cpu-seconds=N      Processor time limit (5)
    \\  --memory-mb=N        Address space limit of the process (256)
    \\  --heap-mb=N          JavaScript heap limit (64)
    \\  --fuel=N             Limit calls, loops and native work
    \\  --max-output=N       Bytes of output (1048576)
    \\  --max-calls=N        Calls to host functions (1000)
    \\  --workers=N          Allow N workers in total (0)
    \\  --allow=LIST         eval, clock, random, wasm
    \\  --clock-ms=N         A constant clock instead of the system's
    \\  --provide=NAME=FILE  Let host.call("NAME") return this file's text
    \\  --report             Print the outcome and layers to stderr
    \\
    \\Exit status: 0 success, 1 exception, 2 usage, 3 isolation unavailable,
    \\124 time, 125 another limit, 126 crashed or killed for a violation.
    \\
;

const Provided = struct {
    names: []const []const u8,
    texts: []const []const u8,

    fn call(context: ?*anyopaque, _: Allocator, request: sandbox.Request) anyerror![]const u8 {
        const p: *const Provided = @ptrCast(@alignCast(context.?));
        for (p.names, p.texts) |n, text| if (std.mem.eql(u8, n, request.name)) return text;
        return error.Unknown;
    }
};

fn invalid(arg: []const u8) u8 {
    std.debug.print("bubali-sandbox: invalid argument '{s}'\n{s}", .{ arg, usage });
    return 2;
}

fn option(arg: []const u8, comptime name: []const u8) ?[]const u8 {
    return if (std.mem.startsWith(u8, arg, name ++ "=")) arg[name.len + 1 ..] else null;
}

fn host(init: std.process.Init, args: []const [:0]const u8) !u8 {
    const a = init.arena.allocator();
    const io = init.io;
    var o = sandbox.Options{ .exe = try std.process.executablePathAlloc(io, a) };
    var file: ?[]const u8 = null;
    var report = false;
    var names: std.ArrayList([]const u8) = .empty;
    var texts: std.ArrayList([]const u8) = .empty;
    for (args) |arg| {
        if (option(arg, "--level")) |v| {
            o.level = std.meta.stringToEnum(sandbox.Level, v) orelse return invalid(arg);
        } else if (option(arg, "--timeout-ms")) |v| {
            o.timeout_ms = std.fmt.parseInt(u32, v, 10) catch return invalid(arg);
        } else if (option(arg, "--cpu-seconds")) |v| {
            o.cpu_seconds = std.fmt.parseInt(u32, v, 10) catch return invalid(arg);
        } else if (option(arg, "--memory-mb")) |v| {
            o.memory_bytes = @as(usize, std.fmt.parseInt(u32, v, 10) catch return invalid(arg)) << 20;
        } else if (option(arg, "--heap-mb")) |v| {
            o.heap_bytes = @as(usize, std.fmt.parseInt(u32, v, 10) catch return invalid(arg)) << 20;
        } else if (option(arg, "--fuel")) |v| {
            o.fuel = std.fmt.parseInt(u64, v, 10) catch return invalid(arg);
        } else if (option(arg, "--max-output")) |v| {
            o.max_output_bytes = std.fmt.parseInt(usize, v, 10) catch return invalid(arg);
        } else if (option(arg, "--max-calls")) |v| {
            o.max_calls = std.fmt.parseInt(u32, v, 10) catch return invalid(arg);
        } else if (option(arg, "--workers")) |v| {
            o.workers = std.fmt.parseInt(u8, v, 10) catch return invalid(arg);
        } else if (option(arg, "--clock-ms")) |v| {
            o.clock = .fixed;
            o.fixed_clock_ms = std.fmt.parseInt(i52, v, 10) catch return invalid(arg);
        } else if (option(arg, "--allow")) |v| {
            var list = std.mem.splitScalar(u8, v, ',');
            while (list.next()) |name| {
                if (std.mem.eql(u8, name, "eval")) o.eval = true else if (std.mem.eql(u8, name, "wasm")) o.wasm = true else if (std.mem.eql(u8, name, "random")) o.random = true else if (std.mem.eql(u8, name, "clock")) o.clock = .system else return invalid(arg);
            }
        } else if (option(arg, "--provide")) |v| {
            const at = std.mem.findScalar(u8, v, '=') orelse return invalid(arg);
            try names.append(a, v[0..at]);
            try texts.append(a, std.Io.Dir.cwd().readFileAlloc(io, v[at + 1 ..], a, .limited(sandbox.max_source)) catch |err| {
                std.debug.print("bubali-sandbox: {s}: {t}\n", .{ v[at + 1 ..], err });
                return 2;
            });
        } else if (std.mem.eql(u8, arg, "--report")) {
            report = true;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            std.debug.print("{s}", .{usage});
            return 0;
        } else if (file != null or (arg.len > 1 and arg[0] == '-')) {
            return invalid(arg);
        } else file = arg;
    }
    const path = file orelse return invalid("FILE");
    var reader = std.Io.File.stdin().readerStreaming(io, &.{});
    const source = (if (std.mem.eql(u8, path, "-"))
        reader.interface.allocRemaining(a, .limited(sandbox.max_source))
    else
        std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(sandbox.max_source))) catch |err| {
        std.debug.print("bubali-sandbox: {s}: {t}\n", .{ path, err });
        return 2;
    };
    var provided = Provided{ .names = names.items, .texts = texts.items };
    if (names.items.len != 0) o.handler = .{ .context = &provided, .names = names.items, .call = Provided.call };
    const r = sandbox.run(a, io, o, source) catch |err| {
        std.debug.print("bubali-sandbox: {t}\n", .{err});
        return 2;
    };
    // Files and pipes get the exact bytes. A terminal would obey them.
    const terminal = try std.Io.File.stdout().isTty(io);
    try std.Io.File.stdout().writeStreamingAll(io, if (terminal) try sandbox.printable(a, r.stdout) else r.stdout);
    try std.Io.File.stderr().writeStreamingAll(io, try sandbox.printable(a, r.stderr));
    if (r.outcome != .ok) std.debug.print("bubali-sandbox: {t}{s}{s}\n", .{ r.outcome, if (r.message.len != 0) ": " else "", try sandbox.printable(a, r.message) });
    if (report) std.debug.print("outcome={t} signal={d} ms={d:.1} peak_kb={d} calls={d} seccomp={} landlock={} limits={} namespaces={} speculation={}\n", .{
        r.outcome, r.signal, @as(f64, @floatFromInt(r.elapsed_ns)) / 1e6, r.peak_rss / 1024, r.calls, r.layers.seccomp, r.layers.landlock, r.layers.limits, r.layers.namespaces, r.layers.speculation,
    });
    return switch (r.outcome) {
        .ok => 0,
        .exception => 1,
        .setup => 3,
        .timeout, .cpu_time => 124,
        .fuel, .memory, .output_limit, .call_limit => 125,
        .forbidden_syscall, .crashed, .protocol => 126,
    };
}
