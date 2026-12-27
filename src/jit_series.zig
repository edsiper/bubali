//! Eliminate counted loops made up of exact, additive integer recurrences.
//! A step independent of the loop has degree zero. Adding a degree-d
//! expression at each step gives a variable of degree d+1 in the trip
//! count. Products add degrees. A cycle with no such proof is rejected.
//!
//! The JIT emits a leaf for one iteration. Once the input magnitudes prove
//! all JS arithmetic exact, at most five evaluations give the finite
//! differences needed to evaluate every live-out at the exit. No value is
//! committed on a failed proof, including the overflow checks in the final
//! integer interpolation. The usual scalar JIT then runs the original loop.
const std = @import("std");
const bc = @import("bytecode.zig");
const loop = @import("jit_loop.zig");
const V = bc.Value;
const Frame = @import("vm.zig").Frame;
const Field = struct { reg: bc.Index, key: bc.Index, write: bool };
const field_bit: bc.Index = 1 << 31;

// Only numeric values are carried across an iteration. Distinguish
// guarded addresses from ordinary register indices in the final stores.
fn address(f: *Frame, reg: bc.Index) *V {
    return if (reg & field_bit != 0) f.scratch.field_slots[reg & ~field_bit] else &f.registers[reg];
}

const max_exact = 9007199254740991;
const max_degree = 5;
const max_nodes = 48;
const max_outputs = 8;
const Id = u8;
const invalid = 255;
const State = [max_nodes]i64;
const Entry = *const fn (*State) callconv(.c) void;
pub const Hook = *const fn (*anyopaque, *const Program) callconv(.c) bc.Status;
const Input = struct { reg: bc.Index = bc.none, index: Id, value: i64 = 0 };
const Update = struct { reg: bc.Index, index: Id, next: Id, degree: u8 };
const Bound = struct {
    kind: enum { sum, product, accumulate },
    index: Id,
    a: Id,
    b: Id,
};
const Call = struct { load: bc.Index, site: bc.Index, target: *bc.Code };
const Delta = struct { term: Id, subtract: bool };
fn increment(src: *const loop.Plan, index: Id) ?Delta {
    const next = src.nodes[index].next;
    if (next == invalid) return null;
    const op = src.nodes[next];
    if (op.op == .add and op.right == index) return .{ .term = op.left, .subtract = false };
    if ((op.op == .add or op.op == .sub) and op.left == index) return .{ .term = op.right, .subtract = op.op == .sub };
    return null;
}

fn integer(v: V) ?i64 {
    if (!v.isNumber()) return null;
    const n = v.asNum();
    if (!(@abs(n) <= max_exact and n == @trunc(n))) return null;
    return @intFromFloat(n);
}

