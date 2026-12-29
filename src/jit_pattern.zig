//! Tier hot regular expressions to native code for ASCII or Unicode input. The
//! compiler follows ordered branches, allocating a fixed pair of cursor
//! slots for a greedy character run, independently of the input length.
//! Other pattern graphs and work-limit exits use the full matching VM.
const std = @import("std");
const bc = @import("bytecode.zig");
const re = @import("pattern.zig");
const machine = @import("jit_pattern_asm.zig");
const Label = machine.Label;
const Assembler = machine.Assembler;
const Error = machine.Error;
const Inst = re.Instruction;
const Name = []const u8;
const Allocator = std.mem.Allocator;
const Entry = *const fn ([*]const u8, usize, usize, [*]usize, usize) callconv(.c) u32;
const Memory = []align(std.heap.page_size_min) u8;
const classify = @import("jit_classify.zig");
const Wide = struct {
    a: Allocator,
    id: u64,
    image: Memory = undefined,
    alphabet: classify.Alphabet = .{},

    fn create(vm: *@import("vm.zig").Engine, program: *const re.Program) !*Wide {
        const w = try vm.a.create(Wide);
        errdefer vm.a.destroy(w);
        vm.regexp_subject.serial +%= 1;
        w.* = .{ .a = vm.a, .id = vm.regexp_subject.serial };
        w.image = try compileMode(vm.a, program, &w.alphabet);
        vm.stats.regexp_compilations += 1;
        vm.stats.code_bytes += w.image.len;
        if (vm.options.trace_jit) std.debug.print("[jit] regexp Unicode {d} bytes for {d} predicates\n", .{ w.image.len, w.alphabet.count });
        return w;
    }
};

pub const Cache = struct {
    heat: u32 = 0,
    attempted: bool = false,
    // An unanchored scan may skip candidates but cannot reject the
    // entire subject at the starting position. Keep its result separate.
    start_byte: ?u8 = null,
    first: ?@import("pattern_first.zig").Filter = null,
    image: ?Memory = null,
    wide_attempted: bool = false,
    wide: ?*Wide = null,
    pub fn deinit(c: *Cache) void {
        if (comptime bc.supported) if (c.image) |mem| std.posix.munmap(mem);
        if (comptime bc.supported) if (c.wide) |w| {
            std.posix.munmap(w.image);
            w.a.destroy(w);
        };
        c.* = .{};
    }
};
pub const Slots = [192]usize;
// The developer diagnostic and the matcher must use the same bitset.
// Merely inspecting the filter does not count as a match attempt.
pub fn quickRejects(program: *const re.Program, input: Name, start: usize) bool {
    // Replacement can cache an exact one-position mask for an unanchored
    // program. It says nothing about the rest of the subject.
    if (program.ordered != null or (!program.flags.sticky and !program.anchored)) return false;
    const cache = program.cache;
    if (cache.first == null) cache.first = @import("pattern_first.zig").Filter.init(program);
    return cache.first.?.rejects(input, start);
}

fn reject(vm: *@import("vm.zig").Engine, program: *const re.Program, input: Name, start: usize) bool {
    if (!quickRejects(program, input, start)) return false;
    vm.stats.regexp_rejections += 1;
    return true;
}

const Hit = union(enum) {
    fallback,
    miss,
    found: []const usize,
};

pub fn search(vm: *@import("vm.zig").Engine, program: *const re.Program, input: Name, start: usize, slots: *Slots) Hit {
    if (comptime !bc.supported) return .fallback;
    if (program.ordered != null) return .fallback;
    if (vm.options.jit == .off or vm.options.jit == .baseline or vm.metered() or vm.options.parent_interrupt != null) return .fallback;
    const cache = program.cache;
    // A prior wide subject or a diagnostic may already have populated
    // the prefix filter. Reuse it before compiling the ASCII path.
    if (cache.first != null and reject(vm, program, input, start)) return .miss;
    if (!cache.attempted) {
        cache.heat +|= 1;
        if (vm.options.jit != .optimized and cache.heat < vm.options.threshold) return .fallback;
        cache.attempted = true;
        const mem = compile(vm.a, program) catch return .fallback;
        cache.image = mem;
        vm.stats.regexp_compilations += 1;
        vm.stats.code_bytes += mem.len;
        if (vm.options.trace_jit) std.debug.print("[jit] regexp {d} bytes for {d} source bytes\n", .{ mem.len, program.source.len });
        // Group repetitions have loop counters beyond the capture slots.
        // Keep the anchored prefix filter when they become native.
        if (program.slots > program.groups.len * 2 and cache.first == null and reject(vm, program, input, start)) return .miss;
    }
    const mem = cache.image orelse return if (cache.first == null and reject(vm, program, input, start)) .miss else .fallback;
    const entry: Entry = @ptrCast(mem.ptr);
    vm.stats.regexp_entries += 1;
    const budget = 8192 + 16 * @as(usize, @min(input.len, 128 * 1024));
    switch (entry(input.ptr, input.len, start, slots, budget)) {
        0 => return .miss,
        1 => return .{ .found = slots[0 .. program.groups.len * 2] },
        else => {
            vm.stats.regexp_exits += 1;
            return .fallback;
        },
    }
}

