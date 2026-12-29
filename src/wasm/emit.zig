//! Leaf-function code generator for WebAssembly. The incoming arguments
//! are a pointer to the local and operand slots, memory zero, and its size.
//! An exit returns a validated instruction index. The helper never holds
//! host pointers across a call or growth of linear memory.
const std = @import("std");
const w = @import("types.zig");
const ops = @import("ops.zig");
const cpu = @import("builtin").cpu;
const arm = cpu.arch == .aarch64;
pub const sse41 = cpu.arch == .x86_64 and std.Target.x86.featureSetHas(cpu.features, .sse4_1);
pub const sse42 = cpu.arch == .x86_64 and std.Target.x86.featureSetHas(cpu.features, .sse4_2);
pub const ssse3 = cpu.arch == .x86_64 and std.Target.x86.featureSetHas(cpu.features, .ssse3);
const popcnt = cpu.arch == .x86_64 and std.Target.x86.featureSetHas(cpu.features, .popcnt);
pub const E = error{ OutOfMemory, TooLarge };
pub const Source = union(enum) {
    slot: u32,
    constant: u64,
    vector: *const w.Raw,
    // Caller-saved values held across operations in a straight-line block.
    gpr: u8,
    fp: u8,
    pub fn at(i: u32) Source {
        return .{ .slot = i };
    }
};
const Branch = struct { offset: u32, pc: u32 };
// Use the architecture's four-bit condition encoding for branches
// and for materialized boolean results. The low bit inverts a condition.
pub const Condition = enum(u8) {
    always = 16,
    eq = if (arm) 0 else 4,
    ne = if (arm) 1 else 5,
    below_equal = if (arm) 9 else 6,
    ordered_ge = if (arm) 10 else 3,
    ordered_gt = if (arm) 12 else 7,
    nonnegative = if (arm) 5 else 9,
    _,

    pub fn inverse(c: Condition) Condition {
        std.debug.assert(c != .always);
        return @fromBackingInt(@intCast(@backingInt(c) ^ 1));
    }
};
const Emit = @This();
a: std.mem.Allocator,
bytes: std.ArrayList(u8) = .empty,
patches: std.ArrayList(Branch) = .empty,

