//! Ordered Thompson matcher for the opt-in linear RegExp dialect.
//! No candidate can depend on an earlier capture value. At each input
//! boundary only the first (highest priority) thread per state survives.
//! A second bit of state distinguishes repetitions which still need to
//! consume a character. Consuming a character advances every open loop.
const std = @import("std");
const re = @import("pattern.zig");
const text = @import("text.zig");
const match = @import("pattern_match.zig");
const Meter = @import("limits.zig").Meter;
const Allocator = std.mem.Allocator;
const Inst = re.Instruction;
const none = re.none;
const Error = re.Error;
const RunError = match.Error;
const Id = u32;

pub const Look = struct {
    head: *const Inst,
    first_group: usize,
    end_group: usize,
    first_look: usize,
    behind: bool,
    negative: bool,
    entry: Id = 0,
    order: []const Id = &.{},
};

const Action = union(enum) {
    accept,
    jump,
    split: Id,
    reference_point: *const Inst,
    consume: *const Inst,
    save: usize,
    clear: *const re.Repetition,
    require,
    advanced,
    look: usize,
};

const Step = struct {
    action: Action,
    next: Id = 0,
};

const Builder = struct {
    a: Allocator,
    scratch: Allocator,
    steps: std.ArrayList(Step) = .empty,

    fn append(b: *Builder, action: Action, next: Id) Error!Id {
        if (b.steps.items.len >= 1 << 20) return error.NonLinear;
        const id: Id = @intCast(b.steps.items.len);
        try b.steps.append(b.a, .{ .action = action, .next = next });
        return id;
    }

    // A copy has its own label map so all paths through a disjunction
    // share the same join, even inside a bounded repetition.
    const Region = struct {
        const Pending = struct { ins: *const Inst, pc: Id };
        labels: std.AutoHashMapUnmanaged(*const Inst, Id) = .empty,
        todo: std.ArrayList(Pending) = .empty,
        exit: Id,
        builder: *Builder,

        fn id(r: *Region, instruction: ?*const Inst) Error!Id {
            const ins = instruction orelse return r.exit;
            if (ins.action == .end_iteration) return r.exit;
            const b = r.builder;
            const slot = try r.labels.getOrPut(b.scratch, ins);
            if (!slot.found_existing) {
                slot.value_ptr.* = try b.append(.jump, 0);
                try r.todo.append(b.scratch, .{ .ins = ins, .pc = slot.value_ptr.* });
            }
            return slot.value_ptr.*;
        }
    };

    fn region(b: *Builder, head: *const Inst, exit: Id, expansion: usize, depth: usize) Error!Id {
        if (depth > 512) return error.NonLinear;
        var r = Region{ .exit = exit, .builder = b };
        defer r.todo.deinit(b.scratch);
        defer r.labels.deinit(b.scratch);
        const entry = try r.id(head);
        while (r.todo.pop()) |item| {
            const ins = item.ins;
            const step: Step = if (ins.action == .clear_count) blk: {
                const check = ins.next.?;
                const rep = check.action.repeat;
                const body = check.next.?.next.?;
                const continuation = try r.id(rep.exit);
                const first = try b.repetition(rep, body, continuation, expansion, depth + 1);
                break :blk .{ .action = .jump, .next = first };
            } else .{ .next = try r.id(ins.next), .action = switch (ins.action) {
                .pass => .jump,
                .test_char => .{ .consume = ins },
                .branch => |other| .{ .split = try r.id(other) },
                .start, .end, .boundary, .buffer_start, .buffer_end, .final_line => .{ .reference_point = ins },
                .save => |slot| .{ .save = slot },
                .look => |l| .{ .look = l.index },
                .reference, .named_ref => return error.NonLinear,
                else => unreachable,
            } };
            b.steps.items[item.pc] = step;
        }
        return entry;
    }

    fn iteration(b: *Builder, rep: *const re.Repetition, body: *const Inst, after: Id, copies: usize, depth: usize) Error!Id {
        const inner = try b.region(body, after, copies, depth);
        if (rep.first_group == rep.end_group and rep.first_look == rep.end_look) return inner;
        return b.append(.{ .clear = rep }, inner);
    }

    fn repetition(b: *Builder, rep: *const re.Repetition, body: *const Inst, exit: Id, expansion: usize, depth: usize) Error!Id {
        const q = rep.q;
        const unbounded = q.max == none;
        const reuse = unbounded and !rep.nullable and q.min != 0;
        const copies = expansion * (if (unbounded) q.min + @as(usize, @intFromBool(!reuse)) else q.max);
        if (copies > 16) return error.NonLinear;
        var after = exit;
        // If every path consumes a character, the last compulsory copy
        // can double as the loop body. Nested plus then grows linearly.
        if (reuse) {
            const choice = try b.append(.jump, 0);
            const inner = try b.iteration(rep, body, choice, copies, depth);
            b.steps.items[choice] = if (q.greedy) .{ .action = .{ .split = exit }, .next = inner } else .{ .action = .{ .split = inner }, .next = exit };
            after = inner;
            for (1..q.min) |_| after = try b.iteration(rep, body, after, copies, depth);
            return after;
        }
        // Empty matches count for the mandatory copies. Every further
        // iteration must make progress, including the last bounded one.
        const extras = if (unbounded) @as(usize, 1) else q.max - q.min;
        for (0..extras) |_| {
            const choice = try b.append(.jump, 0);
            const advanced = try b.append(.advanced, if (unbounded) choice else after);
            const inner = try b.iteration(rep, body, advanced, copies, depth);
            const first = try b.append(.require, inner);
            b.steps.items[choice] = if (q.greedy) .{ .action = .{ .split = exit }, .next = first } else .{ .action = .{ .split = first }, .next = exit };
            after = choice;
        }
        for (0..q.min) |_| after = try b.iteration(rep, body, after, copies, depth);
        return after;
    }

    // Each zero-width edge is acyclic when the progress bit is included.
    // Compute a reverse evaluation order once for a lookaround. A consume
    // reads from the preceding input row and has no same-row dependency.
    fn schedule(b: *Builder, start: Id) Error![]const Id {
        var stack: std.ArrayList(Id) = .empty;
        defer stack.deinit(b.scratch);
        var order: std.ArrayList(Id) = .empty;
        const states = (b.steps.items.len - start) * 2;
        const seen = try b.scratch.alloc(u2, states);
        defer b.scratch.free(seen);
        @memset(seen, 0);
        for (0..states) |index| {
            if (seen[index] != 0) continue;
            try stack.append(b.scratch, start * 2 + @as(Id, @intCast(index)));
            while (stack.pop()) |key| {
                if (key & finished != 0) {
                    const value = key & ~finished;
                    seen[value - start * 2] = 2;
                    try order.append(b.a, value);
                    continue;
                }
                if (key < start * 2) continue; // shared accepting state
                const visited = &seen[key - start * 2];
                if (visited.* == 2) continue;
                if (visited.* == 1) return error.NonLinear;
                visited.* = 1;
                try stack.append(b.scratch, key | finished);
                const ins = b.steps.items[key >> 1];
                const require = key & 1;
                switch (ins.action) {
                    .accept, .consume => {},
                    .require => try stack.append(b.scratch, ins.next * 2 + 1),
                    .advanced => if (require == 0) {
                        try stack.append(b.scratch, ins.next * 2);
                    },
                    else => {
                        try stack.append(b.scratch, ins.next * 2 + require);
                        if (ins.action == .split) try stack.append(b.scratch, ins.action.split * 2 + require);
                    },
                }
            }
        }
        return order.items;
    }
    const finished: Id = 1 << 31;
};