pub const Program = struct {
    calls: [loop.max_calls]Call = undefined,
    num_calls: u8 = 0,
    condition_calls: u8 = 0,
    fields: [loop.max_fields]Field = undefined,
    field_count: u8 = 0,
    field_accesses: u8 = 0,
    condition_fields: u8 = 0,
    counter: Id = undefined,
    limit: Id = undefined,
    stride: Delta = undefined,
    ascending: bool = undefined,
    inclusive: bool = undefined,
    inputs: [loop.max_slots]Input = undefined,
    input_count: u8 = 0,
    outputs: [max_outputs]Update = undefined,
    output_count: u8 = 0,
    proof: [max_nodes]Bound = undefined,
    proof_count: u8 = 0,
    degree: u8 = 0,
    uniform_limit: u64 = 0,
    offset: u32 = 0,
    entry: Entry = undefined,

    pub fn analyze(src: *const loop.Plan, code: *const bc.Code) ?Program {
        if (src.len > max_nodes or src.num_regions != 0 or src.output != null or src.has_members or src.bigint_only or src.comparison == invalid) return null;
        const comparison = src.nodes[src.comparison];
        var p = Program{
            .num_calls = src.num_calls,
            .condition_calls = src.condition_calls,
            .field_count = src.num_fields,
            .field_accesses = src.field_accesses,
            .condition_fields = src.condition_fields,
        };
        // A literal name on a fixed local object, or a read-only numeric
        // binding. Call-relative captures need a separate closure guard.
        for (src.fields[0..src.num_fields], 0..) |field, i| {
            if (field.binding or (field.key != bc.none and field.reg & loop.binding_flag != 0) or
                (field.write and field.key == bc.none)) return null;
            p.fields[i] = .{ .reg = field.reg, .key = field.key, .write = field.write };
        }
        // The numeric planner already expanded these functions. Keep the
        // checks for the exact targets that supplied their arithmetic.
        for (src.calls[0..src.num_calls], 0..) |call, i| {
            if (code.insts[call.load].op == .get) return null;
            p.calls[i] = .{
                .load = call.load,
                .site = call.site,
                .target = code.insts[call.site].callTarget() orelse return null,
            };
        }
        var degrees: [max_nodes]u8 = @splat(invalid);
        var remaining: usize = src.len - 1;
        for (src.nodes[0..src.len], 0..) |n, i| {
            if (i == src.comparison) continue;
            switch (n.op) {
                .object, .to_key => {
                    // Metadata for the field guards, never integer operands.
                    if (n.last != 0 or n.next != invalid or n.left != invalid) return null;
                    degrees[i] = 0;
                    remaining -= 1;
                },
                .read_local, .field, .constant => {
                    if (p.input_count == p.inputs.len) return null;
                    p.inputs[p.input_count] = if (n.op == .constant)
                        .{ .index = @intCast(i), .value = integer(n.value) orelse return null }
                    else
                        .{ .index = @intCast(i), .reg = if (n.op == .field) field_bit | n.reg else n.reg };
                    p.input_count += 1;
                    if (n.next == invalid) {
                        degrees[i] = 0;
                        remaining -= 1;
                    }
                },
                .add, .sub, .mul, .neg => {},
                else => return null,
            }
        }
        // The order of these rules is also the evaluation order for the
        // magnitude bounds at entry. It is not in general bytecode order.
        while (remaining != 0) {
            const before = remaining;
            for (src.nodes[0..src.len], 0..) |n, i| {
                if (i == src.comparison or degrees[i] != invalid) continue;
                const id: Id = @intCast(i);
                if (n.op == .read_local or n.op == .field) {
                    const change = increment(src, id) orelse return null;
                    const degree = degrees[change.term];
                    if (degree == invalid) continue;
                    if (degree >= max_degree or p.output_count == max_outputs) return null;
                    degrees[i] = degree + 1;
                    p.degree = @max(p.degree, degrees[i]);
                    p.outputs[p.output_count] = .{ .reg = if (n.op == .field) field_bit | n.reg else n.reg, .index = id, .next = n.next, .degree = degrees[i] };
                    p.output_count += 1;
                    p.proof[p.proof_count] = .{ .kind = .accumulate, .index = id, .a = id, .b = change.term };
                } else {
                    const a = degrees[n.left];
                    const b = degrees[n.right];
                    if (a == invalid or b == invalid) continue;
                    degrees[i] = if (n.op == .mul) a + b else @max(a, b);
                    if (degrees[i] > max_degree) return null;
                    p.proof[p.proof_count] = .{ .kind = if (n.op == .mul) .product else .sum, .index = id, .a = n.left, .b = n.right };
                }
                remaining -= 1;
                p.proof_count += 1;
            }
            if (before == remaining) return null;
        }
        const swap = degrees[comparison.left] == 0;
        p.counter = if (swap) comparison.right else comparison.left;
        p.limit = if (swap) comparison.left else comparison.right;
        if (degrees[p.counter] != 1 or degrees[p.limit] != 0 or src.nodes[p.counter].op != .read_local) return null;
        p.stride = increment(src, p.counter) orelse return null;
        p.ascending = (comparison.op == .lt or comparison.op == .le) != swap;
        p.inclusive = comparison.op == .le or comparison.op == .ge;
        return p;
    }

    pub fn emit(p: *Program, src: *const loop.Plan, backend: anytype, hook: Hook) !void {
        // Magnitude rules are monotone in every input and in the trip
        // count. Do the common case's proof once, at compile time.
        const skip = try backend.loopStub(p, hook, src.tail + 1);
        try p.leaf(src, backend);
        backend.recursivePatch(skip, backend.position());
    }

    fn leaf(p: *Program, src: *const loop.Plan, backend: anytype) !void {
        p.uniform_limit = p.uniformLimit();
        p.offset = backend.position();
        try backend.leafStart();
        for (src.nodes[0..src.len], 0..) |n, i| {
            if (n.left == invalid or i == src.comparison) continue;
            try backend.seriesOp(n.op, @intCast(i), n.left, n.right);
        }
        try backend.scalarReturn();
    }

    pub fn link(p: *Program, code: [*]const u8) void {
        p.entry = @ptrCast(@alignCast(code + p.offset));
    }

    inline fn checkedCount(p: *const Program, state: *State, magnitude: u64) ?u64 {
        p.entry(state);
        const count = p.tripCount(state) orelse return null;
        if (@max(magnitude, count) > p.uniform_limit and !p.prove(state, count)) return null;
        return count;
    }

    fn tripCount(p: *const Program, state: *const State) ?u64 {
        const first = state[p.counter];
        const bound = state[p.limit];
        const delta = state[p.stride.term];
        // The first native evaluation uses wrapping machine instructions.
        // Establish these bounds before using any result in checked math.
        if (@abs(bound) > max_exact or @abs(delta) > max_exact) return null;
        const stride = if (p.stride.subtract) -delta else delta;
        const by = if (p.ascending) stride else -stride;
        if (by <= 0) return null;
        const distance = (if (p.ascending) bound - first else first - bound) + @as(i64, @intFromBool(p.inclusive));
        if (distance <= 0) return null;
        const n = if (by == 1) distance else 1 + @divTrunc(distance - 1, by);
        if (n < 32 or n > std.math.maxInt(u32)) return null;
        return @intCast(n);
    }

    fn uniformLimit(p: *const Program) u64 {
        var state: State = undefined;
        // Search powers of two. The tighter per-input proof remains
        // available for large or asymmetric inputs at loop entry.
        var lo: u6 = 0;
        var hi: u6 = 53;
        while (hi - lo > 1) {
            const bit = lo + (hi - lo) / 2;
            const bound = @as(i64, 1) << bit;
            for (p.inputs[0..p.input_count]) |v| {
                state[v.index] = if (v.reg == bc.none) v.value else bound;
            }
            if (p.prove(&state, @intCast(bound))) lo = bit else hi = bit;
        }
        return if (lo == 0) 0 else @as(u64, 1) << lo;
    }

    fn prove(p: *const Program, values: *const State, count: u64) bool {
        var limits: [max_nodes]u64 = undefined;
        for (p.inputs[0..p.input_count]) |input| limits[input.index] = @abs(values[input.index]);
        for (p.proof[0..p.proof_count]) |rule| {
            const a = limits[rule.a];
            const b = limits[rule.b];
            const limit = switch (rule.kind) {
                .sum => a + b,
                .product => a *| b,
                .accumulate => a +| count *| b,
            };
            if (limit > max_exact) return false;
            limits[rule.index] = limit;
        }
        return true;
    }
};

