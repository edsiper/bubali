//! Added to a private copy of the shell by instrument.sh. This sampler uses
//! process CPU time. Run it with a single JS thread and a regular file on
//! descriptor 3. It is deliberately absent from the timing binaries.
const std = @import("std");
const linux = std.os.linux;
const bc = @import("bytecode.zig");
const allocator = std.heap.page_allocator;

fn tick(_: linux.SIG, _: *const linux.siginfo_t, ptr: ?*anyopaque) callconv(.c) void {
    const ctx = std.debug.cpu_context.fromPosixSignalContext(ptr) orelse return;
    const pc = ctx.getPc();
    if (linux.write(3, std.mem.asBytes(&pc), 8) != 8) linux.exit(1);
}

// The private measure.js writes a marker just after warmup and another
// before checking the final output. No samples are taken during setup.
pub fn marker(name: []const u8, input: []const bc.Value) bool {
    if (!std.mem.eql(u8, name, "print") or input.len != 1 or !input[0].isString()) return false;
    const str = input[0].bytes();
    const begin = std.mem.eql(u8, str, "@sample-begin");
    if (!begin and !std.mem.eql(u8, str, "@sample-end")) return false;
    if (begin) {
        if (linux.sigaction(.PROF, &.{
            .handler = .{ .sigaction = tick },
            .mask = @splat(0),
            .flags = linux.SA.SIGINFO | linux.SA.RESTART,
        }, null) != 0) @panic("sigaction failed");
    }
    // setitimer uses timeval, whose second field holds microseconds.
    const interval = linux.timespec{ .sec = 0, .nsec = if (begin) 1000 else 0 };
    if (linux.setitimer(2, &.{ .it_interval = interval, .it_value = interval }, null) != 0)
        @panic("setitimer failed");
    return true;
}

const Range = struct { start: u32, end: u32, kind: u8 };
var ranges: std.ArrayList(Range) = .empty;

pub fn reset() void {
    ranges.clearRetainingCapacity();
}

pub fn read(start: u32, end: u32, nested: bool) void {
    if (end <= start) return;
    ranges.append(allocator, .{ .start = start, .end = end, .kind = if (nested) 16 else 8 }) catch @panic("profile ranges");
}

// PC records are nonzero words. A zero word starts a generated-code map.
// Classify by the last bytecode offset at or below the PC, using the last
// instruction on ties. Keep emission ranges separately because continuation
// offsets for a forwarded value can point into a cold reload block.
pub fn publish(code: *const bc.Code, memory: []const u8, offsets: []const u32) void {
    const buf = allocator.alloc(u8, 24 + memory.len) catch @panic("profile map");
    defer allocator.free(buf);
    @memset(buf, 0);
    std.mem.writeInt(u64, buf[8..16], @intFromPtr(memory.ptr), .little);
    std.mem.writeInt(u64, buf[16..24], memory.len, .little);
    const map = buf[24..];
    for (code.insts, offsets) |ins, off| {
        if (off < map.len) map[off] = switch (ins.op) {
            .get => 1,
            .call => 2,
            else => 4,
        };
    }
    var last: u8 = 4;
    for (map) |*kind| {
        if (kind.* == 0) kind.* = last;
        last = kind.*;
    }
    for (ranges.items) |r| {
        for (map[r.start..r.end]) |*kind| kind.* |= r.kind;
    }
    if (linux.write(3, buf.ptr, buf.len) != buf.len) @panic("profile write");
}