pub fn unicodeSearch(vm: *@import("vm.zig").Engine, program: *const re.Program, input: *const @import("value.zig").String, start: usize, slots: *Slots) Hit {
    if (comptime !bc.supported) return .fallback;
    if (program.ordered != null) return .fallback;
    if (vm.options.jit == .off or vm.options.jit == .baseline or vm.metered() or vm.options.parent_interrupt != null) return .fallback;
    const cache = program.cache;
    if (!cache.wide_attempted) {
        cache.heat +|= 1;
        if (vm.options.jit != .optimized and cache.heat < vm.options.threshold) return .fallback;
        cache.wide_attempted = true;
        cache.wide = Wide.create(vm, program) catch return .fallback;
    }
    if (reject(vm, program, input.data, start)) return .miss;
    const wide = cache.wide orelse return .fallback;
    const subject = &vm.regexp_subject;
    subject.prepare(vm.a, &wide.alphabet, wide.id, input, program.flags.full()) catch return .fallback;
    const entry: Entry = @ptrCast(wide.image.ptr);
    vm.stats.regexp_entries += 1;
    vm.stats.regexp_unicode_entries += 1;
    const characters = subject.masks.items;
    const budget = 8192 + 16 * @as(usize, @min(characters.len, 128 * 1024));
    switch (entry(@ptrCast(characters.ptr), characters.len, subject.position(start), slots, budget)) {
        0 => return .miss,
        1 => {
            const captures = slots[0 .. program.groups.len * 2];
            for (captures) |*pos| if (pos.* != re.none) {
                pos.* = subject.offsets.items[pos.*];
            };
            return .{ .found = captures };
        },
        else => {
            vm.stats.regexp_exits += 1;
            return .fallback;
        },
    }
}

const Predicate = struct {
    bits: [128]u8,
    fn init(t: re.Test, flags: re.Flags) Error!Predicate {
        if (t.strings().len != 0) return error.TooLarge;
        var p: Predicate = undefined;
        for (0..128) |i| p.bits[i] = @intFromBool(t.matches(@intCast(i), flags));
        return p;
    }
    fn overlaps(a: *const Predicate, b: *const Predicate) bool {
        for (a.bits, b.bits) |x, y| if (x != 0 and y != 0) return true;
        return false;
    }
    /// In a greedy run, a mandatory disjoint successor cannot start
    /// inside the consumed interval. No backtrack record is necessary.
    fn backtrack(p: *const Predicate, after: ?*const Inst) bool {
        var cur = after;
        while (cur) |ins| : (cur = ins.next) switch (ins.action) {
            .pass, .save => continue,
            .end => return ins.flags.multi,
            .buffer_end => return false,
            .test_char => |t| return p.overlaps(&(init(t, ins.flags) catch return true)),
            .run => |r| return r.quant.min == 0 or p.overlaps(&(init(r.test_char, ins.flags) catch return true)),
            else => return true,
        };
        return false;
    }

    fn testByte(p: *const Predicate, m: *Assembler, fail: Label, previous: bool) Error!void {
        const lo = std.mem.findScalar(u8, &p.bits, 1) orelse return m.jump(.always, fail);
        const hi = std.mem.findScalarLast(u8, &p.bits, 1).?;
        if (lo == 0 and hi == 127 and std.mem.findScalar(u8, &p.bits, 0) == null) return;
        try m.read(previous);
        if (lo == hi) {
            try m.compare(.byte, lo);
            return m.jump(.ne, fail);
        }
        if (std.mem.findScalar(u8, p.bits[lo .. hi + 1], 0) == null) {
            if (lo != 0) try m.sub(.byte, lo);
            try m.compare(.byte, hi - lo);
            return m.jump(.above, fail);
        }
        try m.lookup(&p.bits);
        try m.compare(.byte, 0);
        try m.jump(.eq, fail);
    }
};