pub fn run(ptr: *anyopaque, p: *const Program) callconv(.c) bc.Status {
    const f: *Frame = @ptrCast(@alignCast(ptr));
    if (f.fuel_limited) return .deopt;
    if (p.num_calls != 0) {
        if (!f.inline_allowed) return .deopt;
        for (p.calls[0..p.num_calls]) |call| {
            if (f.code.insts[call.site].callTarget() != call.target) return .deopt;
            if (@import("execution.zig").loopTarget(ptr, call.load, call.site) != .done) return .deopt;
        }
    }
    // No calls, allocation or collection are possible between obtaining
    // these addresses and committing the updates. Accessors, read-only
    // destinations and aliases all take the original loop.
    for (p.fields[0..p.field_count], 0..) |field, i| {
        const flags = @as(u32, @intCast(i)) | (@as(u32, @intFromBool(field.write)) << 8);
        if (@import("execution.zig").fieldGuard(ptr, field.reg, field.key, flags) != .done) return .deopt;
    }
    var state: State = undefined;
    var magnitude: u64 = 0;
    for (p.inputs[0..p.input_count]) |input| {
        const v = if (input.reg == bc.none) input.value else integer(address(f, input.reg).*) orelse return .deopt;
        state[input.index] = v;
        magnitude = @max(magnitude, @abs(v));
    }
    const outputs = p.outputs[0..p.output_count];
    for (outputs) |out| {
        // An integer recurrence starting at positive zero or a nonzero
        // integer cannot produce -0 through exact addition or subtraction.
        if (address(f, out.reg).*.is(V.num(-0.0))) return .deopt;
    }
    const count = p.checkedCount(&state, magnitude) orelse return .deopt;
    if (p.output_count == 2 and p.degree <= 3) {
        if (!pair(f, p, &state, count)) return .deopt;
        f.vm.stats.series_pairs += 1;
    } else if (!general(f, p, &state, count)) return .deopt;
    f.vm.stats.register_loop_entries += 1;
    if (p.num_calls != 0 and f.vm.options.inline_counters) {
        f.vm.stats.inline_hits +|= count * p.num_calls + p.condition_calls;
    }
    if (p.field_accesses != 0 and f.vm.options.inline_counters) {
        f.vm.stats.property_hits +|= count * p.field_accesses + p.condition_fields;
    }
    f.vm.stats.series_loops += 1;
    f.vm.stats.series_iterations +|= count;
    return .done;
}

