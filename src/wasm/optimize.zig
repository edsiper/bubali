//! Local value numbering for straight-line Wasm regions. A local or
//! operand refers to a value until a boundary needs its concrete slot.
//! Direct calls to small, total functions use the same virtual slots.
//! No instruction in a region can trap, suspend, or call into the host.
const std = @import("std");
const w = @import("types.zig");
const ops = @import("ops.zig");
const num = @import("numeric.zig");
const store = @import("store.zig");
const Emit = @import("emit.zig");
const simd = @import("emit_simd.zig");
const js = @import("js_import.zig");
const memory = @import("loop_memory.zig");
const Source = Emit.Source;
const arm = @import("builtin").cpu.arch == .aarch64;
const Block = @This();
const E = error{Full};
const none = 0xff;
const budget = 72;
const Id = u8;
const Node = struct {
    op: u16 = 0,
    left: Id = none,
    right: Id = none,
    uses: u16 = 0,
    src: Source = undefined,
    preferred: ?Source = null,
    offset: u32 = 0,
};
const Slot = struct {
    index: u32,
    value: Id,
    written: bool = false,
};
const Condition = struct { value: Id, kind: Emit.Condition, target: u32 };
pub const Result = struct {
    len: u32 = 0,
    calls: u32 = 0,
    host_calls: u32 = 0,
    integer_imports: u32 = 0,
    bounded_loops: u32 = 0,
    registers: u32 = 0,
    folded: u32 = 0,
    required: u32 = 0,
    loops: u32 = 0,
    vectors: u32 = 0,
    memory_loops: u32 = 0,
};
imports_context: ?*js.Context = null,
counter: ?u32 = null,
nodes: [160]Node = undefined,
vector_pool: [budget]w.Raw = undefined,
slots: [160]Slot = undefined,
count: u8 = 0,
used: u8 = 0,
cost: u32 = 0,
result: Result = .{},
condition: ?Condition = null,
loop: bool = false,
address: Id = none,
extent: u32 = 0,
minimum: u64 = 0,
gprs: u16 = 0,
fps: u16 = 0,

fn node(b: *Block, n: Node) E!Id {
    if (b.count == b.nodes.len) return error.Full;
    const id = b.count;
    b.count += 1;
    b.nodes[id] = n;
    return id;
}
fn constant(b: *Block, bits: u64) E!Id {
    for (b.nodes[0..b.count], 0..) |n, i| {
        if (n.op == 0 and n.src == .constant and n.src.constant == bits) return @intCast(i);
    }
    return b.node(.{ .src = .{ .constant = bits } });
}
fn vectorLiteral(b: *Block, bits: w.Raw) E!Id {
    for (b.nodes[0..b.count], 0..) |n, i| {
        if (n.op == 0 and n.src == .vector and n.src.vector.* == bits) return @intCast(i);
    }
    const literal_value = &b.vector_pool[b.cost];
    literal_value.* = bits;
    return b.node(.{ .src = .{ .vector = literal_value } });
}

fn vectorStep(b: *Block, m: *const w.Module, it: w.Inst, base: u32) E!u32 {
    const op = it.op - w.vector;
    const spec = ops.vector(it.op).?;
    const first = base + it.sp - spec.n;
    b.result.vectors += 1;
    if (op == 0x0c) {
        try b.put(first, try b.vectorLiteral(m.vectors.items[it.a]));
        return first + 1;
    }
    const x = try b.get(first);
    const y = if (spec.n == 1) none else try b.get(first + 1);
    if (op >= 0x0f and op <= 0x14) {
        if (b.literal(x)) |v| {
            b.result.folded += 1;
            try b.put(first, try b.vectorLiteral(simd.splat(op, v)));
            return first + 1;
        }
    }
    for (b.nodes[0..b.count], 0..) |n, i| {
        if (n.op != it.op or n.left != x or n.right != y) continue;
        b.result.folded += 1;
        try b.put(first, @intCast(i));
        return first + 1;
    }
    try b.put(first, try b.node(.{ .op = it.op, .left = x, .right = y }));
    return first + 1;
}

