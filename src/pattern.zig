//! ECMAScript regular expression compiler. A fragment is a linked list of
//! instructions with one unpatched exit. Alternation and repetition add
//! explicit backtracking points. Lookbehind reverses each sequence at
//! compile time, preserving the original left-to-right capture numbering.
const std = @import("std");
const text = @import("text.zig");
const unicode = @import("unicode.zig");
const eq = text.eq;
const Allocator = std.mem.Allocator;
const Name = []const u8;
const Names = std.ArrayList(Name);
const linear = @import("pattern_linear.zig");
pub const Error = error{ OutOfMemory, InvalidPattern, UnterminatedGroup, NegatedStringSet, NonLinear };
const bad = error.InvalidPattern;
pub const none = std.math.maxInt(usize);
pub const Flags = struct {
    indices: bool = false,
    global: bool = false,
    ignore: bool = false,
    linear_time: bool = false,
    multi: bool = false,
    dot_all: bool = false,
    unicode: bool = false,
    sets: bool = false,
    sticky: bool = false,

    pub fn parse(s: Name) Error!Flags {
        return parseWith(s, false);
    }
    fn parseWith(s: Name, enabled: bool) Error!Flags {
        var result = Flags{};
        for (s, 0..) |c, i| {
            if (std.mem.findScalar(u8, s[0..i], c) != null) return bad;
            switch (c) {
                'd' => result.indices = true,
                'g' => result.global = true,
                'i' => result.ignore = true,
                'l' => if (enabled) {
                    result.linear_time = true;
                } else return bad,
                'm' => result.multi = true,
                's' => result.dot_all = true,
                'u' => result.unicode = true,
                'v' => result.sets = true,
                'y' => result.sticky = true,
                else => return bad,
            }
        }
        if (result.unicode and result.sets) return bad;
        return result;
    }
    pub fn full(f: Flags) bool {
        return f.unicode or f.sets;
    }
};

pub fn word(c: u21, flags: Flags) bool {
    if (c < 128) return c == '_' or std.ascii.isAlphanumeric(@intCast(c));
    if (flags.ignore and flags.full()) return unicode.simpleFold(c, true) < 128;
    return false;
}

const Range = struct { lo: u21, hi: u21 };
const Set = struct {
    parts: []const Test,
    op: enum { either, both, subtract },
    words: []const Name = &.{},
    may_contain_strings: bool = false,
};

pub const Test = struct {
    invert: bool = false,
    value: union(enum) {
        dot,
        digit,
        word,
        space,
        range: Range,
        property: unicode.RegexProperty,
        set: *const Set,
    },
    fn char(c: u21) Test {
        return .{ .value = .{ .range = .{ .lo = c, .hi = c } } };
    }
    fn acceptsEmpty(t: Test) bool {
        // A Unicode set may include an empty string alternative.
        for (t.strings()) |part| if (part.len == 0) return true;
        return false;
    }
    fn single(t: Test) ?u21 {
        if (t.value == .range and t.value.range.lo == t.value.range.hi and !t.invert) return t.value.range.lo;
        return null;
    }
    pub fn strings(t: Test) []const Name {
        return if (t.value == .set) t.value.set.words else &.{};
    }
    fn mayContainStrings(t: Test) bool {
        return t.value == .set and t.value.set.may_contain_strings;
    }
    // Conservative proof for using an ASCII mask on a mixed subject.
    // Case folding can introduce non-ASCII equivalents such as U+017F.
    pub fn asciiOnly(t: Test, flags: Flags) bool {
        if (flags.ignore or t.invert) return false;
        return switch (t.value) {
            .digit, .word => true,
            .range => |r| r.hi < 128,
            .set => |set| blk: {
                if (set.op != .either or set.words.len != 0 or set.parts.len > 128) return false;
                for (set.parts) |part| if (part.invert or part.value != .range or part.value.range.hi >= 128) return false;
                break :blk true;
            },
            else => false,
        };
    }

    fn requiresNonAscii(t: Test, flags: Flags) bool {
        if (flags.ignore or t.strings().len != 0) return false;
        if (t.value == .range) {
            const r = t.value.range;
            return if (t.invert) r.lo == 0 and r.hi >= 127 else r.lo >= 128;
        }
        if (t.value != .set) return false;
        // Check plain ranges only. A property escape or nested set may
        // need more work than a quick filter is worth.
        const set = t.value.set;
        if (set.op != .either) return false;
        if (t.invert) {
            for (set.parts) |part| if (!part.invert and part.value == .range and part.value.range.lo == 0 and part.value.range.hi >= 127) return true;
            return false;
        }
        for (set.parts) |part| if (part.value != .range or !part.requiresNonAscii(flags)) return false;
        return true;
    }
    pub fn matches(t: Test, c: u21, flags: Flags) bool {
        const yes = switch (t.value) {
            .dot => flags.dot_all or !text.isLine(c),
            .digit => c >= '0' and c <= '9',
            .space => text.isSpace(c),
            .word => word(c, flags),
            .range => |r| blk: {
                if (r.lo <= c and c <= r.hi) break :blk true;
                if (!flags.ignore) break :blk false;
                // Both sides fit in ASCII. Extra Unicode equivalents of K
                // and S cannot be members of this range.
                if (c < 128 and r.hi < 128) {
                    const alt = c ^ 0x20;
                    break :blk std.ascii.isAlphabetic(@intCast(c)) and r.lo <= alt and alt <= r.hi;
                }
                if (r.lo == r.hi) break :blk unicode.simpleFold(c, flags.full()) == unicode.simpleFold(r.lo, flags.full());
                var buf: [8]u21 = undefined;
                for (unicode.equivalents(c, flags.full(), &buf)) |alt| if (r.lo <= alt and alt <= r.hi) break :blk true;
                break :blk false;
            },
            .property => |p| blk: {
                if (!flags.ignore) break :blk p.matches(c);
                var buf: [8]u21 = undefined;
                // u complements a property before folding, v after folding.
                const before = t.invert and !flags.sets;
                for (unicode.equivalents(c, true, &buf)) |alt| if (p.matches(alt) != before) break :blk !before;
                break :blk before;
            },
            .set => |set| blk: {
                for (set.parts, 0..) |part, i| {
                    const hit = part.matches(c, flags);
                    switch (set.op) {
                        .either => if (hit) break :blk true,
                        .both => if (!hit) break :blk false,
                        .subtract => if (hit != (i == 0)) break :blk false,
                    }
                }
                break :blk set.op != .either;
            },
        };
        return yes != t.invert;
    }
};