/// A counter and one additive recurrence need only the preceding
/// increments. The proof bounds each single increment times the full
/// count, including for the induction variable. Differences between
/// increments can be larger, so check their contributions separately.
const Pair = struct { counter: i64, sum: i64 };

fn solvePair(p: *const Program, state: *State, count: u64) ?Pair {
    const first: usize = @intFromBool(p.outputs[0].index != p.counter);
    const counter = p.outputs[first];
    const out = p.outputs[first ^ 1];
    const n: i64 = @intCast(count);
    const begin = state[counter.index];
    const second = state[counter.next];
    const step = second - begin;
    const end = begin + step * n;
    const initial = state[out.index];
    const v1 = state[out.next];
    const d1 = v1 - initial;
    var value = initial + n * d1;
    if (out.degree >= 2) {
        state[counter.index] = second;
        state[out.index] = v1;
        p.entry(state);
        const v2 = state[out.next];
        const d2 = (v2 - v1) - d1;
        // count is at most 2^32-1, so C(count,2) fits a signed word.
        const choose2: i64 = @intCast((count * (count - 1)) >> 1);
        value = addTerm(value, choose2, d2) orelse return null;
        if (out.degree == 3) {
            state[counter.index] = state[counter.next];
            state[out.index] = v2;
            p.entry(state);
            const d3 = (state[out.next] - v2) - (v2 - v1) - d2;
            if (d3 != 0) {
                const numerator = @mulWithOverflow(choose2, n - 2);
                if (numerator[1] != 0) return null;
                value = addTerm(value, @divExact(numerator[0], 3), d3) orelse return null;
            }
        }
    }
    std.debug.assert(@abs(end) <= max_exact and @abs(value) <= max_exact);
    return .{ .counter = end, .sum = value };
}

fn pair(f: *Frame, p: *const Program, state: *State, count: u64) bool {
    const first: usize = @intFromBool(p.outputs[0].index != p.counter);
    const counter = p.outputs[first];
    const out = p.outputs[first ^ 1];
    const values = solvePair(p, state, count) orelse return false;
    address(f, counter.reg).* = V.int(values.counter);
    address(f, out.reg).* = V.int(values.sum);
    return true;
}