pub fn pos(e: *Emit) u32 {
    return @intCast(e.bytes.items.len);
}
pub fn emit(e: *Emit, data: []const u8) E!void {
    if (e.bytes.items.len > 768 * 1024) return error.TooLarge;
    try e.bytes.appendSlice(e.a, data);
}
pub fn byte(e: *Emit, n: u8) E!void {
    try e.bytes.append(e.a, n);
}
pub fn word(e: *Emit, n: u32) E!void {
    if (e.bytes.items.len > 768 * 1024) return error.TooLarge;
    std.mem.writeInt(u32, try e.bytes.addManyAsArray(e.a, 4), n, .little);
}
pub fn begin(e: *Emit) E!void {
    if (arm) try e.word(0xd503245f) else try e.emit(&.{ 0xf3, 0x0f, 0x1e, 0xfa });
}
pub fn stop(e: *Emit, next: u32) E!void {
    if (arm) {
        try e.literal(0, next, false);
        try e.word(0xd65f03c0);
    } else {
        try e.byte(0xb8);
        try e.word(next);
        try e.byte(0xc3);
    }
}
fn jumpAt(e: *Emit, cond: Condition) E!u32 {
    if (arm) {
        const offset = e.pos();
        try e.word(if (cond == .always) 0x14000000 else 0x54000000 | @as(u32, @backingInt(cond)));
        return offset;
    }
    if (cond == .always) try e.byte(0xe9) else try e.emit(&.{ 0x0f, 0x80 | @backingInt(cond) });
    const offset = e.pos();
    try e.word(0);
    return offset;
}
fn patch(e: *Emit, site: u32, dest: u32) void {
    const delta = dest -% site;
    const data = e.bytes.items[site..][0..4];
    const v = if (arm) blk: {
        const op = std.mem.readInt(u32, data, .little);
        if (op == 0x14000000) break :blk op | ((delta >> 2) & 0x03ffffff);
        break :blk op | (((delta >> 2) & 0x7ffff) << 5);
    } else delta -% 4;
    std.mem.writeInt(u32, data, v, .little);
}
pub fn skip(e: *Emit, cond: Condition) E!u32 {
    return e.jumpAt(cond);
}
pub fn bind(e: *Emit, site: u32) void {
    e.patch(site, e.pos());
}
pub fn jumpBack(e: *Emit, cond: Condition, dest: u32) E!void {
    const site = try e.skip(cond);
    e.patch(site, dest);
}
pub fn jump(e: *Emit, cond: Condition, pc: u32) E!void {
    try e.patches.append(e.a, .{ .offset = try e.jumpAt(cond), .pc = pc });
}
pub fn finish(e: *Emit, positions: []const u32) E!void {
    for (e.patches.items) |p| {
        if (p.pc >= positions.len or positions[p.pc] == w.none) return error.TooLarge;
        e.patch(p.offset, positions[p.pc]);
    }
}
fn literal(e: *Emit, reg: u8, bits: u64, wide: bool) E!void {
    if (arm) {
        const flag: u32 = if (wide) 0x80000000 else 0;
        try e.word(flag | 0x52800000 | (@as(u32, @truncate(bits & 0xffff)) << 5) | reg);
        const count: usize = if (wide) 4 else 2;
        for (1..count) |k| {
            const part: u32 = @intCast((bits >> @intCast(16 * k)) & 0xffff);
            if (part != 0) try e.word(flag | 0x72800000 | (@as(u32, @intCast(k)) << 21) | (part << 5) | reg);
        }
    } else {
        const large = wide and bits > 0xffffffff;
        if (large or reg >= 8) try e.byte(@as(u8, if (large) 0x48 else 0x40) | @as(u8, @intFromBool(reg >= 8)));
        try e.byte(0xb8 + (reg & 7));
        try e.word(@truncate(bits));
        if (large) try e.word(@intCast(bits >> 32));
    }
}
/// Integer temporaries use registers x3, x4 or rax, rcx. The slot's
/// unused high bits are cleared even after a previous vector operation.
pub fn load(e: *Emit, reg: u8, src: Source, wide: bool) E!void {
    const id = if (arm) reg + 3 else reg;
    if (src == .constant) return e.literal(id, src.constant, wide);
    if (src == .gpr) {
        if (arm) {
            const code: u32 = if (wide) 0xaa0003e0 else 0x2a0003e0;
            return e.word(code | (@as(u32, src.gpr) << 16) | id);
        }
        return e.emit(&.{ if (wide) 0x4c else 0x44, 0x89, 0xc0 | ((src.gpr & 7) << 3) | id });
    }
    if (src == .fp) {
        if (arm) {
            const code: u32 = if (wide) 0x9e660000 else 0x1e260000;
            return e.word(code | (@as(u32, src.fp) << 5) | id);
        }
        try e.byte(0x66);
        if (wide or src.fp >= 8) try e.byte(@as(u8, if (wide) 0x48 else 0x40) | @as(u8, if (src.fp >= 8) 4 else 0));
        return e.emit(&.{ 0x0f, 0x7e, 0xc0 | ((src.fp & 7) << 3) | id });
    }
    if (arm) {
        const op: u32 = if (wide) 0xf9400000 else 0xb9400000;
        const scale: u32 = if (wide) 2048 else 4096;
        try e.word(op | src.slot * scale | id);
    } else {
        if (wide) try e.byte(0x48);
        try e.emit(&.{ 0x8b, 0x87 | (id << 3) });
        try e.word(src.slot * 16);
    }
}
pub fn store(e: *Emit, slot: u32) E!void {
    if (arm) {
        if (slot < 32) return e.word(0xa9007c03 | (slot << 16));
        try e.word(0xf9000003 | (slot << 11));
        try e.word(0xf900041f | (slot << 11));
    } else {
        try e.emit(&.{ 0x66, 0x48, 0x0f, 0x6e, 0xd0, 0xf3, 0x0f, 0x7f, 0x97 });
        try e.word(slot * 16);
    }
}
pub fn floatLoad(e: *Emit, reg: u8, src: Source, wide: bool) E!void {
    if (src == .fp) {
        if (arm) return e.word(0x1e604000 | (@as(u32, src.fp) << 5) | reg);
        return e.sseReg(0, 0x28, reg, src.fp);
    }
    if (src == .constant or src == .gpr) {
        try e.load(reg, src, wide);
        if (arm) {
            const op: u32 = if (wide) 0x9e670000 else 0x1e270000;
            try e.word(op | (@as(u32, reg + 3) << 5) | reg);
        } else {
            try e.byte(0x66);
            if (wide) try e.byte(0x48);
            try e.emit(&.{ 0x0f, 0x6e, 0xc0 | (reg << 3) | reg });
        }
        return;
    }
    if (arm) {
        const op: u32 = if (wide) 0xfd400000 else 0xbd400000;
        const scale: u32 = if (wide) 2048 else 4096;
        try e.word(op | src.slot * scale | reg);
    } else {
        try e.emit(&.{ if (wide) 0xf2 else 0xf3, 0x0f, 0x10, 0x87 | (reg << 3) });
        try e.word(src.slot * 16);
    }
}
pub fn storeVector(e: *Emit, slot: u32) E!void {
    if (arm) try e.word(0x3d800000 | (slot << 10)) else {
        try e.emit(&.{ 0xf3, 0x0f, 0x7f, 0x87 });
        try e.word(slot * 16);
    }
}
pub fn move(e: *Emit, dst: u32, src: Source) E!void {
    if (src == .constant or src == .gpr) {
        try e.load(0, src, true);
        return e.store(dst);
    }
    if (src == .fp or src == .vector) {
        try e.loadVector(0, src);
        return e.storeVector(dst);
    }
    if (dst == src.slot) return;
    if (arm) try e.word(0x3dc00000 | (src.slot << 10)) else {
        try e.emit(&.{ 0xf3, 0x0f, 0x6f, 0x87 });
        try e.word(src.slot * 16);
    }
    try e.storeVector(dst);
}
pub fn testZero(e: *Emit, src: Source, wide: bool) E!void {
    if (src == .gpr) {
        if (arm) {
            return e.word(@as(u32, if (wide) 0xf100001f else 0x7100001f) | (@as(u32, src.gpr) << 5));
        }
        const r = src.gpr & 7;
        return e.emit(&.{ if (wide) 0x4d else 0x45, 0x85, 0xc0 | (r << 3) | r });
    }
    try e.load(0, src, wide);
    if (arm) {
        try e.word(if (wide) 0xf100007f else 0x7100007f);
    } else {
        if (wide) try e.byte(0x48);
        try e.emit(&.{ 0x85, 0xc0 });
    }
}
pub fn testValue(e: *Emit, src: Source, x: u32) E!void {
    try e.load(0, src, false);
    if (arm) {
        if (x > 4095) return error.TooLarge;
        try e.word(0x7100007f | (x << 10));
    } else {
        try e.byte(0x3d);
        try e.word(x);
    }
}

