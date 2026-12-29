//! The Wasm call stack is independent of the host stack. Locals occupy
//! the argument slots of the caller. Validation gives each instruction a
//! fixed stack height. Branches move only the arguments of their label.
const std = @import("std");
const w = @import("types.zig");
const store = @import("store.zig");
const jit = @import("jit.zig");
const memory = @import("memory.zig");
const ops = @import("ops.zig");
const num = @import("numeric.zig");
const simd = @import("simd.zig");
const shared = @import("../shared.zig");
const promises = @import("../promises.zig");
const builtins = @import("../builtins.zig");
const rt = @import("../vm.zig");
const mem = @import("../heap.zig");
const VM = rt.Engine;
const Error = rt.Error;
const E = Error || error{WasmTrap};
const Object = mem.Object;
const V = @import("../value.zig").Value;
const Instance = store.Instance;
const Raw = w.Raw;
const value = store.value;
const nil = store.nil;
const Inst = w.Inst;
const Frame = struct {
    inst: *Instance,
    f: *w.Function,
    pc: u32 = 0,
    base: usize,
    results: usize,
};
pub const Scratch = struct {
    slots: std.ArrayList(Raw) = .empty,
    frames: std.ArrayList(Frame) = .empty,

    fn bytes(s: *const Scratch) usize {
        return s.slots.capacity * @sizeOf(Raw) + s.frames.capacity * @sizeOf(Frame);
    }
    // A suspended frame stops *after* its call and has already
    // transferred its arguments. A running top frame polls *before*
    // the allocating instruction, while its inputs still belong to it.
    fn mark(stack: *const Scratch, h: *mem.Heap, top: ?u32) !void {
        for (stack.frames.items, 0..) |f, i| {
            try h.mark(f.inst.self);
            const slots = stack.slots.items[f.base..];
            for (f.f.locals, 0..) |ty, k| if (ty.ref()) try h.mark(value(slots[k]));
            const operands = slots[f.f.locals.len..];
            var node: u32 = if (top != null and i + 1 == stack.frames.items.len) top.? else @truncate(f.f.body[f.pc - 1].imm);
            while (node != 0) {
                const ref = f.f.refs[node - 1];
                try h.mark(value(operands[ref.slot]));
                node = ref.previous;
            }
        }
    }
    pub fn deinit(s: *Scratch, a: std.mem.Allocator) void {
        s.slots.deinit(a);
        s.frames.deinit(a);
    }
};
const Run = @This();
vm: *VM,
stack: Scratch,
outer: V = V.undef,
destination: V = V.undef,
waiting: bool = false,
caller: ?*rt.Frame = null,
callback: ?*const rt.NativeFrame = null,
parent: ?*Run = null,
precise: bool = false,

pub fn mark(run: *Run, h: *mem.Heap, top: u32) !void {
    try h.markAll(&.{ run.outer, run.destination });
    try run.stack.mark(h, top);
}

fn activate(run: *Run) void {
    run.caller = run.vm.frame;
    run.parent = run.vm.wasm_run;
    run.vm.wasm_run = run;
}

/// An ordinary Promise reaction owns this object while the call is paused.
/// Once a reaction fires, ownership of its stack moves back to the runner.
/// If nobody can resolve the promise, the GC can collect the whole cycle.
pub const Continuation = struct {
    stack: Scratch = .{},
    outer: V,
    destination: V,
    instance: V,
    index: u32,
    base: usize,
    pub fn deinit(c: *Continuation, heap: *mem.Heap) void {
        if (heap.budget) |b| b.release(c.stack.bytes());
        c.stack.deinit(heap.a);
        heap.payloadAllocator().destroy(c);
    }
    pub fn mark(c: *Continuation, h: *mem.Heap) !void {
        try h.markAll(&.{ c.outer, c.destination, c.instance });
        try c.stack.mark(h, null);
    }
};
fn pause(run: *Run, s: *Instance, index: u32, base: usize, input: V) Error!void {
    const vm = run.vm;
    // The runner owns its active stack. A suspended stack belongs to the
    // heap until the continuation is resumed or becomes unreachable.
    const bytes = run.stack.bytes();
    if (vm.heap.budget) |b| try b.charge(bytes);
    errdefer if (vm.heap.budget) |b| b.release(bytes);
    const c = try vm.heap.payloadAllocator().create(Continuation);
    c.* = .{ .outer = run.outer, .destination = run.destination, .instance = s.self, .index = index, .base = base };
    const holder = vm.heap.object(V.nil, .{ .wasm_continuation = c }) catch |err| {
        vm.heap.payloadAllocator().destroy(c);
        return err;
    };
    const ok = try builtins.native(vm, .wasm, "#resume", 1, holder);
    const fail = try builtins.native(vm, .wasm, "#throw", 1, holder);
    try promises.then(vm, input, ok, fail, V.undef);
    c.stack = run.stack;
    run.stack = .{};
    run.waiting = true;
    vm.stats.wasm_suspensions += 1;
    vm.heap.external_since_gc +|= bytes;
}

