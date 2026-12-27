//! Escape analysis for repeated RegExp.exec. A loop can consume a match
//! through scalar fields, lengths and numeric conversions, without ever
//! exposing the match object. Speculate on private offsets and locals,
//! publishing all observable effects together on the final failed search.
const std = @import("std");
const bc = @import("bytecode.zig");
const loop = @import("jit_loop.zig");
const rt = @import("vm.zig");
const mem = @import("heap.zig");
const text = @import("text.zig");
const native = @import("jit_pattern.zig");
const V = bc.Value;
const Object = mem.Object;
const Index = bc.Index;
const invalid = 255;
const State = [loop.max_slots]f64;
const Entry = *const fn (*State) callconv(.c) void;
pub const Hook = *const fn (*anyopaque, *const Program) callconv(.c) bc.Status;
const Kind = enum { local, index, count, length, number };
const Input = struct {
    kind: Kind,
    index: Index,
    slot: u8,
    write: bool = false,
};

pub const Program = struct {
    receiver: Index,
    subject: Index,
    result: Index,
    number: Index = bc.none,
    test_only: bool = false,
    required: u8 = 0,
    count: u8 = 0,
    inputs: [loop.max_slots]Input = undefined,
    offset: u32 = 0,
    entry: Entry = undefined,

    pub fn link(p: *Program, code: [*]const u8) void {
        p.entry = @ptrCast(@alignCast(code + p.offset));
    }
};

const Ref = union(enum) {
    unknown,
    result,
    key: V,
    capture: Index,
    scalar: u8,
    number,
    fn id(r: Ref) ?u8 {
        return if (r == .scalar) r.scalar else null;
    }
};

fn binding(code: *const bc.Code, pc: Index) ?Index {
    const ins = code.insts[pc];
    return switch (ins.op) {
        .read_local => if (ins.b >= 3 and !code.isBoxed(ins.b)) ins.b else null,
        .read_global, .read_up => pc | loop.binding_flag,
        else => null,
    };
}

