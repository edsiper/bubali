//! Compile a switch on character codes with literal replacement pieces.
//! An escaping loop copies the gap before each match, updates the
//! marker and appends a literal. The code after the loop still owns the
//! trailing gap. Keep all five locals observable, even on an OSR entry.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const heap = @import("heap.zig");
const V = bc.Value;
const String = @import("value.zig").String;
const Index = bc.Index;
const none = bc.none;
const Plan = @This();
const max_cases = 32;
const empty: u8 = max_cases;
const max_bytes = @import("operations.zig").max_string_bytes;

input: Index,
index: Index,
prefix: Index,
mark: Index,
piece: Index,
table: [256]u8 = @splat(empty),
literals: [max_cases]Index = undefined,
slice: bool = false,

const Mismatch = error{Mismatch};
// The bytecode matcher proves the complete control flow from the loop
// bound to the backedge. Registers at and above first are temporaries.
// Captured locals and exception handlers require ordinary execution.
const Match = struct {
    code: *const bc.Code,
    first: Index,
    pc: Index,
    tail: Index,
    fn next(m: *Match, op: bc.Op) Mismatch!bc.Inst {
        if (m.pc >= m.tail) return error.Mismatch;
        const ins = m.code.insts[m.pc];
        m.pc += 1;
        if (ins.op != op or ins.handler != none) return error.Mismatch;
        return ins;
    }
    fn ahead(m: *Match, op: bc.Op) bool {
        return m.pc < m.tail and m.code.insts[m.pc].op == op;
    }
    fn local(m: *const Match, reg: Index) Mismatch!Index {
        if (reg >= m.first or m.code.isBoxed(reg)) return error.Mismatch;
        return reg;
    }
    fn read(m: *Match, r: Index) Mismatch!Index {
        const i = try m.next(.read_local);
        if (i.a != r or i.c != none) return error.Mismatch;
        return m.local(i.b);
    }
    fn write(m: *Match, r: Index) Mismatch!Index {
        const i = try m.next(.write_local);
        if (i.b != r) return error.Mismatch;
        return m.local(i.a);
    }
    fn constant(m: *Match, r: Index) Mismatch!Index {
        const i = try m.next(.constant);
        if (i.a != r) return error.Mismatch;
        return i.b;
    }
    fn member(m: *Match, r: Index) Mismatch![]const u8 {
        const key = try m.constant(r + 1);
        const v = m.code.constants[key];
        const i = try m.next(.get);
        if (i.b != r or i.c != r + 1 or i.a != r + 2 or i.d != none or i.e != key + 1 or !v.isString()) return error.Mismatch;
        return v.bytes();
    }
    fn bin(m: *Match, op: bc.Op, a: Index, b: Index, c: Index) Mismatch!void {
        const i = try m.next(op);
        if (i.a != a or i.b != b or i.c != c) return error.Mismatch;
    }
    fn branch(m: *Match, op: bc.Op, r: Index) Mismatch!Index {
        const i = try m.next(op);
        if (i.a != r) return error.Mismatch;
        return i.b;
    }
    fn call(m: *Match, r: Index, count: Index) Mismatch!void {
        const i = try m.next(.call);
        if (i.a != r + 3 + count or i.b != r + 2 or i.c != r or i.d != r + 3 or i.e != count or i.tail or i.evalScope() != null) return error.Mismatch;
    }
    fn bounds(m: *Match, p: *Plan) Mismatch!void {
        const r = m.first;
        p.index = try m.read(r);
        p.input = try m.read(r + 1);
        if (!std.mem.eql(u8, try m.member(r + 1), "length")) return error.Mismatch;
        try m.bin(.lt, r, r, r + 3);
        if (try m.branch(.if_false, r) != m.tail + 1) return error.Mismatch;
        if (try m.read(r) != p.input or !std.mem.eql(u8, try m.member(r), "charCodeAt") or try m.read(r + 3) != p.index) return error.Mismatch;
        try m.call(r, 1);
    }
    // A case can share its body with following labels. Every body ends
    // in a break. The default must jump straight to the increment.
    fn choices(m: *Match, p: *Plan) Mismatch!void {
        const r = m.first + 5;
        var to: [max_cases]Index = undefined;
        var n: u8 = 0;
        while (m.ahead(.constant)) {
            if (n == max_cases) return error.Mismatch;
            const v = m.code.constants[try m.constant(r + 1)];
            if (!v.isSmallInteger() or v.asNum() < 0 or v.asNum() >= 128) return error.Mismatch;
            const byte: usize = @intFromFloat(v.asNum());
            if (p.table[byte] != empty) return error.Mismatch;
            p.table[byte] = n;
            try m.bin(.strict_eq, r, r - 1, r + 1);
            to[n] = try m.branch(.if_true, r);
            n += 1;
        }
        if (n == 0) return error.Mismatch;
        const def = (try m.next(.jump)).a;
        for (to[0..n], 0..) |target, k| {
            if (k > 0 and target == to[k - 1]) {
                p.literals[k] = p.literals[k - 1];
                continue;
            }
            if (def >= m.tail or m.pc != target) return error.Mismatch;
            const literal = try m.constant(r);
            if (!m.code.constants[literal].isString()) return error.Mismatch;
            p.literals[k] = literal;
            const dest = try m.write(r);
            if (k == 0) p.piece = dest else if (dest != p.piece) return error.Mismatch;
            if ((try m.next(.jump)).a != def + 1) return error.Mismatch;
        }
        if (m.pc != def or (try m.next(.jump)).a != m.tail - 4) return error.Mismatch;
    }
    // Accept an unconditional slice or a gap guarded by either
    // "if (mark !== i)" or "mark !== i && ...".
    fn build(m: *Match, p: *Plan) Mismatch!void {
        const r = m.first;
        var end: Index = none;
        if (m.pc + 2 < m.tail and (m.code.insts[m.pc + 2].op == .strict_ne or m.code.insts[m.pc + 2].op == .ne)) {
            p.mark = try m.read(r);
            if (try m.read(r + 1) != p.index) return error.Mismatch;
            try m.bin(m.code.insts[m.pc].op, r, r, r + 1);
            end = try m.branch(.if_false, r);
        }
        if (!m.ahead(.read_local)) return error.Mismatch;
        const out = m.code.insts[m.pc].a;
        if (out != r and out != r + 1) return error.Mismatch;
        p.prefix = try m.read(out);
        if (try m.read(out + 1) != p.input) return error.Mismatch;
        const method = try m.member(out + 1);
        p.slice = std.mem.eql(u8, method, "slice");
        if (!p.slice and !std.mem.eql(u8, method, "substring")) return error.Mismatch;
        const from = try m.read(out + 4);
        if (end != none and from != p.mark) return error.Mismatch;
        p.mark = from;
        if (try m.read(out + 5) != p.index) return error.Mismatch;
        try m.call(out + 1, 2);
        try m.bin(.add, out, out, out + 6);
        if (try m.write(out) != p.prefix) return error.Mismatch;
        if (out != r) {
            const move = try m.next(.move);
            if (move.a != r or move.b != out) return error.Mismatch;
        }
        if (end != none and m.pc != end) return error.Mismatch;
        if (try m.read(r) != p.index or !m.code.constants[try m.constant(r + 1)].is(V.int(1))) return error.Mismatch;
        try m.bin(.add, r, r, r + 1);
        if (try m.write(r) != p.mark or try m.read(r) != p.prefix or try m.read(r + 1) != p.piece) return error.Mismatch;
        try m.bin(.add, r, r, r + 1);
        if (try m.write(r) != p.prefix) return error.Mismatch;
        if (try m.read(r) != p.index) return error.Mismatch;
        const num = try m.next(.to_numeric);
        const inc = try m.next(.inc);
        if (num.a != r or num.b != r or inc.a != r + 1 or inc.b != r or try m.write(r + 1) != p.index or m.pc != m.tail) return error.Mismatch;
    }
};

