//! Fetch the optional benchmark fixtures only on explicit request. Both
//! archives and selected entries are pinned. No package installer, install
//! scripts or extraction of arbitrary paths is needed.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const A = std.mem.Allocator;
fn verify(data: Str, expected: Str) !void {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &hash, .{});
    if (!std.mem.eql(u8, &std.fmt.bytesToHex(hash, .lower), expected)) return error.HashMismatch;
}
fn member(a: A, data: Str, path: Str) !Str {
    var input = Io.Reader.fixed(data);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var gzip = std.compress.flate.Decompress.init(&input, .gzip, &window);
    var name: [4096]u8 = undefined;
    var link: [4096]u8 = undefined;
    var it = std.tar.Iterator.init(&gzip.reader, .{ .file_name_buffer = &name, .link_name_buffer = &link });
    while (try it.next()) |file| {
        if (file.kind != .file or !std.mem.eql(u8, file.name, path)) continue;
        if (file.size > 16 * 1024 * 1024) return error.Oversize;
        const result = try a.alloc(u8, @intCast(file.size));
        try gzip.reader.readSliceAll(result);
        return result;
    }
    return error.MissingMember;
}
fn present(io: Io, dir: Io.Dir, a: A, name: Str) !?Str {
    return dir.readFileAlloc(io, name, a, .limited(20 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}
fn write(io: Io, dir: Io.Dir, name: Str, data: Str) !void {
    const file = try dir.createFile(io, name, .{ .exclusive = true });
    defer file.close(io);
    try file.writeStreamingAll(io, data);
}
fn prepare(client: *std.http.Client, dir: Io.Dir, a: A, line: Str) !void {
    var parts = std.mem.tokenizeScalar(u8, line, ' ');
    const name = parts.next() orelse return error.Manifest;
    const hash = parts.next() orelse return error.Manifest;
    const url = parts.next() orelse return error.Manifest;
    const path = parts.next();
    const io = client.io;
    std.debug.print("Checking {s}\n", .{name});
    const data = if (try present(io, dir, a, name)) |existing| existing else blk: {
        var w = Io.Writer.Allocating.init(a);
        const response = try client.fetch(.{ .location = .{ .url = url }, .response_writer = &w.writer });
        if (response.status != .ok) return error.FetchFailed;
        const bytes = w.written();
        const script = if (path) |inside| script: {
            try verify(bytes, parts.next() orelse return error.Manifest);
            break :script try member(a, bytes, inside);
        } else bytes;
        try verify(script, hash);
        try write(io, dir, name, script);
        break :blk script;
    };
    try verify(data, hash);
    if (std.mem.eql(u8, name, "acorn.js")) {
        // Shell file APIs vary. Supply a UTF-8 string literal with the
        // original source rather than relying on a host-specific read().
        const file = "acorn-source.js";
        const quote = try std.json.Stringify.valueAlloc(a, data, .{});
        const source = try std.mem.concat(a, u8, &.{ "globalThis.acornInput=", quote, ";\n" });
        if (try present(io, dir, a, file)) |original| {
            if (!std.mem.eql(u8, source, original)) return error.ModifiedSource;
        } else try write(io, dir, file, source);
    }
}
pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) {
        std.debug.print("Usage: zig build benchmark-data -- DIRECTORY\n", .{});
        return 2;
    }
    const dir = try Io.Dir.cwd().createDirPathOpen(init.io, args[1], .{});
    defer dir.close(init.io);
    var client = std.http.Client{ .allocator = init.gpa, .io = init.io };
    defer client.deinit();
    var lines = std.mem.tokenizeAny(u8, @embedFile("benchmarks.txt"), "\r\n");
    var count: usize = 0;
    while (lines.next()) |line| {
        var arena = std.heap.ArenaAllocator.init(init.gpa);
        defer arena.deinit();
        try prepare(&client, dir, arena.allocator(), line);
        count += 1;
    }
    std.debug.print("Verified {d} upstream JavaScript files\n", .{count});
    return 0;
}