pub const Plan = struct {
    program: Program,
    body: loop.Plan = .{},
    initial: [256]u8 = @splat(invalid),
    locals: [256]u8 = @splat(invalid),
    roles: [256]enum { unknown, local, block, temp } = @splat(.unknown),
    values: [256]Ref = @splat(.unknown),

    fn input(p: *Plan, kind: Kind, index: Index) ?u8 {
        const pr = &p.program;
        for (pr.inputs[0..pr.count]) |in| {
            if (in.kind == kind and in.index == index) return in.slot;
        }
        if (pr.count == pr.inputs.len) return null;
        const id = p.body.add(.{ .op = .read_local, .reg = index }) orelse return null;
        pr.inputs[pr.count] = .{ .kind = kind, .index = index, .slot = id };
        pr.count += 1;
        return id;
    }
    fn readLocal(p: *Plan, code: *const bc.Code, reg: Index) ?u8 {
        if (reg < 3 or code.isBoxed(reg) or reg == p.program.result or p.roles[reg] == .temp) return null;
        if (p.roles[reg] == .unknown) {
            p.roles[reg] = .local;
            p.initial[reg] = p.input(.local, reg) orelse return null;
            p.locals[reg] = p.initial[reg];
        }
        return if (p.locals[reg] == invalid) null else p.locals[reg];
    }
    fn scalar(p: *Plan, r: Ref) ?u8 {
        if (r == .capture) return p.input(.number, r.capture);
        return r.id();
    }
    fn get(p: *Plan, ins: bc.Inst) ?Ref {
        if (ins.d != bc.none) return null;
        const object = p.values[ins.b];
        const key = p.values[ins.c];
        if (key == .key and text.eq(key.key.bytes(), "length")) {
            if (object == .result) return .{ .scalar = p.input(.count, 0) orelse return null };
            if (object == .capture) return .{ .scalar = p.input(.length, object.capture) orelse return null };
        }
        if (object != .result) return null;
        if (key == .key and text.eq(key.key.bytes(), "index")) return .{ .scalar = p.input(.index, 0) orelse return null };
        const index = p.body.nodes[key.id() orelse return null];
        if (index.op != .constant) return null;
        const n = index.value.asNum();
        if (!(n >= 0 and n < 96 and n == @trunc(n))) return null;
        p.program.required = @max(p.program.required, @as(u8, @intFromFloat(n)) + 1);
        return .{ .capture = @intFromFloat(n) };
    }
    fn expression(p: *Plan, ins: bc.Inst) ?u8 {
        // Addition could concatenate an unconverted capture string.
        const x = (if (ins.op == .add) p.values[ins.b].id() else p.scalar(p.values[ins.b])) orelse return null;
        const y = switch (ins.op) {
            .pos, .to_numeric => return x,
            .neg => p.body.constant(V.num(-0.0)) orelse return null,
            .bnot => p.body.constant(V.zero) orelse return null,
            .inc, .dec => p.body.constant(V.int(1)) orelse return null,
            .add => p.values[ins.c].id() orelse return null,
            else => p.scalar(p.values[ins.c]) orelse return null,
        };
        const op = switch (ins.op) {
            .inc => bc.Op.add,
            .dec => bc.Op.sub,
            else => ins.op,
        };
        return p.body.add(.{ .op = op, .left = x, .right = y });
    }

    fn lower(p: *Plan, code: *const bc.Code, pc: Index) bool {
        const ins = code.insts[pc];
        if (ins.a < 3 or ins.a >= code.regs) return false;
        const value: Ref = switch (ins.op) {
            .declare_local => {
                if (ins.a == p.program.result or p.roles[ins.a] == .local or code.isBoxed(ins.a)) return false;
                p.roles[ins.a] = .block;
                p.locals[ins.a] = invalid;
                return true;
            },
            .init_local, .write_local => {
                if (ins.op == .init_local) {
                    if (p.roles[ins.a] != .block or p.locals[ins.a] != invalid) return false;
                } else _ = p.readLocal(code, ins.a) orelse return false;
                p.locals[ins.a] = p.values[ins.b].id() orelse return false;
                return true;
            },
            .read_local => if (ins.b == p.program.result) (if (p.program.test_only) return false else Ref.result) else .{ .scalar = p.readLocal(code, ins.b) orelse return false },
            .read_global, .read_up => blk: {
                const previous = p.program.number;
                if (previous != bc.none) {
                    const old = code.insts[previous & ~loop.binding_flag];
                    if (old.op != ins.op or old.b != ins.b) return false;
                } else p.program.number = pc | loop.binding_flag;
                break :blk .number;
            },
            .constant => blk: {
                const v = code.constants[ins.b];
                if (v.isString()) break :blk .{ .key = v };
                break :blk .{ .scalar = p.body.constant(v) orelse return false };
            },
            .move => p.values[ins.b],
            .index_key => if (p.values[ins.b] == .scalar or p.values[ins.b] == .key) p.values[ins.b] else return false,
            .get => p.get(ins) orelse return false,
            .call => blk: {
                if (ins.e != 1 or ins.c != bc.none or ins.evalScope() != null or ins.tail or p.values[ins.b] != .number) return false;
                break :blk .{ .scalar = p.scalar(p.values[ins.d]) orelse return false };
            },
            .pos, .to_numeric, .neg, .bnot, .inc, .dec, .add, .sub, .mul, .div, .band, .bor, .bxor, .shl, .shr, .ushr => .{
                .scalar = p.expression(ins) orelse return false,
            },
            else => return false,
        };
        if (value == .unknown or ins.a == p.program.result or p.roles[ins.a] == .local or p.roles[ins.a] == .block) return false;
        p.roles[ins.a] = .temp;
        p.values[ins.a] = value;
        return true;
    }

    pub fn analyze(code: *const bc.Code, tail: Index) ?Plan {
        const head = code.insts[tail].a;
        if (code.regs > 256 or tail <= head + 5 or tail - head > 96 or tail + 1 >= code.insts.len) return null;
        const h = code.insts[head..tail];
        const receiver = binding(code, head) orelse return null;
        if (h[1].op != .constant or h[2].op != .get or h[2].d != bc.none or h[2].b != h[0].a or h[2].c != h[1].a) return null;
        const name = code.constants[h[1].b];
        if (!name.isString()) return null;
        const testing = text.eq(name.bytes(), "test");
        if (!testing and !text.eq(name.bytes(), "exec")) return null;
        const subject = binding(code, head + 3) orelse return null;
        const call = h[4];
        if (h[3].a != call.d or call.op != .call or
            call.b != h[2].a or call.c != h[0].a or call.e != 1 or call.evalScope() != null or call.tail) return null;
        var i: Index = 5;
        var result: Index = bc.none;
        if (h[i].op == .write_local) {
            result = h[i].a;
            if (h[i].b != call.a or result < 3 or code.isBoxed(result) or result == receiver or result == subject) return null;
            i += 1;
        }
        var condition = call.a;
        if (!testing and i + 2 < h.len and h[i].op == .constant and code.constants[h[i].b].is(V.nil)) {
            const ne = h[i + 1];
            if ((ne.op != .strict_ne and ne.op != .ne) or ne.b != condition or ne.c != h[i].a) return null;
            condition = ne.a;
            i += 2;
        }
        if (i >= h.len or h[i].op != .if_false or h[i].a != condition or h[i].b != tail + 1) return null;
        var p = Plan{ .program = .{ .receiver = receiver, .subject = subject, .result = result, .test_only = testing } };
        p.body.head = head;
        p.body.tail = tail;
        if (result != bc.none) p.roles[result] = .local;
        // Do not let a temporary in the header escape into an input.
        for (h[0..i]) |ins| {
            if (ins.op == .write_local) continue;
            if (ins.a < 3 or ins.a >= code.regs or ins.a == result or ins.a == receiver or ins.a == subject) return null;
            p.roles[ins.a] = .temp;
        }
        for (i + 1..h.len) |k| if (!p.lower(code, head + @as(Index, @intCast(k)))) return null;
        for (p.program.inputs[0..p.program.count]) |*in| {
            if (in.kind != .local) continue;
            const value = p.locals[in.index];
            if (value == in.slot) continue;
            if (value == invalid) return null;
            p.body.nodes[in.slot].next = value;
            p.body.nodes[value].last = p.body.len;
            in.write = true;
        }
        if (!p.body.allocate()) return null;
        for (p.program.inputs[0..p.program.count]) |*in| in.slot = p.body.nodes[in.slot].slot;
        return p;
    }

    pub fn emit(p: *const Plan, out: *Program, backend: anytype, hook: Hook) !void {
        out.* = p.program;
        const skip = try backend.loopStub(out, hook, p.body.tail + 1);
        out.offset = backend.position();
        try backend.scalarStart();
        const nodes = p.body.nodes[0..p.body.len];
        for (nodes) |n| switch (n.op) {
            .constant => try backend.scalarInput(n.slot, n.value),
            .read_local => try backend.scalarInput(n.slot, null),
            else => if (n.last != 0) try backend.scalar(n, nodes[n.left], nodes[n.right]),
        };
        for (nodes) |n| if (n.next != invalid) {
            try backend.scalarResult(n.slot, nodes[n.next].slot);
        };
        try backend.scalarReturn();
        backend.recursivePatch(skip, backend.position());
    }
};

