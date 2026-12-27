//! Checked, signed wide-integer loops. Numeric loop control stays a
//! Number. The body computes a new generation of BigInt values in private
//! slots, then performs its parallel assignments only after the final
//! overflow check. A side exit boxes the preceding committed generation.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const loop = @import("jit_loop.zig");
const bigint = @import("bigint.zig");
const V = bc.Value;
const invalid = 255;
const State = [loop.max_slots + 1]i256;
const Entry = *const fn (*State, usize) callconv(.c) usize;
const Input = struct { slot: u8, reg: bc.Index = bc.none, write: bool = false, literal: i256 = 0 };
pub const Hook = *const fn (*anyopaque, *const Program) callconv(.c) bc.Status;

pub const Program = struct {
    head: bc.Index,
    counter: bc.Index,
    limit: bc.Index = bc.none,
    bound: V = V.undef,
    inclusive: bool,
    inputs: [loop.max_slots]Input = undefined,
    count: u8 = 0,
    offset: u32 = 0,
    entry: Entry = undefined,

    pub fn link(p: *Program, code: [*]const u8) void {
        p.entry = @ptrCast(@alignCast(code + p.offset));
    }
    fn input(p: *Program, source: Input) void {
        p.inputs[p.count] = source;
        p.count += 1;
    }

    pub fn analyze(src: *const loop.Plan, code: *const bc.Code) ?Program {
        if (!src.counted or src.num_regions != 0 or src.num_calls != 0 or src.num_fields != 0) return null;
        const cmp = src.nodes[src.comparison];
        const counter = src.nodes[cmp.left];
        const limit = src.nodes[cmp.right];
        var p = Program{ .head = src.head, .counter = counter.reg, .inclusive = cmp.op == .le };
        if (limit.op == .constant) p.bound = limit.value else p.limit = limit.reg;
        // Unary plus has different semantics from ToNumeric on BigInt.
        for (code.insts[src.head..src.tail]) |ins| if (ins.op == .pos) return null;
        var wide: [loop.max_nodes]bool = @splat(false);
        var arithmetic = false;
        for (src.nodes[0..src.len], 0..) |n, i| {
            if (i == src.comparison or i == cmp.left or i == cmp.right or i == counter.next) continue;
            switch (n.op) {
                .read_local => p.input(.{ .slot = n.slot, .reg = n.reg, .write = n.next != invalid }),
                .bigint => {
                    const literal = std.fmt.parseInt(i256, code.keys[n.reg], 0) catch return null;
                    p.input(.{ .slot = n.slot, .literal = literal });
                },
                .constant => continue,
                .add, .sub, .band, .bor, .bxor, .neg, .bnot => {
                    if (!wide[n.left]) return null;
                    if (!n.increment and n.op != .neg and n.op != .bnot and !wide[n.right]) return null;
                    arithmetic = true;
                },
                else => return null,
            }
            wide[i] = true;
        }
        if (!arithmetic) return null;
        for (src.nodes[0..src.len], 0..) |n, i| {
            if (n.next != invalid and i != cmp.left and !wide[n.next]) return null;
        }
        return p;
    }

    pub fn emit(p: *Program, src: *const loop.Plan, backend: anytype, hook: Hook) !void {
        const skip = try backend.loopStub(p, hook, src.tail + 1);
        p.offset = backend.position();
        try backend.leafStart();
        const head = backend.position();
        const cmp = src.nodes[src.comparison];
        const step = src.nodes[cmp.left].next;
        var exits: std.ArrayList(u32) = .empty;
        for (src.nodes[0..src.len], 0..) |n, i| {
            if (i == src.comparison or i == step or n.left == invalid or n.last == 0) continue;
            if (try backend.bigintOp(n.op, n.slot, src.nodes[n.left].slot, src.nodes[n.right].slot, n.increment)) |at| {
                try exits.append(backend.allocator, at);
            }
        }
        var carries = src.*;
        carries.nodes[cmp.left].next = invalid;
        const Moves = struct {
            a: @TypeOf(backend),
            pub fn moveFloat(self: @This(), dest: u8, from: u8) !void {
                try self.a.bigintCopy(dest, from);
            }
        };
        try carries.carry(Moves{ .a = backend });
        try backend.bigintBackedge(head);
        for (exits.items) |at| backend.recursivePatch(at, backend.position());
        try backend.bigintReturn();
        backend.recursivePatch(skip, backend.position());
    }
};

