//! Full-string alternatives without captures have only one observable
//! result for a given subject. Group literal paths by length and compare
//! several bytes per branch, with no cursor checkpoints or retry loop.
const std = @import("std");
const re = @import("pattern.zig");
const machine = @import("jit_pattern_asm.zig");
const Name = []const u8;
const Allocator = std.mem.Allocator;

const List = struct {
    a: Allocator,
    words: std.ArrayList(Name) = .empty,
    buffer: [128]u8 = undefined,
    budget: u16 = 4096,

    const State = struct {
        len: usize = 0,
        start: bool = false,
        end: bool = false,
    };

    // Walk the compiled graph so escapes, empty arms and noncapturing
    // groups have already been resolved. Bound Cartesian expansions.
    fn collect(self: *List, entry: ?*const re.Instruction, initial: State, depth: usize) !bool {
        if (depth > 24) return false;
        var state = initial;
        var pc = entry;
        while (pc) |ins| {
            if (self.budget == 0) return false;
            self.budget -= 1;
            pc = ins.next;
            switch (ins.action) {
                .pass => {},
                .start, .buffer_start => {
                    if (state.len != 0 or (ins.action == .start and ins.flags.multi)) return false;
                    state.start = true;
                },
                .end, .buffer_end => {
                    if (ins.action == .end and ins.flags.multi) return false;
                    state.end = true;
                },
                .branch => |other| {
                    if (!try self.collect(pc, state, depth + 1)) return false;
                    pc = other;
                },
                .test_char => |t| {
                    if (state.end or state.len == self.buffer.len or ins.flags.ignore or t.invert or t.value != .range) return false;
                    const r = t.value.range;
                    if (r.lo != r.hi or r.lo >= 128) return false;
                    self.buffer[state.len] = @intCast(r.lo);
                    state.len += 1;
                },
                else => return false,
            }
        }
        if (!state.start or !state.end or self.words.items.len >= 256) return false;
        try self.words.append(self.a, try self.a.dupe(u8, self.buffer[0..state.len]));
        return true;
    }

    fn shorter(_: void, a: Name, b: Name) bool {
        if (a.len != b.len) return a.len < b.len;
        return std.mem.lessThan(u8, a, b);
    }
};

// Use overlapping comparisons at the end when the width is odd. Every
// byte read is inside the exact length already checked by the caller.
fn compare(m: *machine.Assembler, word: Name, success: machine.Label, miss: machine.Label) !void {
    if (word.len == 0) return m.jump(.always, success);
    const width: usize = if (word.len >= 4) 4 else if (word.len >= 2) 2 else 1;
    var i: usize = 0;
    while (i + width < word.len) : (i += width) {
        try m.compareLiteral(i, word[i..][0..width]);
        try m.jump(.ne, miss);
    }
    const last = word.len - width;
    try m.compareLiteral(last, word[last..]);
    try m.jump(.eq, success);
}

pub fn generate(m: *machine.Assembler, program: *const re.Program) !?Name {
    if (!program.anchored or program.groups.len != 1) return null;
    var list = List{ .a = m.a };
    if (!try list.collect(program.entry, .{}, 0)) return null;
    const words = list.words.items;
    std.mem.sortUnstable(Name, words, {}, List.shorter);
    const success = try m.label();
    const fail = try m.label();
    try m.begin();
    try m.compare(.pos, 0);
    try m.jump(.ne, fail);
    var i: usize = 0;
    while (i < words.len) {
        const len = words[i].len;
        const next = try m.label();
        try m.compare(.limit, len);
        try m.jump(.ne, next);
        while (i < words.len and words[i].len == len) : (i += 1) {
            if (i != 0 and std.mem.eql(u8, words[i], words[i - 1])) continue;
            const miss = try m.label();
            try compare(m, words[i], success, miss);
            m.bind(miss);
        }
        try m.jump(.always, fail);
        m.bind(next);
    }
    m.bind(fail);
    try m.result(0);
    m.bind(success);
    try m.store(0, .pos);
    try m.store(1, .limit);
    try m.result(1);
    return try m.finish();
}

test "whole subject literal alternatives require compatible anchors and inert captures" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { Name, Name, bool }{
        .{ "^(?:a|bb|ccc)$", "yg", true },  .{ "^x$|^y$", "", true },
        .{ "^(?:ab|d)(?:a|)$", "u", true }, .{ "^(?:\\x41|\\u0042|\\0)$", "", true },
        .{ "^(a|b)$", "", false },          .{ "^(a|b)", "", false },
        .{ "^a|b$", "", false },            .{ "^x$", "m", false },
        .{ "^x$", "i", false },             .{ "^xy+$", "", false },
        .{ "^x(?:a|b$)", "", false },       .{ "^x$a", "", false },
        .{ "^é$", "", false },
    }) |item| {
        var m = machine.Assembler{ .a = a };
        const result = try generate(&m, try re.compile(a, item[0], item[1]));
        try std.testing.expectEqual(item[2], result != null);
        if (!item[2]) try std.testing.expectEqual(0, m.bytes.items.len);
    }
}
