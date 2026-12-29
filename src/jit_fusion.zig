//! Scalar replacement of a temporary array and its elements. A loop pushes
//! numbers or fresh records, then a second loop consumes them in order. Both
//! bodies must be pure numeric expressions. A virtual element is represented
//! by the SSA values of its fields, so it never needs an address.
const std = @import("std");
const bc = @import("bytecode.zig");
const loop = @import("jit_loop.zig");
const rt = @import("vm.zig");
const Object = @import("heap.zig").Object;
const Index = bc.Index;
const V = bc.Value;
const Id = u8;
const invalid = 255;
const record = 254;
const cursor = 253;
const sequence = 252;
const max_regs = 256;
const max_inputs = loop.max_slots;

pub const Hook = *const fn (*anyopaque, *const Guard) callconv(.c) bc.Status;

pub const Guard = struct {
    inputs: [max_inputs]Index = undefined,
    count: u8 = 0,
    counter: Index,
    result: Index,
    begin: V,
    initial: V,
    limit_reg: Index = bc.none,
    limit: V = V.undef,
    inclusive: bool,
    objects: bool,
    iterator: bool,

    fn add(g: *Guard, reg: Index) bool {
        if (reg >= g.result or g.count == max_inputs) return false;
        g.inputs[g.count] = reg;
        g.count += 1;
        return true;
    }
};

fn inheritedIndices(obj: *Object, count: usize) bool {
    // Deleting the last indexed descriptor leaves the sparse hint set.
    // Only a live index below the number of pushes is relevant here.
    if (obj.array_flags.sparse_indices) for (obj.props.keys()) |name| {
        const i = @import("objects.zig").arrayIndex(name) orelse continue;
        if (i < count) return true;
    };
    const items = obj.itemSlice();
    for (items[0..@min(items.len, count)]) |value| if (!value.is(V.empty)) return true;
    return false;
}

fn methods(vm: *rt.Engine, count: usize, iterator: bool) bool {
    // Lookup cannot invoke JS. The array would inherit its push and
    // iterator, and the iterator in turn would inherit next.
    const array = Object.from(vm.proto(.array));
    const base = Object.from(vm.proto(.object));
    if (!array.proto.is(vm.proto(.object)) or !base.proto.is(V.nil) or inheritedIndices(array, count) or inheritedIndices(base, count)) return false;
    const push = array.props.get("push") orelse return false;
    if (push.accessor or !push.value.isObject()) return false;
    const fn_obj = Object.from(push.value);
    if (fn_obj.realm != vm.realm or fn_obj.data != .native or fn_obj.data.native.family != .array or !std.mem.eql(u8, fn_obj.data.native.name, "push")) return false;
    if (!iterator or vm.protectors.array_iterator) return true;
    const iter = array.props.get(vm.sym(.iterator).bytes()) orelse return false;
    if (iter.accessor or !iter.value.is(vm.realm.array_values)) return false;
    return originalNext(vm);
}

pub fn originalNext(vm: *rt.Engine) bool {
    if (vm.protectors.array_iterator) return true;
    const proto = vm.proto(.array_iterator);
    const next = Object.from(proto).props.get("next") orelse return false;
    if (next.accessor or !next.value.isObject()) return false;
    const n = Object.from(next.value);
    return n.realm == vm.realm and n.data == .native and n.data.native.family == .iterator and
        std.mem.eql(u8, n.data.native.name, "next") and n.data.native.data.is(proto);
}

pub fn enter(ptr: *anyopaque, g: *const Guard) callconv(.c) bc.Status {
    const f: *rt.Frame = @ptrCast(@alignCast(ptr));
    const vm = f.vm;
    if (!f.inline_allowed or f.fuel_limited or vm.options.profile or vm.needsSafepoint() or vm.callLimitReached()) return .deopt;
    for (g.inputs[0..g.count]) |reg| if (!f.registers[reg].isNumber()) return .deopt;
    const limit = if (g.limit_reg == bc.none) g.limit else f.registers[g.limit_reg];
    const end = @import("execution.zig").initialIndex(limit) orelse return .deopt;
    const count = end - @as(i64, @intFromFloat(g.begin.asNum())) + @as(i64, @intFromBool(g.inclusive));
    if (count <= 0 or count > std.math.maxInt(u32) or !methods(vm, @intCast(count), g.iterator)) return .deopt;
    // The original array and loop initializer unconditionally overwrite
    // both temporaries on a miss. No local binding is initialized early.
    f.registers[g.counter] = g.begin;
    f.registers[g.result] = g.initial;
    vm.stats.fused_arrays += 1;
    if (g.objects) vm.stats.virtual_objects +|= @intCast(count);
    return .done;
}

