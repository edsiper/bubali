//! Inline forward paths through small JavaScript functions, including nested
//! helpers. Commit ordered own-data stores once every guard and calculation
//! has succeeded. Side exits restart at the original call, with all operands
//! evaluated and no callee effects to replay.
const std = @import("std");
const bc = @import("bytecode.zig");
const loop = @import("jit_loop.zig");
const Path = @import("access_path.zig").Path;
const V = bc.Value;
pub const max_fields = 12;
const Tag = @import("value.zig").Tag;
const Index = bc.Index;
const Id = u8;
const invalid = 255;
const State = [96]Id;

pub const Input = struct {
    kind: enum { literal, argument, receiver, field, computed },
    reg: Index = 0,
    value: V = V.undef,

    fn number(input: Input) bool {
        return input.kind == .computed or (input.kind == .literal and input.value.isNumber());
    }
};
pub const Predicate = struct {
    op: bc.Op,
    left: Id,
    right: Id = 0,
    expected: bc.RuntimeType = .never,
    nullish: bool = false,
    identity: ?Tag = null,

    /// A NaN-boxed reference compares unordered with any known number.
    /// Strict equality against a numeric literal needs no extra tag check.
    pub fn numeric(cond: Predicate, p: *const Plan) bool {
        if (cond.nullish or cond.identity != null) return false;
        return switch (cond.op) {
            .strict_eq => p.inputs[cond.left].number() or p.inputs[cond.right].number(),
            .lt, .le, .gt, .ge, .eq => true,
            else => false,
        };
    }
};
// Analysis-only continuation. The caller's state is immutable while
// exploring the callee, including when two returns resume the same PC.
const Caller = struct {
    site: bc.Inst,
    regs: *const State,
    next: Index,
    result: Index,
    level: u8,
    parent: ?*const Caller,
};

// Profile the first Boolean among the leading arguments of a call.
// A position is useful to a nested inlinee even if the wrapper never
// branches itself. Mixed sites retain full JavaScript truth testing.
const Flag = struct {
    reg: Index,
    value: bool,

    fn prediction(site: bc.Inst) ?Flag {
        if (site.extra_targets != 0) return null;
        return switch (site.feedback) {
            .first_true, .first_false => .{ .reg = site.d, .value = site.feedback == .first_true },
            .second_true, .second_false => .{ .reg = site.d + 1, .value = site.feedback == .second_true },
            else => null,
        };
    }
};

pub fn observe(site: *bc.Inst, regs: [*]const V) void {
    if (site.op != .call or site.e == 0 or site.e == bc.none or site.extra_targets != 0) return;
    if (site.feedback == .cold) {
        if (regs[site.d].isBool()) {
            site.feedback = if (regs[site.d].is(V.yes)) .first_true else .first_false;
        } else if (site.e >= 2 and regs[site.d + 1].isBool()) {
            site.feedback = if (regs[site.d + 1].is(V.yes)) .second_true else .second_false;
        }
    } else if (Flag.prediction(site.*)) |flag| {
        if (!regs[flag.reg].is(V.boolean(flag.value))) site.feedback = .cold;
    }
}

const Counts = struct {
    calls: u8 = 0,
    tails: u8 = 0,
};
pub const Writes = struct {
    // All slot values fit in caller-saved registers on both backends.
    slots: [4]Id = undefined,
    values: [4]Id = undefined,
    count: Id = 0,
};

const Step = union(enum) {
    invoke: struct { callee: Id, target: *const bc.Code, body: Id, tail: bool },
    result: Id,
    deopt,
    commit: struct { writes: Writes, result: Id },
    branch: struct { predicate: Predicate, yes: Id, no: Id },
};

// A raw truth test on a parameter often uses a Boolean. A numeric
// select would then fail its guard on every call. Use the tagged path
// for branching record updates when it is available.
pub fn preferTagged(plan: *const loop.Plan) bool {
    if (plan.num_regions != 0 or plan.num_fields == 0) return false;
    for (plan.fields[0..plan.num_fields]) |field| if (field.write) {
        for (plan.nodes[0..plan.len]) |n| {
            if (n.op == .not and plan.nodes[n.left].op == .argument) return true;
        }
        break;
    };
    return false;
}