pub fn compile(a: Allocator, pattern: *const re.Program, looks: []Look, captures: bool) Error!*const Program {
    var temp = std.heap.ArenaAllocator.init(a);
    defer temp.deinit();
    var b = Builder{ .a = a, .scratch = temp.allocator() };
    const accept = try b.append(.accept, 0);
    for (looks) |*look| {
        if (pattern.flags.global or pattern.flags.sticky or (!captures and (!look.behind or look.end_group != look.first_group))) return error.NonLinear;
        const first: Id = @intCast(b.steps.items.len);
        look.entry = try b.region(look.head, accept, 1, 0);
        look.order = try b.schedule(first);
    }
    const entry = try b.region(pattern.entry, accept, 1, 0);
    const prog = try a.create(Program);
    prog.* = .{ .entry = entry, .steps = b.steps.items, .looks = looks, .slots = pattern.groups.len * 2 };
    return prog;
}

const Boundary = struct {
    pos: usize,
    before: usize,
    after: usize,
    left: ?u21,
    right: ?u21,
    fn at(s: []const u8, pos: usize) Boundary {
        var before = pos;
        var after = pos;
        const left = match.step(s, &before, false, true);
        const right = match.step(s, &after, false, false);
        return .{ .pos = pos, .before = before, .after = after, .left = left, .right = right };
    }
    fn accepts(p: Boundary, ins: *const Inst) bool {
        const f = ins.flags;
        return switch (ins.action) {
            .start => p.left == null or (f.multi and text.isLine(p.left.?)),
            .end => p.right == null or (f.multi and text.isLine(p.right.?)),
            .boundary => |positive| ((p.left != null and re.word(p.left.?, f)) != (p.right != null and re.word(p.right.?, f))) == positive,
            // Buffer-only anchors require Unicode mode.
            else => unreachable,
        };
    }
    fn matches(p: Boundary, ins: *const Inst, backwards: bool) bool {
        const c = (if (backwards) p.left else p.right) orelse return false;
        return ins.action.test_char.matches(c, ins.flags);
    }
};

