//! Lower short, straight-line expressions on arrays and typed views to
//! the same guarded instructions as inline graphs. All operands stay in
//! their original frame slots until the last guard. A single exit can
//! retry the whole expression, including any conversions, in baseline.
const std = @import("std");
const ir = @import("jit_inline.zig");
const bc = @import("bytecode.zig");
const Id = ir.Id;
const Index = bc.Index;
const Source = @import("jit_resume.zig").Source;
const Locals = @import("jit_locals.zig");
const live = @import("jit_inline_live.zig");
const Plan = @This();
const reads = @import("jit_field_reads.zig");
const Error = error{Unsupported};

// 64 frame registers and 64 distinct SSA values fit two separate
// sets of bitmasks. There is no spilling beyond the FP register file.
const max = @bitSizeOf(u64);
// A keyed access can need a numeric key guard, a second numeric
// guard for a write and the access itself.
const budget = 48;
values: [max]Id = @splat(0),
sources: [max]Source = undefined,
numbers: u64 = 0,
integral: u64 = 0,
fields: [ir.registers]ir.Field = undefined,
steps: [budget]ir.Step = undefined,
written: u64 = 0,
n: u8 = 1,
count: u8 = 0,
indexed: bool = false,
arithmetic: bool = false,
fields_len: u8 = 0,
slots: u8 = 0,

fn mark(reg: usize) u64 {
    return @as(u64, 1) << @intCast(reg);
}

fn step(p: *Plan, s: ir.Step) Error!void {
    if (p.count == budget) return error.Unsupported;
    p.steps[p.count] = s;
    p.count += 1;
}

fn value(p: *Plan, src: Source) Error!Id {
    if (p.n == max) return error.Unsupported;
    const id = p.n;
    p.sources[id] = src;
    p.n += 1;
    return id;
}

fn input(p: *Plan, r: Index) Error!Id {
    if (r >= max) return error.Unsupported;
    if (p.values[r] == 0) p.values[r] = try p.value(.{ .input = r });
    return p.values[r];
}

fn write(p: *Plan, r: Index, id: Id) Error!void {
    if (r >= max) return error.Unsupported;
    p.values[r] = id;
    p.written |= mark(r);
}

fn result(p: *Plan, s: ir.Step, numeric: bool) Error!Id {
    if (p.slots == ir.registers) return error.Unsupported;
    // Give each intermediate a distinct slot. No helper can clobber it.
    const id = try p.value(.{ .spill = p.slots });
    p.slots += 1;
    var op = s;
    op.result = id;
    try p.step(op);
    if (numeric) p.numbers |= mark(id);
    return id;
}

fn number(p: *Plan, id: Id) Error!void {
    if (p.numbers & mark(id) != 0) return;
    if (p.sources[id] == .literal) return error.Unsupported;
    try p.step(.{ .op = .number, .x = id });
    p.numbers |= mark(id);
}

fn read(p: *Plan, code: *const bc.Code, ins: bc.Inst, slot: bc.PropertyEntry) Error!Id {
    const base = try p.input(ins.b);
    const name = code.constants[ins.e - 1];
    var f = ir.Field{ .key = name.bytes(), .entry = slot, .shapes = .{ .n = 1 } };
    f.shapes.ids[0] = slot.shape;
    for (p.steps[0..p.count]) |s| {
        if (s.x != base or s.op != .field) continue;
        if (s.op.field.entry.shape != slot.shape) return error.Unsupported;
        f.check_shape = false;
        f.check_object = false;
        if (s.op.field.entry.offset == slot.offset) return s.result;
    }
    if (p.fields_len == p.fields.len) return error.Unsupported;
    const dest = &p.fields[p.fields_len];
    p.fields_len += 1;
    dest.* = f;
    return p.result(.{ .op = .{ .field = dest }, .x = base }, false);
}

fn supported(kind: bc.Indexed) bool {
    return switch (kind) {
        .dense, .uint8, .uint16, .uint32, .int8, .int16, .int32, .float32, .float64 => true,
        else => false,
    };
}