fn literal(b: *Block, id: Id) ?u64 {
    const n = b.nodes[id];
    return if (n.op == 0 and n.src == .constant) n.src.constant else null;
}
fn find(b: *Block, slot: u32) ?*Slot {
    for (b.slots[0..b.used]) |*s| if (s.index == slot) return s;
    return null;
}
fn addSlot(b: *Block, s: Slot) E!void {
    if (b.used == b.slots.len) return error.Full;
    b.slots[b.used] = s;
    b.used += 1;
}
fn get(b: *Block, slot: u32) E!Id {
    if (b.find(slot)) |s| return s.value;
    const id = try b.node(.{ .src = .at(slot) });
    try b.addSlot(.{ .index = slot, .value = id });
    return id;
}
fn put(b: *Block, slot: u32, id: Id) E!void {
    if (b.find(slot)) |s| {
        s.value = id;
        s.written = true;
    } else try b.addSlot(.{ .index = slot, .value = id, .written = true });
}
fn calculation(b: *Block, op: u16, left: Id, right: Id) E!Id {
    // An instruction's type already fixes how to interpret the bits.
    if (op >= 0xbc and op <= 0xbf) return left;
    const x = b.literal(left);
    if (op == js.to_i32 and x != null) return b.constant(@import("../text.zig").toUint32(@bitCast(x.?)));
    const y = if (right == none) @as(?u64, 0) else b.literal(right);
    if (x != null and y != null) {
        const v = num.eval(op, x.?, y.?) catch unreachable;
        b.result.folded += 1;
        return b.constant(@truncate(v));
    }
    if (y) |v| switch (op) {
        0x6a, 0x6b, 0x72...0x78, 0x7c, 0x7d, 0x84...0x8a => if (v == 0) return left,
        0x6c, 0x7e => {
            if (v == 0) return right;
            if (v == 1) return left;
            if (std.math.isPowerOfTwo(v)) {
                const shift = try b.constant(@ctz(v));
                return b.calculation(if (op == 0x6c) 0x74 else 0x86, left, shift);
            }
        },
        0x71, 0x83 => if (v == 0) return right,
        else => {},
    };
    for (b.nodes[0..b.count], 0..) |n, i| if (n.op == op and n.left == left and n.right == right) {
        b.result.folded += 1;
        return @intCast(i);
    };
    return b.node(.{ .op = op, .left = left, .right = right });
}
fn allowed(it: w.Inst) bool {
    if (it.sp == w.none) return false;
    return switch (it.op) {
        0x1a, 0x20...0x22, 0x41...0x44, 0xd0 => true,
        else => Emit.supported(it.op),
    };
}
fn record(b: *Block, it: w.Inst, locals: u32, base: u32) E!u32 {
    const sp = base + it.sp;
    switch (it.op) {
        0x1a => return sp - 1,
        0x20 => try b.put(sp, try b.get(locals + it.a)),
        0x21, 0x22 => {
            try b.put(locals + it.a, try b.get(sp - 1));
            return sp - @as(u32, @intFromBool(it.op == 0x21));
        },
        0x41...0x44 => try b.put(sp, try b.constant(it.imm)),
        0xd0 => try b.put(sp, try b.constant(store.nil)),
        else => {
            const binary = ops.num(it.op).binary;
            const first = sp - @as(u32, if (binary) 2 else 1);
            const x = try b.get(first);
            const y = if (binary) try b.get(sp - 1) else none;
            try b.put(first, try b.calculation(it.op, x, y));
            return first + 1;
        },
    }
    return sp + 1;
}
fn inlineJS(b: *Block, m: *const w.Module, it: w.Inst, base: u32) E!?u32 {
    const ctx = b.imports_context orelse return null;
    const generic = ctx.inspect(it.a) orelse return null;
    if (b.cost + generic.len > budget) return null;
    const argc: u32 = @intCast(m.signature(it.a).params.len);
    const first = base + it.sp - argc;
    var bounds: [16]u64 = @splat(1 << 31);
    for (bounds[0..argc], 0..) |*bound, i| {
        const id = try b.get(first + @as(u32, @intCast(i)));
        if (b.literal(id)) |bits| {
            bound.* = @abs(@as(i32, @bitCast(@as(u32, @truncate(bits)))));
        } else if (b.counter) |slot| {
            const n = b.nodes[id];
            if (n.op == 0 and n.src == .slot and n.src.slot == slot) bound.* = counter_limit;
        }
    }
    const p = if (generic.integer(bounds[0..argc])) |specialized| blk: {
        b.result.integer_imports += 1;
        break :blk specialized;
    } else generic;
    var ids: [64]Id = undefined;
    for (p.terms[0..p.len], 0..) |term, i| ids[i] = switch (term.op) {
        0x20 => try b.get(first + term.x),
        0x41, 0x44 => try b.constant(term.bits),
        else => try b.calculation(term.op, ids[term.x], if (term.y == js.absent) none else ids[term.y]),
    };
    try b.put(first, ids[p.result]);
    b.result.host_calls += 1;
    b.cost += generic.len;
    return first + 1;
}
fn inlineCall(b: *Block, m: *const w.Module, it: w.Inst, base: u32) E!?u32 {
    const imports = m.importsOf(.function);
    if (it.sp == w.none) return null;
    if (it.a < imports) return b.inlineJS(m, it, base);
    const callee = m.functions[it.a - imports];
    if (callee.body.len == 0 or callee.body.len > 32 or callee.locals.len > 16 or callee.max_stack > 32) return null;
    if (b.cost + callee.body.len > budget) return null;
    const body = callee.body[0 .. callee.body.len - 1];
    for (body) |inst| if (!allowed(inst)) return null;
    const sig = m.signature(it.a);
    const first = base + it.sp - @as(u32, @intCast(sig.params.len));
    const stack = first + @as(u32, @intCast(callee.locals.len));
    for (callee.locals[sig.params.len..], sig.params.len..) |ty, i| {
        try b.put(first + @as(u32, @intCast(i)), try b.constant(@intCast(store.zero(ty))));
    }
    for (body) |inst| _ = try b.record(inst, first, stack);
    for (0..sig.results.len) |i| {
        const k: u32 = @intCast(i);
        try b.put(first + k, try b.get(stack + k));
    }
    b.cost += @intCast(body.len);
    b.result.calls += 1;
    return first + @as(u32, @intCast(sig.results.len));
}
// Each access must be relative to the same incoming local. No pointer
// survives a call into Wasm, JS or a possible memory growth operation.
fn memoryStep(b: *Block, m: *const w.Module, it: w.Inst, base: u32) E!?u32 {
    if (it.a != 0 or m.memories[0].wide or m.memories[0].shared or it.imm +| ops.width(it.op) > 4095) return null;
    const writing = it.op >= 0x36;
    const first = base + it.sp - @as(u32, if (writing) 2 else 1);
    const address = try b.get(first);
    const src = b.nodes[address];
    if (src.op != 0 or src.src != .slot or src.src.slot >= base) return null;
    if (b.address != none and b.address != address) return null;
    b.address = address;
    b.minimum = m.memories[0].min * w.page;
    const offset: u32 = @intCast(it.imm);
    b.extent = @max(b.extent, offset + ops.width(it.op));
    // Stores are observable roots. Loads are never shared across a store.
    const id = try b.node(.{
        .op = it.op,
        .left = address,
        .offset = offset,
        .right = if (writing) try b.get(first + 1) else none,
        .uses = @intFromBool(writing),
    });
    if (writing) return first;
    try b.put(first, id);
    return first + 1;
}

