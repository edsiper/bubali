//! Join a run of dense array elements into one immutable string. Only
//! the final value of the local or captured accumulator can escape.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const val = @import("value.zig");
const Object = @import("heap.zig").Object;
const V = bc.Value;
const Index = bc.Index;
const Plan = @This();
const Parts = @import("string_parts.zig");

array: Index,
cursor: Index,
output: Index,
skip: Index = 0,
callback: bool = false,
method: Index = bc.none,

// The only effect of the callback must be appending its argument to
// a captured string. The caller discards the return value. Recognize an
// optional null check because accepted primitives are never nullish.
fn accumulator(code: *const bc.Code) ?Index {
    const ops = code.insts;
    if (!code.activated or code.length != 1 or ops.len > 40 or !code.tiering.stable()) return null;
    const params = @import("jit_parameters.zig").analyze(code, &@as([40]bool, @splat(false))) orelse return null;
    var body = ops[params.end..];
    if (body.len >= 8 and body[3].op == .if_false) {
        const swapped = body[0].op == .read_local;
        const value = body[@intFromBool(swapped)];
        const arg = body[@intFromBool(!swapped)];
        const ne = body[2];
        if (value.op != .constant or !code.constants[value.b].nullish() or arg.op != .read_local or arg.b != 3 or
            (ne.op != .strict_ne and ne.op != .ne) or ne.b != body[0].a or ne.c != body[1].a or ne.b == ne.c or body[3].a != ne.a) return null;
        body = body[4..];
    }
    if (body.len < 5 or body[0].op != .read_up or body[1].op != .read_local or body[1].b != 3 or body[0].a == body[1].a or
        body[2].op != .add or body[2].b != body[0].a or body[2].c != body[1].a or body[3].op != .write_up or
        body[3].a != body[0].b or body[3].b != body[2].a) return null;
    for (ops) |op| if (op.handler != bc.none) return null;
    for (body[4..]) |op| switch (op.op) {
        .constant, .move, .not => {},
        .ret => return body[0].b,
        else => return null,
    };
    return null;
}

fn property(code: *const bc.Code, body: []const bc.Inst) ?Index {
    const base = body[0];
    const key = body[1];
    const get = body[2];
    if (base.op != .read_local or key.op != .constant or key.c != 1 or !code.constants[key.b].isString() or
        get.op != .get or get.e != key.b + 1 or get.d != bc.none or get.b != base.a or get.c != key.a or get.b == get.c) return null;
    return key.b;
}

pub fn analyze(code: *const bc.Code, head: Index, tail: Index) ?Plan {
    const body = code.insts[head..tail];
    if (body.len < 17 or body.len > 22 or body[0].op != .read_local or code.eval_mode or code.generator or code.async_fn) return null;
    // i < parts.length, optionally leaving the last N entries for the caller.
    const key = property(code, body[1..]) orelse return null;
    if (!std.mem.eql(u8, code.constants[key].bytes(), "length")) return null;
    const index = body[0].b;
    var p = Plan{ .cursor = index, .array = body[1].b, .output = undefined };
    var bound = body[3].a;
    var check: usize = 4;
    if (body[4].op == .constant) {
        const n = code.constants[body[4].b];
        if (!n.isSmallInteger() or n.asNum() < 0 or body[5].op != .sub or body[5].b != bound or
            body[5].c != body[4].a or body[5].b == body[5].c) return null;
        p.skip = @intFromFloat(n.asNum());
        bound = body[5].a;
        check += 2;
    }
    const condition = body[check];
    const branch = body[check + 1];
    if (condition.op != .lt or condition.b != body[0].a or condition.c != bound or branch.op != .if_false or branch.a != condition.a or
        branch.c != 1 or branch.b != tail + 1 or branch.d != head + 1 or branch.e < 3) return null;
    for (body[1..check]) |op| if (op.a == body[0].a) return null;

    // The compiler marks the first dead temporary on the branch. Only
    // the cursor and the accumulator may change below it.
    for (body) |op| {
        if (op.handler != bc.none) return null;
        if (op.op == .write_local or op.op == .clone_local) {
            if (op.a < 3 or op.a >= branch.e or code.isBoxed(op.a)) return null;
        } else if (op.a < branch.e) return null;
        if (op.op == .read_local and (op.b < 3 or op.b >= branch.e or code.isBoxed(op.b))) return null;
    }
    const inc = body[body.len - 4 ..];
    if (index == p.array or inc[0].op != .read_local or inc[0].b != index or inc[1].op != .to_numeric or inc[1].b != inc[0].a or
        inc[2].op != .inc or inc[2].b != inc[1].a or inc[3].op != .write_local or inc[3].a != index or inc[3].b != inc[2].a) return null;
    var act = body[check + 2 .. body.len - 4];
    if (act[act.len - 1].op == .clone_local) {
        if (act[act.len - 1].a != index) return null;
        act = act[0 .. act.len - 1];
    }
    if (act.len != 7 and act.len != 9) return null;
    if (act[0].op != .read_local or act[0].b == p.array or act[0].b == index) return null;
    p.output = act[0].b;
    const items = act[act.len - 6 ..];
    if (items[0].op != .read_local or items[0].b != p.array or items[1].op != .read_local or items[1].b != index or items[0].a == items[1].a or
        items[2].op != .index_key or items[2].b != items[1].a or items[2].c != items[0].a or items[2].a == items[0].a or
        items[3].op != .get or items[3].b != items[0].a or items[3].c != items[2].a or items[3].d != bc.none or items[3].e != 0) return null;

    if (items[5].op == .write_local) {
        const add = items[4];
        switch (add.feedback) {
            .string_add, .integer_join, .generic => {},
            else => return null,
        }
        if (act.len != 7 or add.op != .add or add.b != act[0].a or add.c != items[3].a or
            items[5].a != p.output or items[5].b != add.a) return null;
        for (items[0..4]) |op| if (op.a == add.b) return null;
        return p;
    }
    const call = items[5];
    if (items[4].op != .move or items[4].b != items[3].a or call.op != .call or call.d != items[4].a or
        call.e != 1 or call.tail or call.evalScope() != null) return null;
    if (act.len == 9) {
        p.method = property(code, act) orelse return null;
        if (call.b != act[2].a or call.c != act[0].a or call.b == call.c) return null;
    } else if (call.b != act[0].a or call.c != bc.none) return null;
    for (items[0..5]) |op| if (op.a == call.b or op.a == call.c) return null;
    _ = accumulator(call.callTarget() orelse return null) orelse return null;
    p.callback = true;
    return p;
}

