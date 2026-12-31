//! Eliminate stretches of a counted loop which only compares a local
//! with an ordinary array element. A match always resumes the scalar loop
//! at the start of that iteration, before any observable code can run.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const Object = @import("heap.zig").Object;
const search = @import("array_search.zig");
const V = bc.Value;
const Index = bc.Index;
const Inst = bc.Inst;
const Plan = @This();

const Direction = enum {
    // while (n--) and while (--n >= 0) visit n-1 through zero.
    leading_dec,
    // for (; i >= 0; --i) and for (; i < end; ++i).
    down,
    up,
};

direction: Direction,
index: Index,
array: Index = bc.none,
needle: Index = bc.none,
bound: Index = bc.none,

fn update(body: []const Inst, op: bc.Op, index: Index) bool {
    return body.len >= 4 and body[0].op == .read_local and body[0].b == index and
        body[1].op == .to_numeric and body[1].b == body[0].a and
        body[2].op == op and body[2].b == body[1].a and
        body[3].op == .write_local and body[3].a == index and body[3].b == body[2].a;
}

fn zero(code: *const bc.Code, ins: Inst) bool {
    if (ins.op != .constant) return false;
    const n = code.constants[ins.b];
    return n.isNumber() and n.asNum() == 0;
}

fn header(p: *Plan, code: *const bc.Code, h: []const Inst) ?usize {
    if (h.len < 7 or h[0].op != .read_local) return null;
    p.index = h[0].b;
    if (update(h, .dec, p.index)) {
        p.direction = .leading_dec;
        if (h[4].op == .if_false and h[4].a == h[1].a and h[1].a != h[2].a) return 4;
        if (zero(code, h[4]) and h[4].a != h[2].a and h[5].op == .ge and
            h[5].b == h[2].a and h[5].c == h[4].a and h[6].a == h[5].a) return 6;
        return null;
    }
    var at: usize = 2;
    var right = h[1].a;
    if (zero(code, h[1])) {
        p.direction = .down;
    } else {
        p.direction = .up;
        if (h[1].op != .read_local) return null;
        if (h[2].op == .constant and h[3].op == .get) {
            const name = code.constants[h[2].b];
            if (!name.isString() or !std.mem.eql(u8, name.bytes(), "length") or
                h[3].d != bc.none or h[3].b != right or h[3].c != h[2].a or
                h[2].a == right or h[2].a == h[0].a) return null;
            p.array = h[1].b;
            at = 4;
            right = h[3].a;
        } else p.bound = h[1].b;
    }
    const condition = h[at];
    const op: bc.Op = if (p.direction == .down) .ge else .lt;
    if (h[0].a == h[1].a or h[0].a == right or condition.op != op or condition.b != h[0].a or
        condition.c != right or h[at + 1].a != condition.a) return null;
    return at + 1;
}

// The nonmatching edge must jump directly to the loop latch. The other
// edge can contain arbitrary code, including a return or an outer continue.
fn comparison(p: *Plan, body: []const Inst) bool {
    if (body.len < 7) return false;
    const h = body[0..7];
    const left = h[2].op == .index_key;
    const get = if (left) h[0..4] else h[1..5];
    const value = if (left) h[4] else h[0];
    if (value.op != .read_local or get[0].op != .read_local or get[1].op != .read_local or
        get[1].b != p.index or get[0].a == get[1].a or get[2].op != .index_key or
        get[2].b != get[1].a or get[2].c != get[0].a or get[2].a == get[0].a or
        get[3].op != .get or get[3].b != get[0].a or get[3].c != get[2].a or
        get[3].d != bc.none or get[3].e != 0 or get[3].indexed != .dense) return false;
    if (p.array != bc.none and p.array != get[0].b) return false;
    p.array = get[0].b;
    p.needle = value.b;
    if (!left) for (get) |ins| {
        if (ins.a == value.a) return false;
    };
    const test_ins = h[5];
    if (test_ins.op != .strict_eq or test_ins.b == test_ins.c or
        test_ins.b != (if (left) get[3].a else value.a) or
        test_ins.c != (if (left) value.a else get[3].a)) return false;
    return h[6].op == .if_false and h[6].a == test_ins.a and h[6].c == 1;
}