fn trap(vm: *VM, msg: w.Name) E {
    const err = vm.fail(.wasm_runtime_error, msg);
    return if (err == error.Exception) error.WasmTrap else err;
}
fn finishError(err: E) Error {
    return switch (err) {
        error.WasmTrap => error.Exception,
        else => |e| e,
    };
}
fn exhaustion(vm: *VM) E {
    const e = vm.rangeError("Maximum WebAssembly call stack size exceeded");
    return if (e == error.Exception) error.WasmTrap else e;
}
fn ensure(run: *Run, size: usize) E!void {
    if (size > 1024 * 1024) return exhaustion(run.vm);
    if (size > run.stack.slots.items.len) try run.stack.slots.resize(run.vm.a, size);
}
fn frame(run: *Run) *Frame {
    return &run.stack.frames.items[run.stack.frames.items.len - 1];
}
fn branch(run: *Run, f: *Frame, label: u32, sp: usize) E!void {
    const dest = f.f.labels[label];
    const data = run.stack.slots.items[f.base + f.f.locals.len ..];
    if (dest.arity != 0) @memmove(data[dest.height..][0..dest.arity], data[sp - dest.arity .. sp]);
    if (dest.target <= f.pc) {
        try run.vm.tick();
        jit.consider(run.vm, f.inst, f.f);
    }
    f.pc = dest.target;
}
fn host(run: *Run, s: *Instance, index: u32, base: usize) Error!void {
    const vm = run.vm;
    const slots = run.stack.slots.items[base..];
    const sig = s.m.signature(index);
    var small: [16]V = undefined;
    const args = if (sig.params.len <= small.len) small[0..sig.params.len] else try vm.a.alloc(V, sig.params.len);
    defer if (args.len > small.len) vm.a.free(args);
    for (args, sig.params, 0..) |*a, t, i| a.* = try store.toJS(vm, t, slots[i]);
    const fn_obj = s.host[index];
    const suspending = Object.from(fn_obj).data == .wasm_suspending;
    const func = if (suspending) Object.from(fn_obj).data.wasm_suspending else fn_obj;
    if (suspending and run.destination.is(V.undef)) return vm.fail(.wasm_suspend_error, "trying to suspend without WebAssembly.promising");
    const result = try vm.call(func, V.undef, args);
    if (suspending and promises.isPromise(result)) return run.pause(s, index, base, result);
    try hostResults(vm, s, index, slots, result);
}
fn hostResults(vm: *VM, s: *Instance, index: u32, slots: []Raw, result: V) Error!void {
    const sig = s.m.signature(index);
    if (sig.results.len == 1) {
        slots[0] = try store.toRaw(vm, s.owner, sig.results[0], result);
    } else if (sig.results.len > 1) {
        const it = @import("../iterator.zig");
        const iter = try it.from(vm, result, false);
        var small: [16]V = undefined;
        const out = if (sig.results.len <= small.len) small[0..sig.results.len] else try vm.a.alloc(V, sig.results.len);
        defer if (out.len > small.len) vm.a.free(out);
        for (out) |*v| {
            const item = try it.next(vm, iter);
            if (item.done) return vm.typeError("multi-return length mismatch");
            v.* = item.value;
        }
        if (!(try it.next(vm, iter)).done) {
            try it.close(vm, iter);
            return vm.typeError("multi-return length mismatch");
        }
        for (out, sig.results, 0..) |v, t, i| slots[i] = try store.toRaw(vm, s.owner, t, v);
    }
}
fn enter(run: *Run, fn_obj: V, where: usize, tail: bool) E!void {
    const vm = run.vm;
    try vm.tick();
    const n = Object.from(fn_obj).data.native;
    const s = store.instance(n.data);
    const i = n.wasm_index;
    const sig = s.m.signature(i);
    var base = where;
    if (tail) {
        vm.stats.wasm_tail_calls += 1;
        base = run.stack.frames.pop().?.base;
        const data = run.stack.slots.items;
        @memmove(data[base..][0..sig.params.len], data[where..][0..sig.params.len]);
    }
    const imports = s.m.importsOf(.function);
    if (i < imports) {
        try run.ensure(base + @max(sig.results.len, sig.params.len));
        if (i < s.m.string_builtins.len and s.m.string_builtins[i].len != 0) {
            return @import("strings.zig").execute(vm, s.m.string_builtins[i], run.stack.slots.items[base..]) catch |err|
                if (err == error.Exception) error.WasmTrap else err;
        }
        return run.host(s, i, base);
    }
    if (run.stack.frames.items.len >= 4096) return exhaustion(vm);
    const f = &s.m.functions[i - imports];
    try run.ensure(base + f.locals.len + f.max_stack);
    const slots = run.stack.slots.items[base..];
    for (f.locals[sig.params.len..], sig.params.len..) |ty, k| slots[k] = store.zero(ty);
    jit.consider(vm, s, f);
    if (f.native == null) vm.stats.wasm_interpreted += 1;
    try run.stack.frames.append(vm.a, .{ .inst = s, .f = f, .base = base, .results = sig.results.len });
}
fn leave(run: *Run) void {
    const f = run.stack.frames.pop().?;
    const slots = run.stack.slots.items[f.base..];
    @memmove(slots[0..f.results], slots[f.f.locals.len..][0..f.results]);
}
fn call(run: *Run, f: *Frame, it: Inst, stack: []Raw) E!void {
    const s = f.inst;
    var sp: usize = it.sp;
    const obj = if (it.op == 0x10 or it.op == 0x12) s.functions[it.a] else blk: {
        sp -= 1;
        const indirect = it.op == 0x11 or it.op == 0x13;
        const ref = if (indirect) table: {
            const items = s.table(it.b).itemSlice();
            if (stack[sp] >= items.len) return trap(run.vm, "table index is out of bounds");
            break :table items[@intCast(stack[sp])];
        } else value(stack[sp]);
        if (ref.is(V.nil)) return trap(run.vm, if (indirect) "null function or function signature mismatch" else "dereferencing a null pointer");
        if (!store.matches(s.owner, w.Type.index(it.a), ref)) return trap(run.vm, "null function or function signature mismatch");
        break :blk ref;
    };
    const n = Object.from(obj).data.native;
    const params = store.instance(n.data).m.signature(n.wasm_index).params.len;
    try run.enter(obj, f.base + f.f.locals.len + sp - params, it.op == 0x12 or it.op == 0x13 or it.op == 0x15);
}