// A new closure can use the same code but write a different cell. Check
// the live target and resolve its capture on every entry. Only ordinary
// own data slots can supply a method without invoking a getter.
fn capture(p: Plan, f: *rt.Frame) ?V {
    const vm = f.vm;
    if (!f.inline_allowed or vm.callLimitReached()) return null;
    var fun = f.registers[p.output];
    if (p.method != bc.none) {
        if (!fun.isObject()) return null;
        const base = Object.from(fun);
        if (base.data != .ordinary or base.props.layout == null) return null;
        fun = (base.props.valuePtr(f.code.constants[p.method].bytes(), false) orelse return null).*;
    }
    if (!fun.isObject()) return null;
    const obj = Object.from(fun);
    const code = obj.functionCode() orelse return null;
    if (obj.realm != vm.realm or vm.register_top + code.regs > vm.register_stack.len) return null;
    const slot = accumulator(code) orelse return null;
    return obj.data.function.context.captures[slot];
}

pub fn run(p: Plan, f: *rt.Frame) bc.Status {
    const vm = f.vm;
    if (f.deopt_requested or f.code.tiering.invalidated or vm.options.parent_interrupt != null or vm.metered() or vm.heap.budget != null or
        vm.options.dialect.coverage != .off or vm.realm.profiler.recording != null or vm.options.gc_interval != 0) return .deopt;
    const regs = f.registers;
    const from = regs[p.cursor];
    const source = regs[p.array];
    if (!source.isObject() or !from.isSmallInteger() or from.asNum() < 0) return .deopt;
    const array = Object.from(source);
    if (array.data != .array or array.array_flags.sparse_indices) return .deopt;
    const i: usize = @intFromFloat(from.asNum());
    const end = array.indexedLength() -| p.skip;
    if (end <= i + 3 or end - i > 1 << 20 or end > array.itemSlice().len) return .deopt;
    const cell = if (p.callback) p.capture(f) orelse return .deopt else V.undef;
    const prefix = if (p.callback) cell.ptr(val.Cell).value else regs[p.output];
    // Keep long prefixes on their amortized append path. Repeatedly
    // copying a growing prefix across batches can take quadratic time.
    if (!prefix.isString() or prefix.bytes().len > 1024) return .deopt;
    const initial = prefix.ptr(val.String);
    var measured = Parts{ .bytes = initial.data.len, .units = initial.length };
    var j = i;
    const pieces = array.itemSlice();
    while (j < end and measured.add(pieces[j])) j += 1;
    if (j - i < 4) return .deopt;
    const output = vm.heap.fillString(measured.bytes, measured.units, Parts.Writer{
        .prefix = initial.data,
        .items = pieces[i..j],
        .integers = measured.integers,
    }) catch |err| {
        f.failure = err;
        return .failed;
    };
    // Publish the complete prefix before resuming at a hole, observable
    // conversion or length overflow. The ordinary loop rechecks its bound.
    if (p.callback) vm.heap.setCell(cell, output) else regs[p.output] = output;
    regs[p.cursor] = V.int(j);
    f.needs_poll = true;
    vm.stats.register_loop_entries += 1;
    vm.stats.string_runs += 1;
    if (vm.options.inline_counters) vm.stats.string_adds += j - i;
    return if (j == end) .done else .deopt;
}