fn indexedAccess(p: *Plan, key: bc.Inst, use: bc.Inst) Error!void {
    // Only in-bounds numeric indices keep the original key. Stores
    // terminate the expression, so no later guard can repeat a write.
    const writing = use.op == .set;
    const base = try p.input(key.c);
    const idx = try p.input(key.b);
    try p.number(idx);
    try p.write(key.a, idx);
    if (use.indexed == .dense) {
        const cache = use.cache() orelse return error.Unsupported;
        if (cache.array_access != .dense) return error.Unsupported;
        var s = ir.Step{ .op = .{ .element = .{ .check_object = true, .minimum = 0 } }, .x = base, .y = idx, .integral_key = p.integral & mark(idx) != 0 };
        for (p.steps[0..p.count]) |prior| {
            if (prior.op != .element or prior.x != base) continue;
            s.op.element.check_object = false;
            s.array_proven = true;
            if (prior.y == idx) {
                if (!writing) {
                    try p.write(use.a, prior.result);
                    p.indexed = true;
                    return;
                }
                s.checked = true;
                s.present = true;
            }
        }
        if (writing) {
            s.z = try p.input(use.c);
            try p.number(s.z);
            const dense = s.op.element;
            s.op = .{ .put_element = dense };
            try p.step(s);
        } else {
            const output = try p.result(s, false);
            try p.write(use.a, output);
        }
        p.indexed = true;
        return;
    }
    var s = ir.Step{ .op = .{ .view = .{ .kind = use.indexed, .write = writing, .check_object = true, .check_mutable = writing } }, .x = base, .y = idx, .integral_key = p.integral & mark(idx) != 0 };
    for (p.steps[0..p.count]) |prior| {
        if (prior.op != .view or prior.x != base or prior.op.view.kind != use.indexed) continue;
        s.op.view.check_kind = false;
        s.op.view.check_object = false;
        if (prior.y == idx) s.checked = true;
    }
    if (writing) {
        s.z = try p.input(use.c);
        try p.number(s.z);
        try p.step(s);
    } else {
        const output = try p.result(s, true);
        if (use.indexed != .float32 and use.indexed != .float64) p.integral |= mark(output);
        try p.write(use.a, output);
    }
    p.indexed = true;
}

fn scan(p: *Plan, code: *const bc.Code, pc: Index, offsets: []u32, joins: []const bool, locals: Locals) Error!Index {
    const insts = code.insts;
    p.sources[0] = .{ .literal = bc.Value.undef };
    var i = pc;
    while (i + 1 < insts.len and i - pc < 32) : (i += 1) {
        const ins = insts[i];
        if ((i != pc and joins[i]) or ins.handler != bc.none) break;
        if (p.slots == ir.registers) break;
        // End before a conditional read's receiver. Our exit becomes
        // a join, which would otherwise prevent the second access from
        // sharing a layout guard with the first.
        if (p.indexed and (ins.op == .read_local or ins.op == .read_up)) {
            const at = i + 1 + @as(Index, @intFromBool(insts[i + 1].op == .constant));
            if (at < insts.len and insts[at].op == .get and
                @import("jit_repeat_read.zig").Plan.analyze(code, offsets, joins, locals, at) != null) break;
        }
        switch (ins.op) {
            .constant => {
                const v = code.constants[ins.b];
                const id = try p.value(.{ .literal = v });
                if (v.isNumber()) p.numbers |= mark(id);
                try p.write(ins.a, id);
            },
            .move => try p.write(ins.a, try p.input(ins.b)),
            .write_local, .init_local => {
                if (code.isBoxed(ins.a) or (ins.op == .write_local and !locals.ready(i, ins.a))) break;
                try p.write(ins.a, try p.input(ins.b));
            },
            .read_up => {
                // A missing receiver ID denotes the current frame. A
                // capture load still checks the uninitialized marker.
                const slot = for (p.steps[0..p.count]) |s| {
                    if (s.op == .captured and s.op.captured == ins.b) break s.result;
                } else try p.result(.{ .op = .{ .captured = ins.b } }, false);
                try p.write(ins.a, slot);
            },
            .read_local => {
                if (code.isBoxed(ins.b) or ins.c != bc.none or !locals.ready(i, ins.b)) break;
                try p.write(ins.a, try p.input(ins.b));
            },
            .get => {
                const slot = reads.entry(code, ins) orelse break;
                if (ins.c >= max) break;
                const key = p.sources[p.values[ins.c]];
                if (key != .literal or !key.literal.is(code.constants[ins.e - 1])) break;
                const id = try p.read(code, ins, slot);
                try p.write(ins.a, id);
            },
            .index_key => {
                const use = insts[i + 1];
                if (i + 2 >= insts.len or joins[i + 1] or ins.a == ins.c or use.d != bc.none or use.e != 0 or use.handler != bc.none or !supported(use.indexed)) break;
                switch (use.op) {
                    .get => if (ins.c != use.b or ins.a != use.c) break,
                    .set => if (ins.c != use.a or ins.a != use.b or ins.a == use.c) break,
                    else => break,
                }
                try p.indexedAccess(ins, use);
                i += 1;
                if (use.op == .set) {
                    i += 1;
                    break;
                }
            },
            .to_numeric, .pos => {
                const x = try p.input(ins.b);
                try p.number(x);
                try p.write(ins.a, x);
            },
            .add, .sub, .mul, .div, .bor, .bxor, .band, .shr, .ushr, .shl => {
                if (ins.feedback != .word and ins.feedback != .number) break;
                const x = try p.input(ins.b);
                const y = try p.input(ins.c);
                try p.number(x);
                try p.number(y);
                const id = try p.result(.{ .op = .{ .arithmetic = ins.op }, .x = x, .y = y }, true);
                switch (ins.op) {
                    .bor, .bxor, .band, .shr, .ushr, .shl => p.integral |= mark(id),
                    else => {},
                }
                p.arithmetic = true;
                try p.write(ins.a, id);
            },
            else => break,
        }
    }
    // Simple copies are covered by the ordinary fused index lowering.
    if (!p.indexed or (!p.arithmetic and p.slots < 3)) return error.Unsupported;
    // Outputs are published in register order. Exclude moves whose
    // source register might already have been overwritten at commit.
    var left = p.written;
    while (left != 0) : (left &= left - 1) {
        const reg = @ctz(left);
        const src = p.sources[p.values[reg]];
        if (src == .input and src.input != reg and p.written & mark(src.input) != 0) return error.Unsupported;
    }
    return i;
}

