//! Compile validated instruction regions. Numeric and control operations
//! execute directly. Exits for calls, traps and runtime operations preserve
//! all input slots and return their instruction number to the dispatcher.
//! A following region can immediately re-enter the same RX image.
const std = @import("std");
const w = @import("types.zig");
const ops = @import("ops.zig");
const store = @import("store.zig");
const Emit = @import("emit.zig");
const js = @import("js_import.zig");
const recursive = @import("recursive.zig");
const Source = Emit.Source;
const VM = @import("../vm.zig").Engine;
const enabled = @import("../bytecode.zig").supported;
const Entry = *const fn ([*]w.Raw, [*]u8, usize) callconv(.c) u32;
const E = Emit.E;
const arm = @import("builtin").cpu.arch == .aarch64;
const Compiler = @This();
e: Emit,
m: *w.Module,
f: *w.Function,
base: u32,
labels: []u32,
targets: []bool,
offsets: []u32,
optimized: bool,
work: usize = 0,
simd: usize = 0,
calls: usize = 0,
host_calls: usize = 0,
integer_imports: usize = 0,
bounded_loops: usize = 0,
imports_context: ?*js.Context = null,
registers: usize = 0,
loops: usize = 0,
memory_loops: usize = 0,
folded: usize = 0,
required: u32 = 0,