fn fitsCompare(bits: u64, wide: bool) bool {
    // AArch64 accepts 12 bits with an optional shift by 12. A 64-bit
    // x86-64 compare sign-extends its 32-bit immediate.
    if (arm) return bits < 4096 or (bits & 4095 == 0 and bits >> 12 < 4096);
    return !wide or bits <= 0x7fffffff;
}

pub fn compareFlags(e: *Emit, op: u16, wide: bool, x: Source, y: Source) E!Condition {
    if (op == 0 or (y == .constant and y.constant == 0)) {
        try e.testZero(x, wide);
    } else if (x == .gpr and y == .gpr) {
        if (arm) {
            const code: u32 = if (wide) 0xeb00001f else 0x6b00001f;
            try e.word(code | (@as(u32, y.gpr) << 16) | (@as(u32, x.gpr) << 5));
        } else {
            try e.emit(&.{ if (wide) 0x4d else 0x45, 0x39, 0xc0 | ((y.gpr & 7) << 3) | (x.gpr & 7) });
        }
    } else if (x == .gpr and y == .constant and fitsCompare(y.constant, wide)) {
        const imm: u32 = @truncate(y.constant);
        if (arm) {
            const code: u32 = if (wide) 0xf100001f else 0x7100001f;
            const field = if (imm < 4096) imm << 10 else (1 << 22) | ((imm >> 12) << 10);
            try e.word(code | field | (@as(u32, x.gpr) << 5));
        } else {
            const small = imm <= 127;
            try e.emit(&.{ if (wide) 0x49 else 0x41, if (small) 0x83 else 0x81, 0xf8 | (x.gpr & 7) });
            if (small) try e.byte(@intCast(imm)) else try e.word(imm);
        }
    } else {
        try e.load(0, x, wide);
        try e.load(1, y, wide);
        if (arm) try e.word(if (wide) 0xeb04007f else 0x6b04007f) else {
            if (wide) try e.byte(0x48);
            try e.emit(&.{ 0x39, 0xc8 });
        }
    }
    // Wasm opcode order from eqz through ge_u, shared by i32 and i64.
    const tests = if (arm)
        [_]u8{ 0, 0, 1, 11, 3, 12, 8, 13, 9, 10, 2 }
    else
        [_]u8{ 4, 4, 5, 12, 2, 15, 7, 14, 6, 13, 3 };
    return @fromBackingInt(@intCast(tests[op]));
}

fn compareInt(e: *Emit, op: u16, wide: bool, x: Source, y: Source) E!void {
    const cond = try e.compareFlags(op, wide, x, y);
    if (arm) {
        try e.word(0x1a9f07e3 | (@as(u32, @backingInt(cond.inverse())) << 12));
    } else {
        try e.emit(&.{ 0x0f, 0x90 | @backingInt(cond), 0xc0, 0x0f, 0xb6, 0xc0 });
    }
}
fn compareFloat(e: *Emit, op: u16, wide: bool, x: Source, y: Source) E!void {
    const flip = !arm and (op == 2 or op == 4);
    try e.floatLoad(0, if (flip) y else x, wide);
    try e.floatLoad(1, if (flip) x else y, wide);
    if (arm) {
        try e.word(if (wide) 0x1e612000 else 0x1e212000);
        const cond = ([_]u32{ 0, 1, 4, 12, 9, 10 })[op];
        try e.word(0x1a9f07e3 | ((cond ^ 1) << 12));
    } else {
        if (wide) try e.byte(0x66);
        try e.emit(&.{ 0x0f, 0x2e, 0xc1 });
        if (op <= 1) {
            // UCOMIS sets ZF and PF on unordered. Equality must be ordered.
            try e.emit(&.{ 0x0f, if (op == 0) 0x94 else 0x95, 0xc0, 0x0f, if (op == 0) 0x9b else 0x9a, 0xc1, if (op == 0) 0x20 else 0x08, 0xc8 });
        } else try e.emit(&.{ 0x0f, if (op <= 3) 0x97 else 0x93, 0xc0 });
        try e.emit(&.{ 0x0f, 0xb6, 0xc0 });
    }
}
fn integer(e: *Emit, op: u16, wide: bool, x: Source, y: Source) E!void {
    try e.load(0, x, wide);
    try e.load(1, y, wide);
    if (arm) {
        const flag: u32 = if (wide) 0x80000000 else 0;
        if (op == 16) try e.word(flag | 0x4b0403e4);
        const code: u32 = switch (op) {
            3 => 0x0b040063,
            4 => 0x4b040063,
            5 => 0x1b047c63,
            10 => 0x0a040063,
            11 => 0x2a040063,
            12 => 0x4a040063,
            13 => 0x1ac42063,
            14 => 0x1ac42863,
            15 => 0x1ac42463,
            16, 17 => 0x1ac42c63,
            else => unreachable,
        };
        try e.word(flag | code);
    } else {
        if (wide) try e.byte(0x48);
        switch (op) {
            3 => try e.emit(&.{ 0x01, 0xc8 }),
            4 => try e.emit(&.{ 0x29, 0xc8 }),
            5 => try e.emit(&.{ 0x0f, 0xaf, 0xc1 }),
            10 => try e.emit(&.{ 0x21, 0xc8 }),
            11 => try e.emit(&.{ 0x09, 0xc8 }),
            12 => try e.emit(&.{ 0x31, 0xc8 }),
            13...17 => try e.emit(&.{ 0xd3, ([_]u8{ 0xe0, 0xf8, 0xe8, 0xc0, 0xc8 })[op - 13] }),
            else => unreachable,
        }
    }
}

