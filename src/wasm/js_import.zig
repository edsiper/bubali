//! Specialize a call to an immutable Wasm import binding. This pass only
//! accepts total arithmetic on i32 arguments. Keep the original binary64
//! operations, including rounding after each multiply and add. A bound on
//! the magnitude proves every JS ToInt32 can truncate through signed i64.
const std = @import("std");
const w = @import("types.zig");
const bc = @import("../bytecode.zig");
const Object = @import("../heap.zig").Object;
const Instance = @import("store.zig").Instance;
const VM = @import("../vm.zig").Engine;

pub const to_i32 = 0x1ff;
pub const absent = 255;
const max = 64;

pub const Context = struct {
    vm: *VM,
    instance: *Instance,
    guards: [8]w.ImportGuard = undefined,
    count: usize = 0,

    pub fn inspect(ctx: *Context, index: u32) ?Program {
        const s = ctx.instance;
        const fn_value = s.host[index];
        if (!fn_value.isObject()) return null;
        const obj = Object.from(fn_value);
        if (obj.data != .function or obj.realm != ctx.vm.realm) return null;
        if (index < s.m.string_builtins.len and s.m.string_builtins[index].len != 0) return null;
        const code = obj.functionCode() orelse return null;
        code.prepare(ctx.vm) catch return null;
        if (code.tiering.request != .normal) return null;
        const sig = s.m.signature(index);
        if (sig.results.len != 1 or sig.results[0] != .i32 or sig.params.len > 16) return null;
        for (sig.params) |ty| if (ty != .i32) return null;
        const program = Program.analyze(code, @intCast(sig.params.len)) orelse return null;
        for (ctx.guards[0..ctx.count]) |g| if (g.index == index) return program;
        if (ctx.count == ctx.guards.len) return null;
        const revision = ctx.vm.heap.revision(obj) orelse return null;
        ctx.guards[ctx.count] = .{ .index = index, .revision = revision };
        ctx.count += 1;
        return program;
    }
};

// The compiled module can outlast the original instance and serve a new
// one with entirely different imports. Store only nonrecycled revision
// numbers in the module. A miss selects the ordinary native entry map.
pub fn matches(vm: *VM, s: *Instance, guards: []const w.ImportGuard) bool {
    if (vm.call_depth >= vm.options.max_call_depth or vm.options.profile) return false;
    for (guards) |g| {
        const value = s.host[g.index];
        if (!value.isObject()) return false;
        const obj = Object.from(value);
        if (obj.header.revision != g.revision or obj.realm != vm.realm) return false;
        if (vm.options.dialect.native_syntax and obj.functionCode().?.tiering.request != .normal) return false;
    }
    return true;
}

const Value = struct {
    id: u8 = absent,
    kind: enum { signed, unsigned, double } = .signed,
    bound: f64 = 2147483648,
};

const Term = struct {
    op: u16,
    x: u8 = absent,
    y: u8 = absent,
    bits: u64 = 0,
};

