//! Convert complete bench_report TSV files to a standalone, offline viewer.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const page = @embedFile("bench_view.html");
const marker = "<!-- RESULTS -->";
const header = "workload\tengine\ttrials\tns/op\tMAD%\tRSS_KiB\tprocess_CPU_us\n";

const trial_header = "\n\nworkload\tfirst\tsecond\tmatched\tfirst_faster\tties\tsecond_faster\tmedian_time_first_over_second\tmin_time_first_over_second\tmax_time_first_over_second\n";

fn escape(out: *Io.Writer, value: Str) !void {
    var pos: usize = 0;
    for (value, 0..) |byte, i| {
        const entity = switch (byte) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            else => continue,
        };
        try out.writeAll(value[pos..i]);
        try out.writeAll(entity);
        pos = i + 1;
    }
    try out.writeAll(value[pos..]);
}

fn embed(out: *Io.Writer, label: Str, text: Str) !void {
    if (label.len == 0 or !std.mem.startsWith(u8, text, header)) return error.InvalidTable;
    const body = text[header.len..];
    if (body.len == 0 or body[0] == '\n') return error.IncompleteTable;
    const rows = if (std.mem.find(u8, body, "\n\n")) |end| body[0..end] else std.mem.trimEnd(u8, body, "\n");
    var lines = std.mem.tokenizeScalar(u8, rows, '\n');
    var total: usize = 0;
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, '\t');
        const key = fields.next() orelse return error.InvalidTable;
        if (std.mem.findScalar(u8, key, '/') == null) return error.InvalidTable;
        const engine = fields.next() orelse return error.InvalidTable;
        if (engine.len == 0) return error.InvalidTable;
        const n = try std.fmt.parseInt(usize, fields.next() orelse return error.InvalidTable, 10);
        if (n == 0) return error.IncompleteTable;
        for (0..4) |i| {
            const raw = fields.next() orelse return error.InvalidTable;
            if (i >= 2 and raw.len == 0) continue;
            const value = try std.fmt.parseFloat(f64, raw);
            if (!std.math.isFinite(value) or value < 0 or (i == 0 and value == 0)) return error.InvalidTable;
        }
        if (fields.next() != null) return error.InvalidTable;
        total += n;
    }
    if (total == 0) return error.IncompleteTable;
    try out.writeAll("<pre hidden data-run=\"");
    try escape(out, label);
    if (std.mem.find(u8, body, trial_header)) |pos| {
        const block = body[pos + trial_header.len ..];
        const end = std.mem.find(u8, block, "\n\n") orelse block.len;
        var trials = std.mem.tokenizeScalar(u8, block[0..end], '\n');
        try out.writeAll("\" data-pairs=\"");
        while (trials.next()) |line| {
            var fields = std.mem.splitScalar(u8, line, '\t');
            for (0..3) |_| if ((fields.next() orelse return error.InvalidTable).len == 0) return error.InvalidTable;
            var counts: [4]usize = undefined;
            for (&counts) |*n| n.* = try std.fmt.parseInt(usize, fields.next() orelse return error.InvalidTable, 10);
            if (counts[0] == 0 or counts[1] +| counts[2] +| counts[3] != counts[0]) return error.InvalidTable;
            // Only the seven fields through second_faster are used by the chart.
            const len = line.len - fields.rest().len;
            try escape(out, std.mem.trimEnd(u8, line[0..len], "\t"));
            try out.writeByte('\n');
        }
    }
    try out.writeAll("\">");
    try escape(out, rows);
    try out.writeAll("</pre>\n");
}

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 2) {
        std.debug.print("Usage: zig build bench-view -- 'Label=results.tsv' ... > report.html\n", .{});
        return 2;
    }
    var buf: [8192]u8 = undefined;
    var file = Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &file.interface;
    const at = std.mem.find(u8, page, marker) orelse return error.InvalidTemplate;
    try out.writeAll(page[0..at]);
    for (args[1..]) |arg| {
        const eq = std.mem.findScalar(u8, arg, '=') orelse return error.MissingLabel;
        const input = try Io.Dir.cwd().readFileAlloc(init.io, arg[eq + 1 ..], a, .limited(8 * 1024 * 1024));
        try embed(out, arg[0..eq], input);
    }
    try out.writeAll(page[at + marker.len ..]);
    try out.flush();
    return 0;
}

test "embedded run and engine names stay text" {
    var out = Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try embed(&out.writer, "a\"&b", header ++ "zig/x\t</pre>\t1\t51.1\t0\t5\t10\n");
    try std.testing.expectEqualStrings("<pre hidden data-run=\"a&quot;&amp;b\">zig/x\t&lt;/pre&gt;\t1\t51.1\t0\t5\t10</pre>\n", out.written());
    try std.testing.expectError(error.InvalidTable, embed(&out.writer, "bad", header ++ "zig/x\tzig\t1\tNaN\t0\t5\t10\n"));
    try std.testing.expectError(error.IncompleteTable, embed(&out.writer, "bad", header ++ "zig/x\tzig\t0\t0\t0\t5\t10\n"));
}

test "trial counts stay isolated from median rows and balance" {
    var out = Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    const input = header ++ "zig/x\tzig\t3\t51.1\t0\t5\t10\nzig/x\tr\"st\t3\t52.2\t1\t6\t12" ++ trial_header;
    try embed(&out.writer, "test", input ++ "zig/x\tzig\tr\"st\t3\t1\t0\t2\t1.1\t0.3\t1.2\n");
    try std.testing.expect(std.mem.find(u8, out.written(), "data-pairs=\"zig/x\tzig\tr&quot;st\t3\t1\t0\t2\n\">zig/x\tzig") != null);
    try std.testing.expectError(error.InvalidTable, embed(&out.writer, "test", input ++ "zig/x\tzig\tr\"st\t3\t2\t1\t1\t1.1\t0.3\t1.2\n"));
}
