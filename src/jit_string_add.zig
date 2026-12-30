//! Addition of primitive or boxed strings. Check both operands before
//! attempting their conversion. A failed guard resumes at the add, where
//! ToPrimitive can run observable code from left to right.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const watch = @import("jit_watch.zig");
const Object = @import("heap.zig").Object;
const V = bc.Value;
const ops = @import("operations.zig");
const Source = @import("jit_resume.zig").Source;

pub fn observe(left: V, right: V) bc.Feedback {
    if (left.isString() and right.isSmallInteger() or right.isString() and left.isSmallInteger()) return .integer_join;
    return if (candidate(left) and candidate(right)) .string_add else .generic;
}

fn candidate(v: V) bool {
    if (v.isString()) return true;
    if (!v.isObject()) return false;
    const obj = Object.from(v);
    return obj.data == .boxed and obj.data.boxed.isString();
}

fn attach(f: *rt.Frame) ?*watch.Watch {
    const vm = f.vm;
    const strings = Object.from(vm.proto(.string));
    const base = Object.from(vm.proto(.object));
    if (!strings.proto.is(base.valueOf()) or !base.proto.is(V.nil)) return null;
    const symbol = vm.sym(.toPrimitive).bytes();
    if (strings.props.contains(symbol) or base.props.contains(symbol)) return null;
    const desc = strings.props.get("valueOf") orelse return null;
    if (desc.accessor or !desc.value.isObject()) return null;
    const method = Object.from(desc.value);
    if (method.realm != vm.realm or method.data != .native or method.data.native.family != .string or
        !std.mem.eql(u8, method.data.native.name, "valueOf")) return null;
    // A dictionary update retires the holder revision even for a change
    // to an existing data property. A compact slot could be written directly.
    if (strings.props.layout != null) return null;
    return watch.install(vm, f.code, &.{ strings, base });
}

fn unbox(f: *rt.Frame, v: V) ?V {
    if (v.isString()) return v;
    if (!v.isObject() or !f.inline_allowed or f.vm.callLimitReached() or f.code.tiering.invalidated) return null;
    const obj = Object.from(v);
    if (obj.data != .boxed or !obj.data.boxed.isString() or obj.realm != f.vm.realm or
        !obj.proto.is(f.vm.proto(.string))) return null;
    const image = f.code.optimized orelse return null;
    if (image.string_guard == null) image.string_guard = attach(f) orelse return null;
    const guard = image.string_guard.?;
    if (guard.link == null or guard.realm != f.vm.realm) return null;

    // Two slots name the shared prototypes. The rest cache previously
    // validated wrappers by weak revision. Additional wrappers can still
    // use the fast path after checking for both own overrides.
    if (std.mem.findScalar(u32, guard.ids[2..guard.len], obj.header.revision) == null) {
        if (obj.props.contains("valueOf") or obj.props.contains(f.vm.sym(.toPrimitive).bytes())) return null;
        if (guard.len < guard.ids.len) {
            guard.ids[guard.len] = f.vm.heap.revision(obj) orelse return null;
            guard.len += 1;
            obj.array_flags.watched = true;
        }
    }
    return obj.data.boxed;
}

fn miss(f: *rt.Frame, ins: *bc.Inst) bc.Status {
    ins.feedback = .generic;
    f.code.tiering.invalidated = true;
    return .deopt;
}

/// Match t = x + y followed by t = t + z. Loading a literal or a plain
/// local into a separate register is safe if we also publish that register.
/// No other bytecode may observe the intermediate string.
pub fn pairEnd(code: *const bc.Code, pc: bc.Index, joins: []const bool) ?bc.Index {
    if (pc + 2 >= code.insts.len or joins[pc + 1]) return null;
    const dest = code.insts[pc].a;
    const middle = code.insts[pc + 1];
    const load = switch (middle.op) {
        .constant => middle.c == 0 and code.constants[middle.b].isString(),
        .move, .read_local => middle.b != dest and !code.isBoxed(middle.b),
        else => false,
    };
    const last = pc + 1 + @as(bc.Index, @intFromBool(load));
    if (last + 1 >= code.insts.len or joins[last]) return null;
    const add = code.insts[last];
    if (add.op != .add or add.feedback != .string_add or add.a != dest or add.b != dest or add.c == dest) return null;
    if (load and middle.a != add.c) return null;
    return last + 1;
}

