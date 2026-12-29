//! Keep a numeric reduction inside a caller. Use the same loop proof
//! as the standalone function. No user code, writes or callbacks occur
//! before success. Any miss can resume at the original call.
const std = @import("std");
const bc = @import("bytecode.zig");
const loop = @import("jit_loop.zig");
const Frame = @import("vm.zig").Frame;
const Object = @import("heap.zig").Object;
const Source = @import("jit_resume.zig").Source;
const V = bc.Value;
const Plan = @This();
const limit = 80;
const invalid = 255;

// The prologue treats .input as an argument number until bind replaces it
// with a source in the caller. Callee locals never escape into machine code.
const Slots = [limit]?Source;

// A null source denotes the actual argument list. The caller expands
// these reductions directly, before binding ordinary array plans.
array: ?Source,
depth: u8,
start: Source,
each: bool,
factor: Source = .{ .literal = V.int(1) },
offset: ?V = null,
square: bool = false,

fn input(node: loop.Node, slots: *const Slots) ?Source {
    return switch (node.op) {
        .read_local => if (node.next == invalid) slots[node.reg] else null,
        .constant => if (node.value.isNumber()) .{ .literal = node.value } else null,
        else => null,
    };
}

// Graph.enter has checked code identity, activation, captures and argument
// count. The simple parameter prefix cannot call default initializers.
pub noinline fn analyze(code: *const bc.Code, depth: u8) ?Plan {
    if (code.call_sites > 1 or code.regs > limit or code.insts.len > limit or !code.tiering.stable()) return null;
    std.debug.assert(code.length <= 3 and std.mem.findScalar(bool, code.boxed, true) == null);
    const params = @import("jit_parameters.zig").analyze(code, &@as([limit]bool, @splat(false))) orelse return null;
    const body = code.insts;
    var tail = params.end;
    while (tail < body.len and body[tail].op != .loop) : (tail += 1) {}
    if (tail >= body.len or body[tail].a < params.end) return null;
    const p = loop.Plan.analyze(code, tail) orelse return null;
    if (!p.counted or p.length == invalid or p.exit_test != invalid or p.num_regions != 1 or
        p.num_fields != 0 or p.num_calls != 0 or p.has_members or p.output != null or p.countdown != bc.none)
        return null;
    const r = p.regions[0];
    const index = p.nodes[p.comparison].left;
    if (r.arguments and params.count != 0) return null;
    if (r.kind != .dense or r.dynamic or r.write or r.reg >= code.regs or r.index != index or
        r.flags.counter != 0 or r.flags.offset != 0 or r.flags.shift != .none) return null;
    const each = p.iterator_index != 0;
    const exit = if (each) p.iterator_exit else p.tail + 1;
    if (exit + 1 >= body.len or body[exit].op != .read_local or body[exit + 1].op != .ret or
        body[exit + 1].a != body[exit].a) return null;
    const result = body[exit].b;
    if (each and p.head == 0) return null;
    const end = p.head - @as(u32, @intFromBool(each));
    if (end < params.end) return null;
    var slots: Slots = @splat(null);
    for (0..params.count) |i| slots[3 + i] = .{ .input = @intCast(i) };
    for (body[params.end..end]) |ins| switch (ins.op) {
        .declare_local => slots[ins.a] = null,
        .constant => {
            if (ins.c != 0 or !code.constants[ins.b].isNumber()) return null;
            slots[ins.a] = .{ .literal = code.constants[ins.b] };
        },
        .init_local, .move, .read_local => slots[ins.a] = slots[ins.b] orelse return null,
        .clone_local => {},
        else => return null,
    };
    var array_reg = r.reg;
    if (each) {
        const open = body[end];
        if (open.op != .iterator or open.c != 0 or open.a != r.reg or open.callTarget() != null) return null;
        array_reg = open.b;
    } else {
        const first = slots[p.nodes[index].reg] orelse return null;
        if (first != .literal or !first.literal.is(V.int(0))) return null;
    }
    var plan = Plan{
        .depth = depth,
        .array = if (r.arguments) null else slots[array_reg] orelse return null,
        .start = slots[result] orelse return null,
        .each = each,
    };
    if (plan.array) |arr| if (arr != .input) return null;

    // Account for every calculation, even if its value was discarded.
    // An extra arithmetic instruction could otherwise coerce an object.
    var sum: u8 = invalid;
    var element: u8 = invalid;
    var used: std.StaticBitSet(loop.max_nodes) = .empty;
    const step = p.nodes[index].next;
    used.set(step);
    for (p.nodes[0..p.len], 0..) |n, i| {
        if (n.next != invalid and i != index) {
            if (sum != invalid or n.op != .read_local or n.reg != result) return null;
            sum = @intCast(i);
        }
        switch (n.op) {
            .read_local => {
                if (i != index and slots[n.reg] == null) return null;
                // The caller checks only the counter, accumulator, each
                // element and the optional scale. Even a discarded unary
                // plus on an unrelated input may invoke valueOf.
                if (i != index and n.next == invalid) continue;
            },
            .get => {
                if (element != invalid or n.projected or n.reg != 0 or n.member != null) return null;
                element = @intCast(i);
            },
            .constant, .index_key, .lt => {},
            .to_key, .array => if (n.must_be_number) return null,
            .add, .mul => continue,
            else => return null,
        }
        used.set(i);
    }
    if (sum == invalid or element == invalid) return null;
    const next = p.nodes[sum].next;
    const add = p.nodes[next];
    if (add.op != .add or add.left != sum) return null;
    used.set(next);
    if (add.right != element) {
        const product = p.nodes[add.right];
        if (product.op != .mul or (product.left != element and product.right != element)) return null;
        used.set(add.right);
        const k = if (product.left == element) product.right else product.left;
        const n = p.nodes[k];
        if (k == element) {
            plan.square = true;
        } else if (n.op == .add and p.nodes[n.right].op == .constant and p.nodes[n.right].value.isNumber()) {
            used.set(k);
            used.set(n.left);
            plan.factor = input(p.nodes[n.left], &slots) orelse return null;
            plan.offset = p.nodes[n.right].value;
        } else {
            used.set(k);
            plan.factor = input(n, &slots) orelse return null;
        }
    }
    if (used.count() != p.len) return null;
    return plan;
}