pub fn exception(vm: *VM, tag: V, args: []const Raw, wrapped: V) Error!V {
    const values = try vm.heap.payloadAllocator().dupe(Raw, args);
    errdefer vm.heap.payloadAllocator().free(values);
    return vm.object(.wasm_exception, .{ .wasm_exception = .{ .tag = tag, .values = values, .wrapped = wrapped } });
}
fn raise(vm: *VM, ex: V) E {
    if (ex.is(V.nil)) return trap(vm, "null exception reference");
    const info = Object.from(ex).data.wasm_exception;
    vm.exception = if (info.wrapped.is(V.empty)) ex else info.wrapped;
    return error.Exception;
}
fn handle(run: *Run) E!bool {
    const vm = run.vm;
    const thrown = vm.exception;
    const ex = if (thrown.isObject() and Object.from(thrown).data == .wasm_exception) Object.from(thrown).data.wasm_exception else null;
    while (run.stack.frames.items.len > 0) {
        const f = run.frame();
        const s = f.inst;
        const pc = f.pc - 1;
        const handlers = f.f.handlers;
        // The first matching clause in the innermost active try wins.
        var chosen: ?w.Catch = null;
        var limit = pc;
        while (true) {
            chosen = null;
            for (handlers) |h| {
                if (limit < h.start or pc >= h.end) continue;
                if (chosen != null and h.start <= chosen.?.start) continue;
                if (h.tag) |tag| {
                    const wanted = s.tags[tag];
                    if (ex) |e| {
                        if (!wanted.is(e.tag)) continue;
                    } else if (!Object.from(wanted).data.wasm_tag.js) continue;
                }
                chosen = h;
            }
            limit = (chosen orelse break).delegate orelse break;
        }
        if (chosen) |h| {
            if (h.caught_local) |index| run.stack.slots.items[f.base + index] = thrown.bits;
            const dest = f.f.labels[h.label];
            const stack = run.stack.slots.items[f.base + f.f.locals.len + dest.height ..];
            if (h.tag != null) {
                if (ex) |e| @memcpy(stack[0..e.values.len], e.values) else stack[0] = thrown.bits;
            }
            if (h.capture) stack[dest.arity - 1] = if (ex != null) thrown.bits else (try exception(vm, vm.realm.wasm_js_tag, &.{thrown.bits}, thrown)).bits;
            vm.exception = V.undef;
            if (dest.target <= f.pc) try vm.tick();
            f.pc = dest.target;
            return true;
        }
        _ = run.stack.frames.pop();
    }
    return false;
}
fn scalar(vm: *VM, it: Inst, stack: []Raw) E!void {
    const spec = ops.num(it.op);
    const end: usize = it.sp;
    const first = end - 1 - @as(usize, @intFromBool(spec.binary));
    stack[first] = num.eval(it.op, stack[first], stack[end - 1]) catch |err| return trap(vm, if (vm.options.dialect.d8) switch (err) {
        error.IntegerOverflow => switch (it.op) {
            0x6d, 0x7f => "divide result unrepresentable",
            else => "float unrepresentable in integer range",
        },
        error.DivideByZero => switch (it.op) {
            0x6f, 0x70, 0x81, 0x82 => "remainder by zero",
            else => "divide by zero",
        },
        error.InvalidConversion => "float unrepresentable in integer range",
    } else switch (err) {
        error.IntegerOverflow => "integer overflow",
        error.DivideByZero => "divide by zero",
        error.InvalidConversion => "invalid conversion to integer",
    });
}
fn addressResult(wide: bool, n: ?usize) Raw {
    if (n) |x| return x;
    return if (wide) std.math.maxInt(u64) else std.math.maxInt(u32);
}
fn tableOp(vm: *VM, s: *Instance, it: Inst, stack: []Raw) E!void {
    const op = it.op;
    const sp = it.sp;
    if (op == 0x10d) {
        s.elements[it.a] = &.{};
        return;
    }
    const table = s.table(it.a);
    const items = table.itemSlice();
    const msg = "table index is out of bounds";
    switch (op) {
        0x25 => {
            const at = stack[sp - 1];
            if (at >= items.len) return trap(vm, msg);
            stack[sp - 1] = items[@intCast(at)].bits;
        },
        0x26 => {
            const at = stack[sp - 2];
            if (at >= items.len) return trap(vm, msg);
            items[@intCast(at)] = value(stack[sp - 1]);
        },
        0x10c, 0x10e, 0x111 => {
            const at = stack[sp - 3];
            const src = stack[sp - 2];
            const n = stack[sp - 1];
            if (!memory.fits(items.len, at, n)) return trap(vm, msg);
            const dst = items[@intCast(at)..][0..@intCast(n)];
            if (op == 0x111) {
                @memset(dst, value(src));
                return;
            }
            const from = if (op == 0x10c) s.elements[it.b] else s.table(it.b).itemSlice();
            if (!memory.fits(from.len, src, n)) return trap(vm, if (op == 0x10c and s.m.version == .v8) "element segment out of bounds" else msg);
            @memmove(dst, from[@intCast(src)..][0..dst.len]);
        },
        0x10f => {
            const old = try memory.growTable(vm, table, @intCast(stack[sp - 1]), value(stack[sp - 2]));
            stack[sp - 2] = addressResult(table.data.wasm_table.limits.wide, old);
        },
        0x110 => stack[sp] = items.len,
        else => unreachable,
    }
}
fn bulk(vm: *VM, s: *Instance, it: Inst, stack: []Raw) E!void {
    const op = it.op;
    const sp = it.sp;
    if (op == 0x109) {
        s.data[it.a] = &.{};
        return;
    }
    const m = s.memory(it.a);
    if (op == 0x3f) {
        stack[sp] = m.size();
        return;
    }
    if (op == 0x40) {
        const old = try memory.grow(vm, s.memories[it.a], @intCast(stack[sp - 1]));
        stack[sp - 1] = addressResult(m.limits.wide, old);
        return;
    }
    const bytes = m.bytes();
    const at = stack[sp - 3];
    const src = stack[sp - 2];
    const len = stack[sp - 1];
    if (!memory.fits(bytes.len, at, len)) return trap(vm, "memory access out of bounds");
    const dst = bytes[@intCast(at)..][0..@intCast(len)];
    if (op == 0x10b) {
        if (m.limits.shared) {
            for (dst) |*d| @atomicStore(u8, d, @truncate(src), .monotonic);
        } else @memset(dst, @truncate(src));
        return;
    }
    const from = if (op == 0x108) s.data[it.b] else s.memory(it.b).bytes();
    if (!memory.fits(from.len, src, len)) return trap(vm, "memory access out of bounds");
    memory.copy(dst, from[@intCast(src)..][0..dst.len], m.limits.shared, op == 0x10a and s.memory(it.b).limits.shared);
}

