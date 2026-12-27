//! Specialize a closed, recursive numeric function to an internal calling
//! convention. Guards run once at the outer invocation. Every path in the
//! body must be free of observable effects and must return a number. A depth
//! failure can therefore unwind to the ordinary entry without replaying JS.
const std = @import("std");
const bc = @import("bytecode.zig");
const Index = bc.Index;
const max_slots = @import("jit_loop.zig").max_slots;
const max_regs = 96;
const max_insts = 128;
const max_params = 6;
const invalid = 255;

/// The analyzed body reads at most one self binding. Check it against
/// the evaluated closure on both direct recursion and a cached return.
pub fn bound(vm: *@import("vm.zig").Engine, code: *const bc.Code, callee: bc.Value, pc: Index) bool {
    if (pc == bc.none) return true;
    const Object = @import("heap.zig").Object;
    const ins = code.insts[pc];
    const binding = switch (ins.op) {
        .read_up => Object.from(callee).data.function.captures[ins.b].ptr(@import("value.zig").Cell).value,
        .read_global => blk: {
            const key = code.keys[ins.b];
            if (vm.realm.lexical.get(key)) |b| break :blk b.value;
            const d = Object.from(vm.realm.bindings()).props.get(key) orelse return false;
            if (d.accessor) return false;
            break :blk d.value;
        },
        else => unreachable,
    };
    return binding.is(callee);
}

// Branching recursion often recomputes the same input in different
// subtrees. A direct-mapped table belongs to one compiled function image.
// The key is the exact binary64 argument, including its zero sign. An
// integer conversion selects a bucket only. Each successful entry records
// the longest path below that call, so reducing the embedder's stack limit
// or reaching the same input deeper in the tree can never bypass a limit.
pub const Memo = struct {
    const Entry = extern struct {
        key: u64 = 0,
        value: u64 = 0,
        depth: u32 = std.math.maxInt(u32),
    };
    entries: [64]Entry = @splat(.{}),
    // A caller may outlive several callee images. Keep only the code
    // identity in the caller and reload the active table on every probe.
    binding: Index,

    pub const Inline = struct {
        const Source = @import("jit_resume.zig").Source;
        const V = bc.Value;
        code: *const bc.Code,
        depth: u8,
        callee: Source,
        argument: Source,

        pub fn read(f: *@import("vm.zig").Frame, plan: *const Inline, spills: [*]const V) callconv(.c) u64 {
            const vm = f.vm;
            if (!plan.code.tiering.stable() or vm.needsSafepoint()) return V.empty.bits;
            const image = plan.code.optimized orelse return V.empty.bits;
            const table = image.memo orelse return V.empty.bits;
            const arg = plan.argument.read(f, spills);
            if (!arg.isNumber()) return V.empty.bits;
            // Limit the fast path to inputs whose truncation is identical
            // on both architectures. Equality always compares all 64 bits.
            const number = arg.asNum();
            if (!(number >= -2147483648.0 and number < 2147483648.0)) return V.empty.bits;
            const index: u32 = @bitCast(@as(i32, @intFromFloat(number)));
            const entry = table.entries[index & (table.entries.len - 1)];
            if (entry.key != arg.bits or entry.depth > 512 or
                vm.call_depth + plan.depth + entry.depth > vm.options.max_call_depth) return V.empty.bits;
            if (!bound(vm, plan.code, plan.callee.read(f, spills), table.binding)) return V.empty.bits;
            return entry.value;
        }
    };

    comptime {
        std.debug.assert(@sizeOf(Entry) == 24 and @offsetOf(Entry, "depth") == 16);
    }
};

const Kind = enum { unknown, uninitialized, other, number, callee };
const Types = [max_regs]Kind;
const Step = enum { skip, argument, constant, copy, arithmetic, branch, jump, call, ret };

fn merge(dest: *?Types, state: *const Types) void {
    if (dest.*) |*before| {
        for (before, state) |*t, v| if (t.* != v) {
            t.* = .unknown;
        };
    } else dest.* = state.*;
}

