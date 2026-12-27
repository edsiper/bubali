//! Single-pass stack and control-flow validation. After a branch the
//! operand stack is polymorphic down to the current block height. Definite
//! assignment of non-null locals is scoped to each arm of each block.
const std = @import("std");
const w = @import("types.zig");
const ops = @import("ops.zig");
const describe = @import("describe.zig");
const Operand = struct { ty: Type, origin: u32 };
const Reader = @import("reader.zig");
const E = w.DecodeError;
const Type = w.Type;
const Inst = w.Inst;
const A = std.mem.Allocator;
const List = std.ArrayList;
const Validator = @This();

const Control = struct {
    op: u16,
    pc: u32,
    label: u32,
    height: u32,
    assigned: usize,
    params: []const Type,
    results: []const Type,
    dead: bool = false,
    otherwise: ?u32 = null,
    catch_all: bool = false,
    caught_local: ?u32 = null,
    fn branchTypes(c: Control) []const Type {
        return if (c.op == 3) c.params else c.results;
    }
};

m: *w.Module,
r: *Reader,
a: A,
init_expr: bool = false,
locals: []const Type = &.{},
initialized: []bool = &.{},
assigned: List(u32) = .empty,
body: List(Inst) = .empty,
offsets: List(u32) = .empty,
labels: List(w.Label) = .empty,
branches: List(u32) = .empty,
handlers: List(w.Catch) = .empty,
blocks: List(Control) = .empty,
stack: List(Operand) = .empty,
origin: u32 = 0,
popped_origin: u32 = 0,
current_op: u16 = 0,
opcode_offset: usize = 0,
refs: List(w.RefSlot) = .empty,
mapped_height: u32 = 0,
ref_head: u32 = 0,
catch_depth: u32 = 0,
max_catches: u32 = 0,
max_stack: u32 = 0,