const Queue = struct {
    // Store capture snapshots in insertion order. The pending alternatives
    // use the same representation as a stack, the frontier uses it as a FIFO.
    items: std.ArrayList(Id) = .empty,
    data: std.ArrayList(usize) = .empty,

    fn clear(q: *Queue) void {
        q.items.clearRetainingCapacity();
        q.data.clearRetainingCapacity();
    }
    fn push(q: *Queue, a: Allocator, id: Id, values: []const usize) RunError!void {
        if (q.data.items.len + values.len > 8 * 1024 * 1024) return error.PatternLimit;
        try q.items.append(a, id);
        try q.data.appendSlice(a, values);
    }
    fn pop(q: *Queue, values: []usize) ?Id {
        const id = q.items.pop() orelse return null;
        const i = q.data.items.len - values.len;
        @memcpy(values, q.data.items[i..]);
        q.data.shrinkRetainingCapacity(i);
        return id;
    }
};

pub const Program = struct {
    steps: []const Step,
    looks: []const Look,
    slots: usize,
    entry: Id,

    pub fn search(p: *const Program, a: Allocator, s: []const u8, start: usize, sticky: bool, meter: ?Meter) RunError!?[]const usize {
        const size = p.slots + p.looks.len;
        const result = try a.alloc(usize, size);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const scratch = arena.allocator();
        const stride = s.len / 8 + 1;
        const bytes = std.math.mul(usize, stride, p.looks.len) catch return error.PatternLimit;
        if (bytes > 128 * 1024 * 1024) return error.PatternLimit;
        var run = Runner{
            .a = scratch,
            .program = p,
            .s = s,
            .meter = meter,
            .stride = stride,
            .valid = try scratch.alloc(u8, bytes),
            .regs = try scratch.alloc(usize, size),
            .seen = try scratch.alloc(u2, p.steps.len),
        };
        if (p.looks.len != 0) try run.precompute();
        if (!try run.scan(p.entry, start, false, sticky, result)) return null;
        // Capture only the successful positive assertions. Expressions
        // were numbered inside out, so a parent supplies the trigger
        // position for a nested assertion before it is visited below.
        if (p.looks.len != 0) {
            const sub = try scratch.alloc(usize, size);
            var i = p.looks.len;
            while (i != 0) {
                i -= 1;
                const look = p.looks[i];
                const trigger = result[p.slots + i];
                if (trigger == none or look.negative or look.first_group == look.end_group) continue;
                if (!try run.scan(look.entry, trigger, look.behind, true, sub)) unreachable;
                const first = look.first_group * 2;
                const end = look.end_group * 2;
                @memcpy(result[first..end], sub[first..end]);
                @memcpy(result[p.slots + look.first_look .. p.slots + i], sub[p.slots + look.first_look .. p.slots + i]);
            }
        }
        return result[0..p.slots];
    }
};

