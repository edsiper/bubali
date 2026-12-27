//! Extract tabulated month lengths, leap month ordinals and new year dates.
//! Input: ICU4X 0b53a2a1cbe7214c9b170e24e5157e0966c67bb0.
//! Run: zig run tools/calendars.zig -- /path/to/icu4x
//! Data license: src/unicode/ICU4X-LICENSE.txt.
const std = @import("std");
const Io = std.Io;
const Name = []const u8;

const Table = struct {
    out: std.ArrayList(u8) = .empty,
    months: u16 = 0,
    next: u16,
    a: std.mem.Allocator,
    fn read(t: *Table, io: Io, root: Io.Dir, comptime name: Name, east_asian: bool) !void {
        const bytes = try root.readFileAlloc(io, "components/calendar/src/cal/" ++ name ++ "_data.rs", t.a, .limited(1024 * 1024));
        var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            const pos = std.mem.find(u8, line, "gregorian(") orelse continue;
            const start = std.mem.findScalar(u8, line, '(') orelse return error.InvalidData;
            var args = std.mem.tokenizeAny(u8, line[start + 1 .. pos], ", []()");
            if (try std.fmt.parseInt(u16, args.next() orelse return error.InvalidYear, 10) != t.next) return error.InvalidYear;
            var mask: u16 = 0;
            for (0..if (east_asian) @as(usize, 13) else 12) |i| {
                const m = args.next() orelse return error.MissingField;
                if (std.mem.eql(u8, m, "l")) mask |= @as(u16, 1) << @intCast(i) else if (!std.mem.eql(u8, m, "s")) return error.InvalidLength;
            }
            var leap: u8 = 0;
            if (east_asian and std.mem.eql(u8, args.next() orelse return error.MissingField, "Some"))
                leap = try std.fmt.parseInt(u8, args.next() orelse return error.MissingField, 10);
            var date = std.mem.tokenizeAny(u8, line[pos + "gregorian(".len ..], ", )");
            const row = try t.out.addManyAsArray(t.a, 9);
            std.mem.writeInt(u16, row[0..2], try std.fmt.parseInt(u16, date.next() orelse return error.MissingField, 10), .little);
            row[2] = try std.fmt.parseInt(u8, date.next() orelse return error.MissingField, 10);
            row[3] = try std.fmt.parseInt(u8, date.next() orelse return error.MissingField, 10);
            std.mem.writeInt(u16, row[4..6], mask, .little);
            row[6] = leap;
            std.mem.writeInt(u16, row[7..9], t.months, .little);
            t.months += if (leap == 0) @as(u16, 12) else 13;
            t.next += 1;
        }
    }
};

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(a);
    if (argv.len != 2) return error.MissingIcu4xDirectory;
    const root = try Io.Dir.cwd().openDir(init.io, argv[1], .{});
    defer root.close(init.io);
    inline for (.{ "china", "korea", "ummalqura" }, 0..) |name, i| {
        var t = Table{ .a = a, .next = if (i == 2) 1300 else 1900 };
        if (i == 2) try t.read(init.io, root, "hijri/ummalqura", false) else {
            try t.read(init.io, root, "east_asian_traditional/qing", true);
            try t.read(init.io, root, "east_asian_traditional/" ++ name, true);
        }
        if (t.next != if (i == 2) @as(u16, 1601) else 2103) return error.InvalidLength;
        try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = "src/unicode/" ++ name ++ ".bin", .data = t.out.items });
    }
}