fn floatOperation(e: *Emit, op: u16, wide: bool, x: Source, y: Source) E!void {
    try e.floatLoad(0, x, wide);
    if (op >= 7) try e.floatLoad(1, y, wide);
    if (arm) {
        const flag: u32 = if (wide) 0x00400000 else 0;
        const code: u32 = switch (op) {
            0 => 0x1e20c000,
            1 => 0x1e214000,
            2 => 0x1e24c000,
            3 => 0x1e254000,
            4 => 0x1e25c000,
            5 => 0x1e244000,
            6 => 0x1e21c000,
            7 => 0x1e212800,
            8 => 0x1e213800,
            9 => 0x1e210800,
            10 => 0x1e211800,
            11 => 0x1e215800,
            12 => 0x1e214800,
            else => unreachable,
        };
        try e.word(flag | code);
    } else {
        if (op <= 1) {
            const sign: u64 = if (wide) 1 << 63 else 1 << 31;
            try e.floatLoad(1, .{ .constant = if (op == 0) sign - 1 else sign }, wide);
            try e.emit(&.{ 0x0f, if (op == 0) 0x54 else 0x57, 0xc1 });
        } else {
            if (op == 11 or op == 12) return e.sseMinMax(wide, op == 12);
            if (op <= 5) return e.emit(&.{ 0x66, 0x0f, 0x3a, if (wide) 0x0b else 0x0a, 0xc0, ([_]u8{ 2, 1, 3, 0 })[op - 2] });
            const code: u8 = switch (op) {
                6 => 0x51,
                7 => 0x58,
                8 => 0x5c,
                9 => 0x59,
                10 => 0x5e,
                else => unreachable,
            };
            try e.emit(&.{ if (wide) 0xf2 else 0xf3, 0x0f, code, if (op == 6) 0xc0 else 0xc1 });
        }
    }
}
fn extend(e: *Emit, op: u16, x: Source) E!void {
    try e.load(0, x, false);
    switch (op) {
        0xa7, 0xad => {},
        0xac, 0xc4 => if (arm) try e.word(0x93407c63) else try e.emit(&.{ 0x48, 0x63, 0xc0 }),
        0xc0...0xc3 => {
            if (arm) {
                const mask: u32 = if (op >= 0xc2) 0x80400000 else 0;
                try e.word(mask | @as(u32, if (op & 1 == 0) 0x13001c63 else 0x13003c63));
            } else {
                if (op >= 0xc2) try e.byte(0x48);
                try e.emit(&.{ 0x0f, if (op & 1 == 0) 0xbe else 0xbf, 0xc0 });
            }
        },
        else => unreachable,
    }
}
fn convert(e: *Emit, op: u16, x: Source) E!void {
    const from = ops.num(op).input;
    const to64 = ops.num(op).output == .f64;
    if (op == 0xb6 or op == 0xbb) {
        try e.floatLoad(0, x, op == 0xb6);
        if (arm) {
            try e.word(if (to64) 0x1e22c000 else 0x1e624000);
        } else {
            try e.emit(&.{ if (to64) 0xf3 else 0xf2, 0x0f, 0x5a, 0xc0 });
            // cvtsd2ss leaves bits 32..63 of the destination unchanged.
            if (!to64) try e.emit(&.{ 0x66, 0x0f, 0x7e, 0xc0, 0x66, 0x0f, 0x6e, 0xc0 });
        }
        return;
    }
    const unsigned = op == 0xb3 or op == 0xb5 or op == 0xb8 or op == 0xba;
    try e.load(0, x, from == .i64);
    if (arm) {
        var code: u32 = 0x1e220060;
        if (from == .i64) code |= 0x80000000;
        if (to64) code |= 0x00400000;
        if (unsigned) code |= 0x10000;
        try e.word(code);
    } else {
        if (unsigned and from == .i64) {
            // Round the odd low bit into the halved significand. This
            // avoids double rounding of unsigned inputs above 2^63.
            try e.emit(&.{ 0x48, 0x85, 0xc0 });
            const positive = try e.skip(.nonnegative);
            try e.emit(&.{ 0x48, 0x89, 0xc1, 0x48, 0xd1, 0xe9, 0x83, 0xe0, 1, 0x48, 0x09, 0xc8 });
            try e.emit(&.{ 0x0f, 0x57, 0xc0, if (to64) 0xf2 else 0xf3, 0x48, 0x0f, 0x2a, 0xc0, if (to64) 0xf2 else 0xf3, 0x0f, 0x58, 0xc0 });
            const done = try e.skip(.always);
            e.bind(positive);
            try e.emit(&.{ 0x0f, 0x57, 0xc0, if (to64) 0xf2 else 0xf3, 0x48, 0x0f, 0x2a, 0xc0 });
            e.bind(done);
            return;
        }
        try e.emit(&.{ 0x0f, 0x57, 0xc0, if (to64) 0xf2 else 0xf3 });
        if (from == .i64 or unsigned) try e.byte(0x48);
        try e.emit(&.{ 0x0f, 0x2a, 0xc0 });
    }
}
pub fn supported(op: u16) bool {
    return switch (op) {
        0x45...0x68, 0x6a...0x6c, 0x71...0x7a, 0x7c...0x7e, 0x83...0x8c, 0x91...0x9a, 0x9f...0xa7, 0xac, 0xad, 0xb2...0xc4 => true,
        0x69, 0x7b => arm or popcnt,
        0x8d...0x90, 0x9b...0x9e => arm or sse41,
        else => false,
    };
}
pub const first_gpr: u8 = if (arm) 5 else 8;
pub const first_fp: u8 = if (arm) 16 else 6;
pub const gpr_count: u8 = if (arm) 10 else 8;
pub const fp_count: u8 = if (arm) 12 else 10;

