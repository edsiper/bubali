//! What a process under an attacker's control could try. Compiled only into
//! the test build of the runner, which has the same isolation.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const sandbox = @import("bubali").sandbox;
const x86 = builtin.cpu.arch == .x86_64;

pub const Probe = enum {
    open,
    socket,
    fork,
    clone3,
    thread,
    execve,
    kill_host,
    ptrace,
    prctl,
    getrandom,
    io_uring,
    seccomp,
    read_other,
    write_other,
    map_executable,
    map_file,
    make_writable_executable,
    make_executable,
    futex_lock,
    futex_requeue,
    map_fixed,
    map_shared,
    map_huge,
    grow_down,
    remap_fixed,
    advise,
    other_clock,
    other_affinity,
    many_threads,
    empty_output,
    x32,
    i386,
    flood,
    garbage,
    huge_frame,
    fake_calls,
    map_memory,
    trap,
    silent,
};

fn say(kind: sandbox.ToHost, body: []const u8) void {
    const h = sandbox.header(@backingInt(kind), @intCast(body.len));
    _ = linux.write(1, &h, h.len);
    _ = linux.write(1, body.ptr, body.len);
}

fn hang() void {
    var word: u32 = 0;
    while (true) _ = linux.syscall6(.futex, @intFromPtr(&word), 128, 0, 0, 0, 0);
}