pub const Inline = struct {
    program: Program,
    destination: bc.Index,
    counter: bool,

    // Map the effect-free prologue onto the already evaluated arguments.
    // A miss leaves the caller at the original call with every operand
    // intact. An observed series in the callee is only a selection hint.
    const Argument = struct { reg: bc.Index = bc.none, value: i64 = 0 };
    const limit = 96;

    pub fn analyze(site: bc.Inst, src: *loop.Plan) ?Inline {
        if (site.op != .call or site.evalScope() != null or site.d == bc.none or site.e == bc.none) return null;
        const code = site.callTarget() orelse return null;
        const image = code.optimized orelse return null;
        if (image.series.len == 0 or code.owner == null or !code.activated or code.tiering.request != .normal or
            code.call_sites != 0 or code.regs > limit or code.insts.len > limit or code.length > site.e or
            std.mem.findScalar(bool, code.boxed, true) != null) return null;
        const params = @import("jit_parameters.zig").analyze(code, &@as([limit]bool, @splat(false))) orelse return null;
        const body = code.insts;
        var tail = params.end;
        while (tail < body.len and body[tail].op != .loop) : (tail += 1) {}
        if (tail + 2 >= body.len or body[tail].a < params.end or body[tail + 1].op != .read_local or
            body[tail + 2].op != .ret or body[tail + 2].a != body[tail + 1].a) return null;
        for (body[0 .. tail + 3]) |ins| if (ins.handler != bc.none) return null;
        const result = body[tail + 1].b;
        var slots: [limit]?Argument = @splat(null);
        for (0..params.count) |i| {
            const arg = Argument{ .reg = site.d + @as(bc.Index, @intCast(i)) };
            slots[3 + i] = arg;
            slots[params.temporary + i] = arg;
        }
        for (body[params.end..body[tail].a]) |ins| {
            switch (ins.op) {
                .declare_local => slots[ins.a] = null,
                .constant => {
                    if (ins.c != 0) return null;
                    const v = code.constants[ins.b];
                    if (v.is(V.num(-0.0))) return null;
                    slots[ins.a] = .{ .value = integer(v) orelse return null };
                },
                .init_local, .move, .read_local => slots[ins.a] = slots[ins.b] orelse return null,
                .clone_local => {},
                else => return null,
            }
        }
        for (body[body[tail].a..tail]) |ins| {
            switch (ins.op) {
                .read_local, .write_local, .clone_local, .constant, .move, .to_numeric, .inc, .dec, .lt, .le, .gt, .ge, .if_false, .neg, .add, .sub, .mul => {},
                else => return null,
            }
        }
        src.* = loop.Plan.analyze(code, tail) orelse return null;
        if (src.countdown != bc.none or src.num_fields != 0 or src.num_calls != 0) return null;
        var p = Program.analyze(src, code) orelse return null;
        if (p.output_count != 2 or p.degree > 3) return null;
        const output = if (p.outputs[0].reg == result) p.outputs[0] else if (p.outputs[1].reg == result) p.outputs[1] else return null;
        for (p.inputs[0..p.input_count]) |*in| {
            if (in.reg == bc.none) continue;
            const a = slots[in.reg] orelse return null;
            in.reg = a.reg;
            in.value = a.value;
        }
        return .{ .program = p, .destination = site.a, .counter = output.index == p.counter };
    }

    pub fn lower(site: bc.Inst, backend: anytype, success: *std.ArrayList(u32), a: std.mem.Allocator, data: *?*@import("jit_resume.zig").Storage) !bool {
        var body: loop.Plan = undefined;
        const plan = analyze(site, &body) orelse return false;
        const storage = try @import("jit_resume.zig").Storage.ensure(a, data);
        const local = try storage.arena.allocator().create(Inline);
        local.* = plan;
        try local.emit(&body, backend, site, success);
        try storage.series.append(storage.arena.allocator(), &local.program);
        return true;
    }

    // Emit a private iteration leaf into the caller's image. Feedback
    // clearing or recompiling the callee cannot unmap the leaf.
    fn emit(plan: *Inline, src: *const loop.Plan, backend: anytype, site: bc.Inst, success: *std.ArrayList(u32)) !void {
        var checks: [4]u32 = undefined;
        const n = try backend.planGuards(null, true, &checks);
        var misses: std.ArrayList(u32) = .empty;
        try backend.ssaLoad(.{ .input = site.b });
        try backend.guardInlineTarget(site.callTarget().?, &misses);
        const fallback = try backend.guardLoop(plan, &execute);
        try backend.nestedHits(1, @intFromBool(site.tail));
        try success.append(backend.allocator, try backend.decisionJump());
        try plan.program.leaf(src, backend);
        backend.resolveCall(fallback);
        for (checks[0..n]) |at| backend.resolveCall(at);
        for (misses.items) |at| backend.resolveCall(at);
    }

    // Check every input before using wrapping machine arithmetic.
    // Even a failed proof cannot expose a partial result or suppress
    // a coercion. The destination can alias any caller argument.
    fn execute(ptr: *anyopaque, plan: *const Inline) callconv(.c) bc.Status {
        const f: *Frame = @ptrCast(@alignCast(ptr));
        f.registers[plan.destination] = plan.reduce(f, f.registers) orelse return .deopt;
        return .done;
    }

    inline fn reduce(plan: *const Inline, f: *Frame, args: [*]const V) ?V {
        const p = &plan.program;
        var state: State = undefined;
        var magnitude: u64 = 0;
        for (p.inputs[0..p.input_count]) |in| {
            const v = if (in.reg == bc.none) in.value else blk: {
                const arg = args[in.reg];
                if (arg.is(V.num(-0.0))) return null;
                break :blk integer(arg) orelse return null;
            };
            state[in.index] = v;
            magnitude = @max(magnitude, @abs(v));
        }
        const count = p.checkedCount(&state, magnitude) orelse return null;
        const values = solvePair(p, &state, count) orelse return null;
        f.vm.stats.series_pairs += 1;
        f.vm.stats.series_loops += 1;
        f.vm.stats.series_iterations +|= count;
        f.vm.stats.register_loop_entries += 1;
        return V.int(if (plan.counter) values.counter else values.sum);
    }
};