/// A numeric region has no calls or observable exits between these
/// instructions. Preserve r12..r15 once across its entire loop.
pub fn loopRegisters(e: *Emit, restore: bool) E!void {
    if (arm) return;
    if (restore) try e.emit(&.{ 0x41, 0x5f, 0x41, 0x5e, 0x41, 0x5d, 0x41, 0x5c }) else try e.emit(&.{ 0x41, 0x54, 0x41, 0x55, 0x41, 0x56, 0x41, 0x57 });
}

fn sseReg(e: *Emit, prefix: u8, op: u8, dst: u8, src: u8) E!void {
    if (prefix != 0) try e.byte(prefix);
    const rex: u8 = 0x40 | ((dst >> 3) << 2) | (src >> 3);
    if (rex != 0x40) try e.byte(rex);
    try e.emit(&.{ 0x0f, op, 0xc0 | ((dst & 7) << 3) | (src & 7) });
}

pub fn sameReg(a: Source, b: Source) bool {
    return switch (a) {
        .gpr => b == .gpr and a.gpr == b.gpr,
        .fp => b == .fp and a.fp == b.fp,
        else => false,
    };
}
pub fn copyTo(e: *Emit, dst: Source, src: Source) E!void {
    if (sameReg(dst, src)) return;
    if (dst == .gpr) {
        if (src == .constant) return e.literal(dst.gpr, src.constant, true);
        if (src == .gpr) {
            if (arm) return e.word(0xaa0003e0 | (@as(u32, src.gpr) << 16) | dst.gpr);
            return e.emit(&.{ 0x4d, 0x89, 0xc0 | ((src.gpr & 7) << 3) | (dst.gpr & 7) });
        }
        try e.load(0, src, true);
        try e.saveInt(dst);
    } else {
        if (src == .fp or src == .vector or src == .slot) return e.loadVector(dst.fp, src);
        try e.floatLoad(0, src, true);
        try e.saveFp(dst);
    }
}
/// The FP register pool also carries v128. Copies across block boundaries
/// must keep all 128 bits, including when a parallel move spills to a slot.
pub fn loadVector(e: *Emit, dst: u8, src: Source) E!void {
    switch (src) {
        .slot => |slot| {
            if (arm) return e.word(0x3dc00000 | (slot << 10) | dst);
            try e.byte(0xf3);
            if (dst >= 8) try e.byte(0x44);
            try e.emit(&.{ 0x0f, 0x6f, 0x87 | ((dst & 7) << 3) });
            return e.word(slot * 16);
        },
        .fp => |from| {
            if (dst == from) return;
            if (arm) return e.word(0x4ea01c00 | (@as(u32, from) << 16) | (@as(u32, from) << 5) | dst);
            return e.sseReg(0, 0x28, dst, from);
        },
        .vector => |p| {
            try @import("emit_simd.zig").constant(e, if (dst < 5) dst else 0, p.*);
            if (dst >= 5) try e.loadVector(dst, .{ .fp = 0 });
        },
        .constant => |v| {
            std.debug.assert(v == 0);
            if (arm) return e.word(0x4f00e400 | @as(u32, dst));
            return e.sseReg(0x66, 0xef, dst, dst);
        },
        .gpr => unreachable,
    }
}
pub fn saveInt(e: *Emit, dst: Source) E!void {
    if (dst == .slot) return e.store(dst.slot);
    if (arm) return e.word(0xaa0303e0 | @as(u32, dst.gpr));
    try e.emit(&.{ 0x49, 0x89, 0xc0 | (dst.gpr & 7) });
}
pub fn saveFp(e: *Emit, dst: Source) E!void {
    if (dst == .slot) return e.storeVector(dst.slot);
    if (arm) return e.word(0x1e604000 | @as(u32, dst.fp));
    try e.sseReg(0, 0x28, dst.fp, 0);
}
pub fn fpResult(op: u16) bool {
    if (op == @import("js_import.zig").to_i32) return false;
    if (op == 0x98 or op == 0xa6) return false;
    const out = ops.num(op).output;
    return out == .f32 or out == .f64;
}
pub fn number(e: *Emit, op: u16, dst: u32, x: Source, y: Source) E!void {
    return e.numberTo(op, .at(dst), x, y);
}
/// Use the allocated registers directly when this can be done without
/// overwriting an input. Other operand combinations use the temporary
/// registers of the general numeric emitter below.
fn registerInteger(e: *Emit, op: u16, wide: bool, dst: Source, x: Source, y: Source) E!bool {
    const d = dst.gpr;
    if (arm) {
        const high: u32 = if (wide) 0x80000000 else 0;
        if ((op == 3 or op == 4) and x == .gpr and y == .constant and y.constant < 4096) {
            const add: u32 = if (op == 3) 0x11000000 else 0x51000000;
            try e.word(high | add | (@as(u32, @intCast(y.constant)) << 10) | (@as(u32, x.gpr) << 5) | d);
            return true;
        }
        const code: u32 = switch (op) {
            3 => 0x0b000000,
            4 => 0x4b000000,
            5 => 0x1b007c00,
            10 => 0x0a000000,
            11 => 0x2a000000,
            12 => 0x4a000000,
            13 => 0x1ac02000,
            14 => 0x1ac02800,
            15 => 0x1ac02400,
            17 => 0x1ac02c00,
            else => return false,
        };
        if (x != .gpr) try e.load(0, x, wide);
        if (y != .gpr) try e.load(1, y, wide);
        const r: u32 = if (x == .gpr) x.gpr else 3;
        const s: u32 = if (y == .gpr) y.gpr else 4;
        try e.word(high | code | (s << 16) | (r << 5) | d);
        return true;
    }

    var left = x;
    var right = y;
    if (op == 3 or op == 5 or (op >= 10 and op <= 12)) {
        if (sameReg(dst, y) or (x == .constant and !sameReg(dst, y) and y == .gpr)) std.mem.swap(Source, &left, &right);
    }
    const size: u8 = if (wide) 0x48 else 0x40;
    const mod = 0xc0 | (d & 7);
    if (right == .constant) {
        const bits = right.constant;
        if (op >= 13 and op <= 17) {
            try e.copyTo(dst, left);
            const shift = ([_]u8{ 4, 7, 5, 0, 1 })[op - 13];
            try e.emit(&.{ size | 1, 0xc1, mod | (shift << 3), @truncate(bits) });
            return true;
        }
        const imm: u32 = @truncate(bits);
        const signed: i32 = @bitCast(imm);
        if (wide and bits != @as(u64, @bitCast(@as(i64, signed)))) return false;
        const small = signed >= -128 and signed < 128;
        try e.copyTo(dst, left);
        if (op == 5) {
            try e.emit(&.{ size | 5, if (small) 0x6b else 0x69, mod | ((d & 7) << 3) });
        } else {
            const ext: u8 = switch (op) {
                3 => 0,
                4 => 5,
                10 => 4,
                11 => 1,
                12 => 6,
                else => unreachable,
            };
            try e.emit(&.{ size | 1, if (small) 0x83 else 0x81, mod | (ext << 3) });
        }
        if (small) try e.byte(@truncate(imm)) else try e.word(imm);
        return true;
    }
    if (op >= 13 or right != .gpr or (sameReg(dst, right) and !sameReg(dst, left))) return false;
    try e.copyTo(dst, left);
    if (op == 5) {
        try e.emit(&.{ size | 5, 0x0f, 0xaf, 0xc0 | ((d & 7) << 3) | (right.gpr & 7) });
    } else {
        const code: u8 = switch (op) {
            3 => 0x01,
            4 => 0x29,
            10 => 0x21,
            11 => 0x09,
            12 => 0x31,
            else => unreachable,
        };
        try e.emit(&.{ size | 5, code, mod | ((right.gpr & 7) << 3) });
    }
    return true;
}