pub const Quantifier = struct { min: usize, max: usize, greedy: bool = true };
pub const Repetition = struct {
    q: Quantifier,
    nullable: bool,
    counter: usize,
    first_group: usize,
    end_group: usize,
    first_look: usize,
    end_look: usize,
    exit: *Instruction,
    forced: [2]u64 = .{ 0, 0 },

    pub inline fn mustConsume(r: *const Repetition, byte: u8) bool {
        return byte < 128 and (r.forced[byte >> 6] >> @truncate(byte)) & 1 != 0;
    }
};

pub const Instruction = struct {
    next: ?*Instruction = null,
    flags: Flags,
    action: Action,
    requires_non_ascii: bool = false,
    const Action = union(enum) {
        pass,
        test_char: Test,
        start,
        end,
        buffer_start,
        buffer_end,
        final_line,
        boundary: bool,
        save: usize,
        reference: usize,
        named_ref: Name,
        branch: *Instruction,
        look: struct { start: *Instruction, behind: bool, negative: bool, index: usize },
        clear_count: usize,
        repeat: *const Repetition,
        begin_iteration: *const Repetition,
        end_iteration: *const Repetition,
        run: struct { test_char: Test, quant: Quantifier },
    };
};

const Fragment = struct {
    head: *Instruction,
    tail: *Instruction,
    high: bool = false,
    nullable: bool = true,
    // Every successful forward path must encounter the start of the
    // subject. A lookbehind may walk back to it from any later position.
    anchored: bool = false,

    fn chain(first: Fragment, second: Fragment) Fragment {
        first.tail.next = second.head;
        return .{ .head = first.head, .tail = second.tail, .high = first.high or second.high, .nullable = first.nullable and second.nullable, .anchored = first.anchored or second.anchored };
    }
};
pub const Program = struct {
    cache: *@import("jit_pattern.zig").Cache,
    source: Name,
    options: Name,
    flags: Flags,
    entry: *const Instruction,
    anchored: bool = false,
    groups: []const Name,
    slots: usize,
    ordered: ?*const linear.Program = null,
};

