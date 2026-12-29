//! Backtracking VM for regular expressions. Save changed capture slots in
//! an undo log instead of copying the complete capture set at each branch.
//! Positions here are CESU-8 byte offsets, translated at the JS boundary.
const std = @import("std");
const re = @import("pattern.zig");
const text = @import("text.zig");
const unicode = @import("unicode.zig");
const Name = []const u8;
const Inst = re.Instruction;
const none = re.none;
const Allocator = std.mem.Allocator;
const Meter = @import("limits.zig").Meter;
const work_per_fuel = @import("limits.zig").work_per_fuel;
pub const Error = error{ OutOfMemory, ExecutionLimit, PatternLimit };
const Choice = struct {
    pc: ?*const Inst,
    pos: usize,
    checkpoint: usize,
    // A greedy run of one character class needs just one choice point,
    // regardless of the number of input characters in that run.
    stop: usize = none,
    full: bool = false,
};
const Change = struct { slot: usize, old: usize };

// Keep plain ranges (including single literals) in the dispatch loop.
inline fn matches(item: re.Test, c: u21, flags: re.Flags) bool {
    if (item.value == .range and !flags.ignore) {
        const r = item.value.range;
        return (r.lo <= c and c <= r.hi) != item.invert;
    }
    return item.matches(c, flags);
}

fn previous(s: Name, pos: *usize) u21 {
    var i = pos.* - 1;
    while (i > 0 and s[i] & 0xc0 == 0x80) i -= 1;
    pos.* = i;
    return text.read(s, &i);
}

pub inline fn step(s: Name, pos: *usize, full: bool, backwards: bool) ?u21 {
    if (backwards) {
        if (pos.* == 0) return null;
        const c = s[pos.* - 1];
        if (c < 128) {
            pos.* -= 1;
            return c;
        }
    } else {
        if (pos.* >= s.len) return null;
        const c = s[pos.*];
        if (c < 128) {
            pos.* += 1;
            return c;
        }
    }
    return wideStep(s, pos, full, backwards);
}

fn wideStep(s: Name, pos: *usize, full: bool, backwards: bool) u21 {
    if (backwards) {
        const last = previous(s, pos);
        if (full and last >= 0xdc00 and last <= 0xdfff and pos.* > 0) {
            var start = pos.*;
            const first = previous(s, &start);
            if (first >= 0xd800 and first <= 0xdbff) {
                pos.* = start;
                return 0x10000 + ((first - 0xd800) << 10) + last - 0xdc00;
            }
        }
        return last;
    }
    return if (full) text.codePoint(s, pos) else text.read(s, pos);
}

fn equalAt(input: Name, needle: Name, pos: usize, flags: re.Flags, backwards: bool) ?usize {
    // Byte prefix matches can end in the middle of a surrogate pair.
    // Full Unicode mode compares code points on both sides instead.
    if (!flags.ignore and !flags.full()) {
        if (backwards) {
            if (pos < needle.len or !text.endsWith(input[0..pos], needle)) return null;
            return pos - needle.len;
        }
        if (!text.startsWith(input[pos..], needle)) return null;
        return pos + needle.len;
    }
    const full = flags.full();
    var i = if (backwards) needle.len else 0;
    var j = pos;
    while (step(needle, &i, full, backwards)) |c| {
        const next = step(input, &j, full, backwards) orelse return null;
        if (c != next and (!flags.ignore or unicode.simpleFold(c, full) != unicode.simpleFold(next, full))) return null;
    }
    return j;
}

// For an unbounded leading run, every later start inside the run offers a
// subset of the same continuation positions. After all choices fail, none
// of these starts need to be revisited. A prefix that saves captures or
// consumes input invalidates this argument, as does an unanchored sibling.
fn leadingRun(start: *const Inst) ?*const Inst {
    var pc: ?*const Inst = start;
    while (pc) |ins| {
        switch (ins.action) {
            .pass, .start, .boundary, .buffer_start => pc = ins.next,
            .branch => |alt| {
                var sibling = ins.next;
                while (sibling) |s| : (sibling = s.next) {
                    if (s.action == .pass or s.action == .save) continue;
                    if (s.action == .buffer_start or (s.action == .start and !s.flags.multi)) break;
                    return null;
                } else return null;
                pc = alt;
            },
            .run => |r| return if (r.quant.max == none) ins else null,
            else => return null,
        }
    }
    return null;
}