fn registerFloat(e: *Emit, op: u16, wide: bool, dst: Source, x: Source, y: Source) E!bool {
    if (x != .fp or y != .fp) return false;
    if (arm) {
        const code: u32 = switch (op) {
            7 => 0x1e202800,
            8 => 0x1e203800,
            9 => 0x1e200800,
            10 => 0x1e201800,
            else => unreachable,
        };
        const flag: u32 = if (wide) 0x00400000 else 0;
        try e.word(flag | code | (@as(u32, y.fp) << 16) | (@as(u32, x.fp) << 5) | dst.fp);
        return true;
    }
    // Even for commutative operations keep operand order for NaNs.
    if (sameReg(dst, y) and !sameReg(dst, x)) return false;
    try e.copyTo(dst, x);
    try e.sseReg(if (wide) 0xf2 else 0xf3, ([_]u8{ 0x58, 0x5c, 0x59, 0x5e })[op - 7], dst.fp, y.fp);
    return true;
}

pub fn numberTo(e: *Emit, op: u16, dst: Source, x: Source, y: Source) E!void {
    if (dst == .gpr) switch (op) {
        0x6a...0x6c, 0x71...0x78 => if (try e.registerInteger(op - 0x67, false, dst, x, y)) return,
        0x7c...0x7e, 0x83...0x8a => if (try e.registerInteger(op - 0x79, true, dst, x, y)) return,
        else => {},
    };
    if (dst == .fp) switch (op) {
        0x92...0x95 => if (try e.registerFloat(op - 0x8b, false, dst, x, y)) return,
        0xa0...0xa3 => if (try e.registerFloat(op - 0x99, true, dst, x, y)) return,
        else => {},
    };
    switch (op) {
        @import("js_import.zig").to_i32 => {
            // The JS import plan proves abs(x) < 2^63. Truncate toward
            // zero as i64, then retain the low 32 bits for JS ToInt32.
            try e.floatLoad(0, x, true);
            if (arm) {
                try e.word(0x9e780003); // fcvtzs x3,d0
                try e.word(0x2a0303e3); // mov w3,w3
            } else try e.emit(&.{ 0xf2, 0x48, 0x0f, 0x2c, 0xc0, 0x89, 0xc0 });
        },
        0x45...0x4f => try e.compareInt(op - 0x45, false, x, y),
        0x50...0x5a => try e.compareInt(op - 0x50, true, x, y),
        0x5b...0x60 => try e.compareFloat(op - 0x5b, false, x, y),
        0x61...0x66 => try e.compareFloat(op - 0x61, true, x, y),
        0x67...0x69 => try e.countBits(op - 0x67, false, x),
        0x79...0x7b => try e.countBits(op - 0x79, true, x),
        0x6a...0x78 => try e.integer(op - 0x67, false, x, y),
        0x7c...0x8a => try e.integer(op - 0x79, true, x, y),
        0x98, 0xa6 => try e.copySign(op == 0xa6, x, y),
        0x8b...0x97, 0x99...0xa5 => {
            const wide = op >= 0x99;
            try e.floatOperation(op - @as(u16, if (wide) 0x99 else 0x8b), wide, x, y);
            return e.saveFp(dst);
        },
        0xa7, 0xac, 0xad, 0xc0...0xc4 => try e.extend(op, x),
        0xb2...0xbb => {
            try e.convert(op, x);
            return e.saveFp(dst);
        },
        0xbc...0xbf => return e.move(dst.slot, x),
        else => unreachable,
    }
    try e.saveInt(dst);
}
/// Memory zero must be unshared and use 32-bit addresses. Form the full
/// effective end in 64 bits before testing it, so an overflowing addition
/// cannot wrap through the guard.
pub fn access(e: *Emit, it: w.Inst, first: u32, pc: u32) E!void {
    const size = ops.width(it.op);
    const displacement: u32 = @intCast(it.imm);
    const writing = (it.op >= 0x36 and it.op <= 0x3e) or it.op == 0x20b or (it.op >= 0x258 and it.op <= 0x25b);
    try e.load(0, .at(first), false);
    if (arm) {
        if (displacement != 0) {
            try e.literal(4, displacement, false);
            try e.word(0x8b040063);
        }
        try e.word(0x91000064 | (@as(u32, size) << 10));
        try e.word(0xeb02009f);
    } else {
        try e.emit(&.{ 0x48, 0x8d, 0x88 });
        try e.word(displacement + size);
        try e.emit(&.{ 0x48, 0x39, 0xd1 });
    }
    const site = try e.skip(.below_equal);
    try e.stop(pc);
    e.bind(site);
    if (it.op >= 0x200) return @import("emit_simd.zig").access(e, it, first, writing);
    if (arm) {
        try e.word(0x8b030023);
        if (writing) {
            try e.load(1, .at(first + 1), size == 8);
            try e.word(switch (size) {
                1 => 0x39000064,
                2 => 0x79000064,
                4 => 0xb9000064,
                8 => 0xf9000064,
                else => unreachable,
            });
        } else {
            try e.word(switch (it.op) {
                0x2c => 0x39c00063,
                0x2e => 0x79c00063,
                0x30 => 0x39800063,
                0x32 => 0x79800063,
                0x34 => 0xb9800063,
                else => switch (size) {
                    1 => 0x39400063,
                    2 => 0x79400063,
                    4 => 0xb9400063,
                    8 => 0xf9400063,
                    else => unreachable,
                },
            });
        }
    } else {
        if (writing) {
            try e.load(1, .at(first + 1), size == 8);
            if (size == 2) try e.byte(0x66);
            if (size == 8) try e.byte(0x48);
            try e.emit(&.{ if (size == 1) 0x88 else 0x89, 0x8c, 0x06 });
        } else {
            if (size == 8 or it.op == 0x30 or it.op == 0x32 or it.op == 0x34) try e.byte(0x48);
            if (size < 4) try e.emit(&.{ 0x0f, switch (it.op) {
                0x2c, 0x30 => 0xbe,
                0x2e, 0x32 => 0xbf,
                else => if (size == 1) @as(u8, 0xb6) else 0xb7,
            } }) else try e.byte(if (it.op == 0x34) 0x63 else 0x8b);
            try e.emit(&.{ 0x84, 0x06 });
        }
        try e.word(displacement);
    }
    if (!writing) try e.store(first);
}