pub fn compile(a: Allocator, pattern: Name, options: Name) Error!*const Program {
    return compileWith(a, pattern, options, .{});
}
pub fn compileWith(a: Allocator, pattern: Name, options: Name, dialect: @import("lexer.zig").Dialect) Error!*const Program {
    const flags = try Flags.parseWith(options, dialect.linear_regexp);
    if (flags.linear_time and (flags.full() or flags.ignore or flags.indices)) return error.NonLinear;
    var p = Parser{ .a = a, .flags = flags, .s = pattern };
    // Decimal escapes can reference a group declared later in the pattern.
    var i: usize = 0;
    var nest: usize = 0;
    while (i < pattern.len) : (i += 1) switch (pattern[i]) {
        '\\' => i += 1,
        '[' => if (nest == 0 or flags.sets) {
            nest += 1;
        },
        ']' => nest -|= 1,
        '(' => if (nest == 0) {
            const rest = pattern[i + 1 ..];
            if (rest.len == 0 or rest[0] != '?') p.total += 1 else if (rest.len > 2 and rest[1] == '<' and rest[2] != '=' and rest[2] != '!') {
                p.total += 1;
                p.named = true;
            }
        },
        else => {},
    };
    if (p.total > 65535) return bad;
    p.slots = (p.total + 1) * 2;
    try p.groups.append(a, "");
    const code = try p.expression(false);
    if (p.i != pattern.len or p.total + 1 != p.groups.items.len) return bad;
    for (p.references.items) |name| {
        for (p.groups.items) |g| if (eq(g, name)) break else {} else return bad;
    }
    for (p.repetitions.items) |entry| {
        entry.rep.forced = @import("pattern_first.zig").forcedBytes(entry.body, entry.rep);
    }
    const program = try a.create(Program);
    const cache = try a.create(@import("jit_pattern.zig").Cache);
    cache.* = .{};
    program.* = .{ .cache = cache, .source = pattern, .options = options, .flags = flags, .entry = code.head, .anchored = code.anchored, .groups = p.groups.items, .slots = p.slots };
    if (flags.linear_time) program.ordered = try linear.compile(a, program, p.looks.items, dialect.linear_captures);
    return program;
}