fn pc(v: *Validator) u32 {
    return @intCast(v.body.items.len);
}
fn sp(v: *Validator) u32 {
    return @intCast(v.stack.items.len);
}
fn top(v: *Validator) *Control {
    return &v.blocks.items[v.blocks.items.len - 1];
}
fn fail(v: *Validator, msg: w.Name) E {
    return v.r.bad(msg);
}
fn push(v: *Validator, t: Type) E!void {
    try v.stack.append(v.a, .{ .ty = t, .origin = v.origin });
    v.max_stack = @max(v.max_stack, v.sp());
}
fn pushes(v: *Validator, types: []const Type) E!void {
    if (types.len > 1_000_000 -| v.stack.items.len) return v.fail("excessive operand stack");
    try v.stack.ensureUnusedCapacity(v.a, types.len);
    for (types) |ty| v.stack.appendAssumeCapacity(.{ .ty = ty, .origin = v.origin });
    v.max_stack = @max(v.max_stack, v.sp());
}
fn pop(v: *Validator) E!Type {
    const c = v.top();
    if (v.sp() == c.height) {
        if (c.dead) return .unknown;
        return v.r.badAt(v.opcode_offset, "not enough arguments on the stack for {s} (need 1, got 0)", .{describe.opcode(v.current_op)});
    }
    const value = v.stack.items[v.stack.items.len - 1];
    v.stack.items.len -= 1;
    v.mapped_height = @min(v.mapped_height, v.sp());
    v.popped_origin = value.origin;
    return value.ty;
}
fn expect(v: *Validator, t: Type) E!void {
    const actual = try v.pop();
    if (v.m.accepts(t, actual)) return;
    const origin = v.popped_origin;
    const src = if (origin < v.pc()) v.body.items[origin].op else v.current_op;
    const at = if (origin < v.offsets.items.len) v.offsets.items[origin] - v.r.base else v.opcode_offset;
    var a: [64]u8 = undefined;
    var b: [64]u8 = undefined;
    if (v.init_expr and v.current_op == 0x0b) return v.r.badAt(at, "expected {s}, got {s}", .{ describe.typeName(&a, t), describe.typeName(&b, actual) });
    return v.r.badAt(at, "{s}[0] expected type {s}, found {s} of type {s}", .{
        describe.opcode(v.current_op), describe.typeName(&a, t), describe.opcode(src), describe.typeName(&b, actual),
    });
}
fn reference(v: *Validator) E!Type {
    const t = try v.pop();
    if (!t.ref() and t != .unknown) return v.fail("expected reference");
    return t;
}
fn pops(v: *Validator, types: []const Type) E!void {
    var i = types.len;
    while (i != 0) {
        i -= 1;
        try v.expect(types[i]);
    }
}
fn dead(v: *Validator) void {
    v.stack.items.len = v.top().height;
    v.mapped_height = @min(v.mapped_height, v.sp());
    v.top().dead = true;
}
fn check(v: *Validator, expected: []const Type, actual: []const Type) E!void {
    if (expected.len != actual.len) return v.fail("arity mismatch");
    for (expected, actual) |x, y| if (!v.m.accepts(x, y)) {
        var a: [64]u8 = undefined;
        var b: [64]u8 = undefined;
        return v.r.badAt(v.opcode_offset, "expected {s}, got {s}", .{ describe.typeName(&a, x), describe.typeName(&b, y) });
    };
}
fn enter(v: *Validator, op: u16, params: []const Type, results: []const Type) E!void {
    if (op != 0xff) try v.pops(params);
    const c = Control{ .op = op, .pc = v.pc(), .label = @intCast(v.labels.items.len), .height = v.sp(), .params = params, .results = results, .assigned = v.assigned.items.len };
    try v.blocks.append(v.a, c);
    try v.labels.append(v.a, .{
        .target = if (op == 3) v.pc() + 1 else w.none,
        .height = c.height,
        .arity = @intCast(c.branchTypes().len),
    });
    try v.pushes(params);
}
fn target(v: *Validator) E!Control {
    const depth = try v.r.index(v.blocks.items.len);
    return v.blocks.items[v.blocks.items.len - 1 - depth];
}
fn close(v: *Validator, is_else: bool) E!void {
    const c = v.top().*;
    if (!c.dead and v.sp() - c.height != c.results.len)
        return v.r.badAt(v.opcode_offset, "expected {d} elements on the stack for fallthru, found {d}", .{ c.results.len, v.sp() - c.height });
    try v.pops(c.results);
    if (v.sp() != c.height) return v.fail("unconsumed block operands");
    while (v.assigned.items.len > c.assigned) v.initialized[v.assigned.pop().?] = false;
    if (is_else) {
        if (c.op != 4 or c.otherwise != null) return v.fail("unexpected else");
        v.body.items[c.pc].a = v.pc() + 1;
        v.top().otherwise = v.pc();
        v.top().dead = false;
        try v.pushes(c.params);
        return;
    }
    _ = v.blocks.pop();
    if (c.caught_local != null) v.catch_depth -= 1;
    if (c.op != 3) v.labels.items[c.label].target = v.pc() + 1;
    if (c.op == 4) {
        if (c.otherwise) |i| v.body.items[i].a = v.pc() + 1 else {
            try v.check(c.results, c.params);
            v.body.items[c.pc].a = v.pc() + 1;
        }
    }
    if (c.op == 0x1f) {
        const it = v.body.items[c.pc];
        for (v.handlers.items[it.a..][0..it.b]) |*h| h.end = v.pc();
    }
    v.origin = c.pc;
    try v.pushes(c.results);
}
fn block(v: *Validator, it: *Inst) E!void {
    const r = v.r;
    var params: []const Type = &.{};
    var results: []const Type = &.{};
    switch (try r.peek()) {
        0x40 => r.pos += 1,
        0x63, 0x64, 0x69...0x74, 0x7b...0x7f => {
            const t = try v.a.create(Type);
            t.* = try r.value();
            results = @as(*const [1]Type, @ptrCast(t));
        },
        else => {
            const i = try r.int(i33);
            if (i < 0 or i >= v.m.types.len) return v.fail("invalid block type");
            const s = v.m.types[@intCast(i)];
            if (s.kind != .function) return v.fail("expected block function type");
            params = s.params;
            results = s.results;
        },
    }
    if (it.op == 4) try v.expect(.i32);
    if (it.op == 0x1f) {
        it.a = @intCast(v.handlers.items.len);
        it.b = try r.count();
        for (0..it.b) |_| {
            const kind = try r.byte();
            if (kind > 3) return v.fail("invalid catch");
            const tag = if (kind < 2) try r.index(v.m.tags.len) else null;
            const capture = kind & 1 != 0;
            const dest = try v.target();
            const args: []const Type = if (tag) |i| v.m.types[v.m.tags[i]].params else &.{};
            const types = dest.branchTypes();
            if (types.len != args.len + @intFromBool(capture)) return v.fail("catch arity");
            try v.check(types[0..args.len], args);
            if (capture and !v.m.accepts(types[args.len], Type.exnref.required())) return v.fail("catch type");
            try v.handlers.append(v.a, .{ .start = v.pc() + 1, .tag = tag, .capture = capture, .label = dest.label });
        }
    }
    try v.enter(it.op, params, results);
}
// Early versions of the exception proposal use inline catch arms.
// The ordinary branch label denotes the end of the entire try. Each
// exception arm gets a separate entry label for unwinding.
fn legacyCatch(v: *Validator, it: *Inst) E!void {
    const c = v.top();
    if (c.op != 6 or c.catch_all) return v.fail("unexpected catch");
    try v.pops(c.results);
    if (v.sp() != c.height) return v.fail("unconsumed try operands");
    while (v.assigned.items.len > c.assigned) v.initialized[v.assigned.pop().?] = false;
    if (c.caught_local == null) {
        c.caught_local = @as(u32, @intCast(v.locals.len)) + v.catch_depth;
        v.catch_depth += 1;
        v.max_catches = @max(v.max_catches, v.catch_depth);
        c.otherwise = v.pc();
    }
    const tag = if (it.op == 7) try v.r.index(v.m.tags.len) else null;
    const params: []const Type = if (tag) |t| v.m.types[v.m.tags[t]].params else &.{};
    const label: u32 = @intCast(v.labels.items.len);
    try v.labels.append(v.a, .{ .target = v.pc() + 1, .height = c.height, .arity = @intCast(params.len) });
    try v.handlers.append(v.a, .{ .start = c.pc + 1, .end = c.otherwise.?, .tag = tag, .label = label, .capture = false, .caught_local = c.caught_local });
    c.catch_all = tag == null;
    c.dead = false;
    it.a = c.label;
    try v.pushes(params);
}
fn legacyDelegate(v: *Validator) E!void {
    const c = v.top().*;
    if (c.op != 6 or c.caught_local != null) return v.fail("unexpected delegate");
    const depth = try v.r.index(v.blocks.items.len - 1);
    const target_block = v.blocks.items[v.blocks.items.len - 2 - depth];
    const limit = if (target_block.op == 0xff) 0 else target_block.pc + 1;
    try v.handlers.append(v.a, .{ .start = c.pc + 1, .end = v.pc(), .label = w.none, .capture = false, .delegate = limit });
    try v.close(false);
}
fn branch(v: *Validator, it: *Inst) E!void {
    const op = it.op;
    if (op == 0x0d or op == 0x0e) try v.expect(.i32);
    if (op == 0x0e) {
        it.a = @intCast(v.branches.items.len);
        it.b = try v.r.count();
        const height = v.sp();
        var arity: ?usize = null;
        for (0..it.b + 1) |_| {
            const dest = try v.target();
            const types = dest.branchTypes();
            if (arity != null and arity.? != types.len) return v.fail("branch table arity");
            arity = types.len;
            try v.pops(types);
            // pop only changes the length. Preserve actual subtypes until
            // each of the alternative destinations has been checked.
            v.stack.items.len = height;
            try v.branches.append(v.a, dest.label);
        }
        v.dead();
        return;
    }
    const dest = if (op == 0x0f) v.blocks.items[0] else try v.target();
    it.a = dest.label;
    const types = dest.branchTypes();
    if (op == 0xd5 or op == 0xd6) {
        const t = try v.reference();
        const nn = if (t == .unknown) Type.unknown else t.required();
        if (op == 0xd6) {
            if (types.len == 0 or !types[types.len - 1].ref() or !v.m.accepts(types[types.len - 1], nn)) return v.fail("branch reference type");
            try v.pops(types[0 .. types.len - 1]);
            return v.pushes(types[0 .. types.len - 1]);
        }
        try v.pops(types);
        try v.pushes(types);
        try v.push(nn);
        return;
    }
    try v.pops(types);
    if (op == 0x0d) try v.pushes(types) else v.dead();
}
// A shared prefix of the operand stack needs only one chain of
// reference slots even across many calls. pop() records the lowest
// changed height so replacing a reference with a number discards it.
fn stackMap(v: *Validator) E!u32 {
    while (v.ref_head != 0) {
        const ref = v.refs.items[v.ref_head - 1];
        if (ref.slot < v.mapped_height) break;
        v.ref_head = ref.previous;
    }
    for (v.stack.items[v.mapped_height..], v.mapped_height..) |operand, pos| {
        if (!operand.ty.ref()) continue;
        try v.refs.append(v.a, .{ .slot = @intCast(pos), .previous = v.ref_head });
        v.ref_head = @intCast(v.refs.items.len);
    }
    v.mapped_height = v.sp();
    return v.ref_head;
}
fn call(v: *Validator, it: *Inst) E!void {
    const m = v.m;
    const sig = switch (it.op) {
        0x10, 0x12 => blk: {
            it.a = try v.r.index(m.func_types.len);
            break :blk m.signature(it.a);
        },
        0x11, 0x13 => blk: {
            it.a = try v.r.signatureIndex(m);
            it.b = try v.r.index(m.tables.len);
            const t = m.tables[it.b];
            if (!m.accepts(.funcref, t.ty)) return v.fail("non-function table");
            try v.expect(t.limits.address());
            break :blk m.types[it.a];
        },
        0x14, 0x15 => blk: {
            it.a = try v.r.signatureIndex(m);
            try v.expect(Type.index(it.a));
            break :blk m.types[it.a];
        },
        else => unreachable,
    };
    try v.pops(sig.params);
    if (it.op == 0x12 or it.op == 0x13 or it.op == 0x15) {
        try v.check(v.blocks.items[0].results, sig.results);
        v.dead();
    } else {
        it.imm |= try v.stackMap();
        try v.pushes(sig.results);
    }
}
fn select(v: *Validator, it: *Inst) E!void {
    try v.expect(.i32);
    if (it.op == 0x1c) {
        if (try v.r.uint() != 1) return v.fail("invalid select arity");
        const t = try v.r.value();
        try v.expect(t);
        try v.expect(t);
        try v.push(t);
    } else {
        const x = try v.pop();
        const y = try v.pop();
        if (x.ref() or y.ref() or (x != y and x != .unknown and y != .unknown)) return v.fail("invalid select operands");
        try v.push(if (x == .unknown) y else x);
    }
}
fn local(v: *Validator, it: *Inst) E!void {
    it.a = try v.r.index(v.locals.len);
    const t = v.locals[it.a];
    if (it.op != 0x20) {
        try v.expect(t);
        if (!v.initialized[it.a]) {
            try v.assigned.append(v.a, it.a);
            v.initialized[it.a] = true;
        }
    }
    if (!v.initialized[it.a]) return v.fail("uninitialized local");
    if (it.op != 0x21) try v.push(t);
}
fn global(v: *Validator, it: *Inst) E!void {
    it.a = try v.r.index(v.m.globals.len);
    const t = v.m.globals[it.a].kind;
    if (it.op == 0x24) {
        if (!t.mutable) return v.fail("immutable global");
        try v.expect(t.ty);
    } else {
        if (v.init_expr and v.r.version == .v2 and it.a >= v.m.importsOf(.global)) return v.fail("unknown global");
        if (v.init_expr and t.mutable) return v.fail("mutable globals cannot be used in constant expressions");
        try v.push(t.ty);
    }
}