pub fn analyze(code: *const bc.Code, head: Index, tail: Index) ?Plan {
    if (head + 32 >= tail or tail + 1 >= code.insts.len or code.insts[tail].handler != none or code.insts[head].op != .read_local) return null;
    const first = code.insts[head].a;
    if (first + 6 >= code.regs or code.generator or code.async_fn) return null;
    var m = Match{ .code = code, .first = first, .pc = head, .tail = tail };
    var p: Plan = .{ .input = none, .index = none, .prefix = none, .mark = none, .piece = none };
    m.bounds(&p) catch return null;
    m.choices(&p) catch return null;
    m.build(&p) catch return null;
    const locals = [_]Index{ p.input, p.index, p.prefix, p.mark, p.piece };
    for (locals, 0..) |reg, i| if (std.mem.findScalar(Index, locals[0..i], reg) != null) return null;
    return p;
}

// Only own data properties qualify. Inspect the current methods again
// on each entry so replacing a method or adding a getter is observable.
fn original(vm: *rt.Engine, proto: *const heap.Object, name: []const u8) bool {
    const method = (proto.props.valuePtr(name, false) orelse return false).*;
    if (!method.isObject()) return false;
    const obj = heap.Object.from(method);
    return obj.realm == vm.realm and obj.data == .native and obj.data.native.family == .string and std.mem.eql(u8, obj.data.native.name, name);
}

