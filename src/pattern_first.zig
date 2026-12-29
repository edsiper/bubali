//! Necessary first-character conditions. A rejected byte rules out the
//! current candidate position. Every uncertain case, including a possible
//! empty match, keeps the complete matcher.
const std = @import("std");
const re = @import("pattern.zig");

const Mask = u128;
const all = std.math.maxInt(Mask);
const Inst = re.Instruction;

// Accept only cheap, single-character predicates for the repetition
// optimization. In particular a v-mode set may consume a string or be
// nullable. Do not infer a required character from such a set.
fn simple(ins: *const Inst) ?Mask {
    const t = switch (ins.action) {
        .test_char => |t| t,
        .run => |r| if (r.quant.min != 0) r.test_char else return null,
        else => return null,
    };
    if (ins.flags.ignore or t.value == .set or t.value == .property) return null;
    var bits: Mask = 0;
    for (0..128) |i| {
        if (t.matches(@intCast(i), ins.flags)) bits |= @as(Mask, 1) << @intCast(i);
    }
    return bits;
}

fn required(start: *const Inst) ?Mask {
    var pc: ?*const Inst = start;
    while (pc) |ins| : (pc = ins.next) switch (ins.action) {
        .pass, .save => {},
        else => return simple(ins),
    };
    return null;
}

/// At these bytes the only successful choice is a single character of
/// the first arm. Neither the exit nor any sibling can match here. Check
/// the complete continuation after all graph edges have been linked.
pub fn forcedBytes(body: *const Inst, rep: *const re.Repetition) [2]u64 {
    const empty = [2]u64{ 0, 0 };
    if (rep.first_group != rep.end_group) return empty;
    const first = if (body.action == .branch) body.next orelse return empty else body;
    if (first.action != .test_char) return empty;
    var after = first.next orelse return empty;
    while (after.action == .pass) after = after.next orelse return empty;
    if (after.action != .end_iteration or after.action.end_iteration != rep) return empty;
    var bits = simple(first) orelse return empty;
    bits &= ~(required(rep.exit) orelse return empty);
    if (body.action == .branch) bits &= ~(required(body.action.branch) orelse return empty);
    return .{ @truncate(bits), @truncate(bits >> 64) };
}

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
        if (!program.flags.sticky and !program.anchored) return .{ .bits = all };
        return forPosition(program);
    }

    fn forPosition(program: *const re.Program) Filter {
        var b = Builder{};
        const ok = b.visit(program.entry, 0);
        return .{ .bits = if (ok) b.bits else all };
    }

    /// A single predicate with no continuation makes the position mask
    /// exact on ASCII. A v-mode set can also consume strings, even "".
    pub fn singleCharacter(program: *const re.Program) ?[2]u64 {
        const entry = program.entry;
        if (entry.next != null or entry.action != .test_char or entry.action.test_char.strings().len != 0) return null;
        const cache = program.cache;
        if (cache.first == null) {
            var b = Builder{};
            _ = b.include(entry.action.test_char, entry.flags);
            cache.first = .{ .bits = b.bits };
        }
        const bits = cache.first.?.bits;
        return .{ @truncate(bits), @truncate(bits >> 64) };
    }

    /// For an unanchored search on an ASCII subject only. A singleton
    /// mask proves that every match must begin with this byte, even when
    /// several alternatives share it. A scan can skip directly to it.
    pub fn requiredByte(program: *const re.Program) ?u8 {
        const cache = program.cache;
        const no_single_byte = 128;
        if (cache.start_byte == null) {
            const bits = forPosition(program).bits;
            cache.start_byte = if (@popCount(bits) == 1) @intCast(@ctz(bits)) else no_single_byte;
        }
        return if (cache.start_byte.? < no_single_byte) cache.start_byte else null;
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

test "ASCII replacement masks are exact and cannot reject a later match" {
    const matcher = @import("pattern_match.zig");
    const native = @import("jit_pattern.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Name = []const u8;
    for ([_]struct { Name, Name }{
        .{ "[a-z*&<>]", "gi" }, .{ "[^a-z]", "g" }, .{ ".", "gs" },
        .{ "\\d", "g" },        .{ "\\w", "giu" },  .{ "[[a-z]&&[b-d]]", "gv" },
    }) |case| {
        const program = try re.compile(a, case[0], case[1]);
        try std.testing.expect(!native.quickRejects(program, ".b", 0));
        const mask = Filter.singleCharacter(program).?;
        for (0..128) |i| {
            const input = [_]u8{@intCast(i)};
            const found = try matcher.search(a, program, &input, 0, false, null) != null;
            try std.testing.expectEqual(found, (mask[i >> 6] >> @truncate(i)) & 1 != 0);
        }
        try std.testing.expect(!native.quickRejects(program, ".b", 0));
    }
    for ([_]Name{ "a?", "a|b", "ab", "(a)", "[\\q{ab|c}]", "[\\q{|c}]" }) |source| {
        try std.testing.expect(Filter.singleCharacter(try re.compile(a, source, "gv")) == null);
    }
}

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