fn builtin(vm: *rt.Engine, v: V, family: mem.Family, name: []const u8) bool {
    if (!v.isObject()) return false;
    const fn_obj = Object.from(v);
    return fn_obj.realm == vm.realm and fn_obj.data == .native and fn_obj.data.native.family == family and text.eq(fn_obj.data.native.name, name);
}
fn method(vm: *rt.Engine, re: *Object, name: []const u8) bool {
    const d = re.props.get(name) orelse Object.from(re.proto).props.get(name) orelse return false;
    return !d.accessor and builtin(vm, d.value, .regexp, name);
}

pub fn run(ptr: *anyopaque, p: *const Program) callconv(.c) bc.Status {
    const f: *rt.Frame = @ptrCast(@alignCast(ptr));
    const vm = f.vm;
    const exec = @import("execution.zig");
    if (f.fuel_limited or vm.call_depth + @as(usize, @intFromBool(p.test_only)) >= vm.options.max_call_depth) return .deopt;
    const this = exec.regionInput(f, p.receiver) orelse return .deopt;
    const subject = exec.regionInput(f, p.subject) orelse return .deopt;
    if (!this.isObject() or !subject.isString()) return .deopt;
    const obj = Object.from(this);
    if (obj.data != .regexp or obj.realm != vm.realm or !obj.proto.is(vm.proto(.regexp))) return .deopt;
    if (!method(vm, obj, "exec") or (p.test_only and !method(vm, obj, "test"))) return .deopt;
    const re = obj.data.regexp;
    const pattern = re.program;
    if (!pattern.flags.global and !pattern.flags.sticky) return .deopt;
    if (pattern.groups.len < p.required) return .deopt;
    if (p.result != bc.none and f.registers[p.result].is(V.empty)) return .deopt;
    if (p.number != bc.none) {
        const ctor = exec.regionInput(f, p.number) orelse return .deopt;
        if (!builtin(vm, ctor, .constructor, "Number")) return .deopt;
    }
    const last = obj.props.valuePtr("lastIndex", true) orelse return .deopt;
    var pos: usize = @intCast(exec.initialIndex(last.*) orelse return .deopt);
    const src = subject.bytes();
    if (subject.ptr(@import("value.zig").String).length != src.len) return .deopt;
    var state: State = undefined;
    const inputs = p.inputs[0..p.count];
    for (inputs) |in| {
        if (in.kind != .local) continue;
        const v = f.registers[in.index];
        if (!v.isNumber()) return .deopt;
        state[in.slot] = v.asNum();
    }
    // Keep the previous successful match intact when a search misses.
    // If a guard fails, no JS state has changed, including lastIndex and
    // the realm's legacy RegExp properties.
    var slots: [2]native.Slots = undefined;
    var count: usize = 0;
    while (pos <= src.len) {
        const offsets = switch (native.search(vm, pattern, src, pos, &slots[count & 1])) {
            .fallback => return .deopt,
            .miss => break,
            .found => |o| o,
        };
        if (offsets[1] <= pos) return .deopt;
        for (inputs) |in| {
            state[in.slot] = switch (in.kind) {
                .local => continue,
                .count => @floatFromInt(pattern.groups.len),
                .index => @floatFromInt(offsets[0]),
                .length, .number => blk: {
                    const start = offsets[2 * in.index];
                    const end = offsets[2 * in.index + 1];
                    if (start == @import("pattern.zig").none or end == @import("pattern.zig").none) {
                        if (in.kind == .length) return .deopt;
                        break :blk text.nan;
                    }
                    break :blk if (in.kind == .length) @floatFromInt(end - start) else text.parseNumber(src[start..end]);
                },
            };
        }
        p.entry(&state);
        pos = offsets[1];
        count += 1;
    }
    if (count != 0) @import("regexp.zig").saveMatch(vm, this, subject, slots[(count - 1) & 1][0 .. pattern.groups.len * 2]);
    last.* = V.zero;
    if (p.result != bc.none) f.registers[p.result] = if (p.test_only) V.no else V.nil;
    for (inputs) |in| if (in.write) {
        f.registers[in.index] = V.num(state[in.slot]);
    };
    f.vm.stats.register_loop_entries += 1;
    vm.stats.regexp_loops += 1;
    vm.stats.regexp_matches += count;
    return .done;
}