fn countBits(e: *Emit, op: u16, wide: bool, x: Source) E!void {
    try e.load(0, x, wide);
    if (arm) {
        const flag: u32 = if (wide) 0x80000000 else 0;
        if (op == 2) {
            // The 32-bit load clears the upper lanes before CNT.
            try e.word(0x9e670060);
            try e.word(0x0e205800);
            try e.word(0x0e31b800);
            try e.word(0x0e013c03);
        } else {
            if (op == 1) try e.word(flag | 0x5ac00063);
            try e.word(flag | 0x5ac01063);
        }
    } else if (op == 2) {
        try e.byte(0xf3);
        if (wide) try e.byte(0x48);
        try e.emit(&.{ 0x0f, 0xb8, 0xc0 });
    } else {
        // BSF and BSR leave the result undefined for zero. Select a
        // value that produces the full bit width in that case.
        const width: u8 = if (wide) 64 else 32;
        try e.literal(1, if (op == 0) 2 * width - 1 else width, false);
        if (wide) try e.byte(0x48);
        try e.emit(&.{ 0x0f, if (op == 0) 0xbd else 0xbc, 0xc0, 0x0f, 0x44, 0xc1 });
        if (op == 0) try e.emit(&.{ 0x83, 0xf0, width - 1 });
    }
}