const Runner = struct {
    a: Allocator,
    program: *const Program,
    s: []const u8,
    meter: ?Meter,
    valid: []u8,
    stride: usize,
    regs: []usize,
    seen: []u2,
    pending: Queue = .{},
    current: Queue = .{},
    next: Queue = .{},

    fn charge(r: *Runner, cost: usize) RunError!void {
        if (r.meter) |meter| try meter.work(cost *| @import("limits.zig").work_per_fuel);
    }
    fn assertion(r: *Runner, i: usize, pos: usize) bool {
        const mask = @as(u8, 1) << @intCast(pos & 7);
        return r.valid[i * r.stride + pos / 8] & mask != 0;
    }

    // Boolean suffix (or prefix for lookbehind) acceptance at each
    // boundary. A row depends only on its neighbor and inner assertions.
    // Store one bit per assertion per input byte, with two shared work rows.
    fn precompute(r: *Runner) RunError!void {
        @memset(r.valid, 0);
        var previous = try r.a.alloc(bool, 2 * r.program.steps.len);
        var now = try r.a.alloc(bool, previous.len);
        @memset(previous, false);
        @memset(now, false);
        @memset(previous[0..2], true);
        @memset(now[0..2], true);
        for (r.program.looks, 0..) |look, i| {
            var pos: usize = if (look.behind) 0 else r.s.len;
            while (true) {
                const p = Boundary.at(r.s, pos);
                try r.charge(look.order.len);
                for (look.order) |key| {
                    const ins = r.program.steps[key >> 1];
                    const need = key & 1;
                    const next_key = 2 * ins.next + need;
                    now[key] = switch (ins.action) {
                        .accept => true,
                        .consume => |test_char| p.matches(test_char, look.behind) and previous[ins.next * 2],
                        .reference_point => |test_pos| p.accepts(test_pos) and now[next_key],
                        .look => |child| r.assertion(child, pos) and now[next_key],
                        .split => |other| now[next_key] or now[other * 2 + need],
                        .require => now[ins.next * 2 + 1],
                        .advanced => need == 0 and now[next_key],
                        .clear, .save, .jump => now[next_key],
                    };
                }
                if (now[look.entry * 2] != look.negative) r.valid[i * r.stride + pos / 8] |= @as(u8, 1) << @intCast(pos & 7);
                const advance = if (look.behind) p.after else p.before;
                if (advance == pos) break;
                pos = advance;
                std.mem.swap([]bool, &previous, &now);
            }
        }
    }

    fn scan(r: *Runner, entry: Id, start: usize, backwards: bool, sticky: bool, out: []usize) RunError!bool {
        r.current.clear();
        var found = false;
        var pos = start;
        while (true) {
            const boundary = Boundary.at(r.s, pos);
            @memset(r.seen, 0);
            r.next.clear();
            var accepted = false;
            for (r.current.items.items, 0..) |pc, i| {
                @memcpy(r.regs, r.current.data.items[i * r.regs.len ..][0..r.regs.len]);
                if (try r.expand(pc, boundary, backwards, out)) {
                    accepted = true;
                    break;
                }
            }
            if (!accepted and !found and (pos == start or !sticky)) {
                @memset(r.regs, none);
                r.regs[0] = pos;
                accepted = try r.expand(entry, boundary, backwards, out);
            }
            // Continue only with threads that have priority over the best
            // match so far (for example the body of a greedy star).
            found = found or accepted;
            if (r.next.items.items.len == 0 and (sticky or found)) break;
            const advance = if (backwards) boundary.before else boundary.after;
            if (pos == advance) break;
            pos = advance;
            std.mem.swap(Queue, &r.current, &r.next);
        }
        return found;
    }

    fn expand(r: *Runner, entry: Id, p: Boundary, backwards: bool, out: []usize) RunError!bool {
        r.pending.clear();
        var key = entry * 2;
        const slots = r.program.slots;
        while (true) {
            const pc = key >> 1;
            const need = key & 1;
            const bit = @as(u2, 1) << @intCast(need);
            if (r.seen[pc] & bit == 0) advance: {
                r.seen[pc] |= bit;
                try r.charge(1);
                const ins = r.program.steps[pc];
                key = ins.next * 2 + need;
                switch (ins.action) {
                    .accept => {
                        @memcpy(out, r.regs);
                        out[1] = p.pos;
                        return true;
                    },
                    .jump => {},
                    .split => |alt| try r.pending.push(r.a, alt * 2 + need, r.regs),
                    .save => |slot| r.regs[slot] = p.pos,
                    .clear => |rep| {
                        @memset(r.regs[rep.first_group * 2 .. rep.end_group * 2], none);
                        @memset(r.regs[slots + rep.first_look .. slots + rep.end_look], none);
                    },
                    .consume => |test_char| {
                        if (p.matches(test_char, backwards)) try r.next.push(r.a, ins.next, r.regs);
                        break :advance;
                    },
                    .require => key |= 1,
                    .advanced => if (need != 0) break :advance,
                    .reference_point => |assertion_ins| if (!p.accepts(assertion_ins)) break :advance,
                    .look => |index| {
                        if (!r.assertion(index, p.pos)) break :advance;
                        r.regs[slots + index] = p.pos;
                    },
                }
                continue;
            }
            key = r.pending.pop(r.regs) orelse return false;
        }
    }
};