pub fn run(source: []const u8) void {
    const prefix = "//probe:";
    if (!std.mem.startsWith(u8, source, prefix)) return;
    const probe = std.meta.stringToEnum(Probe, source[prefix.len..]) orelse @trap();
    const memory = linux.mmap(null, 4096, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    var result: usize = 0;
    switch (probe) {
        .open => result = linux.openat(linux.AT.FDCWD, "/etc/passwd", .{}, 0),
        .socket => result = linux.socket(linux.AF.INET, linux.SOCK.STREAM, 0),
        .fork => result = linux.syscall5(.clone, 17, 0, 0, 0, 0),
        .clone3 => result = linux.syscall2(.clone3, memory, 64),
        .thread => result = linux.syscall5(.clone, linux.CLONE.VM | linux.CLONE.THREAD | linux.CLONE.SIGHAND, 0, 0, 0, 0),
        .execve => result = linux.syscall3(.execve, @intFromPtr("/bin/sh"), 0, 0),
        .kill_host => result = linux.syscall2(.kill, @as(u32, @bitCast(linux.getppid())), 9),
        .ptrace => result = linux.syscall4(.ptrace, 16, @as(u32, @bitCast(linux.getppid())), 0, 0),
        .prctl => result = linux.prctl(4, 1, 0, 0, 0),
        .getrandom => result = linux.syscall3(.getrandom, memory, 8, 0),
        .io_uring => result = linux.syscall2(.io_uring_setup, 4, memory),
        .seccomp => result = linux.syscall3(.seccomp, 1, 0, memory),
        .read_other => result = linux.syscall3(.read, 3, memory, 1),
        .write_other => result = linux.syscall3(.write, 2, memory, 1),
        .map_executable => result = linux.syscall6(.mmap, 0, 4096, 5, 0x22, std.math.maxInt(usize), 0),
        .map_file => result = linux.syscall6(.mmap, 0, 4096, 1, 0x2, 0, 0),
        .make_writable_executable => result = linux.syscall3(.mprotect, memory, 4096, 7),
        .make_executable => result = linux.syscall3(.mprotect, memory, 4096, 5),
        .futex_lock => result = linux.syscall6(.futex, memory, 6 | 128, 0, 0, 0, 0),
        .futex_requeue => result = linux.syscall6(.futex, memory, 3 | 128, 1, 1, memory + 8, 0),
        .map_fixed => result = linux.syscall6(.mmap, memory, 4096, 3, 0x32, std.math.maxInt(usize), 0),
        .map_shared => result = linux.syscall6(.mmap, 0, 4096, 3, 0x21, std.math.maxInt(usize), 0),
        .map_huge => result = linux.syscall6(.mmap, 0, 1 << 21, 3, 0x40022, std.math.maxInt(usize), 0),
        .grow_down => result = linux.syscall3(.mprotect, memory, 4096, 0x01000003),
        .remap_fixed => result = linux.syscall5(.mremap, memory, 4096, 4096, 3, memory + (1 << 20)),
        .advise => result = linux.syscall3(.madvise, memory, 4096, 14),
        .other_clock => result = linux.syscall2(.clock_gettime, @as(usize, @bitCast(@as(isize, -6))), memory),
        .other_affinity => result = linux.syscall3(.sched_getaffinity, @as(u32, @bitCast(linux.getppid())), 128, memory),
        .many_threads => {
            var n: usize = 0;
            while (n < 200) : (n += 1) {
                const t = std.Thread.spawn(.{ .stack_size = 64 * 1024 }, hang, .{}) catch break;
                t.detach();
            }
            say(.out, if (n < 200) "limited" else "unlimited");
            say(.done, "\x00");
        },
        .empty_output => while (true) say(.out, ""),
        // The same call through the kernel's other two entry points.
        .x32 => result = if (x86) asm volatile ("syscall"
            : [ret] "={rax}" (-> usize),
            : [nr] "{rax}" (@as(usize, 0x40000000 + 39)),
            : .{ .rcx = true, .r11 = true, .memory = true }) else 0,
        .i386 => result = if (x86) asm volatile ("int $0x80"
            : [ret] "={rax}" (-> usize),
            : [nr] "{rax}" (@as(usize, 20)),
            : .{ .memory = true }) else 0,
        .flood => while (true) say(.out, &@as([4096]u8, @splat('x'))),
        .garbage => _ = linux.write(1, "\xffgarbage", 8),
        .huge_frame => _ = linux.write(1, "\x02\xff\xff\xff\x7f", 5),
        // Do not wait for replies, and never read them.
        .fake_calls => while (true) say(.call, "\x04echoy"),
        .map_memory => {
            var total: usize = 0;
            while (true) : (total += 1) {
                const p = linux.mmap(null, 1 << 20, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
                if (linux.errno(p) != .SUCCESS) break;
                const page: [*]volatile u8 = @ptrFromInt(p);
                for (0..256) |i| page[i * 4096] = 1;
            }
            var buf: [32]u8 = undefined;
            say(.out, std.fmt.bufPrint(&buf, "{d}", .{total}) catch unreachable);
            say(.done, "\x00");
        },
        .trap => @panic("probe"),
        .silent => while (true) {},
    }
    // Only a call that the filter let through gets here.
    var buf: [64]u8 = undefined;
    say(.out, std.fmt.bufPrint(&buf, "returned {t}", .{linux.errno(result)}) catch unreachable);
    say(.done, "\x00");
    linux.exit_group(0);
}

/// Exercise Landlock and the resource limits with no filter in front.
pub fn withoutFilter() u8 {
    var config = std.mem.zeroes(sandbox.Config);
    config.memory = 64 << 20;
    config.cpu_seconds = 5;
    // Opened before the restriction, like a descriptor that leaked.
    const leaked = linux.open("/etc/passwd", .{}, 0);
    const parent = linux.open("/", .{ .DIRECTORY = true }, 0);
    if (linux.errno(leaked) != .SUCCESS or linux.errno(parent) != .SUCCESS) return 1;
    const layers = @import("sandbox_main.zig").lockdown(&config, true, false);
    var byte: [1]u8 = undefined;
    const checks = [_]struct { []const u8, usize, linux.E }{
        .{ "leaked descriptor", linux.read(@intCast(leaked), &byte, 1), .BADF },
        // No descriptor is left to open a file with, whatever its rights.
        .{ "open a file", linux.open("/etc/passwd", .{}, 0), .MFILE },
        .{ "create a directory", linux.syscall3(.mkdirat, @as(usize, @bitCast(@as(isize, linux.AT.FDCWD))), @intFromPtr("/tmp/bubali-sandbox-probe"), 0o700), .ACCES },
        .{ "execute", linux.syscall3(.execve, @intFromPtr("/bin/true"), 0, 0), .ACCES },
        .{ "allocate 1 GiB", linux.mmap(null, 1 << 30, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0), .NOMEM },
        .{ "raise a limit", linux.prlimit(0, .AS, &.{ .cur = 1 << 40, .max = 1 << 40 }, null), .PERM },
    };
    var failed = false;
    // Capabilities went with the namespace that granted them.
    var header = [2]u32{ 0x20080522, 0 };
    var caps: [6]u32 = undefined;
    if (linux.errno(linux.syscall2(.capget, @intFromPtr(&header), @intFromPtr(&caps))) != .SUCCESS or caps[0] | caps[1] | caps[3] | caps[4] != 0) {
        failed = true;
        std.debug.print("capabilities remain\n", .{});
    }
    for (checks) |c| {
        const got = linux.errno(c[1]);
        if (got == c[2]) continue;
        failed = true;
        std.debug.print("{s}: {t}, expected {t}\n", .{ c[0], got, c[2] });
    }
    // A thread or process, whichever user limits apply. Root is exempt.
    const child = linux.syscall5(.clone, 17, 0, 0, 0, 0);
    if (child == 0) linux.exit_group(0);
    if (linux.errno(child) == .SUCCESS and linux.getuid() != 0) {
        failed = true;
        std.debug.print("fork succeeded\n", .{});
    }
    return @intFromBool(failed or !layers.landlock or !layers.limits);
}