const Writer = struct {
    plan: *const Plan,
    constants: []const V,
    input: []const u8,
    prefix: []const u8,
    mark: usize,
    start: usize,
    pub fn fill(w: Writer, out: []u8) void {
        @memcpy(out[0..w.prefix.len], w.prefix);
        var pos = w.prefix.len;
        var left = w.mark;
        for (w.input[w.start..], w.start..) |c, i| {
            const which = w.plan.table[c];
            if (which == empty) continue;
            const value = w.constants[w.plan.literals[which]].bytes();
            @memcpy(out[pos..][0 .. i - left], w.input[left..i]);
            pos += i - left;
            @memcpy(out[pos..][0..value.len], value);
            pos += value.len;
            left = i + 1;
        }
        std.debug.assert(pos == out.len);
    }
};

pub fn run(p: *const Plan, f: *rt.Frame) bc.Status {
    const vm = f.vm;
    if (f.deopt_requested or f.code.tiering.invalidated or vm.options.parent_interrupt != null or !vm.canSkipBuiltin() or vm.heap.budget != null or
        vm.options.dialect.coverage != .off or vm.options.gc_interval != 0) return .deopt;
    const regs = f.registers;
    if (!regs[p.input].isString() or !regs[p.prefix].isString() or regs[p.piece].is(V.empty)) return .deopt;
    const input = regs[p.input].ptr(String);
    const prefix = regs[p.prefix].ptr(String);
    const from = regs[p.index];
    const mark = regs[p.mark];
    if (input.data.len > 1 << 20 or prefix.data.len > 4096 or
        !from.isSmallInteger() or !mark.isSmallInteger() or mark.asNum() < 0 or from.asNum() < mark.asNum()) return .deopt;
    const start: usize = @intFromFloat(from.asNum());
    const initial: usize = @intFromFloat(mark.asNum());
    if (start >= input.length) return .deopt;
    const proto = heap.Object.from(vm.proto(.string));
    if (!original(vm, proto, "charCodeAt") or !original(vm, proto, if (p.slice) "slice" else "substring")) return .deopt;
    // An ASCII case byte never occurs inside a multibyte CESU-8 unit.
    // Scan bytes twice, converting only the boundaries to UTF-16.
    const begin = input.offset(start);
    const previous = input.offset(initial);
    var last = V.undef;
    var left = previous;
    var bytes = prefix.data.len;
    var units = prefix.length;
    var calls: usize = 0;
    for (input.data[begin..], begin..) |c, i| {
        const which = p.table[c];
        if (which == empty) continue;
        last = f.code.constants[p.literals[which]];
        const piece = last.ptr(String);
        const extra = i - left;
        if (extra > max_bytes - bytes or piece.data.len > max_bytes - bytes - extra) return .deopt;
        bytes += extra + piece.data.len;
        units += piece.length;
        left = i + 1;
        calls += 1;
    }
    if (calls != 0) {
        // Each matched ASCII unit was replaced by its literal. The other
        // units between the original and final markers were copied once.
        const limit = input.unitsBefore(left);
        units += limit - initial - calls;
        const output = vm.heap.fillString(bytes, units, Writer{ .plan = p, .constants = f.code.constants, .input = input.data[0..left], .prefix = prefix.data, .mark = previous, .start = begin }) catch |err| {
            f.failure = err;
            return .failed;
        };
        regs[p.prefix] = output;
        regs[p.mark] = V.int(limit);
        regs[p.piece] = last;
        f.needs_poll = true;
    }
    regs[p.index] = V.int(input.length);
    vm.stats.register_loop_entries += 1;
    vm.stats.string_maps += 1;
    vm.stats.mapped_units += input.length - start;
    return .done;
}