fn segment(v: *Validator) E!u32 {
    const n = v.m.data_count orelse return v.fail("missing data count section");
    return v.r.index(n);
}
fn bulk(v: *Validator, it: *Inst) E!void {
    const op = it.op;
    const m = v.m;
    const r = v.r;
    if (op == 0x109) {
        it.a = try v.segment();
        return;
    }
    if (op == 0x10d) {
        it.a = try r.index(m.elements.len);
        return;
    }
    const tab = op == 0x25 or op == 0x26 or op >= 0x10c;
    if (op == 0x108) it.b = try v.segment();
    if (op == 0x10c) it.b = try r.index(m.elements.len);
    const size = if (tab) m.tables.len else m.memories.len;
    it.a = if (tab) try r.index(size) else try r.memIndex(size);
    const at = if (tab) m.tables[it.a].limits.address() else m.memories[it.a].address();
    const value: Type = if (tab) m.tables[it.a].ty else .i32;
    switch (op) {
        0x25 => {
            try v.expect(at);
            try v.push(value);
        },
        0x26 => {
            try v.expect(value);
            try v.expect(at);
        },
        0x3f, 0x110 => try v.push(at),
        0x40, 0x10f => {
            try v.expect(at);
            if (tab) try v.expect(value);
            try v.push(at);
        },
        0x108, 0x10c => {
            if (tab and !m.accepts(value, m.elements[it.b].ty)) return v.fail("table initializer type mismatch");
            try v.expect(.i32);
            try v.expect(.i32);
            try v.expect(at);
        },
        0x10a, 0x10e => {
            it.b = if (tab) try r.index(size) else try r.memIndex(size);
            if (tab and !m.accepts(value, m.tables[it.b].ty)) return v.fail("incompatible table types");
            const src = if (tab) m.tables[it.b].limits.address() else m.memories[it.b].address();
            try v.expect(if (at == src) at else .i32);
            try v.expect(src);
            try v.expect(at);
        },
        0x10b, 0x111 => {
            try v.expect(at);
            try v.expect(value);
            try v.expect(at);
        },
        else => unreachable,
    }
}
fn memarg(v: *Validator, it: *Inst) E!Type {
    const r = v.r;
    const flags = try r.uint();
    const atomic = it.op >= w.atomic;
    const width = ops.width(it.op);
    if (atomic and flags & 63 != @ctz(width)) return r.badAt(v.opcode_offset, "invalid alignment for atomic operation; expected alignment is {d}, actual alignment is {d}", .{ @ctz(width), flags & 63 });
    if (flags >= 128 or flags & 63 > @ctz(width)) return v.fail("invalid memory alignment");
    it.a = if (flags & 64 != 0) try r.memoryIndex(v.m.memories.len) else 0;
    if (it.a >= v.m.memories.len) return v.fail("unknown memory");
    const mem = v.m.memories[it.a];
    if (r.version == .v2 and flags >= 64) return v.fail("invalid memory alignment");
    it.imm = if (r.version == .v2) try r.uint() else try r.int(u64);
    if (!mem.wide and it.imm > std.math.maxInt(u32)) return v.fail("memory offset out of range");
    return mem.address();
}
fn memory(v: *Validator, it: *Inst) E!void {
    const at = try v.memarg(it);
    const ty = ops.scalar(it.op);
    if (it.op >= 0x36) try v.expect(ty);
    try v.expect(at);
    if (it.op < 0x36) try v.push(ty);
}
fn atomicMemory(v: *Validator, it: *Inst) E!void {
    if (it.op == 0x403) {
        if (try v.r.byte() != 0) return v.fail("atomic fence immediate");
        return;
    }
    const at = try v.memarg(it);
    const ty: Type = if (it.op < 0x410) .i32 else ops.atomicType(it.op);
    switch (it.op) {
        0x400 => try v.expect(.i32),
        0x401, 0x402 => {
            try v.expect(.i64);
            try v.expect(if (it.op == 0x401) .i32 else .i64);
        },
        0x410...0x416 => {},
        0x417...0x447 => try v.expect(ty),
        0x448...0x44e => {
            try v.expect(ty);
            try v.expect(ty);
        },
        else => unreachable,
    }
    try v.expect(at);
    if (it.op < 0x417 or it.op > 0x41d) try v.push(ty);
}
fn simd(v: *Validator, it: *Inst) E!void {
    const op = it.op - w.vector;
    if (op <= 11 or (op >= 0x54 and op <= 0x5d)) {
        const at = try v.memarg(it);
        const lane = op >= 0x54 and op <= 0x5b;
        const store = op == 11 or (op >= 0x58 and op <= 0x5b);
        if (lane) {
            it.b = try v.r.byte();
            if (it.b >= 16 / ops.width(it.op)) return v.fail("vector memory lane out of bounds");
        }
        if (store or lane) try v.expect(.v128);
        try v.expect(at);
        if (!store) try v.push(.v128);
        return;
    }
    const spec = ops.vector(it.op) orelse return v.fail("unknown SIMD opcode");
    if (op == 12 or op == 13) {
        const bytes = try v.r.take(16);
        if (op == 13) for (bytes) |b| {
            if (b >= 32) return v.fail("shuffle lane out of bounds");
        };
        it.a = @intCast(v.m.vectors.items.len);
        try v.m.vectors.append(v.a, std.mem.readInt(u128, bytes[0..16], .little));
    } else if (spec.lanes > 0) {
        it.a = try v.r.byte();
        if (it.a >= spec.lanes) return v.fail("lane index out of bounds");
    }
    if (spec.n != 0) {
        try v.expect(spec.last);
        if (spec.n > 1) try v.expect(.v128);
        if (spec.n > 2) try v.expect(.v128);
    }
    try v.push(spec.out);
}
fn gcStruct(v: *Validator, it: *Inst) E!void {
    const op = it.op - w.gc;
    it.a = try v.r.index(v.m.types.len);
    const sig = v.m.types[it.a];
    if (sig.kind != .structure) return v.fail("expected struct type");
    const ty = Type.index(it.a);
    if (op <= 1) {
        if (op == 0) {
            var i = sig.fields.len;
            while (i != 0) {
                i -= 1;
                try v.expect(sig.fields[i].ty);
            }
        } else for (sig.fields) |f| {
            if (!f.ty.defaultable()) return v.fail("non-defaultable field");
        }
        return v.push(ty.required());
    }
    it.b = try v.r.index(sig.fields.len);
    const f = sig.fields[it.b];
    if (op == 5) {
        if (!f.mutable) return v.fail("immutable field");
        try v.expect(f.ty);
        return v.expect(ty);
    }
    if ((f.packed_bits == 0) != (op == 2)) return v.fail("invalid packed field access");
    try v.expect(ty);
    try v.push(f.ty);
}
fn arrayField(v: *Validator, i: u32) E!w.Field {
    const sig = v.m.types[i];
    if (sig.kind != .array) return v.fail("expected array type");
    return sig.fields[0];
}
fn gcArray(v: *Validator, it: *Inst) E!void {
    const op = it.op - w.gc;
    if (op == 15) {
        try v.expect(.arrayref);
        return v.push(.i32);
    }
    it.a = try v.r.index(v.m.types.len);
    const f = try v.arrayField(it.a);
    const ty = Type.index(it.a);
    if (op == 18 and !f.mutable) return v.fail("array.init_data can only be used with mutable arrays");
    if (op == 19 and !f.mutable) return v.fail("array.init_elem can only be used with mutable arrays");
    if (op >= 14 and !f.mutable) return v.r.badAt(v.opcode_offset, "Array type #{d} is immutable", .{it.a});
    switch (op) {
        6 => {
            try v.expect(.i32);
            try v.expect(f.ty);
        },
        7 => {
            if (!f.ty.defaultable()) return v.fail("non-defaultable element");
            try v.expect(.i32);
        },
        8 => {
            it.b = try v.r.uint();
            if (it.b > 10_000) return v.fail("too many fixed elements");
            for (0..it.b) |_| try v.expect(f.ty);
        },
        9, 10, 18, 19 => {
            if (op == 9 or op == 18) {
                it.b = try v.segment();
                if (!f.ty.number()) return v.fail("data requires numeric array");
            } else {
                it.b = try v.r.index(v.m.elements.len);
                if (!v.m.accepts(f.ty, v.m.elements[it.b].ty)) return v.fail("element segment type is not a subtype of array element type");
            }
            try v.expect(.i32);
            try v.expect(.i32);
            if (op >= 18) {
                try v.expect(.i32);
                try v.expect(ty);
            }
        },
        11...13 => {
            if ((f.packed_bits == 0) != (op == 11)) return v.fail("invalid packed array access");
            try v.expect(.i32);
            try v.expect(ty);
            try v.push(f.ty);
        },
        14, 16 => {
            if (op == 16) try v.expect(.i32);
            try v.expect(f.ty);
            try v.expect(.i32);
            try v.expect(ty);
        },
        17 => {
            it.b = try v.r.index(v.m.types.len);
            const src = try v.arrayField(it.b);
            if (f.packed_bits != src.packed_bits or !v.m.accepts(f.ty, src.ty)) return v.fail("incompatible array element types");
            try v.expect(.i32);
            try v.expect(.i32);
            try v.expect(Type.index(it.b));
            try v.expect(.i32);
            try v.expect(ty);
        },
        else => unreachable,
    }
    if (op <= 10) try v.push(ty.required());
}
fn gcCast(v: *Validator, it: *Inst) E!void {
    const op = it.op - w.gc;
    if (op <= 23) {
        const ty = try v.r.heap();
        const cast = if (op & 1 == 0) ty.required() else ty;
        it.a = @backingInt(cast);
        try v.expect(v.m.top(ty));
        return v.push(if (op <= 21) .i32 else cast);
    }
    const flags = try v.r.byte();
    if (flags > 3) return v.fail("invalid cast flags");
    const dest = try v.target();
    it.a = dest.label;
    const ht1 = try v.r.heap();
    const ht2 = try v.r.heap();
    const from = if (flags & 1 == 0) ht1.required() else ht1;
    const to = if (flags & 2 == 0) ht2.required() else ht2;
    it.b = @backingInt(to);
    if (!v.m.accepts(from, to)) return v.fail("invalid cast types");
    const rest = if (to.nullable()) from.required() else from;
    const types = dest.branchTypes();
    if (types.len == 0 or !v.m.accepts(types[types.len - 1], if (op == 24) to else rest)) return v.fail("cast target type");
    try v.expect(from);
    try v.pops(types[0 .. types.len - 1]);
    try v.pushes(types[0 .. types.len - 1]);
    try v.push(if (op == 24) rest else to);
}