fn valid(p: Plan, code: *const bc.Code, part: []const Inst) bool {
    for (part) |ins| switch (ins.op) {
        .if_false, .write_local, .clone_local => {},
        else => {
            if (ins.a < 3 or ins.a >= code.regs) return false;
            if (ins.op == .read_local and ins.a == ins.b) continue;
            if (ins.a == p.index or ins.a == p.array or ins.a == p.needle or ins.a == p.bound) return false;
        },
    };
    return true;
}

pub fn analyze(code: *const bc.Code, head: Index, tail: Index) ?Plan {
    const body = code.insts[head..tail];
    var plan = Plan{ .direction = undefined, .index = bc.none };
    const n = plan.header(code, body) orelse return null;
    const exit = body[n];
    if (exit.op != .if_false or exit.c != 1 or exit.b != tail + 1) return null;
    if (!plan.comparison(body[n + 1 ..])) return null;
    for ([_]Index{ plan.array, plan.index, plan.needle, plan.bound }) |r| {
        if (r != bc.none and (r < 3 or r >= code.regs or code.isBoxed(r))) return null;
    }
    if (plan.index == plan.array or plan.index == plan.needle or plan.index == plan.bound) return null;
    const latch = body[n + 7].b;
    if (latch < head + n + 8 or latch > tail) return null;
    var step = code.insts[latch..tail];
    if (step.len > 0 and step[0].op == .clone_local and step[0].a == plan.index) step = step[1..];
    switch (plan.direction) {
        .leading_dec => if (step.len != 0) return null,
        .up, .down => if (step.len != 4 or !update(step, if (plan.direction == .up) .inc else .dec, plan.index)) return null,
    }
    if (!plan.valid(code, body[0 .. n + 8]) or !plan.valid(code, step)) return null;
    return plan;
}

fn natural(v: V) ?usize {
    if (!v.isNumber()) return null;
    const x = v.asNum();
    if (!(x >= 0 and x <= std.math.maxInt(u32) and x == @trunc(x))) return null;
    return @intFromFloat(x);
}

pub fn run(p: Plan, f: *rt.Frame) bc.Status {
    const regs = f.registers;
    const source = regs[p.array];
    const needle = regs[p.needle];
    if (!source.isObject() or needle.is(V.empty)) return .deopt;
    const array = Object.from(source);
    if (!search.eligible(f.vm, array) or array.array_flags.sparse_indices) return .deopt;
    const start = natural(regs[p.index]) orelse return .deopt;
    const lo = if (p.direction == .up) start else 0;
    const hi = switch (p.direction) {
        .leading_dec => start,
        .down => start + 1,
        .up => if (p.bound == bc.none) array.indexedLength() else natural(regs[p.bound]) orelse return .deopt,
    };
    if (lo >= hi or hi > array.indexedLength() or hi > array.itemSlice().len or hi - lo > 1 << 22) return .deopt;
    const items = array.itemSlice()[lo..hi];
    const hit = if (search.SearchHint.absent(f.vm, items, needle)) null else search.strictRead(items, needle, p.direction != .up);
    const skipped = if (hit) |k| (if (p.direction == .up) k else items.len - 1 - k) else items.len;
    if (skipped == 0) return .deopt;
    // Preserve -0 when the first comparison matches. A skipped update
    // always produces a nonnegative integer, or -1 after a failed test.
    regs[p.index] = if (p.direction == .up) V.int(start + skipped) else if (hit == null) V.int(-1) else V.int(start - skipped);
    f.vm.stats.search_loops += 1;
    f.vm.stats.search_skipped += skipped;
    f.vm.stats.register_loop_entries += 1;
    return if (hit == null) .done else .deopt;
}
