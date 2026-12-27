//! A necessary first-character condition for anchored or sticky matches.
//! A rejected byte rules out the only candidate position. Every uncertain
//! case, including a possible empty match, keeps the complete matcher.
const std = @import("std");
const re = @import("pattern.zig");

const Mask = u128;
const all = std.math.maxInt(Mask);
const Builder = struct {
    bits: Mask = 0,
    budget: u16 = 256,

    fn include(b: *Builder, test_char: re.Test, flags: re.Flags) bool {
        if (test_char.strings().len != 0) return false;
        for (0..128) |i| {
            if (test_char.matches(@intCast(i), flags)) b.bits |= @as(Mask, 1) << @intCast(i);
        }
        return b.bits != all;
    }

    // Walk zero-width instructions until each possible path consumes a
    // byte. An assertion can only rule out additional matches.
    fn visit(b: *Builder, start: ?*const re.Instruction, depth: u8) bool {
        if (depth > 16) return false;
        var pc = start;
        while (pc) |ins| {
            if (b.budget == 0) return false;
            b.budget -= 1;
            pc = ins.next;
            switch (ins.action) {
                .pass, .save, .start, .buffer_start, .end, .buffer_end, .final_line, .boundary, .look, .clear_count, .begin_iteration => {},
                .branch => |other| {
                    if (!b.visit(pc, depth + 1)) return false;
                    pc = other;
                },
                .test_char => |t| return b.include(t, ins.flags),
                .run => |r| {
                    if (r.quant.max != 0 and !b.include(r.test_char, ins.flags)) return false;
                    if (r.quant.min != 0) return true;
                },
                .repeat => |r| {
                    if (r.q.max == 0) pc = r.exit else if (r.q.min == 0 and !b.visit(r.exit, depth + 1)) return false;
                },
                // A nullable iteration or a reference can reach the
                // continuation without consuming any character.
                .end_iteration, .reference, .named_ref => return false,
            }
        }
        return false;
    }
};

pub const Filter = struct {
    bits: Mask,

    pub fn init(program: *const re.Program) Filter {
        var b = Builder{};
        const ok = (program.flags.sticky or program.anchored) and b.visit(program.entry, 0);
        return .{ .bits = if (ok) b.bits else all };
    }
    pub fn rejects(filter: Filter, input: []const u8, start: usize) bool {
        if (filter.bits == all) return false;
        if (start >= input.len) return true;
        const c = input[start];
        // A low surrogate at a Unicode start may need to rewind to the
        // previous code unit. All non-ASCII bytes stay on the full path.
        if (c >= 128) return false;
        return filter.bits & (@as(Mask, 1) << @intCast(c)) == 0;
    }
};

test "prefix filters include every possible first byte and preserve nullable paths" {
    const matcher = @import("pattern_match.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Name = []const u8;
    for ([_]struct { Name, Name }{
        .{ "^(?:a|b|c)+d", "" },   .{ "^a?b+", "i" },            .{ "^[^a]b|^ab", "" },      .{ "^(?:a|)b", "" },
        .{ "(a|b)*c", "y" },       .{ "(?<!x)ab", "y" },         .{ "(?=ab)ab", "y" },       .{ "(?=a)", "y" },
        .{ "^x?(?:a+?b|cd)", "" }, .{ "^z{0}a", "" },            .{ "^a{0,2}(?:bb|c)", "" }, .{ "^(?:a*)*", "" },
        .{ "^(?:x+|)$", "" },      .{ "^(?:(?:foo)?)*baz", "" }, .{ "^(?:\\1(a)|b)", "" },   .{ "^\\w+", "m" },
        .{ "^\\b[a-z]+", "iu" },   .{ "^\\s*[/]", "" },          .{ "^\\p{Letter}", "u" },   .{ "^[\\q{ab|cd}]", "v" },
        .{ "^(a?)(b?)$", "" },     .{ "x|a", "" },               .{ "^a|b", "" },
    }) |case| {
        const program = try re.compile(a, case[0], case[1]);
        const filter = Filter.init(program);
        if (std.mem.eql(u8, case[0], "^a?b+")) {
            try std.testing.expect(filter.rejects("q", 0));
            try std.testing.expect(!filter.rejects("A", 0));
        }
        var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer scratch.deinit();
        for (0..129) |byte| {
            var buf = [_]u8{ 'x', 0, 'b', 'c', 'd' };
            buf[1] = @intCast(byte);
            const input: Name = if (byte == 128) "" else if (program.flags.sticky) &buf else buf[1..];
            const start: usize = if (program.flags.sticky and input.len != 0) 1 else 0;
            if (filter.rejects(input, start)) {
                try std.testing.expect(try matcher.search(scratch.allocator(), program, input, start, program.flags.sticky, null) == null);
                _ = scratch.reset(.retain_capacity);
            }
        }
    }
}