fn analyze(b: *Block, m: *const w.Module, f: *const w.Function, targets: []const bool, start: usize, allow_memory: bool) E!void {
    const base: u32 = @intCast(f.locals.len);
    var limit: u32 = 0;
    var pc = start;
    while (pc < f.body.len and b.cost < budget) : (pc += 1) {
        const it = f.body[pc];
        if (it.sp == w.none or (pc != start and targets[pc])) break;
        if (it.op == 0x10) {
            limit = try b.inlineCall(m, it, base) orelse break;
        } else if (allow_memory and it.op >= 0x28 and it.op <= 0x3e) {
            limit = try b.memoryStep(m, it, base) orelse break;
        } else if (simd.registerOp(it.op)) {
            limit = try b.vectorStep(m, it, base);
        } else if (allowed(it)) {
            limit = try b.record(it, 0, base);
        } else if (it.op == 4 or it.op == 0x0d) {
            const target = if (it.op == 4) it.a else blk: {
                const label = f.labels[it.a];
                if (label.arity != 0 and label.height + label.arity != it.sp - 1) break;
                break :blk label.target;
            };
            limit = base + it.sp - 1;
            b.condition = .{ .value = try b.get(limit), .kind = if (it.op == 4) .eq else .ne, .target = target };
            b.loop = it.op == 0x0d and target == start and limit == base and f.body[start].sp == 0;
            pc += 1;
            break;
        } else break;
        b.cost += 1;
    }
    if (pc - start < 2 and b.result.calls == 0 and b.result.host_calls == 0) return;
    b.result.len = @intCast(pc - start);
    // Retain only writes visible at exit. A discarded call argument or
    // a popped intermediate must not keep its computation alive.
    for (b.slots[0..b.used]) |*s| {
        const n = &b.nodes[s.value];
        if (s.index >= limit or (n.op == 0 and n.src == .slot and n.src.slot == s.index)) s.written = false;
        if (s.written) n.uses += 1;
    }
    if (b.condition) |cond| b.nodes[cond.value].uses += 1;
    // A dropped load can still trap. Its address remains part of the
    // range check even if the loaded value is dead.
    if (b.address != none) b.nodes[b.address].uses += 1;
    var id = b.count;
    while (id > 0) {
        id -= 1;
        const n = b.nodes[id];
        if (n.uses == 0 or n.op == 0) continue;
        b.nodes[n.left].uses += 1;
        if (n.right != none) b.nodes[n.right].uses += 1;
    }
}

