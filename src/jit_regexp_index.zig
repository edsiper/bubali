//! Project the index of a successful RegExp.exec call. A hit always
//! produces a truthy array with an own data property named "index".
//! On a miss resume immediately after the call with the real null result.
//! This preserves both an explicit null check and a throwing null.index.
const std = @import("std");
const rt = @import("vm.zig");
const bc = @import("bytecode.zig");
const live = @import("jit_inline_live.zig");
const V = bc.Value;

// Keep the plan in one machine word. The matched block can also
// initialize a couple of locals, for example a running count and prefix.
const Slot = packed struct(u13) {
    dest: u6 = 0,
    literal: u7 = 0,

    fn assign(s: Slot, f: *rt.Frame) void {
        if (s.dest != 0) f.registers[s.dest] = f.code.constants[s.literal];
    }
};

const Source = union(enum) { old, array, literal: bc.Index, key: bc.Index };

pub const Program = packed struct(u64) {
    pc: u32,
    span: u6,
    first: Slot = .{},
    second: Slot = .{},

    pub fn next(p: Program) bc.Index {
        return p.pc + p.span + 1;
    }

    pub fn analyze(a: std.mem.Allocator, code: *const bc.Code, joins: []const bool, pc: bc.Index, locals: @import("jit_locals.zig")) !?Program {
        if (code.regs > 64 or code.insts.len > 512 or code.generator or code.async_fn or code.eval_mode) return null;
        const call = code.insts[pc];
        if (call.op != .call or call.e != 1 or call.c == bc.none or call.tail or code.isBoxed(call.a) or pc + 2 >= code.insts.len) return null;
        var sources: [64]Source = @splat(.old);
        sources[call.a] = .array;
        // Only follow the successful fallthrough. The skipped operations
        // must be unable to call JS, read a TDZ marker or modify a cell.
        for (pc + 1..@min(code.insts.len - 1, pc + 17)) |i| {
            const ins = code.insts[i];
            if (joins[i]) return null;
            switch (ins.op) {
                .if_false, .if_nullish => {
                    if (sources[ins.a] != .array) return null;
                },
                .move, .read_local, .write_local, .init_local => {
                    if (ins.op == .write_local and !locals.ready(i, ins.a)) return null;
                    if (code.isBoxed(ins.a) or code.isBoxed(ins.b)) return null;
                    switch (sources[ins.b]) {
                        .array, .literal => sources[ins.a] = sources[ins.b],
                        else => return null,
                    }
                },
                .constant => {
                    if (code.isBoxed(ins.a)) return null;
                    if (ins.c == 1) {
                        sources[ins.a] = .{ .key = ins.b };
                    } else {
                        if (code.constants[ins.b].is(V.empty)) return null;
                        sources[ins.a] = .{ .literal = ins.b };
                    }
                },
                .get => {
                    if (code.isBoxed(ins.a) or ins.d != bc.none or ins.e == 0 or sources[ins.b] != .array or
                        sources[ins.c] != .key or sources[ins.c].key != ins.e - 1) return null;
                    const k = code.constants[ins.e - 1];
                    if (!k.isString() or !std.mem.eql(u8, k.bytes(), "index")) return null;
                    // Include reflected parameters, loop backedges and
                    // every future branch in the escape check. A static
                    // name can occupy an unmaterialized register.
                    for (code.insts) |*op| if (op.evalScope() != null or op.handler != bc.none) return null;
                    const analysis = live.analyze(a, code, true) catch |err| switch (err) {
                        error.Unsupported => return null,
                        else => |e| return e,
                    };
                    const used = analysis.slots.get(@intCast(i + 1));
                    var plan = Program{ .pc = pc, .span = @intCast(i - pc) };
                    for (sources[0..code.regs], 0..) |src, r| {
                        if (r == ins.a or used & live.bit(r) == 0) continue;
                        switch (src) {
                            .old => {},
                            .array, .key => return null,
                            .literal => |n| {
                                if (n > 127 or r < 3 or plan.second.dest != 0) return null;
                                const lit = Slot{ .dest = @intCast(r), .literal = @intCast(n) };
                                if (plan.first.dest == 0) plan.first = lit else plan.second = lit;
                            },
                        }
                    }
                    return plan;
                },
                else => return null,
            }
        }
        return null;
    }
};

pub fn run(ptr: *anyopaque, bits: u64) callconv(.c) bc.Status {
    const f: *rt.Frame = @ptrCast(@alignCast(ptr));
    const p: Program = @bitCast(bits);
    const ins = &f.code.insts[p.pc];
    f.pc = p.pc;
    const result = @import("jit_builtin.zig").execIndex(f, ins) catch |err| {
        f.failure = err;
        return .failed;
    } orelse return @import("execution.zig").callFallback(ptr, p.pc);
    f.vm.stats.inline_hits += 1;
    if (result.is(V.nil)) {
        f.registers[ins.a] = result;
        return .done;
    }
    f.vm.stats.regexp_index_reads += 1;
    p.first.assign(f);
    p.second.assign(f);
    f.registers[f.code.insts[p.pc + p.span].a] = result;
    return .taken;
}
