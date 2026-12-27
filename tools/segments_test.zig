//! Run the official Unicode break tests. The break markers and hexadecimal
//! input scalars come from the unmodified UCD auxiliary/*BreakTest files.
const std = @import("std");
const seg = @import("segmentation");
const Name = []const u8;
pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 2) return error.ExpectedUCD;
    var root = try std.Io.Dir.cwd().openDir(init.io, args[1], .{});
    defer root.close(init.io);
    var failures: usize = 0;
    for ([_]Name{ "Grapheme", "Word", "Sentence", "Line" }, 0..) |name, index| {
        const mode: seg.Mode = if (index == 3) .grapheme else @fromBackingInt(@intCast(index));
        const file = try std.mem.concat(a, u8, &.{ "auxiliary/", name, "BreakTest.txt" });
        const data = try root.readFileAlloc(init.io, file, a, .limited(4 * 1024 * 1024));
        var lines = std.mem.splitScalar(u8, data, '\n');
        var count: usize = 0;
        var errors: usize = 0;
        while (lines.next()) |line| {
            const raw = std.mem.trim(u8, std.mem.sliceTo(line, '#'), " \r\t");
            if (raw.len == 0) continue;
            count += 1;
            var input: std.ArrayList(u8) = .empty;
            var expected: std.ArrayList(usize) = .empty;
            var parts = std.mem.tokenizeAny(u8, raw, " \t");
            while (parts.next()) |item| {
                if (std.mem.eql(u8, item, "×")) continue;
                if (std.mem.eql(u8, item, "÷")) {
                    try expected.append(a, input.items.len);
                    continue;
                }
                try seg.appendScalar(&input, a, try std.fmt.parseInt(u21, item, 16));
            }
            var pos: usize = 0;
            var it = seg.LineIterator{};
            const start: usize = if (index == 3) 0 else 1;
            for (expected.items[start..]) |end| {
                const actual = if (index == 3) (it.next(input.items) orelse return error.MissingBreak).end else seg.next(input.items, pos, mode).end;
                if (actual != end) {
                    if (errors < 12) std.debug.print("{s} expected {d}, got {d}\n", .{ raw, end, actual });
                    errors += 1;
                    break;
                }
                pos = end;
            }
        }
        std.debug.print("{s} {d}/{d}\n", .{ name, count - errors, count });
        failures += errors;
    }
    if (failures != 0) return error.Failed;
}