test "ordered state merging preserves captures and match priority" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dialect = @import("lexer.zig").Dialect{ .linear_regexp = true, .linear_captures = true };
    const cases = [_][]const u8{
        "((a)?|bc)+?c",            "(((a|)*)+?)b",          "((a+?)((b|a)*))+",    "(?=(b*))(?:a?)*?b",     "((?:^|a*){1,3})c",
        "((a*){2,3}?)(b*)",        "((a?|b){2,})*",         "(?:((a+)?|b)*)+",     "(?:(?<=((a|b)+))c|b)+", "\\b(?=(.)(?!c))(.+?)\\b",
        "(?<=a(?=(b+)))b|((c+)b)", "(?=(a+))(?=(.b))a.",    "((?!ab).)*",          "(?<=(^|a)(b*))c",       "(?=(?<=a)(b(?=(a*))))b",
        "(?<!a)b",                 "(?=([^b]+$)).*b?",      "(?:a?){0,2}(b+|a?)$", "((?:ab|ba)*)+c",        "^.+?$",
        "\\b([^c\\s]+)\\B",        "(?:[ab]|((?=(a+))a))*",
    };
    for (cases) |source| {
        const regular = try re.compile(a, source, "m");
        const ordered = try re.compileWith(a, source, "ml", dialect);
        var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer scratch.deinit();
        const temp = scratch.allocator();
        for ([_][]const u8{ "", "a", "ab", "aaac", "abbc", "aabbbba", "c", "abaac", "abba", "bcaaba", "a\nbb\nc", "Ωaba", "aaabaaa", "ccbcabc" }) |s| {
            var pos: usize = 0;
            while (true) {
                _ = scratch.reset(.retain_capacity);
                const expected = try match.search(temp, regular, s, pos, false, null);
                const actual = try match.search(temp, ordered, s, pos, false, null);
                errdefer std.debug.print("pattern {s} input {s} at {d}\n", .{ source, s, pos });
                try std.testing.expectEqual(expected == null, actual == null);
                if (actual) |captures| try std.testing.expectEqualSlices(usize, expected.?[0..captures.len], captures);
                if (pos == s.len) break;
                _ = text.read(s, &pos);
            }
        }
    }
}

test "linear patterns respect opt-in, complexity, advances, fuel and captures" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dialect = @import("lexer.zig").Dialect{ .linear_regexp = true, .linear_captures = true };
    try std.testing.expectError(error.InvalidPattern, re.compile(a, "a", "l"));
    try std.testing.expectError(error.NonLinear, re.compileWith(a, "(a)\\1", "l", dialect));
    try std.testing.expectError(error.NonLinear, re.compileWith(a, "(?=a)", "l", .{ .linear_regexp = true }));
    try std.testing.expectError(error.NonLinear, re.compileWith(a, "(a{5}){4}", "l", dialect));
    try std.testing.expectError(error.NonLinear, re.compileWith(a, "(((((a?)+)+)+)+)+", "l", dialect));
    _ = try re.compileWith(a, "(((((((a)+)+)+)+)+)+)+", "l", dialect);
    const hard = try re.compileWith(a, "^(a|aa)*b$", "l", dialect);
    const input = try a.alloc(u8, 50000);
    @memset(input, 'a');
    const Tank = struct {
        fn charge(ptr: *anyopaque, units: usize) error{ExecutionLimit}!void {
            const left: *u64 = @ptrCast(@alignCast(ptr));
            const cost = units / @import("limits.zig").work_per_fuel;
            if (left.* < cost) return error.ExecutionLimit;
            left.* -= cost;
        }
    };
    var short: u64 = 300;
    try std.testing.expectError(error.ExecutionLimit, match.search(a, hard, input, 0, false, .{ .engine = &short, .charge = Tank.charge }));
    var fuel: u64 = 30 * input.len;
    try std.testing.expect(try match.search(a, hard, input, 0, false, .{ .engine = &fuel, .charge = Tank.charge }) == null);
    input[input.len - 1] = 'b';
    const hits = (try match.search(a, hard, input, 0, false, null)).?;
    try std.testing.expectEqualSlices(usize, &.{ 0, input.len, input.len - 2, input.len - 1 }, hits);
    const look = try re.compileWith(a, "(?<=(a+))b", "l", dialect);
    try std.testing.expectEqualSlices(usize, &.{ input.len - 1, input.len, 0, input.len - 1 }, (try match.search(a, look, input, 0, false, null)).?);
}
