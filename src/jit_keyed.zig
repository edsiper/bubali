//! Inline an own-property lookup whose key is a formal or a captured
//! binding. Only a hit in the heap's weak key cache completes the call.
//! Any other case runs the original body with its already evaluated inputs.
const std = @import("std");
const bc = @import("bytecode.zig");
const Index = bc.Index;
const Plan = @This();
const limit = 40;

object: Index,
key: union(enum) { parameter: Index, capture: Index },
loose_null: bool,

fn argument(site: bc.Inst, code: *const bc.Code, read: bc.Inst) ?Index {
    if (read.op != .read_local or read.b < 3 or read.b >= code.length + 3 or read.b - 3 >= site.e) return null;
    return site.d + (read.b - 3);
}

pub fn analyze(site: bc.Inst) ?Plan {
    if (site.op != .call or site.e == 0 or site.e == bc.none or site.evalScope() != null) return null;
    const code = site.callTarget() orelse return null;
    const body = code.insts;
    if (!code.activated or code.tiering.request != .normal or body.len > limit) return null;
    const params = @import("jit_parameters.zig").analyze(code, &@as([limit]bool, @splat(false))) orelse return null;
    var pc = params.end;
    if (pc + 4 >= body.len) return null;
    const read = body[pc];
    const base = argument(site, code, read) orelse return null;
    var loose = false;
    if (body[pc + 1].op == .if_nullish) {
        // Optional chaining. The fast path requires an object.
        if (body[pc + 1].a != read.a) return null;
        pc += 2;
    } else if (body[pc + 1].op == .constant) {
        // For an ordinary object the nullish arm of a conditional is
        // unreachable. An exotic [[IsHTMLDDA]] object must miss the guard.
        const literal = body[pc + 1];
        const test_op = body[pc + 2];
        const branch = body[pc + 3];
        if (literal.c != 0 or !code.constants[literal.b].nullish() or
            test_op.b != read.a or test_op.c != literal.a or branch.a != test_op.a) return null;
        const equal = test_op.op == .eq or test_op.op == .strict_eq;
        if (!equal and test_op.op != .ne and test_op.op != .strict_ne) return null;
        if (branch.op != .if_true and branch.op != .if_false) return null;
        loose = test_op.op == .eq or test_op.op == .ne;
        const take = (branch.op == .if_false) == equal;
        if (branch.b <= pc + 3 or branch.b >= body.len) return null;
        pc = if (take) branch.b else pc + 4;
        if (argument(site, code, body[pc]) != base) return null;
        pc += 1;
    } else pc += 1;
    if (pc + 3 >= body.len) return null;
    const object = body[pc - 1].a;
    const key = body[pc];
    const index = body[pc + 1];
    const get = body[pc + 2];
    if (key.a == object or index.op != .index_key or index.b != key.a or index.c != object or
        get.op != .get or get.b != object or get.c != index.a or get.e != 0 or get.d != bc.none or
        get.indexed != .dense) return null;
    // Different closures at one polymorphic site may capture different
    // names. Probe the heap cache even before this specific lookup has
    // filled its own entry. Only a validated data slot can return a value.
    const cache = get.cache() orelse return null;
    if (!cache.runtime_key and (key.op != .read_up or site.extra_targets == 0)) return null;
    var result = get.a;
    pc += 3;
    while (pc < body.len) : (pc += 1) {
        const ins = body[pc];
        switch (ins.op) {
            .move => {
                if (ins.b != result) return null;
                result = ins.a;
            },
            .jump => {
                if (ins.a <= pc or ins.a >= body.len) return null;
                pc = ins.a - 1;
            },
            .ret => {
                if (ins.a != result) return null;
                return .{
                    .object = base,
                    .loose_null = loose,
                    .key = if (key.op == .read_up)
                        .{ .capture = key.b }
                    else
                        .{ .parameter = argument(site, code, key) orelse return null },
                };
            },
            else => return null,
        }
    }
    return null;
}

pub fn lower(plan: Plan, as: anytype, site: bc.Inst, success: *std.ArrayList(u32)) !void {
    var checks: [4]u32 = undefined;
    const n = try as.planGuards(site, true, &checks);
    var misses: std.ArrayList(u32) = .empty;
    try as.keyedCall(plan, &misses);
    try as.store(site.a);
    try as.nestedHits(1, @intFromBool(site.tail));
    try success.append(as.allocator, try as.decisionJump());
    for (checks[0..n]) |at| as.resolveCall(at);
    for (misses.items) |at| as.resolveCall(at);
}