const Parser = struct {
    a: Allocator,
    s: Name,
    flags: Flags,
    i: usize = 0,
    depth: usize = 0,
    class_depth: usize = 0,
    total: usize = 0,
    named: bool = false,
    slots: usize = 0,
    groups: Names = .empty,
    references: Names = .empty,
    seen: Names = .empty,
    looks: std.ArrayList(linear.Look) = .empty,
    repetitions: std.ArrayList(struct { rep: *Repetition, body: *Instruction }) = .empty,

    fn peek(p: *const Parser) u8 {
        return if (p.i < p.s.len) p.s[p.i] else 0;
    }
    fn take(p: *Parser, ch: u8) bool {
        if (p.i == p.s.len or p.s[p.i] != ch) return false;
        p.i += 1;
        return true;
    }
    fn starts(p: *const Parser, word_: Name) bool {
        return std.mem.startsWith(u8, p.s[p.i..], word_);
    }
    fn inst(p: *Parser, action: Instruction.Action) Error!Fragment {
        const i = try p.a.create(Instruction);
        i.* = .{ .flags = p.flags, .action = action };
        return .{ .head = i, .tail = i, .nullable = action != .test_char or action.test_char.acceptsEmpty(), .anchored = action == .buffer_start or (action == .start and !p.flags.multi), .high = switch (action) {
            .test_char => |t| t.requiresNonAscii(p.flags),
            .look => |look| !look.negative and look.start.requires_non_ascii,
            else => false,
        } };
    }
    fn point(p: *Parser) u21 {
        return if (p.flags.full()) text.codePoint(p.s, &p.i) else text.read(p.s, &p.i);
    }
    fn number(p: *Parser) usize {
        var n: usize = 0;
        while (std.ascii.isDigit(p.peek())) : (p.i += 1) n = n *| 10 +| (p.peek() - '0');
        return n;
    }

    // In (?:.|b?z) the first arm already tries the continuation after
    // a lone z. Retrying that same position through b? can multiply the
    // work at each repetition. Both arms must leave identical captures.
    // Check the fragments before linking them to the shared continuation.
    fn pruneEmptyRun(earlier: Fragment, later: Fragment) void {
        if (earlier.head != earlier.tail or earlier.head.action != .test_char) return;
        if (later.head.next != later.tail) return;
        const run = if (later.head.action == .run) later.head else later.tail;
        const fixed = if (run == later.head) later.tail else later.head;
        if (run.action != .run or fixed.action != .test_char) return;
        const q = &run.action.run.quant;
        if (q.min != 0 or q.max == 0) return;
        const first = earlier.head.action.test_char;
        const cp = fixed.action.test_char.single() orelse return;
        if (first.strings().len != 0 or !first.matches(cp, earlier.head.flags)) return;
        // Scoped modifiers can give the two arms different case rules.
        if (fixed.flags.ignore) {
            var buf: [8]u21 = undefined;
            for (unicode.equivalents(cp, fixed.flags.full(), &buf)) |alt| {
                if (!first.matches(alt, earlier.head.flags)) return;
            }
        }
        q.min = 1;
    }

    fn expression(p: *Parser, backwards: bool) Error!Fragment {
        if (p.depth >= 640) return bad;
        p.depth += 1;
        defer p.depth -= 1;
        const base = p.seen.items.len;
        var branches: std.ArrayList(Fragment) = .empty;
        var names: Names = .empty;
        while (true) {
            var current: ?Fragment = null;
            while (p.i < p.s.len and p.peek() != '|' and p.peek() != ')') {
                const part = try p.term(backwards);
                current = if (current) |seq| if (backwards) part.chain(seq) else seq.chain(part) else part;
            }
            const sequence = current orelse try p.inst(.pass);
            sequence.head.requires_non_ascii = sequence.high;
            try branches.append(p.a, sequence);
            if (!p.take('|')) break;
            try names.appendSlice(p.a, p.seen.items[base..]);
            p.seen.shrinkRetainingCapacity(base);
        }
        try p.seen.appendSlice(p.a, names.items);
        var j = branches.items.len - 1;
        if (j == 0) return branches.items[0];
        for (branches.items[0..j], branches.items[1..]) |left, right| pruneEmptyRun(left, right);
        const join = try p.inst(.pass);
        var head = branches.items[j].chain(join);
        while (j > 0) {
            j -= 1;
            const branch = try p.inst(.{ .branch = head.head });
            const nullable = head.nullable or branches.items[j].nullable;
            const all_high = head.high and branches.items[j].high;
            const anchored = head.anchored and branches.items[j].anchored;
            head = branch.chain(branches.items[j]).chain(join);
            head.nullable = nullable;
            head.anchored = anchored;
            head.high = all_high;
            head.head.requires_non_ascii = all_high;
        }
        return head;
    }

    fn quantifier(p: *Parser) Error!?Quantifier {
        if (p.take('*')) return .{ .min = 0, .max = none };
        if (p.take('+')) return .{ .min = 1, .max = none };
        if (p.take('?')) return .{ .min = 0, .max = 1 };
        const pos = p.i;
        if (!p.take('{')) return null;
        if (std.ascii.isDigit(p.peek())) {
            const lo = p.number();
            const hi = if (p.take(',')) if (std.ascii.isDigit(p.peek())) p.number() else none else lo;
            if (p.take('}')) {
                if (lo > hi) return bad;
                return .{ .min = lo, .max = hi };
            }
        }
        if (p.flags.full()) return bad;
        p.i = pos;
        return null;
    }

    fn term(p: *Parser, backwards: bool) Error!Fragment {
        const start = p.groups.items.len;
        const first_look = p.looks.items.len;
        var allow = true;
        if (try p.quantifier() != null) return bad;
        const f = switch (p.peek()) {
            '^', '$' => blk: {
                allow = false;
                p.i += 1;
                break :blk try p.inst(if (p.s[p.i - 1] == '^') .start else .end);
            },
            '(' => try p.group(backwards, &allow),
            '[' => try p.inst(.{ .test_char = try p.class() }),
            '.' => blk: {
                p.i += 1;
                break :blk try p.inst(.{ .test_char = .{ .value = .dot } });
            },
            '\\' => blk: {
                p.i += 1;
                if (p.flags.full() and (p.take('A') or p.take('z') or p.take('Z'))) {
                    allow = false;
                    break :blk try p.inst(switch (p.s[p.i - 1]) {
                        'A' => .buffer_start,
                        'z' => .buffer_end,
                        else => .final_line,
                    });
                }
                if (p.take('b') or p.take('B')) {
                    allow = false;
                    break :blk try p.inst(.{ .boundary = p.s[p.i - 1] == 'b' });
                }
                if (p.peek() >= '1' and p.peek() <= '9') {
                    const at = p.i;
                    const ref = p.number();
                    if (ref <= p.total) break :blk try p.inst(.{ .reference = ref });
                    if (p.flags.full()) return bad;
                    p.i = at;
                }
                if ((p.flags.full() or p.named) and p.take('k')) {
                    if (!p.take('<')) return bad;
                    const name = try p.groupName();
                    try p.references.append(p.a, name);
                    break :blk try p.inst(.{ .named_ref = name });
                }
                break :blk try p.inst(.{ .test_char = try p.escape(false) });
            },
            else => blk: {
                if (p.flags.full() and (p.peek() == ']' or p.peek() == '}')) return bad;
                break :blk try p.inst(.{ .test_char = Test.char(p.point()) });
            },
        };
        var q = (try p.quantifier()) orelse return f;
        if (!allow) return bad;
        q.greedy = !p.take('?');
        if (p.flags.linear_time and (q.min > 16 or (q.max != none and q.max > 16))) return error.NonLinear;
        if (!p.flags.linear_time and f.head == f.tail and f.head.action == .test_char and q.greedy and f.head.action.test_char.strings().len == 0) {
            const matcher = f.head.action.test_char;
            f.head.action = .{ .run = .{ .test_char = matcher, .quant = q } };
            const mandatory = f.high and q.min != 0;
            f.head.requires_non_ascii = mandatory;
            return .{ .head = f.head, .tail = f.tail, .high = mandatory, .nullable = q.min == 0 };
        }
        // An optional consuming atom is an ordered choice with the
        // empty path. Nested repetitions already clear their own
        // captures before the next iteration.
        if (!p.flags.linear_time and q.max <= 1) {
            if (q.max == 0) return p.inst(.pass);
            if (q.min == 1) return f;
            if (!f.nullable) {
                const join = try p.inst(.pass);
                f.head.requires_non_ascii = f.high;
                _ = f.chain(join);
                const choice = try p.inst(.{ .branch = if (q.greedy) join.head else f.head });
                choice.tail.next = if (q.greedy) f.head else join.head;
                return .{ .head = choice.head, .tail = join.tail };
            }
        }
        const exit = try p.inst(.pass);
        const rep = try p.a.create(Repetition);
        rep.* = .{ .q = q, .nullable = f.nullable, .counter = p.slots, .first_group = start, .end_group = p.groups.items.len, .first_look = first_look, .end_look = p.looks.items.len, .exit = exit.head };
        if (!p.flags.linear_time and !backwards and start == p.groups.items.len and q.max > 1 and
            (f.head.action == .branch or f.head.action == .test_char))
        {
            try p.repetitions.append(p.a, .{ .rep = rep, .body = f.head });
        }
        p.slots += 2;
        const init = try p.inst(.{ .clear_count = rep.counter });
        const check = try p.inst(.{ .repeat = rep });
        const begin = try p.inst(.{ .begin_iteration = rep });
        const end = try p.inst(.{ .end_iteration = rep });
        _ = init.chain(check).chain(begin).chain(f).chain(end).chain(check);
        return .{ .head = init.head, .tail = exit.tail, .high = f.high and q.min != 0, .nullable = q.min == 0 or f.nullable, .anchored = f.anchored and q.min != 0 };
    }

    fn group(p: *Parser, backwards: bool, allow: *bool) Error!Fragment {
        p.i += 1;
        const saved = p.flags;
        defer p.flags = saved;
        var capture = true;
        var name: Name = "";
        if (p.take('?')) {
            const behind = p.take('<');
            if (p.take('=') or p.take('!')) {
                const negative = p.s[p.i - 1] == '!';
                allow.* = !behind and !p.flags.full();
                const start = p.groups.items.len;
                const first_look = p.looks.items.len;
                const sub = try p.expression(behind);
                if (!p.take(')')) return error.UnterminatedGroup;
                const index = p.looks.items.len;
                if (p.flags.linear_time) try p.looks.append(p.a, .{
                    .head = sub.head,
                    .first_group = start,
                    .end_group = p.groups.items.len,
                    .first_look = first_look,
                    .behind = behind,
                    .negative = negative,
                });
                var look = try p.inst(.{ .look = .{ .start = sub.head, .behind = behind, .negative = negative, .index = index } });
                look.anchored = !negative and !behind and sub.anchored;
                return look;
            }
            if (behind) {
                name = try p.groupName();
                for (p.seen.items) |prior| if (eq(prior, name)) return bad;
                try p.seen.append(p.a, name);
            } else {
                capture = false;
                if (!p.take(':')) {
                    var add = true;
                    var seen: [128]bool = @splat(false);
                    var changed = false;
                    while (!p.take(':')) {
                        if (add and p.take('-')) {
                            add = false;
                            continue;
                        }
                        const c = p.peek();
                        if (c >= 128 or seen[c]) return bad;
                        switch (c) {
                            'i' => if (p.flags.linear_time and add) return error.NonLinear else {
                                p.flags.ignore = add;
                            },
                            'm' => p.flags.multi = add,
                            's' => p.flags.dot_all = add,
                            else => return bad,
                        }
                        seen[c] = true;
                        changed = true;
                        p.i += 1;
                    }
                    if (!changed) return bad;
                }
            }
        }
        const index = p.groups.items.len;
        if (capture) try p.groups.append(p.a, name);
        const body = try p.expression(backwards);
        if (!p.take(')')) return error.UnterminatedGroup;
        if (!capture) return body;
        const open = try p.inst(.{ .save = index * 2 + @as(usize, @intFromBool(backwards)) });
        const close = try p.inst(.{ .save = index * 2 + @as(usize, @intFromBool(!backwards)) });
        return open.chain(body).chain(close);
    }

    fn groupName(p: *Parser) Error!Name {
        var name: text.Bytes = .empty;
        while (p.i < p.s.len and p.peek() != '>') {
            const c = if (p.take('\\')) blk: {
                if (!p.take('u')) return bad;
                break :blk try p.unicodeEscape(true);
            } else text.codePoint(p.s, &p.i);
            if (c != '_' and c != '$') {
                if (name.items.len == 0) {
                    if (!unicode.has(c, .ID_Start)) return bad;
                } else if (c != 0x200c and c != 0x200d and !unicode.has(c, .ID_Continue)) return bad;
            }
            try text.append(&name, p.a, c);
        }
        if (!p.take('>') or name.items.len == 0) return bad;
        return name.items;
    }

    fn hex(p: *Parser, digits: usize) ?u21 {
        if (p.i + digits > p.s.len) return null;
        var n: u21 = 0;
        for (p.s[p.i..][0..digits]) |c| {
            const d = text.digit(c);
            if (d >= 16) return null;
            n = n * 16 + d;
        }
        p.i += digits;
        return n;
    }
    fn unicodeEscape(p: *Parser, full: bool) Error!u21 {
        if (full and p.take('{')) {
            const start = p.i;
            var cp: u32 = 0;
            while (text.digit(p.peek()) < 16) : (p.i += 1) {
                cp = cp * 16 + text.digit(p.peek());
                if (cp > 0x10ffff) return bad;
            }
            if (p.i == start or !p.take('}')) return bad;
            return @intCast(cp);
        }
        const first = p.hex(4) orelse return if (full) bad else 'u';
        if (full and first >= 0xd800 and first <= 0xdbff and p.starts("\\u")) {
            const pos = p.i;
            p.i += 2;
            if (p.hex(4)) |tail| {
                if (tail >= 0xdc00 and tail <= 0xdfff) return 0x10000 + ((first - 0xd800) << 10) + (tail - 0xdc00);
            }
            p.i = pos;
        }
        return first;
    }

    fn escape(p: *Parser, in_class: bool) Error!Test {
        if (p.i == p.s.len) return bad;
        const c = p.peek();
        p.i += 1;
        const invert = std.ascii.isUpper(c);
        const full = p.flags.full();
        switch (c) {
            'w', 'W' => return .{ .invert = invert, .value = .word },
            's', 'S' => return .{ .invert = invert, .value = .space },
            'd', 'D' => return .{ .invert = invert, .value = .digit },
            'p', 'P' => if (full) {
                if (!p.take('{')) return bad;
                const start = p.i;
                while (p.i < p.s.len and p.peek() != '}') p.i += 1;
                const key = p.s[start..p.i];
                if (!p.take('}')) return bad;
                if (unicode.regexProperty(key)) |prop| return .{ .invert = invert, .value = .{ .property = prop } };
                if (p.flags.sets and !invert) return p.emoji(key);
                return bad;
            },
            'b' => return Test.char(8),
            't' => return Test.char(9),
            'n' => return Test.char(10),
            'v' => return Test.char(11),
            'f' => return Test.char(12),
            'r' => return Test.char(13),
            'c' => {
                const next = p.peek();
                if (std.ascii.isAlphabetic(next) or (!full and in_class and (std.ascii.isDigit(next) or next == '_'))) {
                    p.i += 1;
                    return Test.char(next % 32);
                }
                if (full) return bad;
                p.i -= 1;
                return Test.char('\\');
            },
            'u' => return Test.char(try p.unicodeEscape(full)),
            'x' => {
                if (p.hex(2)) |cp| return Test.char(cp);
                if (full) return bad;
            },
            '0'...'9' => {
                if (c == '0' and !std.ascii.isDigit(p.peek())) return Test.char(0);
                if (full) return bad;
                if (c <= '7') {
                    var num: u21 = c - '0';
                    var left: u8 = if (c <= '3') 2 else 1;
                    while (left != 0 and p.peek() >= '0' and p.peek() <= '7') : (left -= 1) {
                        num = num * 8 + (p.peek() - '0');
                        p.i += 1;
                    }
                    return Test.char(num);
                }
            },
            'q' => if (in_class and p.flags.sets) return p.quotedStrings(),
            'k' => if (p.named) return bad,
            else => {},
        }
        if (full and std.mem.findScalar(u8, "^$\\.*+?()[]{}|/", c) == null and
            !(in_class and (c == '-' or (p.flags.sets and std.mem.findScalar(u8, "!#%&,:;<=>@`~", c) != null)))) return bad;
        p.i -= 1;
        return Test.char(p.point());
    }

    fn classAtom(p: *Parser) Error!Test {
        if (p.take('\\')) return p.escape(true);
        if (p.flags.sets) {
            if (p.peek() == '[') return p.class();
            if (std.mem.findScalar(u8, "(){}/-|", p.peek()) != null) return bad;
            if (p.i + 1 < p.s.len and p.s[p.i] == p.s[p.i + 1] and std.mem.findScalar(u8, "!#$%&*+,.:;<=>?@^`~", p.peek()) != null) return bad;
        }
        return Test.char(p.point());
    }

    fn longer(_: void, a: Name, b: Name) bool {
        return a.len > b.len;
    }

    fn makeSet(p: *Parser, parts: []const Test, op: @FieldType(Set, "op"), words: []Name, strings: bool, invert: bool) Error!Test {
        if (invert and strings) return error.NegatedStringSet;
        const set = try p.a.create(Set);
        std.mem.sort(Name, words, {}, longer);
        set.* = .{ .parts = parts, .op = op, .words = words, .may_contain_strings = strings };
        return .{ .value = .{ .set = set }, .invert = invert };
    }

    fn class(p: *Parser) Error!Test {
        if (p.class_depth >= 160) return bad;
        p.class_depth += 1;
        defer p.class_depth -= 1;
        p.i += 1;
        const invert = p.take('^');
        var parts: std.ArrayList(Test) = .empty;
        var op: @FieldType(Set, "op") = .either;
        var any_range = false;
        var words: Names = .empty;
        var strings = false;
        while (!p.take(']')) {
            if (p.i == p.s.len) return bad;
            if (p.flags.sets and parts.items.len > 0) {
                if (p.starts("--") or p.starts("&&")) {
                    const new_op: @FieldType(Set, "op") = if (p.peek() == '-') .subtract else .both;
                    if (any_range or (parts.items.len > 1 and op != new_op) or p.starts("&&&")) return bad;
                    op = new_op;
                    p.i += 2;
                    if (p.i == p.s.len or p.peek() == ']') return bad;
                } else if (op != .either) return bad;
            }
            var part = try p.classAtom();
            if (p.peek() == '-' and p.i + 1 < p.s.len and p.s[p.i + 1] != ']' and !(p.flags.sets and p.starts("--"))) {
                if (op != .either) return bad;
                any_range = true;
                p.i += 1;
                const other = try p.classAtom();
                if (part.single() != null and other.single() != null) {
                    const lo = part.single().?;
                    const hi = other.single().?;
                    if (hi < lo) return bad;
                    part = .{ .value = .{ .range = .{ .lo = lo, .hi = hi } } };
                } else if (p.flags.full()) return bad else {
                    try parts.append(p.a, part);
                    try parts.append(p.a, Test.char('-'));
                    part = other;
                }
            }
            if (op == .either) {
                strings = strings or part.mayContainStrings();
                try words.appendSlice(p.a, part.strings());
            } else {
                if (op == .both) strings = strings and part.mayContainStrings();
                var n: usize = 0;
                for (words.items) |w| {
                    const hit = for (part.strings()) |test_word| {
                        if (eq(test_word, w)) break true;
                    } else false;
                    if (hit == (op == .both)) {
                        words.items[n] = w;
                        n += 1;
                    }
                }
                words.shrinkRetainingCapacity(n);
            }
            try parts.append(p.a, part);
        }
        return p.makeSet(parts.items, op, words.items, strings, invert);
    }

    fn quotedStrings(p: *Parser) Error!Test {
        if (!p.take('{')) return bad;
        var parts: std.ArrayList(Test) = .empty;
        var words: Names = .empty;
        var has_strings = false;
        while (true) {
            var impossible = false;
            var word_: text.Bytes = .empty;
            var count: usize = 0;
            var cp: u21 = 0;
            while (p.i < p.s.len and p.peek() != '|' and p.peek() != '}') {
                if (p.peek() == '[' or p.peek() == ']' or p.starts("\\q")) return bad;
                const atom = try p.classAtom();
                const next = atom.single() orelse return bad;
                // The grammar combines adjacent fixed-width escapes, but
                // braced escapes name separate code points. A lead followed
                // by a trail can never occur as two points in Unicode mode.
                if (cp >= 0xd800 and cp <= 0xdbff and next >= 0xdc00 and next <= 0xdfff) impossible = true;
                cp = next;
                count += 1;
                try text.append(&word_, p.a, if (p.flags.ignore) unicode.simpleFold(cp, true) else cp);
            }
            if (count == 1) try parts.append(p.a, Test.char(cp)) else {
                has_strings = true;
                if (!impossible) try words.append(p.a, word_.items);
            }
            if (!p.take('|')) break;
        }
        if (!p.take('}')) return bad;
        return p.makeSet(parts.items, .either, words.items, has_strings, false);
    }

    fn emoji(p: *Parser, key: Name) Error!Test {
        var parts: std.ArrayList(Test) = .empty;
        var words: Names = .empty;
        const all = eq(key, "RGI_Emoji");
        var lines = std.mem.tokenizeScalar(u8, @embedFile("unicode/emoji.bin"), '\n');
        while (lines.next()) |line| {
            const semi = std.mem.findScalar(u8, line, ';').?;
            if (!all and !eq(key, line[0..semi])) continue;
            const points = line[semi + 1 ..];
            if (std.mem.find(u8, points, "..")) |at| {
                const lo = std.fmt.parseInt(u21, points[0..at], 16) catch unreachable;
                const hi = std.fmt.parseInt(u21, points[at + 2 ..], 16) catch unreachable;
                try parts.append(p.a, .{ .value = .{ .range = .{ .lo = lo, .hi = hi } } });
            } else if (std.mem.findScalar(u8, points, ' ') == null) {
                try parts.append(p.a, Test.char(std.fmt.parseInt(u21, points, 16) catch unreachable));
            } else {
                var word_: text.Bytes = .empty;
                var codes = std.mem.tokenizeScalar(u8, points, ' ');
                while (codes.next()) |code| try text.append(&word_, p.a, std.fmt.parseInt(u21, code, 16) catch unreachable);
                try words.append(p.a, word_.items);
            }
        }
        if (parts.items.len == 0 and words.items.len == 0) return bad;
        return p.makeSet(parts.items, .either, words.items, true, false);
    }
};