pub const Plan = struct {
    inputs: [48]Input = undefined,
    count: Id = 0,
    fields: [max_fields]loop.Field = undefined,
    origins: [max_fields]*bc.Code = undefined,
    callee: Index,
    expressions: [loop.max_regions]loop.Node = undefined,
    expression_count: Id = 0,
    field_count: Id = 0,
    steps: [32]Step = undefined,
    len: Id = 0,
    root: Id = invalid,
    pending: Writes = .{},
    numbers: u64 = 0,
    budget: u16 = 320,
    frames: u8 = 1,
    speculate: bool,
    flag: ?Flag,

    fn eligible(site: bc.Inst) bool {
        const code = site.callTarget() orelse return false;
        if (code.tiering.request != .normal or site.op != .call or site.evalScope() != null or site.e == bc.none or code.eval_mode or code.async_fn or
            code.generator or code.regs > 96 or code.insts.len > 144 or code.insts.len < 4) return false;
        return code.kind == .function or code.kind == .method or code.kind == .arrow;
    }

    pub fn analyze(site: bc.Inst) ?Plan {
        if (!eligible(site)) return null;
        var p = Plan{ .speculate = site.feedback != .generic, .callee = site.b, .flag = Flag.prediction(site) };
        p.root = p.path(site, @splat(invalid), 0, 0, null);
        if (p.root == invalid or p.steps[p.root] == .result) return null;
        // An explicit deoptimization is a side exit, never a reason to
        // inline a body which cannot return on any path.
        for (p.steps[0..p.len]) |step| if (step == .result or step == .commit) return p;
        return null;
    }

    /// A branch may have an inexpensive return on just one arm. If a
    /// trained call, membership test or captured write lies
    /// outside the tree, let the SSA compiler try both arms first.
    pub fn partial(p: *const Plan, code: *const bc.Code) bool {
        for (p.steps[0..p.len]) |step| {
            if (step == .branch and (step.branch.yes == invalid or step.branch.no == invalid)) break;
        } else return false;
        for (code.insts, 0..) |ins, pc| {
            if (ins.op == .write_up or (ins.op == .has and ins.feedback == .named_membership)) return true;
            if (ins.op != .call) continue;
            if (trainedPredicate(code, pc)) return true;
            const target = ins.callTarget() orelse continue;
            if (!target.activated) continue;
            if (!p.coversTarget(target)) return true;
        }
        return false;
    }

    // A guarded builtin feeding a branch can expose a whole return
    // path. Require the original call's result, consumed immediately.
    fn trainedPredicate(code: *const bc.Code, pc: usize) bool {
        if (pc + 1 >= code.insts.len) return false;
        const site = code.insts[pc];
        const use = code.insts[pc + 1];
        if ((use.op != .if_true and use.op != .if_false) or use.a != site.a) return false;
        const info = site.builtinCall();
        if (info.revision == 0 or info.via_call) return false;
        return switch (info.intrinsic) {
            .is_array, .has_own, .own_method, .own_call, .map_has, .set_has, .regexp_test, .includes, .startsWith, .endsWith => true,
            else => false,
        };
    }

    fn coversTarget(p: *const Plan, target: *const bc.Code) bool {
        for (p.steps[0..p.len]) |part| {
            if (part == .invoke and part.invoke.target == target) return true;
        }
        return false;
    }

    /// Prefer an SSA region that covers the whole body and adds a
    /// call, membership test or write beyond the decision tree. With
    /// explicit exits, require an additional trained operation and
    /// restrict every exit to an unobserved branch of the root.
    pub fn extendsCoverage(p: *const Plan, graph: *const @import("jit_inline.zig").Graph) bool {
        var covered = false;
        var complete = true;
        for (graph.steps.items) |step| switch (step.op) {
            .exit => {
                complete = false;
                const state = step.before orelse return false;
                if (state.code != graph.root or !@import("jit_inline.zig").Graph.untrained(state.code, state.pc)) return false;
            },
            .membership => {
                if (step.before.?.code == graph.root) covered = true;
            },
            .builtin_op => {
                const state = step.before orelse continue;
                if (state.code == graph.root and trainedPredicate(state.code, state.pc)) covered = true;
            },
            .target => |code| {
                const state = step.before orelse continue;
                if (state.code != graph.root) continue;
                const ins = state.code.insts[state.pc];
                if (ins.op != .call or ins.flags.samples < 2) continue;
                if (!p.coversTarget(code)) covered = true;
            },
            else => {},
        };
        return covered or (complete and (graph.calls > 1 or graph.writes != 0));
    }

    fn input(p: *Plan, item: Input) Id {
        for (p.inputs[0..p.count], 0..) |v, i| if (v.kind == item.kind and v.reg == item.reg and v.value.is(item.value)) return @intCast(i);
        if (p.count == p.inputs.len) return invalid;
        p.inputs[p.count] = item;
        p.count += 1;
        return p.count - 1;
    }

    fn literal(p: *Plan, v: V) Id {
        return p.input(.{ .kind = .literal, .value = v });
    }

    fn push(p: *Plan, step: Step) Id {
        if (p.len == p.steps.len) return invalid;
        p.steps[p.len] = step;
        p.len += 1;
        return p.len - 1;
    }

    fn usable(p: *const Plan, id: Id) bool {
        // A receiver may need boxing or substitution of the global object.
        // Consume it only behind an ordinary-object property guard.
        return id != invalid and p.inputs[id].kind != .receiver;
    }

    fn field(p: *Plan, code: *bc.Code, pc: Index, base: Id, key: Id) Id {
        const ins = code.insts[pc];
        if (base == invalid or key == invalid or ins.d != bc.none or ins.cache() == null or ins.feedback.viewAccessor()) return invalid;
        const object = p.inputs[base];
        const property = p.inputs[key];
        if ((object.kind != .argument and object.kind != .receiver and object.kind != .field) or property.kind != .literal or
            !property.value.isString() or property.value.ptr(@import("value.zig").String).header.kind != .literal) return invalid;
        const parent: Id = if (object.kind == .field) @intCast(object.reg) else invalid;
        const write = ins.op == .set;
        const name = property.value.bytes();
        // Forward the most recent assignment through a read of exactly
        // the same object and key. Another object can alias the first,
        // including through the prototype chain. Refuse that path.
        if (!write) {
            var j = p.pending.count;
            while (j > 0) {
                j -= 1;
                const previous = p.fields[p.pending.slots[j]];
                if (!std.mem.eql(u8, previous.name, name)) continue;
                if (previous.parent != parent or previous.reg != object.reg) return invalid;
                return p.pending.values[j];
            }
        }
        // Reads can use an inherited slot. A write always needs its own
        // independent writable-slot and remembered-set checks.
        for (p.fields[0..p.field_count], 0..) |f, i| {
            if (!f.binding and f.parent == parent and f.reg == object.reg and f.write == write and std.mem.eql(u8, f.name, name))
                return p.input(.{ .kind = .field, .reg = @intCast(i) });
        }
        if (p.field_count == p.fields.len) return invalid;
        const slot = p.field_count;
        p.origins[slot] = code;
        p.fields[slot] = .{ .reg = object.reg, .parent = parent, .key = pc, .name = name, .literal = property.value, .feedback = ins.cache(), .initial = invalid, .current = invalid, .write = write };
        p.field_count += 1;
        return p.input(.{ .kind = .field, .reg = slot });
    }

    fn inherited(p: *const Plan, i: usize) ?Path {
        const f = p.fields[i];
        if (f.binding or f.write or f.firstShape() != null) return null;
        const ins = p.origins[i].insts[f.key];
        if (ins.e == 0 or !p.origins[i].constants[ins.e - 1].is(f.literal)) return null;
        return Path.data(ins, f.literal);
    }

    fn binding(p: *Plan, code: *bc.Code, pc: Index) Id {
        const ins = code.insts[pc];
        if (ins.op == .read_global) {
            if (ins.b >= code.globals.len) return invalid;
            for (p.pending.slots[0..p.pending.count]) |slot| {
                if (std.mem.eql(u8, p.fields[slot].name, code.keys[ins.b])) return invalid;
            }
        }
        for (p.fields[0..p.field_count], 0..) |f, i| {
            if (!f.binding) continue;
            const origin = p.origins[i];
            const old = origin.insts[f.key];
            if (old.op != ins.op) continue;
            if (if (ins.op == .read_global) std.mem.eql(u8, origin.keys[old.b], code.keys[ins.b]) else old.b == ins.b)
                return p.input(.{ .kind = .field, .reg = @intCast(i) });
        }
        if (p.field_count == p.fields.len) return invalid;
        const slot = p.field_count;
        p.origins[slot] = code;
        p.fields[slot] = .{ .reg = p.callee, .binding = true, .key = pc, .name = "", .initial = invalid, .current = invalid };
        p.field_count += 1;
        return p.input(.{ .kind = .field, .reg = slot });
    }

    fn objectGuarded(p: *const Plan, item: Input) bool {
        for (p.fields[0..p.field_count]) |f| {
            if (f.binding) continue;
            if (item.kind == .field) {
                if (f.parent == item.reg) return true;
            } else if (f.parent == invalid and f.reg == item.reg) return true;
        }
        return false;
    }

    // A sloppy receiver is safe to return only when a property guard
    // has ruled out boxing or substitution of the global object.
    fn materialize(p: *Plan, id: Id) Id {
        if (id == invalid or p.usable(id)) return id;
        const item = p.inputs[id];
        if (!p.objectGuarded(item)) return invalid;
        return p.input(.{ .kind = .argument, .reg = item.reg });
    }

    // Accumulate an ordered list for this path. No store occurs before
    // all receiver, value, nested target and branch checks have succeeded.
    fn addStore(p: *Plan, code: *bc.Code, pc: Index, regs: *const State) bool {
        const ins = code.insts[pc];
        const n = p.pending.count;
        if (n == p.pending.slots.len or ins.e == 0 or ins.handler != bc.none) return false;
        if (ins.hasTransition()) return false;
        const dest = p.field(code, pc, regs[ins.a], regs[ins.b]);
        if (dest == invalid) return false;
        const value = p.materialize(regs[ins.c]);
        if (value == invalid) return false;
        p.pending.slots[n] = @intCast(p.inputs[dest].reg);
        p.pending.values[n] = value;
        p.pending.count += 1;
        return true;
    }

    // Missing arguments are literal undefined. Convert side-effect-free
    // primitives only for this operand. Keep the original value available
    // for a later tagged return or equality test.
    fn numericInput(p: *Plan, id: Id) Id {
        if (!p.usable(id)) return invalid;
        if (p.requireNumber(id)) return id;
        const item = p.inputs[id];
        if (item.kind != .literal) return invalid;
        const v = item.value;
        if (v.is(V.undef)) return p.literal(V.nan);
        if (v.is(V.nil) or v.is(V.no)) return p.literal(V.zero);
        if (v.is(V.yes)) return p.literal(V.int(1));
        return invalid;
    }

    // All inputs, including those from speculative arms, are checked
    // before evaluation. These operations on Numbers have no JS effects.
    fn expression(p: *Plan, ins: bc.Inst, regs: *const State) Id {
        const x = p.numericInput(regs[ins.b]);
        if (x == invalid) return invalid;
        const y = switch (ins.op) {
            .pos, .to_numeric => return x,
            .inc, .dec => p.literal(V.int(1)),
            .neg => p.literal(V.num(-0.0)),
            .bnot => p.literal(V.zero),
            else => p.numericInput(regs[ins.c]),
        };
        if (y == invalid) return invalid;
        const op: bc.Op = switch (ins.op) {
            .inc => .add,
            .dec => .sub,
            else => ins.op,
        };
        if (p.inputs[x].kind == .literal and p.inputs[y].kind == .literal) {
            const left = p.inputs[x].value.asNum();
            const right = p.inputs[y].value.asNum();
            return p.literal(switch (op) {
                .neg => V.num(-left),
                .bnot => V.int(~@import("text.zig").toInt32(left)),
                else => @import("arithmetic.zig").binary(op, left, right),
            });
        }
        for (p.expressions[0..p.expression_count], 0..) |node, i| {
            if (node.op == op and node.left == x and node.right == y) return p.input(.{ .kind = .computed, .reg = @intCast(i) });
        }
        if (p.expression_count == p.expressions.len) return invalid;
        const slot = p.expression_count;
        p.expressions[slot] = .{ .op = op, .left = x, .right = y, .slot = 0 };
        p.expression_count += 1;
        return p.input(.{ .kind = .computed, .reg = slot });
    }

    fn requireNumber(p: *Plan, id: Id) bool {
        if (p.inputs[id].kind == .literal or p.inputs[id].kind == .computed) return p.inputs[id].number();
        p.numbers |= @as(u64, 1) << @intCast(id);
        return true;
    }

    /// Roll back speculative loads and type checks when an arm is rejected.
    /// In particular a cold path may try to load a method to call it.
    fn path(p: *Plan, site: bc.Inst, initial: State, pc: Index, depth: u8, caller: ?*const Caller) Id {
        if (depth > 11) return invalid;
        const pending = p.pending;
        defer p.pending = pending;
        const inputs = p.count;
        const fields = p.field_count;
        const expressions = p.expression_count;
        const length = p.len;
        const guards = p.numbers;
        const frames = p.frames;
        const result = p.walk(site, initial, pc, depth, caller);
        if (result == invalid) {
            p.count = inputs;
            p.field_count = fields;
            p.expression_count = expressions;
            p.len = length;
            p.numbers = guards;
            p.frames = frames;
        }
        return result;
    }

    fn choice(p: *Plan, predicate: Predicate, yes: Id, no: Id, invert: bool) Id {
        if (yes == invalid and no == invalid) return invalid;
        return p.push(.{ .branch = .{ .predicate = predicate, .yes = if (invert) no else yes, .no = if (invert) yes else no } });
    }

    fn walk(p: *Plan, site: bc.Inst, initial: State, start: Index, depth: u8, caller: ?*const Caller) Id {
        const code = site.callTarget().?;
        var regs = initial;
        var pc = start;
        while (pc < code.insts.len and p.budget != 0) : (pc += 1) {
            p.budget -= 1;
            const ins = code.insts[pc];
            const id: Id = switch (ins.op) {
                .declare_local => {
                    if (code.isBoxed(ins.a)) return invalid;
                    regs[ins.a] = if (ins.b == 0) invalid else p.literal(V.undef);
                    continue;
                },
                .argument => if (ins.b >= site.e)
                    p.literal(V.undef)
                else if (caller) |outer|
                    outer.regs[site.d + ins.b]
                else
                    p.input(.{ .kind = .argument, .reg = site.d + ins.b }),
                .constant => p.literal(code.constants[ins.b]),
                .move => if (ins.a == ins.b) continue else regs[ins.b],
                .init_local => if (code.isBoxed(ins.a)) return invalid else regs[ins.b],
                .read_local => if (ins.b == 1) blk: {
                    if (site.c == bc.none or code.kind == .arrow) return invalid;
                    if (caller) |outer| {
                        const receiver = outer.regs[site.c];
                        if (receiver == invalid) return invalid;
                        const source = p.inputs[receiver];
                        // A method loaded on this intermediate value
                        // already guards it as an ordinary object.
                        if (source.kind == .field and p.objectGuarded(source)) break :blk receiver;
                        if (source.kind != .receiver and source.kind != .argument) return invalid;
                        break :blk p.input(.{ .kind = .receiver, .reg = source.reg });
                    }
                    break :blk p.input(.{ .kind = .receiver, .reg = site.c });
                } else regs[ins.b],
                .read_up => if (caller == null) p.binding(code, pc) else invalid,
                .read_global => p.binding(code, pc),
                .call => {
                    // The target must stay alive with the outer code. Check
                    // each actual closure and realm before committing. The
                    // guard permits global reads in that realm, but cannot
                    // establish a nested helper's captured environment.
                    const callee = regs[ins.b];
                    const level = if (caller) |outer| outer.level + 1 else 2;
                    if (level > 3 or code.owner == null or !p.usable(callee) or ins.extra_targets != 0 or !eligible(ins)) return invalid;
                    const target = ins.callTarget().?;
                    if (target.owner != code.owner or !target.activated) return invalid;
                    const continuation = Caller{ .site = site, .regs = &regs, .next = pc + 1, .result = ins.a, .level = level, .parent = caller };
                    const body = p.path(ins, @splat(invalid), 0, depth + 1, &continuation);
                    if (body == invalid) return invalid;
                    p.frames = @max(p.frames, level);
                    return p.push(.{ .invoke = .{ .callee = callee, .target = target, .body = body, .tail = ins.tail } });
                },
                .intrinsic => {
                    if (!p.speculate or ins.e != 0) return invalid;
                    const op: bc.ShellIntrinsic = @fromBackingInt(@intCast(ins.b));
                    // The optimized frame now owns the inlined activation.
                    // A request to leave it precedes any deferred stores.
                    if (op != .DeoptimizeNow and op != ._DeoptimizeNow) return invalid;
                    return p.push(.deopt);
                },
                .write_local => if (regs[ins.a] == invalid or code.isBoxed(ins.a)) return invalid else regs[ins.b],
                .pos, .to_numeric, .inc, .dec, .neg, .bnot, .add, .sub, .mul, .div, .band, .bor, .bxor, .shl, .shr, .ushr => p.expression(ins, &regs),
                .get => p.field(code, pc, regs[ins.b], regs[ins.c]),
                .set => {
                    if (!p.addStore(code, pc, &regs)) return invalid;
                    continue;
                },
                .jump => {
                    if (ins.a <= pc) return invalid;
                    pc = ins.a - 1;
                    continue;
                },
                .if_true, .if_false, .if_defined, .if_nullish, .if_not_nullish => {
                    const arg = regs[ins.a];
                    if (!p.usable(arg) or ins.b <= pc) return invalid;
                    const op: bc.Op = switch (ins.op) {
                        .if_false => .if_true,
                        .if_not_nullish => .if_nullish,
                        else => ins.op,
                    };
                    const input_value = p.inputs[arg];
                    if (input_value.kind == .literal) {
                        const v = input_value.value;
                        const matches = switch (op) {
                            .if_true => @import("operations.zig").truthy(v),
                            .if_nullish => v.nullish(),
                            .if_defined => !v.is(V.undef),
                            else => unreachable,
                        };
                        if (matches == (op == ins.op)) pc = ins.b - 1;
                        continue;
                    }
                    const yes = p.path(site, regs, ins.b, depth + 1, caller);
                    const no = p.path(site, regs, pc + 1, depth + 1, caller);
                    return p.choice(.{ .op = op, .left = arg }, yes, no, op != ins.op);
                },
                .lt, .le, .gt, .ge, .eq, .ne, .strict_eq, .strict_ne, .not, .type_is => {
                    const x = regs[ins.b];
                    const y = if (ins.op == .not or ins.op == .type_is) x else regs[ins.c];
                    if (!p.usable(x) or !p.usable(y)) return invalid;
                    const op: bc.Op = switch (ins.op) {
                        .ne => .eq,
                        .strict_ne => .strict_eq,
                        .not => .if_true,
                        else => ins.op,
                    };
                    const x_null = op == .eq and p.inputs[x].kind == .literal and p.inputs[x].value.nullish();
                    const nullish = x_null or (op == .eq and p.inputs[y].kind == .literal and p.inputs[y].value.nullish());
                    const identity = if ((op == .eq or op == .strict_eq) and p.speculate and site.feedback != .generic)
                        @import("jit_equality.zig").identity(ins)
                    else
                        null;
                    if (!nullish and identity == null and op != .strict_eq and op != .if_true and op != .type_is and
                        (!p.requireNumber(x) or !p.requireNumber(y))) return invalid;
                    regs[ins.a] = p.literal(V.yes);
                    if (regs[ins.a] == invalid) return invalid;
                    const yes = p.path(site, regs, pc + 1, depth + 1, caller);
                    regs[ins.a] = p.literal(V.no);
                    if (regs[ins.a] == invalid) return invalid;
                    const no = p.path(site, regs, pc + 1, depth + 1, caller);
                    if (op == .type_is) return p.choice(.{ .op = op, .left = x, .expected = @fromBackingInt(@intCast(ins.c)) }, yes, no, ins.d != 0);
                    return p.choice(.{
                        .op = op,
                        .left = if (x_null) y else x,
                        .right = y,
                        .nullish = nullish,
                        .identity = if (nullish) null else identity,
                    }, yes, no, ins.op != op);
                },
                .ret => {
                    const value = p.materialize(regs[ins.a]);
                    if (value == invalid) return invalid;
                    if (caller) |outer| {
                        var state = outer.regs.*;
                        state[outer.result] = value;
                        return p.path(outer.site, state, outer.next, depth + 1, outer.parent);
                    }
                    if (p.pending.count != 0) return p.push(.{ .commit = .{ .writes = p.pending, .result = value } });
                    return p.push(.{ .result = value });
                },
                else => return invalid,
            };
            if (id == invalid or (ins.a < 3 and !(ins.op == .read_local and ins.a == 1 and ins.b == 1))) return invalid;
            regs[ins.a] = id;
        }
        return invalid;
    }

    pub fn needsNumber(p: *const Plan, slot: usize) bool {
        return p.numbers & (@as(u64, 1) << @intCast(slot)) != 0;
    }

    pub fn lower(p: *const Plan, as: anytype, site: bc.Inst, pc: Index, known: []const bool, success: *std.ArrayList(u32)) !void {
        if (p.expression_count != 0 and as.hooks.region_lengths == null) return;
        if (p.frames > 1 and as.hooks.global == null) return;
        if (as.hooks.global == null) for (p.fields[0..p.field_count], 0..) |f, i| {
            if (f.binding or p.inherited(i) != null) return;
        };
        var misses: std.ArrayList(u32) = .empty;
        var done: std.ArrayList(u32) = .empty;
        var guards: [4]u32 = undefined;
        const guard_count = try as.planGuards(site, true, &guards);
        try as.guardInlineDepth(p.frames, &misses);
        var field_numbers: [max_fields]bool = @splat(false);
        for (p.inputs[0..p.count], 0..) |source, i| {
            if (!p.needsNumber(i)) continue;
            switch (source.kind) {
                .argument => try misses.append(as.allocator, try as.guard(source.reg)),
                .field => field_numbers[source.reg] = true,
                else => unreachable,
            }
        }
        var reads: u8 = 0;
        var bindings = loop.BindingState{};
        var proofs = loop.FieldGuards{ .fields = p.fields[0..p.field_count] };
        @memcpy(proofs.numbers[0..field_numbers.len], &field_numbers);
        for (p.fields[0..p.field_count], 0..) |f, i| {
            if (f.binding) {
                const emitted = try as.bindingSlot(&bindings, p.origins[i], f, @intCast(i), field_numbers[i], &misses);
                std.debug.assert(emitted);
            } else {
                bindings = .{};
                if (p.inherited(i)) |cache| {
                    try as.inheritedField(f, cache, @intCast(i), field_numbers[i], &misses);
                } else try proofs.emit(as, i, &misses);
                reads += 1;
            }
        }
        // No region is live across a call. Use its length scratch for
        // computed bits so truth and equality helpers can clobber FP regs.
        for (p.expressions[0..p.expression_count], 0..) |n, i| {
            const rhs = p.inputs[n.right];
            try as.decisionOperands(p.inputs[n.left], rhs);
            try as.scalar(n, .{ .op = .argument, .slot = 0 }, .{ .op = if (rhs.kind == .literal) .constant else .argument, .slot = 1, .value = rhs.value });
            try as.saveDecision(@intCast(i));
        }
        var exits: std.ArrayList(u32) = .empty;
        try p.emit(as, p.root, known, &misses, &done, &exits, .{});
        if (exits.items.len != 0) try as.cold.add(as, exits.items, site.op, pc, .{ .builtin = as.hooks.deopt });
        for (done.items) |at| as.resolveCall(at);
        try as.store(site.a);
        try as.decisionHit(reads, site.tail);
        try success.append(as.allocator, try as.decisionJump());
        for (guards[0..guard_count]) |at| as.resolveCall(at);
        for (misses.items) |at| as.resolveCall(at);
    }

    /// A terminal either jumps to the shared success epilogue with the
    /// result in the return register, or immediately tries the next target.
    fn emit(p: *const Plan, as: anytype, node: Id, known: []const bool, misses: *std.ArrayList(u32), done: *std.ArrayList(u32), exits: *std.ArrayList(u32), nested: Counts) error{ OutOfMemory, CodeTooLarge }!void {
        if (node == invalid) {
            try misses.append(as.allocator, try as.decisionJump());
            return;
        }
        switch (p.steps[node]) {
            .deopt => try exits.append(as.allocator, try as.decisionJump()),
            .invoke => |call| {
                try as.decisionResult(p.inputs[call.callee]);
                try as.guardInlineTarget(call.target, misses);
                return p.emit(as, call.body, known, misses, done, exits, .{
                    .calls = nested.calls + 1,
                    .tails = nested.tails + @as(u8, @intFromBool(call.tail)),
                });
            },
            .result => |id| {
                if (nested.calls != 0) try as.nestedHits(nested.calls, nested.tails);
                try as.decisionResult(p.inputs[id]);
                try done.append(as.allocator, try as.decisionJump());
            },
            .commit => |write| {
                if (nested.calls != 0) try as.nestedHits(nested.calls, nested.tails);
                try as.decisionStore(p, write.writes, p.inputs[write.result]);
                try done.append(as.allocator, try as.decisionJump());
            },
            .branch => |b| {
                // A one-sided inline tree can omit the general truthiness
                // call and cold edge entirely. No deferred write has run
                // yet, so a miss safely restarts the outermost call.
                if (b.predicate.op == .if_true and as.hooks.boolean_guards != null) {
                    if (p.flag) |flag| {
                        const input_value = p.inputs[b.predicate.left];
                        const other = if (flag.value) b.no else b.yes;
                        if (other == invalid and input_value.kind == .argument and input_value.reg == flag.reg) {
                            const hot = if (flag.value) b.yes else b.no;
                            // Inlining a no-op arm is a conditional call.
                            // The other arm can use the ordinary call path
                            // and return to this image, including when it
                            // changes state watched by the caller.
                            const skip = if (hot != invalid and p.steps[hot] == .result) blk: {
                                const result = p.inputs[p.steps[hot].result];
                                break :blk result.kind == .literal and result.value.is(V.undef);
                            } else false;
                            try as.decisionBoolean(flag.reg, flag.value, if (skip) misses else exits);
                            return p.emit(as, hot, known, misses, done, exits, nested);
                        }
                    }
                }
                const no = if (b.predicate.identity) |tag| blk: {
                    const first = p.inputs[b.predicate.left];
                    const second = p.inputs[b.predicate.right];
                    const strict = b.predicate.op == .strict_eq;
                    const x_num = first.number() or (first.kind == .argument and known[first.reg]);
                    const y_num = second.number() or (second.kind == .argument and known[second.reg]);
                    // A strict comparison of a known number to a guarded
                    // object or symbol has a statically false result.
                    if (strict and x_num != y_num) {
                        try as.decisionTag(if (x_num) second else first, tag, exits);
                        return p.emit(as, b.no, known, misses, done, exits, nested);
                    }
                    break :blk try as.decisionIdentity(first, second, tag, strict, exits);
                } else try as.decisionTest(p, b.predicate);
                try p.emit(as, b.yes, known, misses, done, exits, nested);
                as.resolveCall(no);
                try p.emit(as, b.no, known, misses, done, exits, nested);
            },
        }
    }
};