fn take(b: *Block, id: Id) Source {
    const n = &b.nodes[id];
    n.uses -= 1;
    const src = n.src;
    if (n.uses == 0) switch (src) {
        .gpr => |r| b.gprs &= ~(@as(u16, 1) << @intCast(r - Emit.first_gpr)),
        .fp => |r| b.fps &= ~(@as(u16, 1) << @intCast(r - Emit.first_fp)),
        else => {},
    };
    return src;
}
fn spill(b: *Block) Source {
    const dst = Source.at(b.result.required);
    b.result.required += 1;
    return dst;
}
fn allocate(b: *Block, fp: bool, preferred: ?Source) Source {
    const mask = if (fp) &b.fps else &b.gprs;
    if (preferred) |dst| if (fp == (dst == .fp)) {
        const index = if (fp) dst.fp - Emit.first_fp else dst.gpr - Emit.first_gpr;
        const bit = @as(u16, 1) << @intCast(index);
        if (mask.* & bit == 0) {
            mask.* |= bit;
            b.result.registers += 1;
            return dst;
        }
    };
    const i = @ctz(~mask.*);
    if (i >= if (fp) Emit.fp_count else Emit.gpr_count) return b.spill();
    mask.* |= @as(u16, 1) << @intCast(i);
    b.result.registers += 1;
    return if (fp) .{ .fp = Emit.first_fp + i } else .{ .gpr = Emit.first_gpr + i };
}
fn generate(b: *Block, e: *Emit, f: *const w.Function, start: u32) Emit.E!void {
    var carried = Carry{};
    if (b.loop) try carried.prepare(b, e, f);
    if (b.address != none and !b.loop) {
        b.result = .{};
        return;
    }
    if (!arm and !b.loop) b.gprs |= 0xf0; // no callee-saved registers outside loops
    var back = e.pos();
    if (b.address != none) {
        const once = carried.backedgeInBounds(b);
        const base = b.take(b.address);
        const good = try memory.guard(e, base, b.extent);
        // The current iteration has not performed any memory operation.
        // Commit the previous one and resume at the original header, so
        // earlier stores within this iteration occur before the first trap.
        if (!once) for (carried.links[0..carried.len]) |link| try e.move(link.slot, link.reg);
        try e.loopRegisters(true);
        try e.stop(start);
        e.bind(good);
        if (once) {
            // Only the first iteration can fail. Its inputs are still in
            // the original slots. Later iterations need just the address.
            back = e.pos();
            try memory.address(e, base.gpr);
            b.result.folded += 1;
        }
        b.result.memory_loops += 1;
    }
    if (b.loop) {
        const predicate = &b.nodes[b.condition.?.value];
        // Defer a comparison used only by br_if. Its operands stay live
        // until the backedge, which can use the condition flags directly.
        if (predicate.uses == 1 and predicate.op >= 0x45 and predicate.op <= 0x5a) {
            predicate.uses = 0;
            b.result.folded += 1;
        }
    }
    for (b.nodes[0..b.count]) |*n| {
        if (n.uses == 0 or n.op == 0) continue;
        // The emitter loads both operands before publishing the result.
        // Their final uses may therefore release the destination register.
        const x = b.take(n.left);
        const y = if (n.right != none) b.take(n.right) else x;
        if (n.op >= 0x28 and n.op <= 0x3e) {
            if (n.op >= 0x36) {
                try memory.access(e, n.op, n.offset, y);
                n.uses = 0;
            } else {
                n.src = b.allocate(false, n.preferred);
                try memory.access(e, n.op, n.offset, n.src);
            }
        } else if (n.op >= w.vector) {
            n.src = b.allocate(true, n.preferred);
            try simd.registerCompute(e, n.op, n.src, x, y);
        } else {
            n.src = b.allocate(Emit.fpResult(n.op), n.preferred);
            try e.numberTo(n.op, n.src, x, y);
        }
    }
    if (b.loop) try carried.backedge(b, e, back);
    // Snapshot overlapping copies. A swap of two locals and a multi-
    // value return are parallel assignments even when slots coincide.
    for (b.nodes[0..b.count]) |*n| {
        if (n.uses == 0 or n.src != .slot) continue;
        const target = b.find(n.src.slot) orelse continue;
        if (!target.written) continue;
        const temp = b.spill();
        try e.move(temp.slot, n.src);
        n.src = temp;
    }
    for (b.slots[0..b.used]) |s| if (s.written) try e.move(s.index, b.nodes[s.value].src);
    if (b.loop) try e.loopRegisters(true);
    if (!b.loop) if (b.condition) |cond| {
        try e.testZero(b.nodes[cond.value].src, false);
        try e.jump(cond.kind, cond.target);
    };
}