test "regular expression syntax and flags" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try compile(a, "(?<word>\\p{Letter}+)-\\k<word>", "iu");
    _ = try compile(a, "[\\p{ASCII}&&\\p{Letter}]", "v");
    _ = try compile(a, "[\\q{ab|cd}]", "v");
    _ = try compile(a, "[a-z]+(?<!yz)(?=a)$", "g");
    try std.testing.expectError(error.NegatedStringSet, compile(a, "[^\\q{a|abc}]", "v"));
    try std.testing.expectError(bad, compile(a, "[z-a]", ""));
    try std.testing.expectError(bad, compile(a, "a{3,1}", ""));
    try std.testing.expectError(bad, compile(a, "\\1", "u"));
    try std.testing.expectError(bad, compile(a, "(?<x>.)+(?<x>.)", ""));
    try std.testing.expectError(bad, compile(a, "a", "uv"));
}

test "ASCII range tests agree with the case folding tables" {
    for ([_]bool{ false, true }) |full| {
        const flags = Flags{ .ignore = true, .unicode = full };
        for (0..128) |i| {
            const c: u21 = @intCast(i);
            var buf: [8]u21 = undefined;
            const alts = unicode.equivalents(c, full, &buf);
            for ([_]Range{
                .{ .lo = 'a', .hi = 'z' },
                .{ .lo = 'K', .hi = 'K' },
                .{ .lo = 'S', .hi = '[' },
                .{ .lo = 0, .hi = '@' },
                .{ .lo = 'z', .hi = 127 },
            }) |r| {
                const yes = for (alts) |alt| {
                    if (r.lo <= alt and alt <= r.hi) break true;
                } else false;
                var t = Test{ .value = .{ .range = r } };
                try std.testing.expectEqual(yes, t.matches(c, flags));
                t.invert = true;
                try std.testing.expectEqual(!yes, t.matches(c, flags));
            }
        }
    }
}