pub fn eligible(code: *const bc.Code) bool {
    if (code.regs > max or code.peak_backedges == 0 or code.generator or code.async_fn or !code.hasFeedback()) return false;
    for (code.insts) |ins| {
        if ((ins.op == .get or ins.op == .set) and ins.e == 0 and supported(ins.indexed)) {
            if (ins.indexed != .dense) return true;
            const cache = ins.cache() orelse continue;
            if (cache.array_access == .dense) return true;
        }
    }
    return false;
}

fn miss(ptr: *anyopaque, pc: Index) callconv(.c) bc.Status {
    const f: *@import("vm.zig").Frame = @ptrCast(@alignCast(ptr));
    // The header is always a local or capture load. It has no other
    // numeric feedback to preserve. Stop speculating here on recompilation.
    f.vm.stats.expression_exits += 1;
    f.code.insts[pc].feedback = .generic;
    return @import("jit_cold.zig").collect(ptr, pc);
}

pub fn emit(as: anytype, code: *const bc.Code, pc: Index, offsets: []u32, joins: []bool, locals: Locals, live_sets: *?[]const u64) !?Index {
    var p: Plan = .{};
    const end = p.scan(code, pc, offsets, joins, locals) catch return null;
    if (live_sets.* == null) live_sets.* = try live.expressions(as.allocator, code);
    p.written &= live_sets.*.?[end];
    var misses: std.ArrayList(u32) = .empty;

    // Keep the ordinary tagged representation in each spill, including
    // at a field load used both as a number and as a published result.
    for (p.steps[0..p.count]) |item| {
        var s = item;
        if (s.op == .field) s.field_register = @intCast(p.sources[s.result].spill);

        try as.ssaStep(s, p.sources[0..p.n], &misses, .source);
    }
    // All guards succeeded. A final element write has already taken
    // effect. Only nonthrowing register copies may follow it.
    var left = p.written;
    while (left != 0) : (left &= left - 1) {
        const reg = @ctz(left);
        try as.ssaLoad(p.sources[p.values[reg]]);
        try as.store(reg);
    }
    if (as.hooks.inline_counters) try as.ssaCount(@offsetOf(@import("vm.zig").Stats, "expression_runs"));
    if (misses.items.len != 0) {
        try as.jumpTo(end);
        for (misses.items) |at| as.resolveCall(at);
        try as.guardedBuiltin(miss, pc);
    }
    joins[end] = true;
    return end;
}