// The previous character in the run cannot satisfy an absolute end check
// or a mandatory literal outside the run's alphabet.
fn mayRetreat(body: re.Test, flags: re.Flags, after: ?*const Inst) bool {
    var pc = after;
    var boundary = false;
    while (pc) |ins| : (pc = ins.next) switch (ins.action) {
        .pass, .save => {},
        .boundary => boundary = true,
        .buffer_end => return false,
        .end => return ins.flags.multi,
        .test_char => |t| {
            if (t.value != .range or t.invert or ins.flags.ignore) return true;
            const r = t.value.range;
            return r.lo != r.hi or body.matches(r.lo, flags);
        },
        else => return true,
    };
    return boundary;
}

const Matcher = struct {
    a: Allocator,
    program: *const re.Program,
    s: Name,
    slots: []usize,
    undo: std.ArrayList(Change) = .empty,
    choices: std.ArrayList(Choice) = .empty,
    steps: usize = 0,
    leading: ?*const Inst = null,
    retry_after: usize = 0,
    meter: ?Meter,

    ascii: ?bool = null,
    fn allAscii(m: *Matcher) bool {
        if (m.ascii) |cached| return cached;
        for (m.s) |byte| if (byte >= 128) {
            m.ascii = false;
            return false;
        };
        m.ascii = true;
        return true;
    }

    fn tick(m: *Matcher) Error!void {
        m.steps += 1;
        if (m.steps & 1023 == 0) {
            if (m.steps >= 100 * 1024 * 1024) return error.PatternLimit;
            if (m.meter) |meter| try meter.work(work_per_fuel);
        }
    }

    fn write(m: *Matcher, slot: usize, value: usize) Error!void {
        if (m.slots[slot] == value) return;
        if (m.undo.items.len >= 4 * 1024 * 1024) return error.PatternLimit;
        try m.undo.append(m.a, .{ .slot = slot, .old = m.slots[slot] });
        m.slots[slot] = value;
    }

    fn restore(m: *Matcher, len: usize) void {
        while (m.undo.items.len > len) {
            const change = m.undo.pop().?;
            m.slots[change.slot] = change.old;
        }
    }

    fn push(m: *Matcher, pc: ?*const Inst, pos: usize) Error!void {
        if (m.choices.items.len >= 1024 * 1024) return error.PatternLimit;
        try m.choices.append(m.a, .{ .pc = pc, .pos = pos, .checkpoint = m.undo.items.len });
    }

    fn backref(m: *Matcher, n: usize, pos: usize, flags: re.Flags, backwards: bool) ?usize {
        const a = m.slots[n * 2];
        const b = m.slots[n * 2 + 1];
        if (a == none or b == none) return pos;
        return equalAt(m.s, m.s[a..b], pos, flags, backwards);
    }

    fn testStrings(m: *Matcher, inst: *const Inst, pos: usize, backwards: bool) Error!?usize {
        const item = inst.action.test_char;
        const flags = inst.flags;
        var current: ?usize = null;
        const words = item.strings();
        // Push in ascending length order. Longer strings take priority.
        if (words.len > 0 and words[words.len - 1].len == 0) current = pos;
        var j = pos;
        if (step(m.s, &j, flags.full(), backwards)) |c| {
            if (matches(item, c, flags)) {
                if (current) |last| try m.push(inst.next, last);
                current = j;
            }
        }
        var i = words.len;
        while (i > 0) {
            i -= 1;
            if (words[i].len == 0) continue;
            try m.tick();
            if (equalAt(m.s, words[i], pos, flags, backwards)) |next| {
                if (current) |last| {
                    if (last == next) continue;
                    try m.push(inst.next, last);
                }
                current = next;
            }
        }
        return current;
    }

    fn run(m: *Matcher, start: *const Inst, from: usize, backwards: bool) Error!?usize {
        const base = m.choices.items.len;
        const checkpoint = m.undo.items.len;
        defer m.choices.shrinkRetainingCapacity(base);
        var pc: ?*const Inst = start;
        var pos = from;
        while (pc) |ins| {
            try m.tick();
            pc = ins.next;
            const flags = ins.flags;
            const full = flags.full();
            var success = true;
            if (ins.requires_non_ascii and m.allAscii()) {
                success = false;
            } else switch (ins.action) {
                .pass => {},
                .test_char => {
                    if (try m.testStrings(ins, pos, backwards)) |next| pos = next else success = false;
                },
                .run => |r| {
                    var count: usize = 0;
                    var stop = pos;
                    while (count < r.quant.max) {
                        var next = pos;
                        const ch = step(m.s, &next, full, backwards) orelse break;
                        if (!matches(r.test_char, ch, flags)) break;
                        try m.tick();
                        pos = next;
                        count += 1;
                        if (count == r.quant.min) stop = pos;
                    }
                    if (ins == m.leading) m.retry_after = pos;
                    if (count < r.quant.min) success = false else if (count > r.quant.min and pc != null and (backwards or mayRetreat(r.test_char, flags, pc))) {
                        var next = pos;
                        _ = step(m.s, &next, full, !backwards);
                        try m.push(pc, next);
                        const choice = &m.choices.items[m.choices.items.len - 1];
                        choice.stop = stop;
                        choice.full = full;
                    }
                },
                .buffer_start => success = pos == 0,
                .buffer_end => success = pos == m.s.len,
                .final_line => {
                    var here = pos;
                    success = pos == m.s.len or text.eq(m.s[pos..], "\r\n") or (text.isLine(text.read(m.s, &here)) and here == m.s.len);
                },
                .start => {
                    var here = pos;
                    success = pos == 0 or (flags.multi and text.isLine(previous(m.s, &here)));
                },
                .end => {
                    var here = pos;
                    success = pos == m.s.len or (flags.multi and text.isLine(text.read(m.s, &here)));
                },
                .boundary => |condition| {
                    var left = pos;
                    var right = pos;
                    const before = if (step(m.s, &left, full, true)) |c| re.word(c, flags) else false;
                    const after = if (step(m.s, &right, full, false)) |c| re.word(c, flags) else false;
                    success = (before != after) == condition;
                },
                .branch => |alt| try m.push(alt, pos),
                .save => |slot| try m.write(slot, pos),
                .reference => |n| if (m.backref(n, pos, flags, backwards)) |next| {
                    pos = next;
                } else {
                    success = false;
                },
                .named_ref => |name| {
                    for (m.program.groups, 0..) |g, i| {
                        if (m.slots[2 * i] == none or !text.eq(g, name)) continue;
                        if (m.backref(i, pos, flags, backwards)) |next| pos = next else success = false;
                        break;
                    }
                },
                .look => |look| {
                    const before = m.undo.items.len;
                    const found = (try m.run(look.start, pos, look.behind)) != null;
                    if (look.negative) m.restore(before);
                    success = found != look.negative;
                },
                .clear_count => |counter| try m.write(counter, 0),
                .repeat => |r| {
                    var count = m.slots[r.counter];
                    // There is no choice to undo within a forced stretch.
                    // Save the counter once, preserving the outer checkpoint.
                    // The next begin_iteration always writes its own position.
                    if (m.meter == null and !backwards) {
                        const before = count;
                        while (count < r.q.max and pos < m.s.len and r.mustConsume(m.s[pos])) {
                            try m.tick();
                            count += 1;
                            pos += 1;
                        }
                        if (before != count) try m.write(r.counter, count);
                    }
                    if (count >= r.q.max) {
                        pc = r.exit;
                    } else if (count >= r.q.min) {
                        if (r.q.greedy) try m.push(r.exit, pos) else {
                            try m.push(pc, pos);
                            pc = r.exit;
                        }
                    }
                },
                .begin_iteration => |r| {
                    try m.write(r.counter + 1, pos);
                    for (r.first_group * 2..r.end_group * 2) |i| try m.write(i, none);
                },
                .end_iteration => |r| {
                    const count = m.slots[r.counter];
                    if (count >= r.q.min and m.slots[r.counter + 1] == pos) success = false else try m.write(r.counter, count + 1);
                },
            }
            if (success) continue;
            if (m.choices.items.len == base) {
                m.restore(checkpoint);
                return null;
            }
            const choice = &m.choices.items[m.choices.items.len - 1];
            pos = choice.pos;
            pc = choice.pc;
            m.restore(choice.checkpoint);
            if (choice.stop != none and pos != choice.stop) {
                _ = step(m.s, &choice.pos, choice.full, !backwards);
            } else _ = m.choices.pop();
        }
        return pos;
    }
};