const Compiler = struct {
    m: Assembler,
    steps: usize = 0,
    alphabet: ?*classify.Alphabet = null,
    slot_count: usize,
    captures: usize,
    groups: []const Name,
    exhausted: Label = undefined,
    iteration: ?Iteration = null,

    anchored: bool = false,

    // An anchored prefix or earlier alternative can reject a subject
    // even when the rest needs the general matcher. Avoid publishing
    // a stub for short prefixes or retrying it at every input offset.
    fn uncertain(c: *Compiler) Error!void {
        if (c.steps < 7 or c.alphabet != null or !c.anchored) return error.TooLarge;
        return c.m.jump(.always, c.exhausted);
    }
    fn scratch(c: *Compiler) Error!usize {
        if (c.slot_count >= @typeInfo(Slots).array.len) return error.TooLarge;
        const n = c.slot_count;
        c.slot_count += 1;
        return n;
    }
    fn charge(c: *Compiler) Error!void {
        try c.m.sub(.budget, 1);
        try c.m.jump(.eq, c.exhausted);
    }
    fn testCharacter(c: *Compiler, t: re.Test, flags: re.Flags, fail: Label, previous: bool) Error!void {
        if (c.alphabet) |a| {
            try c.m.classified(previous, try a.bit(t, flags));
            try c.m.compare(.byte, 0);
            try c.m.jump(.eq, fail);
        } else {
            const pred = try Predicate.init(t, flags);
            try pred.testByte(&c.m, fail, previous);
        }
    }
    fn line(c: *Compiler, begin: bool, multi: bool, fail: Label) Error!void {
        const m = &c.m;
        if (begin) try m.compare(.pos, 0) else try m.cmp(.pos, .limit);
        if (!multi) return m.jump(.ne, fail);
        const ok = try m.label();
        try m.jump(.eq, ok);
        if (c.alphabet != null) {
            try m.classified(begin, 0);
            try m.compare(.byte, 0);
            try m.jump(.eq, fail);
            m.bind(ok);
            return;
        }
        try m.read(begin);
        try m.compare(.byte, '\n');
        try m.jump(.eq, ok);
        try m.compare(.byte, '\r');
        try m.jump(.ne, fail);
        m.bind(ok);
    }
    fn boundary(c: *Compiler, condition: bool, flags: re.Flags, fail: Label) Error!void {
        const m = &c.m;
        const word = re.Test{ .value = .word };
        const pred = try Predicate.init(word, flags);
        const before = try m.label();
        const after = try m.label();
        try m.immediate(.tmp, 0);
        try m.compare(.pos, 0);
        try m.jump(.eq, before);
        if (c.alphabet) |a| try m.classified(true, try a.bit(word, flags)) else {
            try m.read(true);
            try m.lookup(&pred.bits);
        }
        try m.mov(.tmp, .byte);
        m.bind(before);
        try m.immediate(.byte, 0);
        try m.cmp(.pos, .limit);
        try m.jump(.eq, after);
        if (c.alphabet) |a| try m.classified(false, try a.bit(word, flags)) else {
            try m.read(false);
            try m.lookup(&pred.bits);
        }
        m.bind(after);
        try m.cmp(.byte, .tmp);
        try m.jump(if (condition) .eq else .ne, fail);
    }

    fn run(c: *Compiler, ins: *const Inst, first: bool, fail: Label) Error!Label {
        const m = &c.m;
        const r = ins.action.run;
        const q = r.quant;
        if (!q.greedy) return error.TooLarge;
        // Disjoint ASCII masks do not prove disjoint Unicode sets.
        const retreat = q.min != q.max and (c.alphabet != null or (try Predicate.init(r.test_char, ins.flags)).backtrack(ins.next));
        const minimum = if (retreat or q.min != 0) try c.scratch() else 0;
        if (minimum != 0) {
            try m.mov(.aux, .pos);
            if (q.min != 0) try m.add(.aux, q.min);
            try m.store(minimum, .aux);
        }
        if (q.max != re.none) {
            try m.mov(.tmp, .pos);
            try m.add(.tmp, q.max);
        }
        const head = try m.label();
        const stop = try m.label();
        m.bind(head);
        if (q.max != re.none) {
            try m.cmp(.pos, .tmp);
            try m.jump(.above_equal, stop);
        }
        try m.cmp(.pos, .limit);
        try m.jump(.above_equal, stop);
        try c.testCharacter(r.test_char, ins.flags, stop, false);
        try m.add(.pos, 1);
        try c.charge();
        try m.jump(.always, head);
        m.bind(stop);
        if (first and q.max == re.none) {
            // Starting inside an initial unbounded run cannot add a
            // continuation point to those already tried from its start.
            const skip = try m.label();
            try m.cmp(.pos, .candidate);
            try m.jump(.below_equal, skip);
            try m.mov(.candidate, .pos);
            m.bind(skip);
        }
        if (q.min != 0) {
            try m.load(.aux, minimum);
            try m.cmp(.pos, .aux);
            try m.jump(.below, fail);
        }
        if (!retreat) return fail;
        const previous = try c.scratch();
        const back = try m.label();
        const resume_match = try m.label();
        try m.store(previous, .pos);
        try m.jump(.always, resume_match);
        m.bind(back);
        try c.charge();
        try m.load(.pos, previous);
        try m.load(.aux, minimum);
        try m.cmp(.pos, .aux);
        try m.jump(.below_equal, fail);
        try m.sub(.pos, 1);
        try m.store(previous, .pos);
        m.bind(resume_match);
        return back;
    }

    const Assertion = struct { success: Label, negative: bool, backwards: bool, saved: ?u64 = null };

    /// Assertions are atomic. A successful one restores the cursor and
    /// discards its internal choice points. Captures from a negative
    /// assertion never escape. Divergent capture sets use the general VM.
    fn assertion(c: *Compiler, ins: *const Inst, saved: u64, fail: Label, depth: usize) Error!u64 {
        const look = ins.action.look;
        const m = &c.m;
        const checkpoint = try c.scratch();
        const resume_match = try m.label();
        var context = Assertion{ .success = if (look.negative) fail else resume_match, .negative = look.negative, .backwards = look.behind };
        try m.store(checkpoint, .pos);
        try c.path(look.start, if (look.negative) resume_match else fail, saved, depth + 1, &context);
        m.bind(resume_match);
        try m.load(.pos, checkpoint);
        return if (look.negative) saved else context.saved orelse return error.TooLarge;
    }

    fn reference(c: *Compiler, n: usize, flags: re.Flags, saved: u64, fail: Label, backwards: bool) Error!void {
        if (n >= c.groups.len) return error.TooLarge;
        // A forward reference or a capture on a different branch
        // consumes nothing. Never read scratch left by a failed path.
        const mask = @as(u64, 3) << @as(u6, @intCast(2 * n));
        if (saved & mask != mask) return;
        const m = &c.m;
        if (c.alphabet) |a| try a.reference(flags);
        const head = try m.label();
        const done = try m.label();
        try m.load(.tmp, 2 * n + @as(usize, @intFromBool(backwards)));
        m.bind(head);
        try m.load(.aux, 2 * n + @as(usize, @intFromBool(!backwards)));
        try m.cmp(.tmp, .aux);
        try m.jump(.eq, done);
        if (backwards) {
            try m.compare(.pos, 0);
            try m.jump(.eq, fail);
            try m.sub(.pos, 1);
            try m.sub(.tmp, 1);
        } else {
            try m.cmp(.pos, .limit);
            try m.jump(.above_equal, fail);
        }
        try m.reference(c.alphabet != null, flags.ignore);
        try m.jump(.ne, fail);
        if (!backwards) {
            try m.add(.pos, 1);
            try m.add(.tmp, 1);
        }
        try c.charge();
        try m.jump(.always, head);
        m.bind(done);
    }

    fn consume(c: *Compiler, t: re.Test, flags: re.Flags, fail: Label, backwards: bool) Error!void {
        const m = &c.m;
        if (backwards) {
            try m.compare(.pos, 0);
            try m.jump(.eq, fail);
        } else {
            try m.cmp(.pos, .limit);
            try m.jump(.above_equal, fail);
        }
        try c.testCharacter(t, flags, fail, backwards);
        if (backwards) try m.sub(.pos, 1) else try m.add(.pos, 1);
    }

    /// A lazy run first tries the continuation at the minimum, and
    /// consumes one more character on each subsequent failure. The
    /// reverse greedy case consumes as much as possible toward offset 0.
    fn variableRun(c: *Compiler, t: re.Test, flags: re.Flags, q: re.Quantifier, fail: Label, backwards: bool) Error!Label {
        if (q.min > 65535 or (q.max != re.none and q.max > 65535)) return error.TooLarge;
        const m = &c.m;
        if (q.min != 0) {
            try m.immediate(.tmp, @intCast(q.min));
            const head = try m.label();
            m.bind(head);
            try c.consume(t, flags, fail, backwards);
            try c.charge();
            try m.sub(.tmp, 1);
            try m.jump(.ne, head);
        }
        if (q.max == q.min) return fail;
        const limit = try c.scratch();
        const cursor = try c.scratch();
        const more = try m.label();
        const resume_match = try m.label();
        if (q.greedy) {
            std.debug.assert(backwards);
            try m.store(limit, .pos);
            if (q.max != re.none) try m.immediate(.tmp, @intCast(q.max - q.min));
            const head = try m.label();
            m.bind(head);
            try c.consume(t, flags, resume_match, true);
            try c.charge();
            if (q.max == re.none) try m.jump(.always, head) else {
                try m.sub(.tmp, 1);
                try m.jump(.ne, head);
                try m.jump(.always, resume_match);
            }
            m.bind(more);
            try m.load(.pos, cursor);
            try m.load(.aux, limit);
            try m.cmp(.pos, .aux);
            try m.jump(.above_equal, fail);
            try m.add(.pos, 1);
            try c.charge();
        } else {
            if (q.max != re.none) {
                try m.immediate(.tmp, @intCast(q.max - q.min));
                try m.store(limit, .tmp);
            }
            try m.jump(.always, resume_match);
            m.bind(more);
            if (q.max != re.none) {
                try m.load(.tmp, limit);
                try m.compare(.tmp, 0);
                try m.jump(.eq, fail);
                try m.sub(.tmp, 1);
                try m.store(limit, .tmp);
            }
            try m.load(.pos, cursor);
            try c.consume(t, flags, fail, backwards);
            try c.charge();
        }
        m.bind(resume_match);
        try m.store(cursor, .pos);
        return more;
    }

    const Iteration = struct {
        rep: *const re.Repetition,
        start: usize,
        commit: Label,
    };
    // A greedy noncapturing group may run one atom at a time. Continue
    // from the first successful sequence. If the suffix would have to
    // revisit an earlier alternative, restart in the general matcher.
    fn group(c: *Compiler, r: *const re.Repetition, body: *const Inst, saved: u64, parent: Label, depth: usize, context: ?*Assertion) Error!Label {
        const m = &c.m;
        const start = try c.scratch();
        const count = try c.scratch();
        const head = try m.label();
        const end = try m.label();
        const commit = try m.label();
        try m.immediate(.aux, 0);
        try m.store(count, .aux);
        m.bind(head);
        try c.charge();
        try m.store(start, .pos);
        if (r.q.max != re.none) {
            try m.load(.aux, count);
            try m.compare(.aux, r.q.max);
            try m.jump(.above_equal, end);
        }
        const prior = c.iteration;
        c.iteration = .{ .rep = r, .start = start, .commit = commit };
        try c.path(body, end, saved, depth + 1, context);
        c.iteration = prior;
        m.bind(commit);
        try m.load(.aux, count);
        try m.add(.aux, 1);
        try m.store(count, .aux);
        try m.jump(.always, head);
        m.bind(end);
        try m.load(.pos, start);
        if (r.q.min != 0) {
            try m.load(.aux, count);
            try m.compare(.aux, 0);
            try m.jump(.eq, parent);
            if (r.q.min > 1) {
                try m.compare(.aux, r.q.min);
                try m.jump(.below, c.exhausted);
            }
        }
        // When zero iterations succeeded there is no hidden
        // alternative. Reuse the preceding choice on suffix failure.
        c.slot_count = count + 1;
        if (r.q.min != 0) return c.exhausted;
        const retry = try m.label();
        const done = try m.label();
        try m.jump(.always, done);
        m.bind(retry);
        try m.load(.aux, count);
        try m.compare(.aux, 0);
        try m.jump(.eq, parent);
        try m.jump(.always, c.exhausted);
        m.bind(done);
        return retry;
    }

    fn path(c: *Compiler, entry: ?*const Inst, parent: Label, assigned: u64, depth: usize, context: ?*Assertion) Error!void {
        const backwards = context != null and context.?.backwards;
        if (depth > 12) return error.TooLarge;
        const m = &c.m;
        var saved = assigned;
        var fail = parent;
        var first = depth == 0;
        var pc = entry;
        while (pc) |ins| {
            pc = ins.next;
            c.steps += 1;
            if (c.steps > 512 or m.bytes.items.len > 256 * 1024) return error.TooLarge;
            switch (ins.action) {
                .pass => continue,
                .save => |slot| {
                    if (slot >= c.captures) return error.TooLarge;
                    try m.store(slot, .pos);
                    saved |= @as(u64, 1) << @intCast(slot);
                    // A later backreference can observe where a capture
                    // began. A run inside it cannot skip candidate starts.
                },
                .test_char => |t| try c.consume(t, ins.flags, fail, backwards),
                .run => |r| fail = if (backwards) try c.variableRun(r.test_char, ins.flags, r.quant, fail, true) else try c.run(ins, first, fail),
                .look => saved = try c.assertion(ins, saved, fail, depth),
                .reference => |n| try c.reference(n, ins.flags, saved, fail, backwards),
                .named_ref => |name| {
                    for (c.groups, 0..) |g, i| if (std.mem.eql(u8, name, g) and saved & (@as(u64, 1) << @as(u6, @intCast(i * 2))) != 0) {
                        try c.reference(i, ins.flags, saved, fail, backwards);
                        break;
                    };
                },
                .end_iteration => |rep| {
                    const it = c.iteration orelse return error.TooLarge;
                    if (rep != it.rep) return error.TooLarge;
                    if (rep.nullable) {
                        // Once the minimum has been satisfied, a zero-width
                        // match must backtrack within the atom. A mandatory
                        // empty match needs the interpreter's counter.
                        try m.load(.aux, it.start);
                        try m.cmp(.aux, .pos);
                        try m.jump(.eq, if (rep.q.min == 0) fail else c.exhausted);
                    }
                    return m.jump(.always, it.commit);
                },
                .clear_count => |counter| {
                    const check = ins.next orelse return error.TooLarge;
                    if (check.action != .repeat) return error.TooLarge;
                    const r = check.action.repeat;
                    if (r.counter != counter) return error.TooLarge;
                    const begin = check.next orelse return error.TooLarge;
                    if (begin.action != .begin_iteration or begin.action.begin_iteration != r) return error.TooLarge;
                    const body = begin.next orelse return error.TooLarge;
                    if (r.first_group != r.end_group) return c.uncertain();
                    if (r.q.greedy) {
                        if (backwards or c.alphabet != null or r.q.max <= 1) return c.uncertain();
                        fail = try c.group(r, body, saved, fail, depth, context);
                    } else {
                        if (body.action != .test_char or body.action.test_char.strings().len != 0) return c.uncertain();
                        const end = body.next orelse return error.TooLarge;
                        if (end.action != .end_iteration or end.action.end_iteration != r or end.next != check) return c.uncertain();
                        fail = try c.variableRun(body.action.test_char, body.flags, r.q, fail, backwards);
                    }
                    pc = r.exit;
                },
                .buffer_start, .start => try c.line(true, ins.action == .start and ins.flags.multi, fail),
                .buffer_end, .end => try c.line(false, ins.action == .end and ins.flags.multi, fail),
                .boundary => |yes| try c.boundary(yes, ins.flags, fail),
                .branch => |other| {
                    // Complete the preferred continuation before trying
                    // its sibling. Only then may an earlier run retreat.
                    const alternate = try m.label();
                    const checkpoint = try c.scratch();
                    try m.store(checkpoint, .pos);
                    try c.path(ins.next, alternate, saved, depth + 1, context);
                    m.bind(alternate);
                    try c.charge();
                    try m.load(.pos, checkpoint);
                    // No scratch cursor of the failed arm remains live.
                    // Siblings share the same nesting depth and slot.
                    c.slot_count = checkpoint;
                    pc = other;
                },
                else => return error.TooLarge,
            }
            first = false;
        }
        if (context) |assertion_context| {
            if (!assertion_context.negative) {
                if (assertion_context.saved) |prior| if (prior != saved) return error.TooLarge;
                assertion_context.saved = saved;
            }
            return m.jump(.always, assertion_context.success);
        }
        var pending = false;
        for (2..c.captures) |slot| if ((saved & (@as(u64, 1) << @intCast(slot))) == 0) {
            if (!pending) try m.absent();
            pending = true;
            try m.store(slot, .aux);
        };
        try m.store(1, .pos);
        try m.result(1);
    }

    fn generate(c: *Compiler, program: *const re.Program) Error!Name {
        const m = &c.m;
        c.anchored = program.anchored or program.flags.sticky;
        const retry = try m.label();
        const failed = try m.label();
        c.exhausted = try m.label();
        try m.begin();
        try m.mov(.candidate, .pos);
        m.bind(retry);
        try c.charge();
        try m.mov(.pos, .candidate);
        try m.store(0, .pos);
        try m.add(.candidate, 1);
        try c.path(program.entry, failed, 0, 0, null);
        m.bind(failed);
        if (!program.flags.sticky and !program.anchored) {
            try m.cmp(.candidate, .limit);
            try m.jump(.below_equal, retry);
        }
        try m.result(0);
        m.bind(c.exhausted);
        try m.result(2);
        return m.finish();
    }
};