// A non-suspending function can keep one unpublished prefix in its
// frame across the evaluation of later operands. Exclude loops, locals
// visible to eval or arguments, and paths which could revisit a prefix.
pub fn privateChain(code: *const bc.Code, pc: bc.Index, end: bc.Index, joins: []const bool) ?bc.Index {
    const ops_here = code.insts;
    const slot = ops_here[pc].a;
    if (code.generator or code.async_fn or code.eval_mode or ops_here.len > 768 or slot < 3 or code.isBoxed(slot) or code.regs > 256) return null;
    switch (code.kind) {
        .function, .arrow, .method => {},
        else => return null,
    }
    for (ops_here, 0..) |op, i| {
        if (op.handler != bc.none or op.evalScope() != null or op.tail) return null;
        switch (op.op) {
            .loop, .yield, .await_value => return null,
            .jump => if (op.a <= i) return null,
            .if_true, .if_false, .if_nullish, .if_not_nullish, .if_defined => if (op.b <= i) return null,
            .declare_local, .init_local, .write_local => if (op.a == slot) return null,
            else => {},
        }
    }
    // A zero successor permits consuming a prefix, but not saving a new
    // one. Every path from this site keeps the register private up to
    // the same following pair. No branch may skip over that use.
    var farthest = end;
    for (ops_here[end..@min(ops_here.len, end + 128)], end..) |op, i| {
        if (op.op == .add and op.a == slot and op.b == slot and op.c != slot and op.feedback == .string_add and
            i >= farthest and pairEnd(code, @intCast(i), joins) != null) return @intCast(i);
        switch (op.op) {
            .jump => farthest = @max(farthest, op.a),
            .if_true, .if_false, .if_nullish, .if_not_nullish, .if_defined => farthest = @max(farthest, op.b),
            else => {},
        }
        if (op.a == slot or @import("jit_inline_live.zig").reads(op, slot)) return 0;
    }
    return 0;
}

pub fn growPair(ptr: *anyopaque, start: u64) callconv(.c) bc.Status {
    return pairImpl(ptr, start, true);
}

/// Check every operand before committing either add. The original
/// operations remain available for coercion, limits and long prefixes.
pub fn pair(ptr: *anyopaque, start: u64) callconv(.c) bc.Status {
    return pairImpl(ptr, start, false);
}

inline fn pairImpl(ptr: *anyopaque, start: u64, comptime chain: bool) bc.Status {
    const f: *rt.Frame = @ptrCast(@alignCast(ptr));
    if (f.fuel_limited or f.vm.heap.budget != null) return .deopt;
    const pc: bc.Index = @truncate(start);
    const first = f.code.insts[pc];
    const middle = f.code.insts[pc + 1];
    const regs = f.registers;
    const x = regs[first.b];
    const y = regs[first.c];
    const z = switch (middle.op) {
        .constant => f.code.constants[middle.b],
        .move, .read_local => regs[middle.b],
        .add => regs[middle.c],
        else => unreachable,
    };
    if (!x.isString() or !y.isString() or !z.isString()) return .deopt;
    const String = @import("value.zig").String;
    f.pc = pc;
    const next: bc.Index = @intCast(start >> 32);
    // A nested chain, a side exit or a resumed frame can abandon
    // the pending prefix. Check both ownership and the exact consumer.
    const reuse = chain and f.pending_value.is(x) and f.resume_reg == pc;
    if (chain) f.pending_value = V.undef;
    const output = (if (reuse)
        f.vm.heap.extendThree(x.ptr(String), y.ptr(String), z.ptr(String))
    else
        f.vm.heap.joinThree(x.ptr(String), y.ptr(String), z.ptr(String), chain and next != 0)) catch |err| {
        f.failure = err;
        return .failed;
    } orelse return .deopt;
    if (chain and next != 0) {
        f.resume_reg = next;
        f.pending_value = output;
    }
    if (middle.op != .add) regs[middle.a] = z;
    regs[first.a] = output;
    f.needs_poll = true;
    if (f.vm.options.inline_counters) {
        f.vm.stats.string_adds += 2;
        f.vm.stats.string_pairs += 1;
        if (reuse) f.vm.stats.string_appends += 1;
    }
    return .done;
}