pub fn compile(e: *Emit, m: *const w.Module, f: *const w.Function, targets: []const bool, start: usize, ctx: ?*js.Context) Emit.E!Result {
    const first = f.body[start];
    if (!allowed(first) and first.op != 0x10 and !simd.registerOp(first.op)) return .{};
    var b = Block{ .imports_context = ctx };
    b.analyze(m, f, targets, start, targets[start] and first.sp == 0) catch return .{};
    if (b.address != none and !b.loop) {
        b = .{ .imports_context = ctx };
        b.analyze(m, f, targets, start, false) catch return .{};
    }
    if (b.result.len == 0) return .{};
    b.result.required = @as(u32, @intCast(f.locals.len)) + f.max_stack;
    if (arm and b.result.required + @as(u32, b.count) * 2 > 1024) return .{};
    if (b.result.host_calls > b.result.integer_imports and b.loop and b.address == none) {
        if (b.decrementingLocal(f)) |slot| {
            if (try b.bounded(e, m, f, targets, start, slot)) return b.result;
        }
    }
    try b.generate(e, f, @intCast(start));
    return b.result;
}

// Fits the immediate compare on both targets. This limit also leaves
// room for cubes of the induction variable in exact JS arithmetic.
const counter_limit = 4095;

/// Require the backedge predicate and the next iteration's input to be
/// the same value, exactly the old i32 local minus one. An input in
/// [1, limit] stays within that interval until the untaken backedge.
fn decrementingLocal(b: *Block, f: *const w.Function) ?u32 {
    const cond = b.condition orelse return null;
    if (cond.kind != .ne) return null;
    const dec = b.nodes[cond.value];
    if (dec.op != 0x6b and dec.op != 0x6a) return null;
    const step: u32 = @truncate(b.literal(dec.right) orelse return null);
    if (step != (if (dec.op == 0x6b) @as(u32, 1) else 0xffffffff)) return null;
    const old = b.nodes[dec.left];
    if (old.op != 0 or old.src != .slot) return null;
    const index = old.src.slot;
    if (index >= f.locals.len or f.locals[index] != .i32) return null;
    const next = b.find(index) orelse return null;
    if (!next.written or next.value != cond.value) return null;
    return index;
}