/// Returns pairs of byte offsets for the entire match and each capture.
/// An absent capture has both offsets set to none.
pub fn search(a: Allocator, program: *const re.Program, s: Name, start: usize, sticky: bool, meter: ?Meter) Error!?[]const usize {
    return searchWith(a, program, s, start, sticky, meter, &.{}, null);
}
pub fn searchWith(a: Allocator, program: *const re.Program, s: Name, start: usize, sticky: bool, meter: ?Meter, scratch: []usize, ascii: ?bool) Error!?[]const usize {
    if (start > s.len) return null;
    if (program.ordered) |nfa| return nfa.search(a, s, start, sticky, meter);
    const slots = if (program.slots <= scratch.len) scratch[0..program.slots] else try a.alloc(usize, program.slots);
    @memset(slots, none);
    var m = Matcher{ .a = a, .ascii = ascii, .program = program, .s = s, .slots = slots, .meter = meter, .leading = if (sticky) null else leadingRun(program.entry) };
    if (program.entry.requires_non_ascii and m.allAscii()) return null;
    defer m.undo.deinit(a);
    defer m.choices.deinit(a);
    const full = program.flags.full();
    var pos = start;
    if (full and pos > 0 and pos < s.len) {
        var i = pos;
        const next = text.read(s, &i);
        if (next >= 0xdc00 and next <= 0xdfff) {
            i = pos;
            const prev = previous(s, &i);
            if (prev >= 0xd800 and prev <= 0xdbff) pos = i;
        }
    }
    const scan = if (!sticky and !program.anchored and meter == null and (ascii orelse false) and s.len - pos >= 64)
        @import("pattern_first.zig").Filter.requiredByte(program)
    else
        null;
    while (true) {
        if (scan) |byte| pos = std.mem.findScalarPos(u8, s, pos, byte) orelse return null;
        if (try m.run(program.entry, pos, false)) |end| {
            slots[0] = pos;
            slots[1] = end;
            return slots[0 .. program.groups.len * 2];
        }
        pos = @max(pos, m.retry_after);
        if (sticky or program.anchored or pos == s.len) return null;
        _ = step(s, &pos, full, false);
    }
}

