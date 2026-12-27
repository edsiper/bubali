//! Lower a straight-line arithmetic expression to checked signed words.
//! The operands and result have to round-trip bit-for-bit through i32.
//! Guard failures resume before the first operation. No partial product,
//! arithmetic constant, or converted argument is visible before commit.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const V = bc.Value;
const Index = bc.Index;
const limit = 8;

pub fn exact(v: V) bool {
    if (!v.isNumber() or v.bits == V.num(-0.0).bits) return false;
    const x = v.asNum();
    return x >= std.math.minInt(i32) and x <= std.math.maxInt(i32) and @trunc(x) == x;
}

/// Only baseline execution provides a profile. Once the site has seen
/// ordinary doubles, avoid repeating the range tests on the slow path.
pub fn observe(op: bc.Op, left: V, right: V) bc.Feedback {
    switch (op) {
        .add, .sub, .mul, .div, .mod, .band, .bor, .bxor, .shl, .shr, .ushr => {},
        else => return .number,
    }
    if (!exact(left)) return .number;
    if (exact(right)) return .word;
    if ((op == .add or op == .sub) and offset(right) != null) return .wide_offset;
    return .number;
}

fn widen(ptr: *anyopaque, pc: Index) callconv(.c) bc.Status {
    const f: *rt.Frame = @ptrCast(@alignCast(ptr));
    const ins = &f.code.insts[pc];
    f.pc = pc;
    ins.feedback = if (f.registers[ins.b].isNumber() and f.registers[ins.c].isNumber()) .number else .generic;
    f.code.tiering.invalidated = true;
    f.vm.stats.word_exits += 1;
    return .deopt;
}

fn literal(code: *const bc.Code, prev: bc.Inst, reg: Index) ?i32 {
    if (prev.op != .constant or prev.a != reg or prev.c != 0) return null;
    const v = code.constants[prev.b];
    if (!exact(v)) return null;
    return @intFromFloat(v.asNum());
}

// Preserve exactness of x + offset for every signed 32-bit x. A
// second large constant can then bring the result back into word range.
// The guard on the combined add proves the final result is exact too.
fn offset(v: V) ?i64 {
    if (!v.isNumber() or v.is(V.num(-0.0))) return null;
    const x = v.asNum();
    if (!(@abs(x) <= 9007199254740991 - 2147483648 and @trunc(x) == x)) return null;
    return @intFromFloat(x);
}

fn addend(code: *const bc.Code, k: bc.Inst, operation: bc.Inst) ?i64 {
    if (k.op != .constant or k.c != 0 or k.a != operation.c or k.a == operation.b) return null;
    const n = offset(code.constants[k.b]) orelse return null;
    return switch (operation.op) {
        .add => n,
        .sub => -n,
        else => null,
    };
}

fn supported(op: bc.Op, rhs: ?i32) bool {
    return switch (op) {
        .add, .sub, .mul, .band, .bor, .bxor, .shl, .shr, .ushr => true,
        .div, .mod => if (rhs) |n| n > 1 and std.math.isPowerOfTwo(n) else true,
        else => false,
    };
}

pub const Step = struct { op: bc.Op, rhs: ?i32 };

pub const Plan = struct {
    dst: Index,
    left: Index,
    right: Index,
    pc: Index,
    end: Index,
    steps: [limit]Step = undefined,
    len: usize = 1,
    scratch: Index = bc.none,
    restore: ?V = null,

    fn combineOffsets(code: *const bc.Code, joins: []const bool, pc: Index) ?Plan {
        if (pc == 0 or pc + 3 >= code.insts.len or joins[pc] or joins[pc + 1] or joins[pc + 2]) return null;
        const first = code.insts[pc];
        const k = code.insts[pc + 1];
        const second = code.insts[pc + 2];
        if (second.a != first.a or second.b != first.a or second.feedback != .number) return null;
        const a = addend(code, code.insts[pc - 1], first) orelse return null;
        const b = addend(code, k, second) orelse return null;
        const delta = std.math.cast(i32, a + b) orelse return null;
        var p = Plan{ .dst = first.a, .left = first.b, .right = first.c, .pc = pc, .end = pc + 3, .scratch = k.a, .restore = code.constants[k.b] };
        p.steps[0] = .{ .op = .add, .rhs = delta };
        return p;
    }

    pub fn analyze(code: *const bc.Code, joins: []const bool, pc: Index) ?Plan {
        const ins = code.insts[pc];
        if (ins.feedback == .wide_offset) return combineOffsets(code, joins, pc);
        if (ins.feedback != .word) return null;
        const right = if (pc > 0 and !joins[pc]) literal(code, code.insts[pc - 1], ins.c) else null;
        if (!supported(ins.op, right)) return null;
        var p = Plan{ .dst = ins.a, .left = ins.b, .right = ins.c, .pc = pc, .end = pc + 1 };
        p.steps[0] = .{ .op = ins.op, .rhs = right };
        while (p.len < limit and p.end + 2 < code.insts.len) {
            const k = code.insts[p.end];
            const use = code.insts[p.end + 1];
            if (joins[p.end] or joins[p.end + 1] or use.feedback != .word or
                use.a != p.dst or use.b != p.dst or use.c == p.dst or
                (p.scratch != bc.none and p.scratch != use.c)) break;
            const rhs = literal(code, k, use.c) orelse break;
            if (!supported(use.op, rhs)) break;
            p.steps[p.len] = .{ .op = use.op, .rhs = rhs };
            p.scratch = use.c;
            p.len += 1;
            p.end += 2;
        }
        if (p.len == 1) switch (ins.op) {
            // A single operation used by a branch or call is already in
            // the representation its consumer needs. Leave it in binary64.
            .add, .sub, .mul, .div, .mod => switch (code.insts[p.end].op) {
                .ret, .init_local, .write_local, .write_up, .write_global, .set => {},
                else => return null,
            },
            else => return null,
        };
        return p;
    }

    pub fn emit(p: *const Plan, as: anytype) !void {
        var guards: std.ArrayList(u32) = .empty;
        defer guards.deinit(as.allocator);
        try as.wordInput(p.left, false, &guards);
        if (p.steps[0].rhs == null) try as.wordInput(p.right, true, &guards);
        for (p.steps[0..p.len]) |s| try as.wordOp(s, &guards);
        try as.wordCommit(p.dst, p.scratch != bc.none);
        if (p.scratch != bc.none) {
            // Keep the normal frame image for every subsequent entry,
            // including consumers outside the expression.
            try as.constant(p.restore orelse V.int(p.steps[p.len - 1].rhs.?));
            try as.store(p.scratch);
        }
        try as.jumpTo(p.end);
        for (guards.items) |at| as.recursivePatch(at, as.position());
        try as.guardedBuiltin(widen, p.pc);
    }
};