fn compile(a: Allocator, program: *const re.Program) !Memory {
    return compileMode(a, program, null);
}
fn compileMode(a: Allocator, program: *const re.Program, alphabet: ?*classify.Alphabet) !Memory {
    if (comptime !bc.supported) return error.Unavailable;
    if (program.groups.len > 32 or program.source.len > 4096) return error.TooLarge;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const slots = program.groups.len * 2;
    var c = Compiler{ .m = .{ .a = arena.allocator() }, .slot_count = slots, .captures = slots, .groups = program.groups, .alphabet = alphabet };
    if (alphabet == null) {
        if (try @import("jit_pattern_words.zig").generate(&c.m, program)) |bytes| return @import("jit.zig").publish(bytes);
    }
    return @import("jit.zig").publish(try c.generate(program));
}

test "native ASCII search agrees with the general matcher on captures, branches and all entry positions" {
    if (!bc.supported) return error.SkipZigTest;
    const a = std.testing.allocator;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const programs = [_]struct { Name, Name }{
        .{ "", "" },               .{ "(ab|a*)b", "g" },                       .{ "^(\\w+):(\\d+)$", "im" },
        .{ "([a-z]*)a+b", "i" },   .{ "(a*)|(a?)", "y" },                      .{ "\\B\\w*\\b", "u" },
        .{ "(a+)\\1$", "" },       .{ "(?<x>a+)\\k<x>$", "i" },                .{ "a+?b", "" },
        .{ "(?<=([a-z]+))b", "" }, .{ "a+(a|b)", "" },                         .{ "(a+)(a+)a", "" },
        .{ "[a-z]{0,5}a", "i" },   .{ "(?<first>a*)b|(?<second>a+)", "d" },    .{ "^a*$", "m" },
        .{ "(?i:a+)(?-i:A)", "" }, .{ "\\b|[\\d_]+", "v" },                    .{ "([\\x00-\\x7f]*)[a-z]", "y" },
        .{ "(.+)(a|b)(.)", "s" },  .{ "[\\p{Letter}&&\\p{Lowercase}]+", "v" },
    };
    const matcher = @import("pattern_match.zig");
    for (programs) |pair| {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const program = try re.compile(arena.allocator(), pair[0], pair[1]);
        const memory = try compile(a, program);
        defer std.posix.munmap(memory);
        const entry: Entry = @ptrCast(memory.ptr);
        for ([_]Name{ "", "a", "aab", "aaa", "aaaaa", "baaaAA", "\\a:1\n", "Y2:45\r\nA:6\n", "\x00Z_99\nAa", "aaABxa" }) |s| {
            for (0..s.len + 1) |i| {
                _ = scratch.reset(.retain_capacity);
                const expected = try matcher.search(scratch.allocator(), program, s, i, program.flags.sticky, null);
                var slots: Slots = undefined;
                const status = entry(s.ptr, s.len, i, &slots, 10000);
                try std.testing.expectEqual(@as(u32, @intFromBool(expected != null)), status);
                if (expected) |offsets| try std.testing.expectEqualSlices(usize, offsets, slots[0..offsets.len]);
            }
        }
    }
}