/// Recognize a loop whose only use of an unboxed var is s += part.
/// Both the prefix and the assignment result must die at the store.
/// A single backedge and no handlers keep the final string immutable
/// once execution leaves the loop.
pub fn canAppend(code: *const bc.Code, joins: []const bool, pc: bc.Index) bool {
    const ins = code.insts;
    if (pc < 2 or pc + 2 >= ins.len or ins.len > 768 or code.regs > 256 or
        code.generator or code.async_fn or code.eval_mode) return false;
    switch (code.kind) {
        .function, .method, .arrow => {},
        else => return false,
    }
    const load = ins[pc - 2];
    const part = ins[pc - 1];
    const add = ins[pc];
    const store = ins[pc + 1];
    const next = ins[pc + 2];
    const slot = load.b;
    if (load.op != .read_local or slot < 3 or code.isBoxed(slot) or load.a <= slot or
        add.a != load.a or add.b != load.a or add.c == add.a) return false;
    if (part.a <= slot or part.a != add.c) return false;
    switch (part.op) {
        .read_local => if (part.b == slot or part.b == load.a) return false,
        .constant => if (part.c != 0) return false,
        else => return false,
    }
    if (store.op != .write_local or store.a != slot or store.b != add.a or
        next.op != .read_local or next.a != add.a or next.b == slot or next.b == add.a) return false;
    if (joins[pc - 1] or joins[pc] or joins[pc + 1]) return false;

    var start: bc.Index = bc.none;
    var end: usize = 0;
    var declaration: usize = ins.len;
    for (ins, 0..) |op, i| {
        if (op.handler != bc.none or op.evalScope() != null) return false;
        switch (op.op) {
            .loop => {
                if (i <= pc + 2 or op.a > pc - 2 or start != bc.none) return false;
                start = op.a;
                end = i;
            },
            .jump => if (op.a <= i) return false,
            .if_true, .if_false, .if_nullish, .if_not_nullish, .if_defined => if (op.b <= i) return false,
            .declare_local => if (op.a == slot) {
                if (op.b != 1 or declaration != ins.len) return false;
                declaration = i;
            },
            else => {},
        }
    }
    if (start == bc.none or declaration >= start) return false;
    for (ins[start..end], start..) |op, i| {
        if (i == pc - 2 or i == pc + 1) continue;
        if (op.a == slot or @import("jit_inline_live.zig").reads(op, slot)) return false;
    }
    return true;
}

pub fn append(ptr: *anyopaque, pc: bc.Index) callconv(.c) bc.Status {
    const f: *rt.Frame = @ptrCast(@alignCast(ptr));
    const ins = &f.code.insts[pc];
    const a = f.registers[ins.b];
    const b = f.registers[ins.c];
    const reuse = f.pending_value.is(a);
    // The short path always copies. The long path uses joinStrings,
    // which can return a caller's operand unchanged for an empty add.
    if (!a.isString() or !b.isString() or a.bytes().len + b.bytes().len > ops.max_string_bytes or
        (!reuse and a.bytes().len + b.bytes().len >= 128 and (a.bytes().len == 0 or b.bytes().len == 0)) or
        f.vm.heap.budget != null or f.fuel_limited)
    {
        f.pending_value = V.undef;
        return run(ptr, pc);
    }
    f.pc = pc;
    f.needs_poll = true;
    const value = f.vm.heap.appendPrivate(a, b, reuse) catch |err| {
        f.failure = err;
        return .failed;
    };
    f.pending_value = value;
    f.registers[ins.a] = value;
    if (f.vm.options.inline_counters) {
        f.vm.stats.string_adds += 1;
        if (reuse) f.vm.stats.string_appends += 1;
    }
    return .done;
}

