//! Combine a chain of ordinary, effect-free getter methods into one read.
//! Methods may forward an index, as in this.list.at(i) -> this.items[i].
//! Every guard precedes the result store. On a miss the original outer
//! call still owns its receiver and evaluated arguments.
const std = @import("std");
const bc = @import("bytecode.zig");
const paths = @import("access_path.zig");
const shapes = @import("shapes.zig");
const Index = bc.Index;
const max_steps = 8;
const max_frames = 3;
const Args = [4]Index;
pub const Subscript = struct {
    reg: Index = bc.none,
    fixed: u32 = 0,
    from_end: bool = false,
};

const Source = union(enum) {
    unknown,
    value: u8,
    parameter: Index,
    receiver: Index,
    literal: u32,
    difference: Subscript,
    key: Subscript,

    fn subscript(s: Source) ?Subscript {
        return switch (s) {
            .literal => |i| .{ .fixed = i },
            .parameter => |r| .{ .reg = r },
            .difference => |i| i,
            else => null,
        };
    }
};

pub const Step = struct {
    source: union(enum) {
        field: bc.PropertyEntry,
        inherited: paths.Path,
        element: Subscript,
        length,
    },
    // If this load is followed by a call, verify its result as a function,
    // then continue on the same receiver in the nested method.
    invoke: ?*bc.Code = null,

    fn named(code: *const bc.Code, ins: bc.Inst) ?Step {
        const cache = ins.cache() orelse return null;
        const key = code.constants[ins.e - 1];
        if (!key.isString()) return null;
        const entry = cache.entries[0];
        if (entry.shape != 0 and entry.key == key.bits) {
            if (entry.shape == shapes.array) return .{ .source = .length };
            return .{ .source = .{ .field = entry } };
        }
        const path = paths.Path.data(ins, key) orelse return null;
        return .{ .source = .{ .inherited = path } };
    }
};