test "ordered choices, backtracking and empty iterations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { Name, Name, Name, Name }{
        .{ "(a*)*b", "aaabc", "", "aaab" },
        .{ "^(ab|a)+b$", "aab", "", "aab" },
        .{ "(?<=a(b+))c\\1", "abbcbb", "", "cbb" },
        .{ "a(?=b)c|b", "abc", "", "b" },
        .{ "[a-z]+?\\d{1,2}", "__test123", "", "test12" },
        .{ "\\b([A-Z]+)\\s+\\1\\b", "ABC abc", "i", "ABC abc" },
        .{ "([a-z]+)\\1", "cxyxyz", "", "xyxy" },
        .{ "[\\p{Letter}--[A-Z]]+", "Ahi!", "v", "hi" },
        .{ "[\\q{abc|ab}]c", "abc", "v", "abc" },
        .{ "(?<x>[^,]+),\\k<x>", "a,bc,bc", "", "bc,bc" },
        .{ "^(?:a*?b?)*?c", "abc", "", "abc" },
    };
    for (cases) |c| {
        const program = try re.compile(a, c[0], c[2]);
        const result = (try search(a, program, c[1], 0, false, null)) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(c[3], c[1][result[0]..result[1]]);
    }
    const rep = try re.compile(a, "(z)((a+)?(b+)?(c))*", "");
    const captures = (try search(a, rep, "zaacbbbcac", 0, false, null)).?;
    try std.testing.expectEqual(none, captures[8]);
}