pub const Plan = struct {
    code: *const bc.Code,
    steps: [max_insts]Step = @splat(.skip),
    // The guard verifies that this binding resolves to the current closure.
    binding: Index = bc.none,
    params: u8 = 0,
    calls: u8 = 0,
    slots: [max_regs]u8 = @splat(invalid),
    first: [max_regs]u8 = @splat(invalid),
    last: [max_regs]u8 = @splat(0),

    fn touch(p: *Plan, reg: Index, pc: u8) void {
        p.first[reg] = @min(p.first[reg], pc);
        p.last[reg] = pc;
    }
    fn eligible(code: *const bc.Code) bool {
        if (code.generator or code.async_fn or code.eval_mode or code.regs > max_regs or code.insts.len > max_insts) return false;
        switch (code.kind) {
            .function, .arrow, .method => {},
            else => return false,
        }
        var calls: usize = 0;
        for (code.insts) |ins| if (ins.op == .call) {
            if (ins.evalScope() != null or ins.tail or ins.e == bc.none or ins.c != bc.none) return false;
            if (ins.callTarget()) |t| if (t != code) return false;
            calls += 1;
        };
        return calls != 0;
    }
    pub fn analyze(a: std.mem.Allocator, code: *const bc.Code) !?Plan {
        if (!eligible(code)) return null;
        const states = try a.alloc(?Types, code.insts.len);
        defer a.free(states);
        @memset(states, null);
        states[0] = @splat(.unknown);
        var p = Plan{ .code = code };
        for (code.insts, 0..) |ins, pc| {
            var s = states[pc] orelse continue;
            var next = pc + 1;
            const i: u8 = @intCast(pc);
            const d = ins.a;
            const x = ins.b;
            const y = ins.c;
            switch (ins.op) {
                .declare_local => {
                    if (code.isBoxed(d)) return null;
                    s[d] = if (x == 1) .other else .uninitialized;
                },
                .move, .read_local, .init_local, .write_local, .pos, .to_numeric => {
                    if (d == 0 and x == 0 and ins.op == .move) {} else {
                        if (d < 3 or x < 3) return null;
                        if (ins.op == .write_local and (s[d] == .unknown or s[d] == .uninitialized)) return null;
                        if (s[x] == .number) {
                            p.touch(x, i);
                            p.touch(d, i);
                            p.steps[i] = .copy;
                        } else if (s[x] != .callee or ins.op == .pos or ins.op == .to_numeric) return null;
                        s[d] = s[x];
                    }
                },
                .callee => s[d] = .callee,
                .read_global, .read_up => {
                    if (p.binding == bc.none) p.binding = i;
                    const prior = code.insts[p.binding];
                    if (prior.op != ins.op or prior.b != x) return null;
                    s[d] = .callee;
                },
                .argument => {
                    if (x >= max_params) return null;
                    p.params = @max(p.params, @as(u8, @intCast(x + 1)));
                    p.touch(d, i);
                    p.steps[i] = .argument;
                    s[d] = .number;
                },
                .constant => {
                    if (!code.constants[x].isNumber()) return null;
                    p.touch(d, i);
                    p.steps[i] = .constant;
                    s[d] = .number;
                },
                .neg, .inc, .dec, .bnot, .add, .sub, .mul, .div, .band, .bor, .bxor, .shl, .shr, .ushr => {
                    if (s[x] != .number) return null;
                    p.touch(x, i);
                    if (!unary(ins.op)) {
                        if (s[y] != .number) return null;
                        p.touch(y, i);
                    }
                    p.touch(d, i);
                    p.steps[i] = .arithmetic;
                    s[d] = .number;
                },
                .lt, .le, .gt, .ge, .eq, .ne, .strict_eq, .strict_ne => {
                    if (s[x] != .number or s[y] != .number or next >= code.insts.len or states[next] != null) return null;
                    const j = code.insts[next];
                    if ((j.op != .if_false and j.op != .if_true) or j.a != d or j.b <= next or j.b >= states.len) return null;
                    p.touch(x, i);
                    p.touch(y, i);
                    p.steps[i] = .branch;
                    s[d] = .unknown;
                    merge(&states[j.b], &s);
                    next += 1;
                },
                .jump => {
                    if (d <= pc or d >= states.len) return null;
                    next = d;
                    p.steps[i] = .jump;
                },
                .call => {
                    if (s[x] != .callee or ins.e > code.regs or ins.d > code.regs - ins.e) return null;
                    for (0..ins.e) |j| {
                        const arg = ins.d + @as(u32, @intCast(j));
                        if (s[arg] != .number) return null;
                        p.touch(arg, i);
                    }
                    p.calls += 1;
                    p.touch(d, i);
                    p.steps[i] = .call;
                    s[d] = .number;
                },
                .ret => {
                    if (s[d] != .number) return null;
                    p.touch(d, i);
                    p.steps[i] = .ret;
                    continue;
                },
                else => return null,
            }
            if (next >= states.len) return null;
            merge(&states[next], &s);
        }
        if (p.params == 0 or p.calls == 0) return null;
        // Slots [0,params) are argument registers, also used for the return
        // value. A range ending at a copy can be coalesced with that copy.
        var busy: [max_slots]u8 = @splat(0);
        @memset(busy[0..p.params], invalid);
        for (code.insts, 0..) |ins, pc| {
            if (p.steps[pc] == .call and ins.e < p.params) return null;
            for (p.first, 0..) |start, r| {
                if (start != pc) continue;
                if (p.steps[pc] == .copy and ins.a == r and p.last[ins.b] == pc and p.slots[ins.b] != invalid) {
                    p.slots[r] = p.slots[ins.b];
                } else {
                    for (&busy, 0..) |end, slot| {
                        if (end <= pc) {
                            p.slots[r] = @intCast(slot);
                            break;
                        }
                    } else return null;
                }
                busy[p.slots[r]] = p.last[r] + 1;
            }
        }
        return p;
    }

    pub fn unary(op: bc.Op) bool {
        return switch (op) {
            .neg, .inc, .dec, .bnot => true,
            else => false,
        };
    }

    /// The call never re-enters the VM. Spill only values crossing the call,
    /// leaving the argument registers free for parallel assignment.
    fn live(p: *const Plan, pc: usize) u16 {
        var mask: u16 = 0;
        for (p.first, 0..) |start, r| {
            if (start < pc and p.last[r] > pc and p.code.insts[pc].a != r)
                mask |= @as(u16, 1) << @as(u4, @intCast(p.slots[r]));
        }
        return mask;
    }

    pub fn emit(p: *const Plan, backend: anytype, memo: ?*Memo) !void {
        var guards: std.ArrayList(u32) = .empty;
        try backend.recursiveStart(p, &guards, memo);
        var labels: [max_insts]u32 = undefined;
        var fixups: [max_insts]?u32 = @splat(null);
        const head = backend.position();
        try backend.recursiveEnter();
        if (memo != null) try backend.recursiveProbe();
        for (p.code.insts, 0..) |ins, pc| {
            labels[pc] = backend.position();
            switch (p.steps[pc]) {
                .skip => {},
                .argument => try backend.moveFloat(p.slots[ins.a], @intCast(ins.b)),
                .copy => try backend.moveFloat(p.slots[ins.a], p.slots[ins.b]),
                .constant => try backend.recursiveConstant(p.slots[ins.a], p.code.constants[ins.b]),
                .arithmetic => try backend.recursiveOp(ins.op, p.slots[ins.a], p.slots[ins.b], if (unary(ins.op)) 15 else p.slots[ins.c]),
                .branch => fixups[pc] = try backend.recursiveBranch(ins.op, p.slots[ins.b], p.slots[ins.c], p.code.insts[pc + 1].op == .if_true),
                .jump => fixups[pc] = try backend.recursiveJump(),
                .call => {
                    const mask = p.live(pc);
                    try backend.recursiveSave(mask);
                    for (0..p.params) |j| try backend.moveFloat(@intCast(j), p.slots[ins.d + j]);
                    try backend.recursiveCall(head, mask, memo != null);
                    try backend.moveFloat(p.slots[ins.a], 0);
                },
                .ret => try backend.recursiveReturn(p.slots[ins.a], memo != null),
            }
        }
        for (fixups, 0..) |f, pc| if (f) |at| {
            const target = if (p.steps[pc] == .jump) p.code.insts[pc].a else p.code.insts[pc + 1].b;
            backend.recursivePatch(at, labels[target]);
        };
        for (guards.items) |at| backend.recursivePatch(at, backend.position());
    }
};