pub const Plan = struct {
    body: loop.Plan,
    guard: Guard,

    pub fn analyze(code: *const bc.Code, src: *const loop.Plan) ?Plan {
        const out = src.output orelse return null;
        if (code.regs > max_regs or src.head < 6 or out.reg >= code.regs or code.isBoxed(out.reg) or
            !out.push or out.sink != .array or out.iterator != bc.none or out.affix != null or out.extra_count != 0 or
            src.num_fields != 0 or src.num_calls != 0 or src.num_regions != out.width or src.has_members or
            src.exit_test != invalid or src.countdown != bc.none or src.push_site == bc.none or !src.counted) return null;

        const ops = code.insts;
        const head = src.head - 6;
        const a = ops[head..][0..6];
        // Enter before [] is even allocated. Entering at the loop header
        // would also see partial arrays after on-stack replacement.
        if (a[0].op != .array or a[0].b != 0 or a[0].c != 0 or a[0].d != 0 or a[0].e != 0 or a[0].handler != bc.none or
            a[1].op != .init_local or a[1].a != out.reg or a[1].b != a[0].a or
            a[2].op != .declare_local or a[2].a != out.counter or a[2].a != a[0].a or
            a[3].op != .constant or a[3].c != 0 or a[3].a <= a[0].a or
            a[4].op != .init_local or a[4].a != out.counter or a[4].b != a[3].a or
            a[5].op != .clone_local or a[5].a != out.counter or code.isBoxed(out.counter)) return null;
        const start = code.constants[a[3].b];
        _ = @import("execution.zig").initialIndex(start) orelse return null;
        const first = src.tail + 1;
        if (first + 10 >= ops.len) return null;
        const b = ops[first..][0..9];
        if (b[0].op != .constant or b[0].c != 0 or b[1].op != .init_local or b[1].b != b[0].a or
            b[2].op != .declare_local) return null;
        const use = Consumer.parse(code, first, out, start) orelse return null;
        const sum = b[1].a;
        const item = b[2].a;
        const exit = use.exit;
        if (sum == out.reg or sum >= a[0].a or item != a[0].a or code.isBoxed(item) or code.isBoxed(sum) or
            exit <= first + 9 or exit >= ops.len - 1 or ops[exit].op != .read_local or ops[exit].b != sum or
            ops[exit].a != a[0].a or ops[exit + 1].op != .ret or ops[exit + 1].a != a[0].a) return null;
        const initial = code.constants[b[0].b];
        if (!initial.isNumber()) return null;
        // The two loops may be interleaved only when the producer does
        // not depend on the accumulator or expose the temporary array.
        var p = Plan{
            .body = .{ .head = head, .tail = exit, .counted = true },
            .guard = .{ .counter = a[3].a, .result = a[0].a, .begin = start, .initial = initial, .inclusive = out.inclusive, .objects = out.literal != bc.none, .iterator = use.iterator },
        };
        switch (out.limit) {
            .constant => |value| p.guard.limit = value,
            .local => |reg| p.guard.limit_reg = reg,
            else => return null,
        }
        var columns: [loop.max_regions]Id = @splat(invalid);
        if (!p.producer(src, out, sum, &columns)) return null;
        if (!p.consumer(code, use, out, item, sum, &columns)) return null;
        for (p.body.nodes[0..p.body.len]) |node| {
            if (node.next != invalid) p.body.nodes[node.next].last = p.body.len;
        }
        if (!p.body.allocate()) return null;
        return p;
    }

    fn producer(p: *Plan, src: *const loop.Plan, out: loop.Output, sum: Index, columns: *[loop.max_regions]Id) bool {
        var remap: [loop.max_nodes]Id = @splat(invalid);
        var counter: Id = invalid;
        for (src.nodes[0..src.len], 0..) |node, i| {
            remap[i] = switch (node.op) {
                .constant => p.body.constant(node.value) orelse return false,
                // The "push" name has no numeric value. Reject any use
                // of a key as a field initializer or arithmetic operand.
                .to_key => invalid,
                .array => if (node.reg != out.reg) return false else invalid,
                .read_local => blk: {
                    if (node.reg == sum or node.reg == out.reg) return false;
                    const induction = node.reg == out.counter;
                    if (induction) {
                        if (counter != invalid or node.next == invalid) return false;
                        counter = @intCast(i);
                    } else if (node.next != invalid or !p.guard.add(node.reg)) return false;
                    break :blk p.body.add(.{ .op = .read_local, .reg = if (induction) p.guard.counter else node.reg }) orelse return false;
                },
                .set => blk: {
                    const slot = src.regions[node.reg].output;
                    if (slot == 0 or slot > out.width or columns[slot - 1] != invalid) return false;
                    columns[slot - 1] = remap[node.right];
                    break :blk invalid;
                },
                .lt, .le, .add, .sub, .mul, .div, .neg => blk: {
                    if (node.left == invalid or node.right == invalid or remap[node.left] == invalid or remap[node.right] == invalid) return false;
                    if ((i == src.comparison) != (node.op == .lt or node.op == .le)) return false;
                    break :blk p.body.add(.{ .op = node.op, .left = remap[node.left], .right = remap[node.right], .increment = node.increment }) orelse return false;
                },
                else => return false,
            };
        }
        if (counter == invalid or src.nodes[src.comparison].left != counter or remap[src.comparison] == invalid) return false;
        for (columns[0..out.width]) |v| if (v == invalid) return false;
        const update = remap[src.nodes[counter].next];
        if (update == invalid) return false;
        p.body.nodes[remap[counter]].next = update;
        p.body.comparison = remap[src.comparison];
        return true;
    }

    fn consumer(p: *Plan, code: *const bc.Code, use: Consumer, out: loop.Output, item: Index, sum: Index, columns: *const [loop.max_regions]Id) bool {
        const acc = p.body.add(.{ .op = .read_local, .reg = p.guard.result }) orelse return false;
        var regs: [max_regs]Id = @splat(invalid);
        var locals = std.StaticBitSet(max_regs).empty;
        const value = if (out.literal == bc.none) columns[0] else record;
        var pc = use.body;
        while (pc < use.exit) : (pc += 1) {
            const ins = code.insts[pc];
            if (ins.a >= code.regs) return false;
            if (ins.op == .write_local) {
                if (ins.a != sum or regs[ins.b] >= sequence or !use.done(code, pc + 1, item)) return false;
                p.body.nodes[acc].next = regs[ins.b];
                return true;
            }
            if (ins.a <= item) return false;
            if (ins.op == .declare_local) {
                if (code.isBoxed(ins.a)) return false;
                locals.set(ins.a);
                regs[ins.a] = invalid;
                continue;
            }
            if (ins.op == .init_local) {
                if (!locals.isSet(ins.a) or regs[ins.a] != invalid or regs[ins.b] == invalid) return false;
                regs[ins.a] = regs[ins.b];
                continue;
            }
            if (locals.isSet(ins.a)) return false;
            regs[ins.a] = switch (ins.op) {
                .read_local => blk: {
                    if (locals.isSet(ins.b)) break :blk if (regs[ins.b] != invalid) regs[ins.b] else return false;
                    if (ins.b == item) break :blk if (use.iterator) value else cursor;
                    if (!use.iterator and ins.b == out.reg) break :blk sequence;
                    if (ins.b == sum) break :blk acc;
                    if (ins.b == out.reg or code.isBoxed(ins.b) or !p.guard.add(ins.b)) return false;
                    break :blk p.body.add(.{ .op = .read_local, .reg = ins.b }) orelse return false;
                },
                .constant => if (ins.c == 1) invalid else p.body.constant(code.constants[ins.b]) orelse return false,
                .move => if (regs[ins.b] == invalid) return false else regs[ins.b],
                .index_key => if (regs[ins.b] == cursor and regs[ins.c] == sequence) cursor else return false,
                .get => blk: {
                    if (ins.e == 0 and ins.d == bc.none and regs[ins.b] == sequence and regs[ins.c] == cursor) break :blk value;
                    if (ins.e == 0 or ins.d != bc.none or regs[ins.b] != record or out.literal == bc.none) return false;
                    const key = code.constants[ins.e - 1];
                    if (!key.isString()) return false;
                    for (code.tables().literals[out.literal].names, 0..) |name, j| {
                        if (std.mem.eql(u8, name, key.bytes())) break :blk columns[j];
                    }
                    return false;
                },
                .add, .sub, .mul, .div => blk: {
                    const x = regs[ins.b];
                    const y = regs[ins.c];
                    if (x >= sequence or y >= sequence) return false;
                    break :blk p.body.add(.{ .op = ins.op, .left = x, .right = y }) orelse return false;
                },
                else => return false,
            };
        }
        return false;
    }
};