test "a redundant empty run needs a covering character and the same capture state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prefix = (try compile(a, ".|b?z", "i")).entry.action.branch;
    try std.testing.expectEqual(1, prefix.action.run.quant.min);
    const suffix = (try compile(a, "a|ab*", "")).entry.action.branch.next.?;
    try std.testing.expectEqual(1, suffix.action.run.quant.min);
    for ([_]Name{ "a|b?z", "(a)|b?a", "a|b{0,0}a", "a|b?[ac]", "(?-i:k)|b?k" }) |s| {
        const other = (try compile(a, s, "iu")).entry.action.branch;
        try std.testing.expectEqual(0, other.action.run.quant.min);
    }
}

test "a mandatory subject start propagates across every alternative" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Name{ "^ab", "(^foo)|(^bar)", "(?=^x)", "(?:^a)+", "\\b^", "(?:^b|^c){1,3}", "(?m:^a)^b" }) |s| {
        try std.testing.expect((try compile(a, s, "")).anchored);
    }
    for ([_]Name{ "a|^b", "^x|", "(?:^a|b)", "(?<=^a)", "(?!^)", "(?:^)?", "(?:^x)*", "(?m:^)", "(?:^a|^b){0,2}" }) |s| {
        try std.testing.expect(!(try compile(a, s, "")).anchored);
    }
    try std.testing.expect((try compile(a, "(?-m:^b)", "m")).anchored);
    try std.testing.expect(!(try compile(a, "(^a|^b)", "m")).anchored);
}