fn vectorLane(comptime size: u8, insert: bool, vec: Raw, x: Raw, index: u32) Raw {
    const T = @Int(.unsigned, size * 8);
    return if (insert) simd.insert(T, vec, x, index) else simd.extract(T, vec, index);
}
fn access(vm: *VM, s: *Instance, it: Inst, stack: []Raw) E!void {
    const op = it.op;
    const m = s.memory(it.a);
    const size = ops.width(op);
    const data = m.bytes();
    const lane = op >= 0x254 and op <= 0x25b;
    const writing = (op >= 0x36 and op <= 0x3e) or op == 0x20b or (op >= 0x258 and op <= 0x25b);
    const base = it.sp - @as(u32, if (writing or lane) 2 else 1);
    const address = stack[base] + it.imm;
    if (!memory.fits(data.len, address, size)) return trap(vm, "memory access out of bounds");
    const bytes = data[@intCast(address)..];
    if (writing) {
        const x = stack[base + 1];
        const input = if (lane) switch (size) {
            inline 1, 2, 4, 8 => |n| vectorLane(n, false, x, 0, it.b),
            else => unreachable,
        } else x;
        memory.write(bytes, size, input, m.limits.shared);
        return;
    }
    const x = memory.read(bytes, size, m.limits.shared);
    stack[base] = switch (op) {
        0x2c => num.bits(@as(i32, num.as(i8, x))),
        0x2e => num.bits(@as(i32, num.as(i16, x))),
        0x30 => num.bits(@as(i64, num.as(i8, x))),
        0x32 => num.bits(@as(i64, num.as(i16, x))),
        0x34 => num.bits(@as(i64, num.as(i32, x))),
        0x201 => simd.extend(i8, x, false),
        0x202 => simd.extend(u8, x, false),
        0x203 => simd.extend(i16, x, false),
        0x204 => simd.extend(u16, x, false),
        0x205 => simd.extend(i32, x, false),
        0x206 => simd.extend(u32, x, false),
        0x207 => simd.splat(u8, x),
        0x208 => simd.splat(u16, x),
        0x209 => simd.splat(u32, x),
        0x20a => simd.splat(u64, x),
        0x254...0x257 => switch (size) {
            inline 1, 2, 4, 8 => |n| vectorLane(n, true, stack[base + 1], x, it.b),
            else => unreachable,
        },
        else => x,
    };
}
fn atomic(vm: *VM, s: *Instance, it: Inst, stack: []Raw) E!void {
    const op = it.op;
    if (op == 0x403) {
        // A sequentially consistent RMW supplies the fence even on
        // targets where the compiler has no standalone fence intrinsic.
        var word: u32 = 0;
        _ = @atomicRmw(u32, &word, .Xchg, 0, .seq_cst);
        return;
    }
    const m = s.memory(it.a);
    const data = m.bytes();
    const size = ops.width(op);
    const n: u32 = switch (op) {
        0x401, 0x402, 0x448...0x44e => 3,
        0x410...0x416 => 1,
        else => 2,
    };
    const base = it.sp - n;
    const addr = stack[base] + it.imm;
    if (addr % size != 0) return trap(vm, "operation does not support unaligned accesses");
    if (!memory.fits(data.len, addr, size)) return trap(vm, "memory access out of bounds");
    const offset: usize = @intCast(addr);
    const bytes = data[offset..];
    const x: u64 = if (n >= 2) @truncate(stack[base + 1]) else 0;
    const y: u64 = if (n == 3) @truncate(stack[base + 2]) else 0;
    if (op == 0x400) {
        stack[base] = if (m.buf().block) |block| block.notify(offset, @intCast(x), vm.clockIo()) else 0;
    } else if (op <= 0x402) {
        if (!m.limits.shared or !vm.options.can_block) return trap(vm, "atomic wait not allowed");
        const ns: i64 = @bitCast(y);
        const ms = if (ns < 0) std.math.inf(f64) else @as(f64, @floatFromInt(ns)) / 1.0e6;
        const res = try shared.wait(vm, .{ .buffer = m.buffer, .offset = offset, .kind = if (size == 4) .int32 else .bigint64, .fixed = size }, 0, x, ms, false);
        stack[base] = switch (res.bytes()[0]) {
            'o' => 0,
            'n' => 1,
            else => 2,
        };
    } else if (op <= 0x416) {
        stack[base] = shared.read(bytes, size, true);
    } else {
        const name = ([_]w.Name{ "store", "add", "sub", "and", "or", "xor", "exchange", "compareExchange" })[(op - 0x417) / 7];
        const old = shared.modify(bytes, size, name, x, y);
        if (op > 0x41d) stack[base] = old;
    }
}
fn vector(s: *Instance, it: Inst, stack: []Raw) void {
    const n = ops.vector(it.op).?.n;
    const at = it.sp - n;
    const c = if (it.op == 0x20c or it.op == 0x20d) s.m.vectors.items[it.a] else 0;
    stack[at] = simd.eval(it, if (n > 0) stack[at] else 0, if (n > 1) stack[at + 1] else 0, if (n > 2) stack[at + 2] else 0, c);
}

