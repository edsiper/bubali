//! Short-circuit Boolean returns in an inlined numeric function. Reuse
//! the call plan's binding and field checks. Conditional branches can
//! then jump straight to either Boolean without materializing the masks
//! or the intermediate results of nested comparisons as doubles.
const std = @import("std");
const loop = @import("jit_loop.zig");
const bc = @import("bytecode.zig");
const Input = @import("jit_decision.zig").Input;
const V = bc.Value;
const Plan = @This();
const limit = 6;
terms: [limit]Test = undefined,
len: usize = 0,
otherwise: bool = false,

// The compiler sets c only if neither edge needs the condition value.
// A miss still executes the ordinary call and its original branch.
pub const Consumer = struct {
    taken: bc.Index,
    next: bc.Index,
    on_true: bool,

    fn target(c: Consumer, outcome: bool) bc.Index {
        return if (outcome == c.on_true) c.taken else c.next;
    }

    pub fn after(code: *const bc.Code, pc: bc.Index) ?Consumer {
        if (pc + 2 >= code.insts.len) return null;
        const site = code.insts[pc];
        const use = code.insts[pc + 1];
        if (site.op != .call or site.tail or (use.op != .if_false and use.op != .if_true) or
            use.c != 1 or use.a != site.a) return null;
        return .{ .taken = use.b, .next = pc + 2, .on_true = use.op == .if_true };
    }
};

pub const Test = struct {
    op: bc.Op,
    left: Input,
    right: Input,
    mask: bool,
    when: bool,
    result: bool,
};

fn boolean(n: loop.Node) ?bool {
    return if (n.op == .constant and n.value.isBool()) n.value.is(V.yes) else null;
}

fn operand(p: *const loop.Plan, id: u8) ?Input {
    const n = p.nodes[id];
    if (n.op == .constant and n.value.isNumber()) return .{ .kind = .literal, .value = n.value };
    // A speculative input must already have a numeric check in the
    // original plan. Its number conversion could otherwise run user code.
    if (!n.must_be_number) return null;
    return switch (n.op) {
        .field => if (p.fields[n.reg].initial == id) .{ .kind = .field, .reg = n.reg } else null,
        .argument => .{ .kind = .argument, .reg = n.reg },
        else => null,
    };
}

fn zero(n: loop.Node) bool {
    return n.op == .constant and n.value.isNumber() and n.value.asNum() == 0;
}

pub fn analyze(p: *const loop.Plan) ?Plan {
    if (p.constructor != null or p.num_regions != 0 or p.num_calls != 0 or p.descriptor != null or
        p.result >= p.len or p.nodes[p.result].op != .if_true) return null;
    for (p.fields[0..p.num_fields]) |f| if (f.write) return null;
    for (p.nodes[0..p.len]) |n| switch (n.op) {
        .move, .field, .argument, .constant, .band, .if_true, .not, .eq, .ne, .strict_eq, .strict_ne, .lt, .le, .gt, .ge => {},
        else => return null,
    };
    var result = Plan{};
    var masks = false;
    var id = p.result;
    while (result.len < limit) {
        const choice = p.nodes[id];
        if (choice.op != .if_true) return null;
        const yes = boolean(p.nodes[choice.left]);
        const no = boolean(p.nodes[choice.right]);
        if (yes == null and no == null) return null;
        const test_node = p.nodes[choice.reg];
        var x = test_node.left;
        var y = test_node.right;
        const bits = switch (test_node.op) {
            .eq, .ne, .strict_eq, .strict_ne, .not => if (zero(p.nodes[y])) p.nodes[x] else if (zero(p.nodes[x])) p.nodes[y] else null,
            .lt, .le, .gt, .ge => null,
            else => return null,
        };
        const mask = bits != null and bits.?.op == .band;
        if (mask) {
            x = bits.?.left;
            y = bits.?.right;
            if (p.nodes[x].op == .constant) std.mem.swap(u8, &x, &y);
            masks = true;
        } else if (test_node.op == .not) return null;
        result.terms[result.len] = .{
            .op = test_node.op,
            .left = operand(p, x) orelse return null,
            .right = operand(p, y) orelse return null,
            .mask = mask,
            .when = yes != null,
            .result = yes orelse no.?,
        };
        result.len += 1;
        if (yes != null and no != null) {
            if (!masks and result.len == 1) return null;
            result.otherwise = no.?;
            return result;
        }
        id = if (yes != null) choice.right else choice.left;
    }
    return null;
}

pub fn lower(plan: *const Plan, as: anytype, p: *const loop.Plan, site: bc.Inst, guards: []const u32, misses: *std.ArrayList(u32), success: *std.ArrayList(u32), consumer: ?Consumer) !void {
    // Retain guards even on unused arithmetic and short-circuited arms.
    // This preserves the original inline plan's treatment of coercion.
    for (p.nodes[0..p.len]) |n| {
        if (n.op == .argument and n.must_be_number) try misses.append(as.allocator, try as.guard(n.reg));
    }
    var edges: [limit]u32 = undefined;
    const terms = plan.terms[0..plan.len];
    for (terms, 0..) |term, i| edges[i] = try as.predicateEdge(term, misses);
    if (consumer) |c| {
        if (as.hooks.inline_counters) {
            // Count only completed tests. A large word operand can still
            // bail out after an earlier term has already been compared.
            for ([_]bool{ plan.otherwise, !plan.otherwise }) |outcome| {
                for (terms, 0..) |term, i| if (term.result == outcome) as.resolveCall(edges[i]);
                try as.predicateHit(p.field_accesses, site.tail, true);
                try as.jumpTo(c.target(outcome));
            }
        } else {
            for (terms, 0..) |term, i| {
                try as.patches.append(as.allocator, .{ .at = edges[i], .target = c.target(term.result) });
            }
            try as.jumpTo(c.target(plan.otherwise));
        }
    } else {
        for (terms, 0..) |term, i| if (term.result == plan.otherwise) as.resolveCall(edges[i]);
        try as.constant(V.boolean(plan.otherwise));
        const done = try as.decisionJump();
        for (terms, 0..) |term, i| if (term.result != plan.otherwise) as.resolveCall(edges[i]);
        try as.constant(V.boolean(!plan.otherwise));
        as.resolveCall(done);
        try as.store(site.a);
        try as.predicateHit(p.field_accesses, site.tail, false);
        try success.append(as.allocator, try as.decisionJump());
    }
    for (guards) |at| as.resolveCall(at);
    for (misses.items) |at| as.resolveCall(at);
}