pub const Program = struct {
    terms: [max]Term = undefined,
    len: u8 = 0,
    result: u8 = absent,

    fn emit(p: *Program, term: Term) ?u8 {
        if (p.len == max) return null;
        const id = p.len;
        p.terms[id] = term;
        p.len += 1;
        return id;
    }

    fn double(p: *Program, v: Value) ?u8 {
        if (v.id == absent) return null;
        if (v.kind == .double) return v.id;
        return p.emit(.{ .op = if (v.kind == .signed) 0xb7 else 0xb8, .x = v.id });
    }

    fn int(p: *Program, v: Value) ?u8 {
        if (v.id == absent) return null;
        if (v.kind != .double) return v.id;
        if (!(v.bound < 0x1p63)) return null;
        return p.emit(.{ .op = to_i32, .x = v.id });
    }

    /// Lower integer-valued expressions modulo 2^32 only if all arithmetic
    /// before each conversion is exact in binary64. Each intermediate has
    /// an absolute bound, including values reused after signed and unsigned
    /// shifts. Arithmetic and negation preserve the low bits. The only
    /// observable result is i32, so the sign of an intermediate zero is
    /// immaterial.
    pub fn integer(p: *const Program, inputs: []const u64) ?Program {
        const exact = (1 << 53) - 1;
        const magnitude = 1 << 31;
        var out = Program{};
        var ids: [max]u8 = undefined;
        var bounds: [max]u64 = undefined;
        var simplified = false;
        for (p.terms[0..p.len], 0..) |term, i| {
            switch (term.op) {
                0x20 => {
                    ids[i] = out.emit(term) orelse return null;
                    bounds[i] = inputs[term.x];
                },
                0x44 => {
                    const n: f64 = @bitCast(term.bits);
                    if (@abs(n) > exact or @trunc(n) != n) return null;
                    const bits: u64 = @bitCast(@as(i64, @intFromFloat(n)));
                    ids[i] = out.emit(.{ .op = 0x41, .bits = bits & 0xffffffff }) orelse return null;
                    bounds[i] = @intFromFloat(@abs(n));
                },
                0xb7, 0xb8, to_i32 => {
                    ids[i] = ids[term.x];
                    bounds[i] = if (term.op == to_i32) @min(magnitude, bounds[term.x]) else bounds[term.x];
                    simplified = true;
                },
                0x9a => {
                    const zero = out.emit(.{ .op = 0x41 }) orelse return null;
                    ids[i] = out.emit(.{ .op = 0x6b, .x = zero, .y = ids[term.x] }) orelse return null;
                    bounds[i] = bounds[term.x];
                },
                0xa0...0xa2 => {
                    const left = bounds[term.x];
                    const right = bounds[term.y];
                    bounds[i] = if (term.op == 0xa2) left *| right else left + right;
                    if (bounds[i] > exact) return null;
                    ids[i] = out.emit(.{ .op = term.op - 0xa0 + 0x6a, .x = ids[term.x], .y = ids[term.y] }) orelse return null;
                },
                0x71...0x76 => {
                    bounds[i] = if (term.op == 0x76) 0xffffffff else magnitude;
                    ids[i] = out.emit(.{ .op = term.op, .x = ids[term.x], .y = ids[term.y] }) orelse return null;
                },
                else => return null,
            }
        }
        if (!simplified or out.len > p.len) return null;
        out.result = ids[p.result];
        return out;
    }

    fn analyze(code: *const bc.Code, argc: u8) ?Program {
        if (code.async_fn or code.generator or code.eval_mode or code.regs > 128 or code.insts.len > max) return null;
        switch (code.kind) {
            .function, .method, .arrow => {},
            else => return null,
        }
        var p = Program{};
        var state: [128]Value = @splat(.{});
        for (code.insts) |ins| {
            if (ins.op == .move and ins.a == 0 and ins.b == 0) continue;
            if (ins.a < 3 or ins.a >= code.regs or code.isBoxed(ins.a)) return null;
            state[ins.a] = switch (ins.op) {
                .declare_local => .{},
                .argument => if (ins.b >= argc) return null else .{ .id = p.emit(.{ .op = 0x20, .x = @intCast(ins.b) }) orelse return null },
                .constant => blk: {
                    const v = code.constants[ins.b];
                    if (!v.isNumber() or !std.math.isFinite(v.asNum())) return null;
                    const id = p.emit(.{ .op = 0x44, .bits = v.bits }) orelse return null;
                    break :blk .{ .id = id, .kind = .double, .bound = @abs(v.asNum()) };
                },
                .read_local, .init_local, .pos, .to_numeric, .move => if (state[ins.b].id == absent) return null else state[ins.b],
                .neg => blk: {
                    const v = state[ins.b];
                    const id = p.emit(.{ .op = 0x9a, .x = p.double(v) orelse return null }) orelse return null;
                    break :blk .{ .id = id, .kind = .double, .bound = v.bound };
                },
                .add, .sub, .mul => blk: {
                    const a = state[ins.b];
                    const b = state[ins.c];
                    const bound = if (ins.op == .mul) a.bound * b.bound else a.bound + b.bound;
                    if (!std.math.isFinite(bound)) return null;
                    const op: u16 = switch (ins.op) {
                        .add => 0xa0,
                        .sub => 0xa1,
                        .mul => 0xa2,
                        else => unreachable,
                    };
                    const id = p.emit(.{ .op = op, .x = p.double(a) orelse return null, .y = p.double(b) orelse return null }) orelse return null;
                    break :blk .{ .id = id, .kind = .double, .bound = bound };
                },
                .band, .bor, .bxor, .shl, .shr, .ushr => blk: {
                    const x = p.int(state[ins.b]) orelse return null;
                    const y = p.int(state[ins.c]) orelse return null;
                    const op: u16 = switch (ins.op) {
                        .band => 0x71,
                        .bor => 0x72,
                        .bxor => 0x73,
                        .shl => 0x74,
                        .shr => 0x75,
                        .ushr => 0x76,
                        else => unreachable,
                    };
                    const id = p.emit(.{ .op = op, .x = x, .y = y }) orelse return null;
                    break :blk if (ins.op == .ushr) .{ .id = id, .kind = .unsigned, .bound = 4294967295 } else .{ .id = id };
                },
                .ret => {
                    p.result = p.int(state[ins.a]) orelse return null;
                    return p;
                },
                else => return null,
            };
        }
        return null;
    }
};