pub const Plan = struct {
    receiver: Index,
    steps: [max_steps]Step = undefined,
    len: u8 = 0,
    frames: u8 = 0,
    tails: u8 = 0,

    pub fn analyze(site: bc.Inst) ?Plan {
        if (site.op != .call or site.e == bc.none or site.evalScope() != null) return null;
        const target = site.callTarget() orelse return null;
        if (target.owner == null) return null;
        var p = Plan{ .receiver = bc.none, .tails = @intFromBool(site.tail) };
        var args: Args = @splat(bc.none);
        for (0..@min(site.e, args.len)) |i| args[i] = site.d + @as(u32, @intCast(i));
        if (!p.walk(target, args, site.c)) return null;
        // Existing scalar inlining already handles simple fixed-name reads.
        if (p.frames < 2 and p.steps[p.len - 1].source != .element) return null;
        return p;
    }

    fn base(p: *Plan, s: Source) ?u8 {
        return switch (s) {
            .value => |v| v,
            .parameter, .receiver => |r| blk: {
                if (p.len == 0) p.receiver = r;
                break :blk if (p.receiver == r) 0 else null;
            },
            else => null,
        };
    }

    fn walk(p: *Plan, code: *const bc.Code, args: Args, this: Index) bool {
        if (p.frames == max_frames or code.regs > 64 or code.insts.len > 52 or !code.activated or code.eval_mode or
            code.async_fn or code.generator or code.tiering.request != .normal or
            (code.kind != .method and code.kind != .function and code.kind != .arrow)) return false;
        p.frames += 1;
        const start = p.len;
        var regs: [64]Source = @splat(.unknown);
        if (code.kind != .arrow) {
            if (start != 0) regs[1] = .{ .value = start } else if (this != bc.none) regs[1] = .{ .receiver = this };
        }
        for (code.insts, 0..) |ins, pc| {
            if (ins.handler != bc.none) return false;
            switch (ins.op) {
                .declare_local => {
                    if (code.isBoxed(ins.a)) return false;
                    regs[ins.a] = .unknown;
                },
                .argument => regs[ins.a] = if (ins.b < args.len and args[ins.b] != bc.none) .{ .parameter = args[ins.b] } else .unknown,
                .move => regs[ins.a] = regs[ins.b],
                .constant => {
                    const v = code.constants[ins.b];
                    regs[ins.a] = if (v.isNumber() and v.asNum() >= 0 and v.asNum() <= std.math.maxInt(u32) and
                        v.asNum() == @trunc(v.asNum())) .{ .literal = @intFromFloat(v.asNum()) } else .unknown;
                },
                .init_local, .read_local => {
                    const local = if (ins.op == .init_local) ins.a else ins.b;
                    if (code.isBoxed(local) or regs[ins.b] == .unknown) return false;
                    regs[ins.a] = regs[ins.b];
                },
                .sub => {
                    // Collapse arr[arr.length - n] to one access on the
                    // identical array. Both operands must be exact integers.
                    if (p.len == start or p.steps[p.len - 1].source != .length or regs[ins.b] != .value or
                        regs[ins.b].value != p.len or pc + 1 >= code.insts.len) return false;
                    const next = code.insts[pc + 1];
                    if (next.op != .index_key or next.b != ins.a or (p.base(regs[next.c]) orelse return false) != p.len - 1) return false;
                    var idx = regs[ins.c].subscript() orelse return false;
                    if (idx.from_end) return false;
                    idx.from_end = true;
                    // The next element reuses the length step's id. Any
                    // independent use of the original length needs a frame.
                    for (&regs) |*v| if (v.* == .value and v.value == p.len) {
                        v.* = .unknown;
                    };
                    regs[ins.a] = .{ .difference = idx };
                    p.len -= 1;
                },
                .index_key => {
                    // Only exact numeric indices can skip ToPropertyKey.
                    if (pc + 1 >= code.insts.len) return false;
                    const next = code.insts[pc + 1];
                    if (next.op != .get or next.b != ins.c or next.c != ins.a or next.e != 0) return false;
                    regs[ins.a] = .{ .key = regs[ins.b].subscript() orelse return false };
                },
                .get => {
                    if (p.len == max_steps or ins.d != bc.none) return false;
                    const base_id = p.base(regs[ins.b]) orelse return false;
                    if (base_id != p.len) {
                        // A repeated ordinary data field can be reused until
                        // the first effect. Getters never pass this guard.
                        if (base_id >= p.len or ins.e == 0) return false;
                        const prior = p.steps[base_id];
                        if (prior.invoke != null or prior.source != .field) return false;
                        const key = bc.Value{ .bits = prior.source.field.key };
                        const name = code.constants[ins.e - 1];
                        if (!name.isString() or !std.mem.eql(u8, name.bytes(), key.bytes())) return false;
                        regs[ins.a] = .{ .value = base_id + 1 };
                        continue;
                    }
                    if (ins.e != 0) {
                        p.steps[p.len] = Step.named(code, ins) orelse return false;
                    } else {
                        if (ins.indexed != .dense or regs[ins.c] != .key) return false;
                        p.steps[p.len] = .{ .source = .{ .element = regs[ins.c].key } };
                    }
                    p.len += 1;
                    regs[ins.a] = .{ .value = p.len };
                },
                .call => {
                    // A callee in this same program shares its lifetime with
                    // the outer target even when feedback is cleared.
                    if (p.len <= start or ins.e > args.len or ins.c == bc.none or ins.extra_targets != 0 or
                        regs[ins.b] != .value or regs[ins.b].value != p.len or
                        (p.base(regs[ins.c]) orelse return false) != p.len - 1 or
                        pc + 1 >= code.insts.len or code.insts[pc + 1].op != .ret or code.insts[pc + 1].a != ins.a) return false;
                    const called = ins.callTarget() orelse return false;
                    if (called.owner != code.owner) return false;
                    var forwarded: Args = @splat(bc.none);
                    for (0..ins.e) |i| {
                        const input = regs[ins.d + i];
                        if (input != .parameter) return false;
                        forwarded[i] = input.parameter;
                    }
                    const method = &p.steps[p.len - 1];
                    if (method.source != .inherited and method.source != .field) return false;
                    method.invoke = called;
                    if (ins.tail) p.tails += 1;
                    return p.walk(called, forwarded, bc.none);
                },
                .ret => return p.len > start and regs[ins.a] == .value and regs[ins.a].value == p.len,
                else => return false,
            }
        }
        return false;
    }
};