const Consumer = struct {
    iterator: bool,
    head: Index,
    body: Index,
    exit: Index,

    fn parse(code: *const bc.Code, first: Index, out: loop.Output, begin: V) ?Consumer {
        const b = code.insts[first..];
        if (b[3].op == .read_local) {
            if (b[3].b != out.reg or b[4].op != .iterator or b[4].b != b[3].a or b[4].c != 0 or b[4].d != 0 or
                b[5].op != .next or b[5].b != b[4].a or b[5].d != 0 or b[6].op != .if_true or b[6].a != b[5].c or
                b[7].op != .declare_local or b[7].a != b[2].a or b[8].op != .init_local or b[8].a != b[2].a or b[8].b != b[5].a) return null;
            return .{ .iterator = true, .head = first + 5, .body = first + 9, .exit = b[6].b };
        }
        // Indexed consumers must traverse the whole array exactly once.
        // Establish the count from .length or the same invariant bound.
        if (b.len < 13 or b[3].op != .constant or !code.constants[b[3].b].is(V.zero) or
            b[4].op != .init_local or b[4].a != b[2].a or b[4].b != b[3].a or
            b[5].op != .clone_local or b[5].a != b[2].a or b[6].op != .read_local or b[6].b != b[2].a) return null;
        var check: Index = 8;
        var bound = b[7].a;
        if (b[7].op == .read_local and b[7].b == out.reg) {
            if (b[8].op != .constant or b[8].c != 1 or b[9].op != .get or b[9].b != b[7].a or b[9].d != bc.none or b[9].e == 0) return null;
            const key = code.constants[b[9].e - 1];
            if (!key.isString() or !std.mem.eql(u8, key.bytes(), "length")) return null;
            check = 10;
            bound = b[9].a;
        } else {
            if (!begin.is(V.zero) or out.inclusive) return null;
            switch (out.limit) {
                .constant => |v| if (b[7].op != .constant or !code.constants[b[7].b].is(v)) return null,
                .local => |reg| if (b[7].op != .read_local or b[7].b != reg) return null,
                else => return null,
            }
        }
        if (b[check].op != .lt or b[check].b != b[6].a or b[check].c != bound or b[check + 1].op != .if_false or b[check + 1].a != b[check].a) return null;
        return .{ .iterator = false, .head = first + 6, .body = first + check + 2, .exit = b[check + 1].b };
    }

    fn done(c: Consumer, code: *const bc.Code, pc: Index, item: Index) bool {
        const b = code.insts[pc..c.exit];
        if (c.iterator) return b.len > 0 and b[0].op == .loop and b[0].a == c.head;
        return b.len == 6 and b[0].op == .clone_local and b[0].a == item and b[1].op == .read_local and b[1].b == item and
            b[2].op == .to_numeric and b[2].b == b[1].a and b[3].op == .inc and b[3].b == b[2].a and
            b[4].op == .write_local and b[4].a == item and b[4].b == b[3].a and b[5].op == .loop and b[5].a == c.head;
    }
};