/// Emit both loops only if the tighter range eliminates an actual
/// floating-point conversion. Large and wrapping inputs use the original
/// binary64 loop, with no interpreter transfer or repeated range test.
noinline fn bounded(b: *Block, e: *Emit, m: *const w.Module, f: *const w.Function, targets: []const bool, start: usize, slot: u32) Emit.E!bool {
    var fast = Block{ .imports_context = b.imports_context, .counter = slot };
    fast.analyze(m, f, targets, start, false) catch return false;
    if (!fast.loop or fast.result.len != b.result.len or fast.result.host_calls != b.result.host_calls or
        fast.result.integer_imports <= b.result.integer_imports or fast.decrementingLocal(f) != slot) return false;
    fast.result.required = b.result.required;
    if (arm and fast.result.required + @as(u32, fast.count) * 2 > 1024) return false;
    try e.testZero(.at(slot), false);
    const zero = try e.skip(.eq);
    try e.testValue(.at(slot), counter_limit);
    const small = try e.skip(.below_equal);
    e.bind(zero);
    try b.generate(e, f, @intCast(start));
    const done = try e.skip(.always);
    e.bind(small);
    try fast.generate(e, f, @intCast(start));
    e.bind(done);
    b.result.required = @max(b.result.required, fast.result.required);
    b.result.integer_imports = fast.result.integer_imports;
    b.result.bounded_loops = 1;
    return true;
}