pub fn run(ptr: *anyopaque, pc: bc.Index) callconv(.c) bc.Status {
    const f: *rt.Frame = @ptrCast(@alignCast(ptr));
    const ins = &f.code.insts[pc];
    f.pc = pc;
    const left = f.registers[ins.b];
    const right = f.registers[ins.c];
    const a = unbox(f, left) orelse return miss(f, ins);
    const b = unbox(f, right) orelse return miss(f, ins);
    f.needs_poll = true;
    f.registers[ins.a] = ops.addStrings(f.vm, a, b) catch |err| {
        f.failure = err;
        return .failed;
    };
    if (f.vm.options.inline_counters) {
        f.vm.stats.string_adds += 1;
        if (left.isObject()) f.vm.stats.unboxed_strings += 1;
        if (right.isObject()) f.vm.stats.unboxed_strings += 1;
    }
    return .done;
}

/// Primitive addition cannot call user code for a string and a small
/// integer. Format directly from a word and copy both spans into the
/// string cache. Any other input must repeat the original addition.
pub fn joinInteger(ptr: *anyopaque, pc: bc.Index) callconv(.c) bc.Status {
    const f: *rt.Frame = @ptrCast(@alignCast(ptr));
    const ins = &f.code.insts[pc];
    f.pc = pc;
    const value = integer(f.vm, f.registers[ins.b], f.registers[ins.c]) catch |err| {
        f.failure = err;
        return .failed;
    };
    f.registers[ins.a] = value orelse return miss(f, ins);
    f.needs_poll = true;
    if (f.vm.options.inline_counters) f.vm.stats.integer_joins += 1;
    return .done;
}

fn integer(vm: *rt.Engine, left: V, right: V) error{OutOfMemory}!?V {
    const suffix = left.isString();
    const n = if (suffix) right else left;
    const s = if (suffix) left else right;
    if (!s.isString() or !n.isSmallInteger()) return null;
    var buf: [11]u8 = undefined;
    const bytes = s.bytes();
    const i: i32 = @intFromFloat(n.asNum());
    const digits = if (ops.integerString(i)) |hit| blk: {
        if (bytes.len == 0) return hit;
        break :blk hit.bytes();
    } else @import("text.zig").shortInteger(&buf, i);
    if (digits.len + bytes.len > ops.max_string_bytes) return null;
    return try vm.heap.joinInteger(left, s.ptr(@import("value.zig").String), i, digits);
}

/// A concatenation cannot run JS or collect while unrooted values are
/// in registers. Fall back before conversions, length errors, and GC.
pub const Inline = struct {
    kind: Kind,
    left: Source,
    right: Source,
    last: Last = .{},

    pub const Kind = enum { strings, integer };

    // Only compare bits until the collection number matches. Both heap
    // addresses and compiler literals can be recycled during a sweep.
    // Host literals have an independent lifetime and cannot be keys.
    const Last = struct {
        left: V = V.empty,
        right: V = V.empty,
        result: V = V.empty,
        collection: u64 = 0,

        fn stable(v: V) bool {
            if (!v.isString()) return v.isNumber();
            const s = v.ptr(@import("value.zig").String);
            return s.header.kind != .literal or s.storage.large.source.owner != null;
        }
    };

    pub fn commit(f: *rt.Frame, plan: *Inline, spills: [*]const V) callconv(.c) u64 {
        const vm = f.vm;
        if (vm.needsCollection()) return V.empty.bits;
        const left = plan.left.read(f, spills);
        const right = plan.right.read(f, spills);
        const hit = plan.last.left.is(left) and plan.last.right.is(right) and plan.last.collection == vm.heap.collections;
        const value = if (hit) @as(?V, plan.last.result) else switch (plan.kind) {
            .strings => blk: {
                std.debug.assert(left.isString() and right.isString());
                break :blk ops.tryAddStrings(vm, left, right);
            },
            .integer => integer(vm, left, right),
        } catch |err| {
            f.failure = err;
            return V.empty.bits;
        };
        const result = value orelse return V.empty.bits;
        if (!hit and Last.stable(left) and Last.stable(right)) {
            plan.last = .{ .left = left, .right = right, .result = result, .collection = vm.heap.collections };
        }
        f.needs_poll = true;
        if (vm.options.inline_counters) switch (plan.kind) {
            .strings => vm.stats.string_adds += 1,
            .integer => vm.stats.integer_joins += 1,
        };
        return result.bits;
    }
};