/// A nested reduction consumes SSA operands. A failed proof resumes the
/// suspended caller at the evaluated call before performing any conversion.
pub const Reduction = struct {
    const recovery = @import("jit_resume.zig");
    code: *const bc.Code,
    body: loop.Plan,
    plan: Inline,

    pub noinline fn analyze(a: std.mem.Allocator, ins: bc.Inst) error{OutOfMemory}!?*const Reduction {
        var body: loop.Plan = undefined;
        var site = ins;
        site.d = 0; // Argument indices in the compact input array.
        const plan = Inline.analyze(site, &body) orelse return null;
        const result = try a.create(Reduction);
        result.* = .{ .body = body, .plan = plan, .code = site.callTarget().? };
        return result;
    }

    const Nested = struct {
        plan: Inline,
        inputs: [3]recovery.Source,

        fn run(f: *Frame, call: *const Nested, spills: [*]const V) callconv(.c) u64 {
            var inputs: [3]V = undefined;
            for (call.inputs, 0..) |source, i| inputs[i] = source.read(f, spills);
            return (call.plan.reduce(f, &inputs) orelse V.empty).bits;
        }
    };

    pub fn emit(r: *const Reduction, backend: anytype, storage: *recovery.Storage, inputs: [3]recovery.Source, live: u16, failures: *std.ArrayList(u32)) !void {
        const a = storage.arena.allocator();
        const call = try a.create(Nested);
        call.* = .{ .plan = r.plan, .inputs = inputs };
        try backend.ssaLeaf(live, @intFromPtr(call), @intFromPtr(&Nested.run), failures);
        const skip = try backend.decisionJump();
        try call.plan.program.leaf(&r.body, backend);
        backend.resolveCall(skip);
        try storage.series.append(a, &call.plan.program);
    }
};

fn addTerm(value: i64, coefficient: i64, difference: i64) ?i64 {
    const term = @mulWithOverflow(coefficient, difference);
    if (term[1] != 0) return null;
    const sum = @addWithOverflow(value, term[0]);
    if (sum[1] != 0) return null;
    return sum[0];
}

noinline fn general(f: *Frame, p: *const Program, state: *State, count: u64) bool {
    const outputs = p.outputs[0..p.output_count];
    var samples: [max_degree + 1][max_outputs]i64 = undefined;
    for (outputs, 0..) |out, i| samples[0][i] = state[out.index];
    for (1..p.degree + 1) |k| {
        if (k != 1) p.entry(state);
        for (outputs, 0..) |out, i| {
            // A recurrence always writes the result of an operation.
            // Its slot cannot overlap any of the read_local input slots.
            samples[k][i] = state[out.next];
            state[out.index] = state[out.next];
        }
    }
    // Newton's forward formula: sum C(count,k) times difference k.
    // Differences have at most 53+degree magnitude bits. Bound the
    // products and partial sums separately, before updating any register.
    var result = samples[0];
    var choose: i64 = 1;
    for (1..p.degree + 1) |k| {
        const numerator = @mulWithOverflow(choose, @as(i64, @intCast(count + 1 - k)));
        if (numerator[1] != 0) return false;
        choose = @divExact(numerator[0], @as(i64, @intCast(k)));
        for (outputs, 0..) |out, i| {
            if (k > out.degree) continue;
            for (0..out.degree + 1 - k) |j| samples[j][i] = samples[j + 1][i] - samples[j][i];
            result[i] = addTerm(result[i], choose, samples[0][i]) orelse return false;
        }
    }
    for (outputs, 0..) |out, i| {
        std.debug.assert(@abs(result[i]) <= max_exact);
        address(f, out.reg).* = V.int(result[i]);
    }
    return true;
}
