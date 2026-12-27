//! Classify 1 ms CPU samples from profile_pc.zig. A later publication
//! supersedes every earlier mapping on the same virtual-memory page.
const std = @import("std");
const Str = []const u8;
const Allocator = std.mem.Allocator;
const Buffers = std.AutoHashMapUnmanaged(u64, struct { address: u64, bytes: Str });
const Range = struct {
    lo: usize = 0,
    hi: usize = 0,

    fn contains(self: Range, pc: u64) bool {
        return pc >= self.lo and pc < self.hi;
    }
};
const stubs = [_]Str{ "execution.knownCallStub", "execution.polymorphicCallStub", "execution.arrowCallStub", "execution.fastCallStub", "execution.transferCallStub" };

fn symbols(data: Str) ![stubs.len]Range {
    var result: [stubs.len]Range = @splat(.{});
    var lines = std.mem.tokenizeScalar(u8, data, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        const address = fields.next() orelse continue;
        const size = fields.next() orelse continue;
        _ = fields.next() orelse continue;
        const name = fields.next() orelse continue;
        for (stubs, &result) |target, *r| {
            if (!std.mem.eql(u8, target, name)) continue;
            if (r.hi != 0) return error.AmbiguousStub;
            const addr = try std.fmt.parseInt(usize, address, 16);
            r.* = .{ .lo = addr, .hi = addr + try std.fmt.parseInt(usize, size, 16) };
        }
    }
    for (result[0..2]) |s| if (s.lo == 0 or s.lo == s.hi) return error.MissingStub;
    return result;
}

const Counts = struct {
    all: usize = 0,
    calls: [stubs.len]usize = @splat(0),
    generated: usize = 0,
    offset_get: usize = 0,
    offset_call: usize = 0,
    emitted_get: usize = 0,
    nested_get: usize = 0,
    fn percent(self: Counts, n: usize) f64 {
        return 100.0 * @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(self.all));
    }
};

fn word(data: *Str) !u64 {
    if (data.len < 8) return error.Truncated;
    const result = std.mem.readInt(u64, data.*[0..8], .little);
    data.* = data.*[8..];
    return result;
}

fn analyze(a: Allocator, ranges: [stubs.len]Range, trace: Str) !Counts {
    var maps: Buffers = .empty;
    defer maps.deinit(a);
    var result = Counts{};
    var data = trace;
    while (data.len != 0) {
        const pc = try word(&data);
        if (pc == 0) {
            const addr = try word(&data);
            const size = try word(&data);
            if (size == 0 or size > data.len or addr % 4096 != 0) return error.InvalidMap;
            for (0..(size + 4095) / 4096) |i| {
                try maps.put(a, addr / 4096 + i, .{ .address = addr, .bytes = data[0..size] });
            }
            data = data[size..];
            continue;
        }
        result.all += 1;
        for (ranges, &result.calls) |s, *count| count.* += @intFromBool(s.contains(pc));
        const map = maps.get(pc / 4096) orelse continue;
        const off = pc - map.address;
        if (off >= map.bytes.len) continue;
        result.generated += 1;
        const tag = map.bytes[off];
        result.offset_get += @intFromBool(tag & 1 != 0);
        result.offset_call += @intFromBool(tag & 2 != 0);
        result.emitted_get += @intFromBool(tag & (8 | 16) != 0);
        result.nested_get += @intFromBool(tag & 16 != 0);
    }
    if (result.all == 0 or result.generated == 0) return error.NoSamples;
    return result;
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 3) return error.ExpectedSymbolsAndTraces;
    const ranges = try symbols(try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], a, .limited(32 * 1024 * 1024)));
    var buf: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &output.interface;
    try out.writeAll("trace\ttotal\tknown\tpolymorphic\tarrow\tfast\ttransfer\tgenerated\tget_pc\tcall_pc\tget_emitted\tget_inlined\tknown_plus_poly_pct\tget_pc_pct\tget_emitted_pct\n");
    for (args[2..]) |file| {
        const trace = try std.Io.Dir.cwd().readFileAlloc(init.io, file, a, .limited(128 * 1024 * 1024));
        const c = try analyze(a, ranges, trace);
        try out.print("{s}\t{d}", .{ std.fs.path.basename(file), c.all });
        for (c.calls) |count| try out.print("\t{d}", .{count});
        try out.print("\t{d}\t{d}\t{d}\t{d}\t{d}\t{d:.4}\t{d:.4}\t{d:.4}\n", .{
            c.generated,                        c.offset_get,            c.offset_call,            c.emitted_get, c.nested_get,
            c.percent(c.calls[0] + c.calls[1]), c.percent(c.offset_get), c.percent(c.emitted_get),
        });
    }
    try out.flush();
}

test "replacement mappings, inline reads and symbol ranges are independent" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    for ([_]u8{ 1 | 8, 2 | 16 }) |tag| {
        for ([_]u64{ 0, 4096, 1 }) |n| try buf.appendSlice(std.testing.allocator, std.mem.asBytes(&n));
        try buf.append(std.testing.allocator, tag);
        for ([_]u64{ 4096, 1024, 1025 }) |n| try buf.appendSlice(std.testing.allocator, std.mem.asBytes(&n));
    }
    const ranges = try symbols("400 1 t execution.knownCallStub\n401 1 t execution.transferCallStub\n500 3 t execution.polymorphicCallStub\n");
    const counts = try analyze(std.testing.allocator, ranges, buf.items);
    try std.testing.expectEqual(6, counts.all);
    try std.testing.expectEqual(2, counts.calls[0]);
    try std.testing.expectEqual(2, counts.calls[4]);
    try std.testing.expectEqual(1, counts.offset_get);
    try std.testing.expectEqual(1, counts.offset_call);
    try std.testing.expectEqual(2, counts.emitted_get);
    try std.testing.expectEqual(1, counts.nested_get);
}