fn packedValue(field: w.Field, x: Raw) Raw {
    return switch (field.packed_bits) {
        8 => num.as(u8, x),
        16 => num.as(u16, x),
        else => x,
    };
}
fn unpack(field: w.Field, x: Raw, signed: bool) Raw {
    if (!signed) return x;
    return switch (field.packed_bits) {
        8 => num.bits(@as(i32, num.as(i8, x))),
        16 => num.bits(@as(i32, num.as(i16, x))),
        else => x,
    };
}
fn aggregate(vm: *VM, s: *Instance, index: u32, len: Raw) E!V {
    if (len > 16 * 1024 * 1024) return trap(vm, "requested new array is too large");
    const data = try vm.heap.payloadAllocator().alloc(Raw, @intCast(len));
    errdefer vm.heap.payloadAllocator().free(data);
    const obj = try vm.heap.object(V.nil, .{ .wasm_aggregate = .{ .owner = s.owner, .index = index, .fields = data } });
    Object.from(obj).flags.extensible = false;
    vm.heap.external_since_gc +|= data.len * @sizeOf(Raw);
    return obj;
}
fn fields(vm: *VM, x: Raw) E![]Raw {
    if (x == nil) return trap(vm, "dereferencing a null pointer");
    return Object.from(value(x)).data.wasm_aggregate.fields;
}
fn structure(vm: *VM, s: *Instance, it: Inst, stack: []Raw) E!void {
    const sig = s.m.types[it.a];
    const sp = it.sp;
    switch (it.op) {
        0x500, 0x501 => {
            const obj = try aggregate(vm, s, it.a, sig.fields.len);
            const out = Object.from(obj).data.wasm_aggregate.fields;
            const start = if (it.op == 0x500) sp - out.len else sp;
            for (sig.fields, out, 0..) |f, *p, i| p.* = if (it.op == 0x500) packedValue(f, stack[start + i]) else store.zero(f.ty);
            stack[start] = obj.bits;
        },
        0x502...0x504 => stack[sp - 1] = unpack(sig.fields[it.b], (try fields(vm, stack[sp - 1]))[it.b], it.op == 0x503),
        0x505 => (try fields(vm, stack[sp - 2]))[it.b] = packedValue(sig.fields[it.b], stack[sp - 1]),
        else => unreachable,
    }
}
fn fromSegment(vm: *VM, s: *Instance, it: Inst, field: w.Field, start: Raw, len: Raw, out: ?[]Raw) E!void {
    if (it.op == 0x509 or it.op == 0x512) {
        const bytes = s.data[it.b];
        const stride = field.bytes();
        if (!memory.fits(bytes.len, start, len * stride)) return trap(vm, if (s.m.version == .v8) "data segment out of bounds" else "out of bounds memory access");
        if (out) |dst| for (dst, 0..) |*x, i| {
            x.* = memory.read(bytes[@as(usize, @intCast(start)) + i * stride ..], stride, false);
        };
    } else {
        const refs = s.elements[it.b];
        if (!memory.fits(refs.len, start, len)) return trap(vm, if (s.m.version == .v8) "element segment out of bounds" else "out of bounds table access");
        if (out) |dst| for (dst, refs[@intCast(start)..][0..dst.len]) |*x, v| {
            x.* = v.bits;
        };
    }
}
fn span(vm: *VM, obj: Raw, offset: Raw, len: Raw) E![]Raw {
    const data = try fields(vm, obj);
    if (!memory.fits(data.len, offset, len)) return trap(vm, "array element access out of bounds");
    return data[@intCast(offset)..][0..@intCast(len)];
}
fn array(vm: *VM, s: *Instance, it: Inst, stack: []Raw) E!void {
    const op = it.op - w.gc;
    const sp = it.sp;
    if (op == 15) {
        stack[sp - 1] = (try fields(vm, stack[sp - 1])).len;
        return;
    }
    const f = s.m.types[it.a].fields[0];
    switch (op) {
        6...10 => {
            const len: Raw = if (op == 8) it.b else stack[sp - 1];
            const at = sp - (if (op == 8) it.b else if (op == 7) @as(u32, 1) else 2);
            // JS constructors enforce the embedding allocation ceiling
            // before reading the segment. Core evaluation checks its range first.
            if (s.m.version == .v8 and len > 16 * 1024 * 1024) return trap(vm, "requested new array is too large");
            if (op == 9 or op == 10) try fromSegment(vm, s, it, f, stack[at], len, null);
            const obj = try aggregate(vm, s, it.a, len);
            const out = Object.from(obj).data.wasm_aggregate.fields;
            @memset(out, store.zero(f.ty));
            if (op == 6) @memset(out, packedValue(f, stack[at])) else if (op == 8) {
                for (out, 0..) |*p, i| p.* = packedValue(f, stack[at + i]);
            } else if (op >= 9) try fromSegment(vm, s, it, f, stack[at], len, out);
            stack[at] = obj.bits;
        },
        11...13 => stack[sp - 2] = unpack(f, (try span(vm, stack[sp - 2], stack[sp - 1], 1))[0], op == 12),
        14 => (try span(vm, stack[sp - 3], stack[sp - 2], 1))[0] = packedValue(f, stack[sp - 1]),
        16 => {
            const dst = try span(vm, stack[sp - 4], stack[sp - 3], stack[sp - 1]);
            @memset(dst, packedValue(f, stack[sp - 2]));
        },
        17 => {
            const dst = try span(vm, stack[sp - 5], stack[sp - 4], stack[sp - 1]);
            const src = try span(vm, stack[sp - 3], stack[sp - 2], stack[sp - 1]);
            @memmove(dst, src);
        },
        18, 19 => {
            const dst = try span(vm, stack[sp - 4], stack[sp - 3], stack[sp - 1]);
            try fromSegment(vm, s, it, f, stack[sp - 2], stack[sp - 1], dst);
        },
        else => unreachable,
    }
}
fn reference(vm: *VM, s: *Instance, it: Inst, stack: []Raw) E!void {
    const sp = it.sp;
    switch (it.op) {
        0xd0 => stack[sp] = nil,
        0xd1 => stack[sp - 1] = @intFromBool(stack[sp - 1] == nil),
        0xd2 => stack[sp] = s.functions[it.a].bits,
        0xd3 => stack[sp - 2] = @intFromBool(stack[sp - 2] == stack[sp - 1]),
        0xd4 => if (stack[sp - 1] == nil) return trap(vm, "dereferencing a null pointer"),
        0x500...0x505 => try structure(vm, s, it, stack),
        0x506...0x513 => try array(vm, s, it, stack),
        0x514...0x517 => {
            const ok = store.matches(s.owner, @fromBackingInt(it.a), value(stack[sp - 1]));
            if (it.op < 0x516) stack[sp - 1] = @intFromBool(ok) else if (!ok) return trap(vm, "illegal cast");
        },
        0x51a, 0x51b => {},
        0x51c => stack[sp - 1] = V.int(num.as(i31, stack[sp - 1])).bits,
        0x51d, 0x51e => {
            const v = value(stack[sp - 1]);
            if (v.is(V.nil)) return trap(vm, "dereferencing a null pointer");
            const i: i32 = @intFromFloat(v.asNum());
            stack[sp - 1] = if (it.op == 0x51d) num.bits(i) else num.bits(i) & 0x7fffffff;
        },
        else => unreachable,
    }
}