pub fn run(ptr: *anyopaque, p: *const Program) callconv(.c) bc.Status {
    const f: *rt.Frame = @ptrCast(@alignCast(ptr));
    if (f.fuel_limited) return .deopt;
    const index = @import("execution.zig").initialIndex;
    const start = index(f.registers[p.counter]) orelse return .deopt;
    const limit = if (p.limit != bc.none) f.registers[p.limit] else p.bound;
    const end = (index(limit) orelse return .deopt) + @as(i64, @intFromBool(p.inclusive));
    if (end <= start) return .deopt;
    var state: State = undefined;
    for (p.inputs[0..p.count]) |input| {
        if (input.reg == bc.none) {
            state[input.slot] = input.literal;
        } else {
            const v = f.registers[input.reg];
            if (v.tag() != .bigint) return .deopt;
            state[input.slot] = bigint.get(v).toInt(i256) catch return .deopt;
        }
    }
    const count: usize = @intCast(end - start);
    const remaining = p.entry(&state, count);
    const completed = count - remaining;
    f.vm.stats.register_loop_entries += 1;
    f.vm.stats.bigint_loop_entries += 1;
    f.vm.stats.bigint_iterations += completed;
    if (remaining != 0) f.vm.stats.bigint_exits += 1;
    if (completed == 0) return .deopt;
    f.needs_poll = true;
    for (p.inputs[0..p.count]) |input| {
        if (!input.write) continue;
        f.registers[input.reg] = bigint.fromInt(f.vm, state[input.slot]) catch |err| {
            f.pc = p.head;
            f.failure = err;
            return .failed;
        };
    }
    f.registers[p.counter] = V.int(end - @as(i64, @intCast(remaining)));
    return if (remaining == 0) .done else .deopt;
}

// A scalar site can specialize independently of a surrounding loop. Keep
// full precision on large operands, but compute two single-limb operands in
// registers and place the result directly in the heap object's inline limbs.
pub fn scalar(op: bc.Op) ?@import("jit.zig").Stub {
    return switch (op) {
        inline .add, .sub, .mul, .div, .mod, .band, .bor, .bxor, .shl, .shr => |operation| struct {
            fn run(ptr: *anyopaque, pc: bc.Index) callconv(.c) bc.Status {
                const f: *rt.Frame = @ptrCast(@alignCast(ptr));
                const ins = &f.code.insts[pc];
                const a = f.registers[ins.b];
                const b = f.registers[ins.c];
                f.pc = pc;
                if (a.tag() != .bigint or b.tag() != .bigint or
                    ((operation == .div or operation == .mod) and bigint.get(b).eqlZero()))
                {
                    // No result or side effect has been committed. The
                    // original operation handles coercion or zero division.
                    ins.feedback = .generic;
                    f.code.tiering.invalidated = true;
                    return .deopt;
                }
                f.needs_poll = true;
                const value = calculate(operation, f.vm, a, b) catch |err| {
                    f.failure = err;
                    return .failed;
                };
                f.registers[ins.a] = value;
                if (f.vm.options.inline_counters) f.vm.stats.bigint_scalars += 1;
                return .done;
            }
        }.run,
        else => null,
    };
}

fn single(v: V) ?i128 {
    const n = bigint.get(v);
    if (n.len() != 1) return null;
    const magnitude: i128 = n.limbs[0];
    return if (n.isPositive()) magnitude else -magnitude;
}

fn narrow(comptime op: bc.Op, left: V, right: V) ?i128 {
    const x = single(left) orelse return null;
    const y = single(right) orelse return null;
    return switch (op) {
        .add => x + y,
        .sub => x - y,
        .mul => std.math.mul(i128, x, y) catch null,
        .div => @divTrunc(x, y),
        .mod => @rem(x, y),
        .band => x & y,
        .bor => x | y,
        .bxor => x ^ y,
        .shl, .shr => blk: {
            const width = @abs(y);
            if ((op == .shl) != (y >= 0)) break :blk x >> @intCast(@min(127, width));
            // The magnitude starts with no more than 64 significant bits.
            if (width > 63) return null;
            break :blk x << @intCast(width);
        },
        else => unreachable,
    };
}

fn calculate(comptime op: bc.Op, vm: *rt.Engine, a: V, b: V) rt.Error!V {
    if (narrow(op, a, b)) |n| return bigint.fromInt(vm, n);
    return bigint.binary(vm, op, a, b);
}