fn step(v: *Validator, it: *Inst) E!void {
    const op = it.op;
    if (v.r.version == .v2) {
        if (v.init_expr and ((op >= 0x6a and op <= 0x6c) or (op >= 0x7c and op <= 0x7e))) return v.fail("invalid constant expression");
        switch (op) {
            8, 10, 0x12...0x15, 0x1f, 0xd3...0xd6, 0x300...0xffff => return v.fail("unknown opcode"),
            else => {},
        }
    }
    switch (op) {
        6, 7, 9, 0x18, 0x19 => try v.r.exceptionMode(.legacy),
        10, 0x1f => try v.r.exceptionMode(.modern),
        else => {},
    }
    if (v.init_expr) switch (op) {
        0x0b, 0x23, 0x41...0x44, 0x6a...0x6c, 0x7c...0x7e, 0xd0, 0xd2, 0x20c, 0x500, 0x501, 0x506...0x508, 0x51a...0x51c => {},
        else => return v.fail("invalid constant expression"),
    };
    switch (op) {
        0 => v.dead(),
        1 => {},
        2...4, 6, 0x1f => try v.block(it),
        7, 0x19 => try v.legacyCatch(it),
        0x18 => try v.legacyDelegate(),
        9 => {
            const dest = try v.target();
            it.a = dest.caught_local orelse return v.fail("rethrow requires a catch target");
            v.dead();
        },
        5, 0x0b => try v.close(op == 5),
        8 => {
            it.a = try v.r.index(v.m.tags.len);
            try v.pops(v.m.types[v.m.tags[it.a]].params);
            v.dead();
        },
        0x0a => {
            try v.expect(.exnref);
            v.dead();
        },
        0x0c...0x0f, 0xd5, 0xd6 => try v.branch(it),
        0x10...0x15 => try v.call(it),
        0x1a => _ = try v.pop(),
        0x1b, 0x1c => try v.select(it),
        0x20...0x22 => try v.local(it),
        0x23, 0x24 => try v.global(it),
        0x25, 0x26, 0x3f, 0x40, 0x108...0x111 => try v.bulk(it),
        0x28...0x3e => try v.memory(it),
        0x41...0x44 => {
            it.imm = try v.r.literal(op);
            try v.push(ops.literal(op));
        },
        0x45...0xc4, 0x100...0x107 => {
            const spec = ops.num(op);
            try v.expect(spec.input);
            if (spec.binary) try v.expect(spec.input);
            try v.push(spec.output);
        },
        0xd0 => {
            const t = try v.r.heap();
            it.a = @backingInt(t);
            try v.push(t);
        },
        0xd1 => {
            _ = try v.reference();
            try v.push(.i32);
        },
        0xd2 => {
            it.a = try v.r.uint();
            if (it.a >= v.m.func_types.len) return v.r.badAt(v.opcode_offset, "function index #{d} is out of bounds", .{it.a});
            if (v.init_expr) v.m.declared[it.a] = true else if (!v.m.declared[it.a]) return v.fail("undeclared function reference");
            try v.push(Type.index(v.m.func_types[it.a]).required());
        },
        0xd3 => {
            try v.expect(.eqref);
            try v.expect(.eqref);
            try v.push(.i32);
        },
        0xd4 => {
            const t = try v.reference();
            try v.push(if (t == .unknown) .unknown else t.required());
        },
        w.vector...w.vector + 0x113 => try v.simd(it),
        0x400...0x403, 0x410...0x44e => try v.atomicMemory(it),
        0x500...0x505 => try v.gcStruct(it),
        0x506...0x513 => try v.gcArray(it),
        0x514...0x519 => try v.gcCast(it),
        0x51a, 0x51b => {
            const input: Type = if (op == 0x51a) .externref else .anyref;
            const output: Type = if (op == 0x51a) .anyref else .externref;
            const t = try v.pop();
            if (!v.m.accepts(input, t)) return v.fail("incompatible external reference");
            try v.push(if (t.nullable()) output else output.required());
        },
        0x51c => {
            try v.expect(.i32);
            try v.push(Type.i31ref.required());
        },
        0x51d, 0x51e => {
            try v.expect(.i31ref);
            try v.push(.i32);
        },
        else => return v.fail("unknown opcode"),
    }
}
fn validate(v: *Validator, results: []const Type) E!void {
    try v.enter(0xff, &.{}, results);
    while (v.blocks.items.len != 0) {
        v.opcode_offset = v.r.pos;
        v.origin = v.pc();
        var it = Inst{ .op = try v.r.opcode(), .sp = if (v.top().dead) w.none else v.sp() };
        v.current_op = it.op;
        if (!v.init_expr and it.gcPoint() and it.sp != w.none) it.imm = @as(u64, try v.stackMap()) << 32;
        try v.step(&it);
        if (v.init_expr and it.op == 0x0b) break;
        if (it.op == 1) continue;
        if (!v.init_expr) try v.offsets.append(v.a, @intCast(v.opcode_offset + v.r.base));
        try v.body.append(v.a, it);
    }
}
pub fn constant(m: *w.Module, r: *Reader, expected: Type) E!w.Expr {
    // A one-instruction numeric initializer needs no control or operand
    // stack. Consecutive identical initializers can share their instruction.
    const op = try r.peek();
    if (op >= 0x41 and op <= 0x44) {
        const start = r.pos;
        r.pos += 1;
        const x = try r.literal(op);
        if (try r.peek() == 0x0b) {
            if (ops.literal(op) != expected) return r.bad("initializer type mismatch");
            r.pos += 1;
            if (m.last_literal) |last| if (last.op == op and last.imm == x) return @as(*const [1]Inst, @ptrCast(last));
            const it = try m.a().create(Inst);
            it.* = .{ .op = op, .imm = x };
            m.last_literal = it;
            return @as(*const [1]Inst, @ptrCast(it));
        }
        r.pos = start;
    }
    var v = Validator{ .m = m, .r = r, .a = m.a(), .init_expr = true };
    try v.validate(&.{expected});
    return v.body.items;
}
pub fn function(m: *w.Module, r: *Reader, sig: w.Signature) E!w.Function {
    const a = m.a();
    const n = try r.count();
    if (n == 0 and sig.results.len == 0 and try r.peek() == 0x0b) {
        r.pos += 1;
        return .{ .locals = sig.params, .body = &.{}, .labels = &.{}, .branches = &.{}, .max_stack = 0 };
    }
    var locals: List(Type) = .empty;
    try locals.appendSlice(a, sig.params);
    for (0..n) |_| {
        const amount = try r.uint();
        const t = try r.value();
        if (amount > 50000 -| locals.items.len) return r.bad("too many locals");
        try locals.appendNTimes(a, t, amount);
    }
    var v = Validator{ .m = m, .r = r, .a = a, .locals = locals.items, .initialized = try a.alloc(bool, locals.items.len) };
    for (v.locals, 0..) |t, i| v.initialized[i] = i < sig.params.len or t.defaultable();
    try v.validate(sig.results);
    // Hidden exception locals are appended after validation so they
    // cannot be addressed by local.get or local.set in the module.
    try locals.appendNTimes(a, .externref, v.max_catches);
    return .{ .locals = locals.items, .body = v.body.items, .labels = v.labels.items, .branches = v.branches.items, .handlers = v.handlers.items, .refs = v.refs.items, .offsets = v.offsets.items, .max_stack = v.max_stack };
}