fn resolve(src: Source, args: [3]Source) Source {
    return if (src == .input) args[src.input] else src;
}

pub fn bind(plan: Plan, args: [3]Source) Plan {
    var copy = plan;
    copy.array = resolve(plan.array.?, args);
    copy.factor = resolve(plan.factor, args);
    copy.start = resolve(plan.start, args);
    return copy;
}

pub fn read(f: *Frame, plan: *const Plan, spills: [*]const V) callconv(.c) u64 {
    const vm = f.vm;
    if (vm.needsSafepoint() or vm.options.dialect.coverage != .off or vm.options.dialect.native_syntax or
        vm.heap.budget != null or vm.options.gc_interval != 0 or vm.options.parent_interrupt != null or
        !vm.canSkipBuiltin()) return V.empty.bits;
    const arr = plan.array.?.read(f, spills);
    if (!arr.isObject()) return V.empty.bits;
    // Leave a slot for the implicit iterator calls. An overridden factory
    // or next method must run through the real call at most once.
    if (plan.each and (vm.call_depth + plan.depth >= vm.options.max_call_depth or
        !@import("iterator.zig").standardArray(vm, arr))) return V.empty.bits;
    const obj = Object.from(arr);
    if (obj.data != .array or obj.array_flags.sparse_indices or obj.indexedLength() > obj.itemSlice().len) return V.empty.bits;
    const initial = plan.start.read(f, spills);
    if (!initial.isNumber()) return V.empty.bits;
    var sum = initial.asNum();
    const factor = plan.factor.read(f, spills);
    if (!factor.isNumber()) return V.empty.bits;
    const scale = if (plan.offset) |off| factor.asNum() + off.asNum() else factor.asNum();
    const items = obj.itemSlice()[0..obj.indexedLength()];
    // Batch the tag tests and products. Each addition still rounds
    // separately in input order, including cancellation and signed zero.
    const n = 4;
    const Bits = @Vector(n, u64);
    const Numbers = @Vector(n, f64);
    var i: usize = 0;
    while (i + n <= items.len) : (i += n) {
        const bits = @as(*align(@alignOf(V)) const Bits, @ptrCast(items[i..].ptr)).*;
        if (@reduce(.Or, bits >= @as(Bits, @splat(V.boundary)))) return V.empty.bits;
        const nums: Numbers = @bitCast(bits);
        const products = nums * (if (plan.square) nums else @as(Numbers, @splat(scale)));
        inline for (0..n) |j| sum += products[j];
    }
    for (items[i..]) |item| {
        if (!item.isNumber()) return V.empty.bits;
        const num = item.asNum();
        sum += num * (if (plan.square) num else scale);
    }
    vm.stats.dense_sums += 1;
    return V.num(sum).bits;
}

test "an inlined sum can restart before a nonnumeric element without repeating an effect" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try @import("vm.zig").Engine.init(std.testing.allocator, .{ .threshold = 8 });
    defer vm.deinit();
    const result = try vm.eval(
        \\function sum(row,scale,initial){
        \\    let total=initial;
        \\    for(const x of row) total+=x*scale;
        \\    return total;
        \\}
        \\function read(row){return sum(row,2,1)}
        \\let row=[1,2,3,4,5,6], calls=0;
        \\for(let i=0;i<120;i++)read(row);
        \\row[4]={valueOf(){calls++;row[5]=100;return 5}};
        \\[read(row),calls].join();
    , "dense-sum.js");
    try std.testing.expectEqualStrings("231,1", result.bytes());
    try std.testing.expect(vm.stats.dense_sums > 0);
}