test "classified native regexps preserve every Unicode start and capture offset" {
    if (!bc.supported) return error.SkipZigTest;
    const a = std.testing.allocator;
    var vm = try @import("vm.zig").Engine.init(a, .{ .jit = .optimized });
    defer vm.deinit();
    const text = @import("text.zig");
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const matcher = @import("pattern_match.zig");
    for ([_]struct { Name, Name }{
        .{ "(.+)\\1$", "u" },                 .{ "(?=(a+))\\1", "iu" },
        .{ "(?<=([α-ω]+))!\\1", "iu" },
        .{ "(?<=\\1(\\w+))!", "iu" },         .{ "(?<x>.+?)=\\k<x>", "iu" },
        .{ "(?<!^\\w).*?$", "um" },           .{ "(.)(.)", "" },
        .{ "(.)(.)", "uy" },                  .{ "^(.*)$", "m" },
        .{ "^(.+)$", "um" },                  .{ "(\\p{Letter}+)(\\P{Letter}*)", "u" },
        .{ "\\b\\w+\\b", "iu" },              .{ "([\\p{Letter}--\\p{ASCII}]+)|(\\p{Emoji}+)", "v" },
        .{ "(\\u{1F34E}+)|(a)(?:b|)", "gu" },
        .{ "(Σ+)(σ+)(σ)", "iu" },
        .{ "\\udc00", "" },                   .{ "\\udc00", "u" },
        .{ "(?i:K)(?-i:k)", "u" },
    }) |spec| {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const pattern = try text.fromUtf8(arena.allocator(), spec[0]);
        const program = try re.compile(arena.allocator(), pattern, spec[1]);
        defer program.cache.deinit();
        for ([_]Name{ "é", "🍎🍎🍎", "αβ!ΑΒ", "𐐀ā=𐐨Ā", "aAa!", "🍎🍎 a𐐀", "Σςσσ", "Kk āa\u{2028}æ", "🥦\u{2029}ß", "👨‍👩‍👦", "λ K中", "a\xed\xb0\x80b" }) |raw| {
            const v = if (std.mem.findScalar(u8, raw, 0xed) != null) try vm.str(raw) else try vm.utf8String(raw);
            const s = v.bytes();
            var start: usize = 0;
            while (true) {
                _ = scratch.reset(.retain_capacity);
                const expected = try matcher.search(scratch.allocator(), program, s, start, program.flags.sticky, null);
                var slots: Slots = undefined;
                switch (unicodeSearch(&vm, program, v.ptr(@import("value.zig").String), start, &slots)) {
                    .found => |positions| try std.testing.expectEqualSlices(usize, expected orelse return error.MissingMatch, positions),
                    .miss => try std.testing.expect(expected == null),
                    .fallback => return error.UnexpectedFallback,
                }
                if (start == s.len) break;
                _ = text.read(s, &start);
            }
        }
        try vm.collect();
    }
    try std.testing.expect(vm.stats.regexp_unicode_entries > 300);
}