/// A backedge is a parallel assignment of the final values to the
/// registers chosen at loop entry. On the fallthrough path commit those
/// same final values to Wasm slots just once.
const Carry = struct {
    const Link = struct { input: Id, output: Id, reg: Source, slot: u32 };
    const Copy = struct { from: Source, to: Source };
    const maximum = Emit.gpr_count + Emit.fp_count;
    links: [maximum]Link = undefined,
    len: u8 = 0,

    fn prepare(c: *Carry, b: *Block, e: *Emit, f: *const w.Function) Emit.E!void {
        b.loop = false;
        var ints: u8 = 0;
        var floats: u8 = 0;
        for (b.nodes[0..b.count], 0..) |n, i| {
            if (n.uses == 0 or n.op != 0 or n.src != .slot) continue;
            const s = b.find(n.src.slot) orelse continue;
            if (!s.written) continue;
            if (s.index >= f.locals.len) return;
            const reg: Source = switch (f.locals[s.index]) {
                .i32, .i64 => blk: {
                    const reserved = @as(u8, @intFromBool(!arm and b.address != none));
                    if (ints == Emit.gpr_count - reserved) return;
                    ints += 1;
                    break :blk .{ .gpr = Emit.first_gpr + ints - 1 };
                },
                .f32, .f64, .v128 => blk: {
                    if (floats == Emit.fp_count) return;
                    floats += 1;
                    break :blk .{ .fp = Emit.first_fp + floats - 1 };
                },
                else => return,
            };
            c.links[c.len] = .{ .input = @intCast(i), .output = s.value, .reg = reg, .slot = s.index };
            c.len += 1;
        }
        if (c.len == 0) return;
        try e.loopRegisters(false);
        for (c.links[0..c.len]) |link| {
            const n = &b.nodes[link.input];
            try e.copyTo(link.reg, n.src);
            n.src = link.reg;
            b.nodes[link.output].preferred = link.reg;
        }
        b.gprs = (@as(u16, 1) << @intCast(ints)) - 1;
        if (!arm and b.address != none) b.gprs |= 0x80; // r15 holds the checked address
        b.fps = (@as(u16, 1) << @intCast(floats)) - 1;
        // Keep repeated floating-point immediates out of the loop. One
        // extra use reserves each register across the backedge. Leave
        // space for expression temporaries under high register pressure.
        for (b.nodes[0..b.count]) |n| {
            if (n.uses == 0 or !((n.op >= 0x92 and n.op <= 0x95) or (n.op >= 0xa0 and n.op <= 0xa3))) continue;
            for ([_]Id{ n.left, n.right }) |id| {
                if (floats + 3 >= Emit.fp_count) break;
                const value = &b.nodes[id];
                if (value.op != 0 or value.src != .constant) continue;
                const reg = Source{ .fp = Emit.first_fp + floats };
                try e.copyTo(reg, value.src);
                value.src = reg;
                value.uses += 1;
                b.fps |= @as(u16, 1) << @intCast(floats);
                floats += 1;
            }
        }
        for (b.nodes[0..b.count]) |*n| {
            if (floats + 3 >= Emit.fp_count) break;
            if (n.op != 0 or n.uses == 0 or n.src != .vector) continue;
            const reg = Source{ .fp = Emit.first_fp + floats };
            try e.copyTo(reg, n.src);
            n.src = reg;
            n.uses += 1;
            b.fps |= @as(u16, 1) << @intCast(floats);
            floats += 1;
        }
        b.result.loops += 1;
        b.loop = true;
    }
    // A taken i32.lt_u must compare the exact address carried into the
    // next iteration with a constant. Check the last possible base plus
    // the widest access in u64. The declared minimum applies to imported
    // memories too, and memoryStep already excluded shared and memory64.
    fn backedgeInBounds(c: *const Carry, b: *Block) bool {
        const cond = b.nodes[b.condition.?.value];
        if (cond.op != 0x49) return false;
        const end: u32 = @truncate(b.literal(cond.right) orelse return false);
        if (end == 0 or @as(u64, end) - 1 + b.extent > b.minimum) return false;
        for (c.links[0..c.len]) |link| if (link.input == b.address) return link.output == cond.left;
        return false;
    }

    fn backedge(c: *Carry, b: *Block, e: *Emit, target: u32) Emit.E!void {
        const cond = b.condition.?;
        var copies: [maximum]Copy = undefined;
        var count: u8 = 0;
        for (c.links[0..c.len]) |link| {
            const src = b.nodes[link.output].src;
            if (Emit.sameReg(src, link.reg)) continue;
            copies[count] = .{ .from = src, .to = link.reg };
            count += 1;
        }
        const predicate = b.nodes[cond.value];
        const branch: Emit.Condition = if (predicate.uses == 0) blk: {
            std.debug.assert(predicate.op >= 0x45 and predicate.op <= 0x5a);
            const x = b.nodes[predicate.left].src;
            const y = if (predicate.right == none) x else b.nodes[predicate.right].src;
            const wide = predicate.op >= 0x50;
            const first: u16 = if (wide) 0x50 else 0x45;
            break :blk try e.compareFlags(predicate.op - first, wide, x, y);
        } else blk: {
            try e.testZero(predicate.src, false);
            break :blk .ne;
        };
        if (count == 0) return e.jumpBack(branch, target);
        const exit = try e.skip(branch.inverse());
        outer: while (count != 0) {
            for (copies[0..count], 0..) |item, i| {
                for (copies[0..count]) |other| {
                    if (Emit.sameReg(item.to, other.from)) break;
                } else {
                    try e.copyTo(item.to, item.from);
                    count -= 1;
                    copies[i] = copies[count];
                    continue :outer;
                }
            }
            // A cycle has no free destination. Save one source before
            // the first write, then resume the ordinary copy schedule.
            const temp = b.spill();
            try e.move(temp.slot, copies[0].from);
            copies[0].from = temp;
        }
        try e.jumpBack(.always, target);
        e.bind(exit);
    }
};