test "SSA string allocation exits before GC and propagates an allocator failure" {
    var allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var vm = try rt.Engine.init(allocator.allocator(), .{});
    defer vm.deinit();
    try vm.safepoint();
    var frame: rt.Frame = undefined;
    frame.vm = &vm;
    frame.failure = null;
    frame.needs_poll = false;
    var plan = Inline{ .left = .{ .spill = 0 }, .right = .{ .spill = 1 }, .kind = .strings };
    const suffix: [512]u8 = @splat('s');
    const spills = [_]V{ try vm.str("prefix"), try vm.str(&suffix) };

    vm.gc_requested = true;
    const live = vm.heap.live;
    try std.testing.expectEqual(V.empty.bits, Inline.commit(&frame, &plan, &spills));
    try std.testing.expect(frame.failure == null and !frame.needs_poll);
    try std.testing.expectEqual(live, vm.heap.live);
    vm.gc_requested = false;

    allocator.fail_index = allocator.alloc_index;
    allocator.resize_fail_index = allocator.resize_index;
    try std.testing.expectEqual(V.empty.bits, Inline.commit(&frame, &plan, &spills));
    try std.testing.expect(frame.failure != null and frame.failure.? == error.OutOfMemory);
    allocator.fail_index = std.math.maxInt(usize);
    allocator.resize_fail_index = std.math.maxInt(usize);
    try vm.collect();
}

test "repeated SSA joins keep weak results only until the next sweep" {
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    var f: rt.Frame = undefined;
    f.vm = &vm;
    f.failure = null;
    f.needs_poll = false;
    var plan = Inline{ .left = .{ .spill = 0 }, .right = .{ .spill = 1 }, .kind = .strings };
    const suffix: [160]u8 = @splat('z');
    var spills = [_]V{ try vm.str("one"), try vm.str(&suffix) };
    for (spills) |v| try vm.retain(v);
    try vm.collect();
    const baseline = vm.heap.live;
    for ([_]bool{ true, false }) |minor| {
        const result = V{ .bits = Inline.commit(&f, &plan, &spills) };
        try std.testing.expectEqual(baseline + 1, vm.heap.live);
        try std.testing.expectEqualStrings("one" ++ &suffix, result.bytes());
        try std.testing.expectEqual(result.bits, Inline.commit(&f, &plan, &spills));
        try std.testing.expectEqual(baseline + 1, vm.heap.live);
        try vm.requestCollection(minor);
        try std.testing.expectEqual(baseline, vm.heap.live);
    }
    for (spills) |v| vm.release(v);

    // Reuse a host-owned literal address without triggering a collection.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    spills[0] = try V.literal(arena.allocator(), "two");
    const a = V{ .bits = Inline.commit(&f, &plan, &spills) };
    spills[0].ptr(@import("value.zig").String).data = "six";
    const b = V{ .bits = Inline.commit(&f, &plan, &spills) };
    try std.testing.expectEqualStrings("two" ++ &suffix, a.bytes());
    try std.testing.expectEqualStrings("six" ++ &suffix, b.bytes());
    try std.testing.expect(f.failure == null and f.needs_poll);
}