fn require(e: *Emit, cond: Condition, pc: u32) E!void {
    const site = try e.skip(cond);
    try e.stop(pc);
    e.bind(site);
}
/// Side exits leave both input slots intact so the interpreter reports a
/// Wasm trap with its original location. In particular, x86 IDIV would
/// raise a host exception even for the valid MIN % -1 case.
pub fn divide(e: *Emit, op: u16, first: u32, pc: u32) E!void {
    const wide = op >= 0x7f;
    const signed = op & 1 != 0;
    const remainder = if (wide) op >= 0x81 else op >= 0x6f;
    try e.load(0, .at(first), wide);
    try e.load(1, .at(first + 1), wide);
    if (arm) {
        const flag: u32 = if (wide) 0x80000000 else 0;
        try e.word(flag | 0x7100009f);
        try e.require(.ne, pc);
        if (signed and !remainder) {
            try e.word(flag | 0x3100049f);
            try e.require(.ne, pc);
        }
        const div: u32 = if (signed) 0x1ac40c60 else 0x1ac40860;
        try e.word(flag | div | @as(u32, if (remainder) 5 else 3));
        if (remainder) try e.word(flag | 0x1b048ca3);
    } else {
        if (wide) try e.byte(0x48);
        try e.emit(&.{ 0x85, 0xc9 });
        try e.require(.ne, pc);
        if (signed) {
            if (wide) try e.byte(0x48);
            try e.emit(&.{ 0x83, 0xf9, 0xff });
            try e.require(.ne, pc);
        }
        try e.emit(&.{ 0x49, 0x89, 0xd0 }); // r8 preserves memory size
        if (signed) {
            if (wide) try e.byte(0x48);
            try e.byte(0x99);
        } else try e.emit(&.{ 0x31, 0xd2 });
        if (wide) try e.byte(0x48);
        try e.emit(&.{ 0xf7, if (signed) 0xf9 else 0xf1 });
        if (remainder) try e.emit(&.{ 0x48, 0x89, 0xd0 });
        try e.emit(&.{ 0x4c, 0x89, 0xc2 });
    }
    try e.store(first);
}

/// Both scalar operands live in the low lanes. Packed AND and OR treat
/// equal magnitudes of opposite signed zero as specified for max and min.
/// NaNs select the arithmetic sum, which quiets signaling inputs.
pub fn sseMinMax(e: *Emit, wide: bool, max: bool) E!void {
    try e.emit(&.{ 0x0f, 0x28, 0xd0, 0x0f, 0x28, 0xd8 }); // xmm2 = xmm3 = lhs
    if (wide) try e.byte(0x66);
    try e.emit(&.{ 0x0f, 0xc2, 0xd9, 0x03 }); // unordered mask
    if (wide) try e.byte(0x66);
    try e.emit(&.{ 0x0f, 0x58, 0xd1, 0x0f, 0x54, 0xd3 }); // (lhs+rhs) & mask
    try e.emit(&.{ 0x0f, 0x28, 0xe0 });
    if (wide) try e.byte(0x66);
    try e.emit(&.{ 0x0f, if (max) 0x5f else 0x5d, 0xc1 });
    if (wide) try e.byte(0x66);
    try e.emit(&.{ 0x0f, if (max) 0x5f else 0x5d, 0xcc });
    try e.emit(&.{ 0x0f, if (max) 0x54 else 0x56, 0xc1, 0x0f, 0x55, 0xd8, 0x0f, 0x56, 0xda, 0x0f, 0x28, 0xc3 });
}
fn copySign(e: *Emit, wide: bool, x: Source, y: Source) E!void {
    try e.load(0, y, wide);
    try e.load(1, x, wide);
    if (arm) {
        try e.word(if (wide) 0xb340f883 else 0x33007883);
    } else {
        const sign: u8 = if (wide) 63 else 31;
        if (wide) try e.byte(0x48);
        try e.emit(&.{ 0xc1, 0xe8, sign });
        if (wide) try e.byte(0x48);
        try e.emit(&.{ 0xc1, 0xe0, sign });
        if (wide) try e.byte(0x48);
        try e.emit(&.{ 0xd1, 0xe1 });
        if (wide) try e.byte(0x48);
        try e.emit(&.{ 0xd1, 0xe9 });
        if (wide) try e.byte(0x48);
        try e.emit(&.{ 0x09, 0xc8 });
    }
}

fn fpLimit(e: *Emit, wide: bool, limit: f64, upper: bool) E!void {
    const bits: u64 = if (wide) @bitCast(limit) else @as(u32, @bitCast(@as(f32, @floatCast(limit))));
    try e.floatLoad(1, .{ .constant = bits }, wide);
    if (arm) {
        const flag: u32 = if (wide) 0x00400000 else 0;
        try e.word(flag | @as(u32, if (upper) 0x1e202020 else 0x1e212000));
    } else {
        if (wide) try e.byte(0x66);
        try e.emit(&.{ 0x0f, 0x2e, if (upper) 0xc8 else 0xc1 });
    }
}

/// A failed ordered comparison also catches NaN. Slow conversions handle
/// the fractional boundary below the lower limit and the exceptional
/// saturation and trap rules using the original input bits.
pub fn truncateFloat(e: *Emit, op: u16, slot: u32, pc: u32) E!void {
    const kind = ops.num(op);
    const wide = kind.input == .f64;
    const to64 = kind.output == .i64;
    const unsigned = op & 1 != 0;
    try e.floatLoad(0, .at(slot), wide);
    if (!arm or op < 0x100) {
        const hi: f64 = if (to64)
            (if (unsigned and arm) 0x1p64 else 0x1p63)
        else
            (if (unsigned) 0x1p32 else 0x1p31);
        try e.fpLimit(wide, if (unsigned) 0 else -hi, false);
        try e.require(.ordered_ge, pc);
        try e.fpLimit(wide, hi, true);
        try e.require(.ordered_gt, pc);
    }
    if (arm) {
        var code: u32 = 0x1e380003;
        if (wide) code |= 0x00400000;
        if (unsigned) code |= 0x10000;
        if (to64) code |= 0x80000000;
        try e.word(code);
    } else {
        // Unsigned i32 results fit the 64-bit signed instruction. The
        // upper half of u64 goes through the checked scalar path.
        try e.byte(if (wide) 0xf2 else 0xf3);
        if (unsigned or to64) try e.byte(0x48);
        try e.emit(&.{ 0x0f, 0x2c, 0xc0 });
    }
    try e.store(slot);
}