fn step(run: *Run) E!void {
    const vm = run.vm;
    const f = run.frame();
    if (f.pc == f.f.body.len) return run.leave();
    // A frame may have started in the interpreter before its first
    // backedge compiled an optimized image with private spill slots.
    if (f.f.native != null and f.base + f.f.native_slots <= 1024 * 1024) {
        try run.ensure(f.base + f.f.native_slots);
        f.pc = jit.enterNative(vm, f.inst, f.f, run.stack.slots.items[f.base..].ptr, f.pc, run.stack.frames.items.len, f.base);
        if (f.pc == f.f.body.len) return run.leave();
    }
    vm.stats.wasm_interpreter_steps += 1;
    const it = f.f.body[f.pc];
    if (run.precise and it.gcPoint()) try vm.wasmSafepoint(run, @intCast(it.imm >> 32));
    f.pc += 1;
    const s = f.inst;
    const locals = run.stack.slots.items[f.base..][0..f.f.locals.len];
    const stack = run.stack.slots.items[f.base + locals.len ..];
    const sp = it.sp;
    switch (it.op) {
        0 => return trap(vm, "unreachable"),
        1...3, 6, 0x0b, 0x18, 0x1a, 0x1f => {},
        7, 0x19 => f.pc = f.f.labels[it.a].target,
        9 => {
            vm.exception = value(locals[it.a]);
            return error.Exception;
        },
        4 => if (stack[sp - 1] == 0) {
            f.pc = it.a;
        },
        5 => f.pc = it.a,
        8 => {
            const tag = s.tags[it.a];
            const n = Object.from(tag).data.wasm_tag.params.len;
            const params = stack[sp - n .. sp];
            if (Object.from(tag).data.wasm_tag.js) {
                vm.exception = value(params[0]);
                return error.Exception;
            }
            return raise(vm, try exception(vm, tag, params, V.empty));
        },
        0x0a => return raise(vm, value(stack[sp - 1])),
        0x0c, 0x0f => try run.branch(f, it.a, sp),
        0x0d => if (stack[sp - 1] != 0) try run.branch(f, it.a, sp - 1),
        0x0e => {
            const i = it.a + @min(num.as(u32, stack[sp - 1]), it.b);
            try run.branch(f, f.f.branches[i], sp - 1);
        },
        0x10...0x15 => try run.call(f, it, stack),
        0x1b, 0x1c => if (stack[sp - 1] == 0) {
            stack[sp - 3] = stack[sp - 2];
        },
        0x20 => stack[sp] = locals[it.a],
        0x21, 0x22 => locals[it.a] = stack[sp - 1],
        0x23 => stack[sp] = s.global(it.a).get(),
        0x24 => try s.global(it.a).write(vm, stack[sp - 1]),
        0x25, 0x26, 0x10c...0x111 => try tableOp(vm, s, it, stack),
        0x28...0x3e, 0x200...0x20b, 0x254...0x25d => try access(vm, s, it, stack),
        0x3f, 0x40, 0x108...0x10b => try bulk(vm, s, it, stack),
        0x41...0x44 => stack[sp] = it.imm,
        0x45...0xc4, 0x100...0x107 => try scalar(vm, it, stack),
        0xd5 => if (stack[sp - 1] == nil) try run.branch(f, it.a, sp - 1),
        0xd6 => if (stack[sp - 1] != nil) try run.branch(f, it.a, sp),
        0x20c...0x253, 0x25e...0x313 => vector(s, it, stack),
        0x400...0x44e => try atomic(vm, s, it, stack),
        0x518, 0x519 => {
            const ok = store.matches(s.owner, @fromBackingInt(it.b), value(stack[sp - 1]));
            if (ok == (it.op == 0x518)) try run.branch(f, it.a, sp);
        },
        0xd0...0xd4, 0x500...0x517, 0x51a...0x51e => try reference(vm, s, it, stack),
        else => unreachable,
    }
}
fn drive(run: *Run) E!void {
    while (run.stack.frames.items.len != 0) {
        run.step() catch |err| {
            if (err != error.Exception or !try run.handle()) return err;
        };
    }
}
fn startCall(run: *Run, fn_obj: V, params: []const Raw, n_results: usize) E!void {
    try run.ensure(@max(params.len, n_results));
    @memcpy(run.stack.slots.items[0..params.len], params);
    try run.enter(fn_obj, 0, false);
    try run.drive();
}
fn takeStack(vm: *VM) Scratch {
    const stack = vm.wasm_scratch;
    vm.wasm_scratch = .{};
    return stack;
}
fn release(run: *Run) void {
    const vm = run.vm;
    vm.wasm_run = run.parent;
    if (run.stack.slots.capacity >= vm.wasm_scratch.slots.capacity) {
        vm.wasm_scratch.deinit(vm.a);
        run.stack.frames.clearRetainingCapacity();
        vm.wasm_scratch = run.stack;
    } else run.stack.deinit(vm.a);
}
pub fn invoke(vm: *VM, fn_obj: V, params: []const Raw, out: []Raw) Error!void {
    return invokeInternal(vm, fn_obj, params, out, false);
}
pub fn invokeExport(vm: *VM, fn_obj: V, params: []const Raw, out: []Raw) Error!void {
    return invokeInternal(vm, fn_obj, params, out, true);
}
fn canCollect(vm: *VM) bool {
    // Only the built-in entry guard may be active. Enclosing native
    // code, e.g. instance setup, can own unregistered temporary roots.
    return vm.gc_block == 1 and vm.wasm_run == null;
}
fn invokeInternal(vm: *VM, fn_obj: V, params: []const Raw, out: []Raw, managed: bool) Error!void {
    if (!store.isFunction(fn_obj)) return vm.typeError("Expected WebAssembly function");
    const sig = store.signature(fn_obj);
    if (sig.params.len != params.len or sig.results.len != out.len) return vm.typeError("Invalid WebAssembly arity");
    const precise = managed and canCollect(vm);
    vm.gc_block += 1;
    defer vm.gc_block -= 1;
    var run = Run{ .vm = vm, .stack = takeStack(vm), .outer = fn_obj, .precise = precise };
    run.activate();
    defer run.release();
    run.startCall(fn_obj, params, out.len) catch |err| return finishError(err);
    @memcpy(out, run.stack.slots.items[0..out.len]);
}
pub fn jsResults(vm: *VM, types: []const w.Type, slots: []const Raw) Error!V {
    if (types.len == 0) return V.undef;
    if (types.len == 1) return store.toJS(vm, types[0], slots[0]);
    const results = try vm.temp().alloc(V, types.len);
    for (results, types, 0..) |*v, t, i| v.* = try store.toJS(vm, t, slots[i]);
    return vm.array(results);
}
fn reject(run: *Run, err: E) Error!void {
    const e = finishError(err);
    if (e != error.Exception) return e;
    try promises.resolve(run.vm, run.destination, promises.takeException(run.vm), true);
}
fn complete(run: *Run) Error!void {
    if (run.waiting) return;
    const result = jsResults(run.vm, store.signature(run.outer).results, run.stack.slots.items) catch |err| return run.reject(err);
    try promises.resolve(run.vm, run.destination, result, false);
}
pub fn promising(vm: *VM, fn_obj: V, params: []const Raw) Error!V {
    const precise = canCollect(vm);
    vm.gc_block += 1;
    defer vm.gc_block -= 1;
    const destination = try promises.pending(vm);
    var run = Run{ .vm = vm, .stack = takeStack(vm), .outer = fn_obj, .destination = destination, .precise = precise };
    run.activate();
    defer run.release();
    run.startCall(fn_obj, params, store.signature(fn_obj).results.len) catch |err| {
        try run.reject(err);
        return destination;
    };
    try run.complete();
    return destination;
}
fn resumeStack(run: *Run, c: *Continuation, result: V, rejected: bool) E!void {
    const vm = run.vm;
    if (rejected) {
        vm.exception = result;
        if (!try run.handle()) return error.Exception;
    } else {
        hostResults(vm, store.instance(c.instance), c.index, run.stack.slots.items[c.base..], result) catch |err| {
            if (err != error.Exception or !try run.handle()) return err;
        };
    }
    try run.drive();
}
pub fn continueCall(vm: *VM, holder: V, result: V, rejected: bool) Error!V {
    const precise = canCollect(vm);
    vm.gc_block += 1;
    defer vm.gc_block -= 1;
    const c = Object.from(holder).data.wasm_continuation;
    var run = Run{ .vm = vm, .stack = c.stack, .outer = c.outer, .destination = c.destination, .precise = precise };
    if (vm.heap.budget) |b| b.release(c.stack.bytes());
    c.stack = .{};
    run.activate();
    defer run.release();
    vm.stats.wasm_resumptions += 1;
    run.resumeStack(c, result, rejected) catch |err| {
        try run.reject(err);
        return V.undef;
    };
    try run.complete();
    return V.undef;
}
pub fn constant(vm: *VM, s: *Instance, expr: w.Expr) Error!Raw {
    var small: [16]Raw = undefined;
    const stack = if (expr.len <= small.len) &small else try vm.temp().alloc(Raw, expr.len);
    for (expr) |it| switch (it.op) {
        0x41...0x44 => stack[it.sp] = it.imm,
        0x23 => stack[it.sp] = s.global(it.a).get(),
        0x20c => stack[it.sp] = s.m.vectors.items[it.a],
        0x6a...0x6c, 0x7c...0x7e => scalar(vm, it, stack) catch |err| return finishError(err),
        else => reference(vm, s, it, stack) catch |err| return finishError(err),
    };
    return stack[0];
}
