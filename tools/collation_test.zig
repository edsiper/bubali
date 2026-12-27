//! Compare every weight against the full Unicode CollationTest data.
const std = @import("std");
const col = @import("collation");
const Name = []const u8;
fn check(a: std.mem.Allocator, raw: Name, shifted: bool) !bool {
    const seq = std.mem.sliceTo(raw, ';');
    const key_start = std.mem.findScalarLast(u8, raw, '[') orelse return error.InvalidData;
    var input: std.ArrayList(u8) = .empty;
    var cps = std.mem.tokenizeAny(u8, seq, " \t");
    while (cps.next()) |cp| try col.appendScalar(&input, a, try std.fmt.parseInt(u21, cp, 16));
    const key = try col.Key.make(a, input.items, .{ .shifted = shifted });
    var levels = std.mem.splitScalar(u8, raw[key_start + 1 ..], '|');
    for (0..if (shifted) @as(usize, 4) else 3) |i| {
        const chunk = levels.next() orelse return error.InvalidData;
        var elems = std.mem.tokenizeAny(u8, chunk, " \t");
        var n: usize = 0;
        const actual = key.levels[i].items;
        while (elems.next()) |elem| : (n += 1) {
            if (n == actual.len or actual[n] != try std.fmt.parseInt(u32, elem, 16)) return false;
        }
        if (n != actual.len) return false;
    }
    return true;
}
pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 2) return error.ExpectedCollationTestDirectory;
    var root = try std.Io.Dir.cwd().openDir(init.io, args[1], .{});
    defer root.close(init.io);
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var failed: usize = 0;
    for ([_]Name{ "NON_IGNORABLE", "SHIFTED" }, 0..) |mode, index| {
        const file = try std.mem.concat(a, u8, &.{ "CollationTest_", mode, ".txt" });
        const data = try root.readFileAlloc(init.io, file, a, .limited(50 * 1024 * 1024));
        var lines = std.mem.splitScalar(u8, data, '\n');
        var count: usize = 0;
        var errors: usize = 0;
        while (lines.next()) |line| {
            if (line.len == 0 or line[0] == '#') continue;
            count += 1;
            _ = arena.reset(.retain_capacity);
            if (!try check(arena.allocator(), line, index != 0)) {
                if (errors < 10) std.debug.print("FAIL {s}\n", .{line});
                errors += 1;
            }
        }
        failed += errors;
        std.debug.print("{s} {d}/{d}\n", .{ mode, count - errors, count });
    }
    if (failed != 0) return error.Mismatch;
}