fn operand(it: w.Inst) ?Source {
    return switch (it.op) {
        0x20 => .at(it.a),
        0x41...0x44 => .{ .constant = it.imm },
        else => null,
    };
}
fn next(c: *Compiler, i: usize) ?w.Inst {
    if (i >= c.f.body.len or c.targets[i] or c.f.body[i].sp == w.none) return null;
    return c.f.body[i];
}
/// Fuse producers into an arithmetic operation and an optional local
/// store. A label, trap or call always terminates the candidate.
fn fuse(c: *Compiler, pc: usize) E!usize {
    const first = c.f.body[pc];
    if (first.sp == w.none) return 0;
    const x = operand(first) orelse return 0;
    const second = c.next(pc + 1) orelse return 0;
    if (second.op == 0x21) {
        try c.e.move(second.a, x);
        return 2;
    }
    if (second.op == 0x1a) return 2;
    if (second.op == 4) {
        try c.e.testZero(x, false);
        try c.e.jump(.eq, second.a);
        return 2;
    }
    const y = operand(second);
    const arith = if (y != null) c.next(pc + 2) orelse return 0 else second;
    if (!Emit.supported(arith.op)) return 0;
    const binary = ops.num(arith.op).binary;
    if (y != null and !binary) return 0;
    var count: usize = if (y != null) 3 else 2;
    const result = c.base + arith.sp - @as(u32, if (binary) 2 else 1);
    const lhs = if (binary and y == null) Source.at(result) else x;
    const rhs = y orelse x;
    var dst = result;
    if (c.next(pc + count)) |after| if (after.op == 0x21) {
        dst = after.a;
        count += 1;
    };
    try c.e.number(arith.op, dst, lhs, rhs);
    return count;
}
fn transfer(c: *Compiler, idx: u32, sp: u32) E!void {
    const label = c.f.labels[idx];
    if (label.arity > sp) return error.TooLarge;
    const src = c.base + sp - label.arity;
    const dst = c.base + label.height;
    if (src < dst) return error.TooLarge;
    if (src != dst) {
        for (0..label.arity) |i| {
            const k: u32 = @intCast(i);
            try c.e.move(dst + k, .at(src + k));
        }
    }
    try c.e.jump(.always, label.target);
}
fn instruction(c: *Compiler, pc: u32, it: w.Inst) E!bool {
    if (it.sp == w.none) return false;
    const e = &c.e;
    const sp = c.base + it.sp;
    switch (it.op) {
        2, 3, 0x0b, 0x1a, 0x1f => return true,
        4 => {
            try e.testZero(.at(sp - 1), false);
            try e.jump(.eq, it.a);
        },
        5 => try e.jump(.always, it.a),
        0x0c, 0x0f => try c.transfer(it.a, it.sp),
        0x0d => {
            try e.testZero(.at(sp - 1), false);
            const l = c.f.labels[it.a];
            if (l.arity == 0 or l.height + l.arity == it.sp - 1) {
                try e.jump(.ne, l.target);
            } else {
                const site = try e.skip(.eq);
                try c.transfer(it.a, it.sp - 1);
                e.bind(site);
            }
        },
        0x0e => {
            if (it.b > 64) return false;
            const targets = c.f.branches[it.a..];
            for (0..it.b) |i| {
                try e.testValue(.at(sp - 1), @intCast(i));
                const site = try e.skip(.ne);
                try c.transfer(targets[i], it.sp - 1);
                e.bind(site);
            }
            try c.transfer(targets[it.b], it.sp - 1);
        },
        0x1b, 0x1c => {
            try e.testZero(.at(sp - 1), false);
            const site = try e.skip(.ne);
            try e.move(sp - 3, .at(sp - 2));
            e.bind(site);
        },
        0x20 => try e.move(sp, .at(it.a)),
        0x21, 0x22 => try e.move(it.a, .at(sp - 1)),
        0x28...0x3e, 0x200...0x20b, 0x254...0x25d => {
            if (it.a != 0 or c.m.memories[0].wide or c.m.memories[0].shared or it.imm > 0x7fffffff - @as(u32, ops.width(it.op))) return false;
            const second = (it.op >= 0x36 and it.op <= 0x3e) or it.op == 0x20b or (it.op >= 0x254 and it.op <= 0x25b);
            try e.access(it, sp - @as(u32, if (second) 2 else 1), pc);
        },
        0x20c...0x253, 0x25e...0x313 => {
            if (!try @import("emit_simd.zig").vector(e, c.m, it, sp)) return false;
        },
        0x41...0x44 => try e.move(sp, .{ .constant = it.imm }),
        0x6d...0x70, 0x7f...0x82 => try e.divide(it.op, sp - 2, pc),
        0xa8...0xab, 0xae...0xb1, 0x100...0x107 => try e.truncateFloat(it.op, sp - 1, pc),
        0xd0 => try e.move(sp, .{ .constant = store.nil }),
        else => {
            if (!Emit.supported(it.op)) return false;
            const binary = ops.num(it.op).binary;
            const first = sp - @as(u32, if (binary) 2 else 1);
            try e.number(it.op, first, .at(first), .at(sp - 1));
        },
    }
    c.work += 1;
    if (it.op >= 0x200 and it.op < 0x400) c.simd += 1;
    return true;
}
fn generate(c: *Compiler) E!void {
    const body = c.f.body;
    @memset(c.labels, w.none);
    @memset(c.offsets, w.none);
    @memset(c.targets, false);
    for (c.f.labels) |l| c.targets[l.target] = true;
    for (body) |it| if (it.op == 4 or it.op == 5) {
        c.targets[it.a] = true;
    };
    var i: usize = 0;
    while (i < body.len) {
        const pc: u32 = @intCast(i);
        c.labels[i] = c.e.pos();
        c.offsets[i] = c.e.pos();
        try c.e.begin();
        if (c.optimized) {
            const region = try @import("optimize.zig").compile(&c.e, c.m, c.f, c.targets, i, c.imports_context);
            if (region.len != 0) {
                c.work += 1;
                c.calls += region.calls;
                c.host_calls += region.host_calls;
                c.integer_imports += region.integer_imports;
                c.bounded_loops += region.bounded_loops;
                c.simd += region.vectors;
                c.registers += region.registers;
                c.loops += region.loops;
                c.memory_loops += region.memory_loops;
                c.folded += region.folded;
                c.required = @max(c.required, region.required);
                i += region.len;
                continue;
            }
            const count = try c.fuse(i);
            if (count != 0) {
                c.work += 1;
                i += count;
                continue;
            }
        }
        if (!try c.instruction(pc, body[i])) {
            c.offsets[i] = w.none;
            try c.e.stop(pc);
        }
        i += 1;
    }
    c.labels[i] = c.e.pos();
    try c.e.stop(@intCast(i));
    try c.e.finish(c.labels);
}
fn compile(vm: *VM, instance: *store.Instance, f: *w.Function) !void {
    const m = instance.m;
    if (f.body.len == 0 or f.body.len > 32768 or (arm and f.locals.len + f.max_stack > 1024)) return;
    var scratch = @import("../arena.zig").init(vm.a);
    defer scratch.deinit();
    const a = scratch.allocator();
    var context = js.Context{ .vm = vm, .instance = instance };
    var c = Compiler{
        .imports_context = if (vm.options.jit != .baseline and !vm.options.profile) &context else null,
        .e = .{ .a = a },
        .m = m,
        .f = f,
        .base = @intCast(f.locals.len),
        .labels = try a.alloc(u32, f.body.len + 1),
        .offsets = try a.alloc(u32, f.body.len),
        .targets = try a.alloc(bool, f.body.len + 1),
        .optimized = vm.options.jit != .baseline,
    };
    try c.generate();
    if (c.work == 0) return;
    if (c.host_calls != 0) {
        // Preserve a generic entry at every dispatchable pc for other
        // instances of this module and jobs with a different call budget.
        f.import_offsets = try m.a().dupe(u32, c.offsets);
        f.import_guards = try m.a().dupe(w.ImportGuard, context.guards[0..context.count]);
        c.imports_context = null;
        c.e.patches.clearRetainingCapacity();
        try c.generate();
    }
    const recursive_offset = if (c.optimized) try recursive.append(&c.e, m, f) else w.none;
    f.native_offsets = try m.a().dupe(u32, c.offsets);
    const code = try @import("../jit.zig").publish(c.e.bytes.items);
    f.native_slots = c.required;
    f.recursive_offset = recursive_offset;
    f.native = code;
    vm.stats.wasm_compilations += 1;
    vm.stats.wasm_simd_instructions += c.simd;
    vm.stats.wasm_inline_sites += c.calls;
    vm.stats.wasm_import_sites += c.host_calls;
    vm.stats.wasm_integer_imports += c.integer_imports;
    vm.stats.wasm_bounded_loops += c.bounded_loops;
    vm.stats.wasm_register_values += c.registers;
    vm.stats.wasm_register_loops += c.loops;
    vm.stats.wasm_memory_loops += c.memory_loops;
    vm.stats.wasm_folded += c.folded;
    vm.stats.code_bytes += code.len;
    vm.heap.external_since_gc +|= code.len;
    if (vm.options.trace_jit) std.debug.print("[jit] wasm {d} bytes for {d} instructions\n", .{ code.len, f.body.len });
}
pub fn consider(vm: *VM, instance: *store.Instance, f: *w.Function) void {
    if (!enabled or f.attempted or vm.options.jit == .off or vm.options.fuel != 0 or vm.options.interrupt != null) return;
    f.heat +|= 1;
    if (vm.options.jit == .auto and f.heat < vm.options.threshold) return;
    f.attempted = true;
    compile(vm, instance, f) catch {
        vm.stats.fallbacks += 1;
    };
}
pub fn enterNative(vm: *VM, s: *store.Instance, f: *w.Function, slots: [*]w.Raw, pc: u32, frames: usize, base: usize) u32 {
    if (!enabled or f.native == null or vm.options.jit == .off or vm.options.fuel != 0 or vm.options.interrupt != null) return pc;
    if (pc == 0 and f.recursive_offset != w.none and frames + recursive.depth <= 4096 and
        base + (f.locals.len + f.max_stack) * recursive.depth <= 1024 * 1024)
    {
        if (recursive.enter(f, slots)) {
            vm.stats.wasm_entries += 1;
            vm.stats.wasm_recursive_entries += 1;
            return @intCast(f.body.len);
        }
        vm.stats.wasm_recursive_exits += 1;
    }
    const specialized = f.import_guards.len != 0 and js.matches(vm, s, f.import_guards);
    const offset = if (specialized) f.import_offsets[pc] else f.native_offsets[pc];
    if (offset == w.none) return pc;
    if (specialized) vm.stats.wasm_import_entries += 1;
    const fn_ptr: Entry = @ptrCast(@alignCast(f.native.?.ptr + offset));
    const data = if (s.memories.len != 0) s.memory(0).bytes() else @as([]u8, &.{});
    vm.stats.wasm_entries += 1;
    return fn_ptr(slots, data.ptr, data.len);
}