test "greedy group commits the first path or restarts with all choices available" {
    if (!bc.supported) return error.SkipZigTest;
    const a = std.testing.allocator;
    const matcher = @import("pattern_match.zig");
    const cases = [_]struct { Name, Name, u32 }{
        .{ "^(?:ab|a)+z$", "aabz", 1 },
        .{ "^(?:ab|a)+z$", "z", 0 },
        .{ "^((?:ab|a)+)b$", "ab", 2 },
        .{ "^(?:ab|c){2,4}(d)$", "cabd", 1 },
        .{ "^(?:ab|c){2,4}(d)$", "d", 0 },
        .{ "^(?:a?)+b$", "b", 2 },
        .{ "^(?:aa|a)*(x)?$", "aaax", 1 },
        .{ "^(?:a(?:bc|b)+d)*(x)$", "abcbdx", 1 },
        .{ "^prefix:([ab])+c", "wrong", 0 },
        .{ "^prefix:([ab])+c", "prefix:abc", 2 },
    };
    for (cases) |tc| {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const program = try re.compile(arena.allocator(), tc[0], "");
        const memory = try compile(a, program);
        defer std.posix.munmap(memory);
        const entry: Entry = @ptrCast(memory.ptr);
        const s = tc[1];
        var slots: Slots = undefined;
        const status = entry(s.ptr, s.len, 0, &slots, 10000);
        try std.testing.expectEqual(tc[2], status);
        const offsets = try matcher.search(arena.allocator(), program, s, 0, false, null);
        if (status == 1) try std.testing.expectEqualSlices(usize, offsets orelse return error.MissingMatch, slots[0..offsets.?.len]);
        if (status == 0) try std.testing.expect(offsets == null);
        // The native scratch space may contain arbitrary partial captures.
        // A fallback must start with a fresh match even when reusing it.
        if (status == 2) {
            const later = try matcher.searchWith(arena.allocator(), program, s, 0, false, null, &slots, true);
            try std.testing.expectEqualSlices(usize, offsets.?, later.?);
        }
    }
}