test "forced characters keep every capture and stop at ambiguous alternatives" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const charge = struct {
        fn check(ptr: *anyopaque, _: usize) error{ExecutionLimit}!void {
            const calls: *usize = @ptrCast(@alignCast(ptr));
            calls.* += 1;
        }
    }.check;
    var calls: usize = 0;
    const meter = Meter{ .engine = &calls, .charge = charge };
    const cases = [_]struct { Name, Name, Name }{
        .{ "^((?:.|\\n(?!x))+?)\\n(x)", "", @as([512]u8, @splat('a')) ++ "\nb\nx" },
        .{ "^((?:.|\\n(?!x)){2,5}?)\\nx", "", "12345\nx" },
        .{ "^((?:.|\\n(?!x)){2,5}?)\\nx", "", "123456\nx" },
        .{ "(a+?)ba\\1", "", "aaabaaaa" },
        .{ "((?:.|bc)+)d", "", "abcdbcd" },
        .{ "((?:a|aX)+?)bc", "", "aaaaXbc" },
        .{ "((?:a|b(c))+?)d", "", "abcaad" },
        .{ "(?:a|bc)*?a", "", "abca" },
        .{ "((?:.|x+)*?)!", "u", "abcdéxx!" },
        .{ "(?<=((?:a|bc)+?)x)y", "", "abcbaxy" },
        .{ "(?:a|[\\q{aa|}])*?b", "v", "aaab" },
        .{ "(?:(?:a|b)+?c)+?d|b", "", "aaacbbcad" },
    };
    for (cases) |c| {
        const program = try re.compile(a, c[0], c[1]);
        const reference = try search(a, program, c[2], 0, false, meter);
        const fast = try search(a, program, c[2], 0, false, null);
        if (reference) |offsets| {
            try std.testing.expectEqualSlices(usize, offsets, fast orelse return error.MissingMatch);
        } else try std.testing.expect(fast == null);
    }
    try std.testing.expect(calls != 0);
    const program = try re.compile(a, "(?:.|\\n(?!x))+?\\nx", "");
    const r = program.entry.next.?.action.repeat;
    try std.testing.expect(r.mustConsume('a'));
    try std.testing.expect(!r.mustConsume('\n') and !r.mustConsume('\r') and !r.mustConsume(0xc2));
}

test "an unanchored singleton prefix advances only the search cursor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const program = try re.compile(a, "(ab)|(a(?=cd))", "");
    const subject = "aa" ++ @as([64]u8, @splat('z')) ++ "acd";
    try std.testing.expect(!@import("jit_pattern.zig").quickRejects(program, subject, 3));
    const hits = (try searchWith(a, program, subject, 1, false, null, &.{}, true)).?;
    try std.testing.expectEqualSlices(usize, &.{ 66, 67, none, none, 66, 67 }, hits);
    try std.testing.expectEqual('a', program.cache.start_byte.?);
    try std.testing.expect(!@import("jit_pattern.zig").quickRejects(program, subject, 3));
    try std.testing.expect(try searchWith(a, program, subject, 1, true, null, &.{}, true) == null);
    const nullable = try re.compile(a, "a?|b", "");
    const empty = (try searchWith(a, nullable, subject, 3, false, null, &.{}, true)).?;
    try std.testing.expectEqualSlices(usize, &.{ 3, 3 }, empty);
}
