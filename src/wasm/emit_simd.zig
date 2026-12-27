//! Native SIMD128 regions. Vector inputs occupy consecutive 16-byte
//! slots. The first input is also the destination. v0-v5 and xmm0-xmm5
//! are caller-saved. All accesses to linear memory come through the
//! scalar emitter's 64-bit bounds check.
const w = @import("types.zig");
const ops = @import("ops.zig");
const Emit = @import("emit.zig");
const E = Emit.E;
const arm = @import("builtin").cpu.arch == .aarch64;
const Raw = w.Raw;

fn load(e: *Emit, reg: u8, slot: u32) E!void {
    if (arm) try e.word(0x3dc00000 | (slot << 10) | reg) else {
        try e.emit(&.{ 0xf3, 0x0f, 0x6f, 0x87 | (reg << 3) });
        try e.word(slot * 16);
    }
}
fn sse(e: *Emit, op: u16, dest: u8, src: u8) E!void {
    try e.emit(&.{ 0x66, 0x0f });
    if (op > 0xff) try e.byte(@intCast(op >> 8));
    try e.emit(&.{ @truncate(op), 0xc0 | (dest << 3) | src });
}
fn copy(e: *Emit, dest: u8, src: u8) E!void {
    try e.emit(&.{ 0x0f, 0x28, 0xc0 | (dest << 3) | src });
}
pub fn constant(e: *Emit, reg: u8, bits: Raw) E!void {
    try e.load(0, .{ .constant = @truncate(bits) }, true);
    try e.load(1, .{ .constant = @truncate(bits >> 64) }, true);
    if (arm) {
        try e.word(0x9e670060 | @as(u32, reg));
        try e.word(0x4e181c80 | @as(u32, reg));
    } else {
        try e.emit(&.{ 0x66, 0x48, 0x0f, 0x6e, 0xc0 | (reg << 3), 0x66, 0x48, 0x0f, 0x6e, 0xe9 });
        try sse(e, 0x6c, reg, 5);
    }
}
fn broadcast(e: *Emit, size: u32) E!void {
    if (arm) return e.word(0x4e000400 | (size << 16));
    if (size == 1) try sse(e, 0x60, 0, 0);
    if (size <= 2) try sse(e, 0x61, 0, 0);
    if (size <= 4) try e.emit(&.{ 0x66, 0x0f, 0x70, 0xc0, 0 }) else try sse(e, 0x6c, 0, 0);
}
fn extend(e: *Emit, width: u32, high: bool, signed: bool) E!void {
    if (arm) {
        var code: u32 = 0x0f00a400 | (width << 19);
        if (high) code |= 0x40000000;
        if (!signed) code |= 0x20000000;
        return e.word(code);
    }
    const k = @ctz(width);
    try sse(e, 0xef, 2, 2);
    if (signed) try sse(e, 0x64 + @as(u16, k), 2, 0);
    try sse(e, @as(u16, if (high) 0x68 else 0x60) + k, 0, 2);
}
fn armLane(size: u32, lane: u32) u32 {
    return (size * (2 * lane + 1)) << 16;
}
fn x86Narrow(e: *Emit, size: u32, store: bool, memory: bool, offset: u32) E!void {
    // Only the selected bytes of ecx/rcx are significant.
    if (size == 2) try e.byte(0x66);
    if (size == 8) try e.byte(0x48);
    const op: u8 = if (store) 0x88 else 0x8a;
    try e.byte(if (size == 1) op else op + 1);
    if (memory) try e.emit(&.{ 0x8c, 0x06 }) else try e.byte(0x8f);
    try e.word(offset);
}
pub fn access(e: *Emit, it: w.Inst, first: u32, writing: bool) E!void {
    const op = it.op - w.vector;
    const size: u32 = ops.width(it.op);
    const displacement: u32 = @intCast(it.imm);
    const lane_access = op >= 0x54 and op <= 0x5b;
    if (arm) {
        try e.word(0x8b030023);
        if (lane_access) {
            try load(e, 0, first + 1);
            const lane = armLane(size, it.b);
            const code: u32 = @as(u32, @ctz(size)) << 30;
            if (writing) {
                try e.word(@as(u32, if (size == 8) 0x4e003c04 else 0x0e003c04) | lane);
                return e.word(code | 0x39000064);
            }
            try e.word(code | 0x39400064);
            try e.word(lane | 0x4e001c80);
        } else if (writing) {
            try load(e, 0, first + 1);
            return e.word(0x3d800060);
        } else if (op == 0) {
            try e.word(0x3dc00060);
        } else if (op >= 7 and op <= 10) {
            try e.word(0x4d40c060 | (@as(u32, op - 7) << 10));
        } else try e.word(if (size == 4) 0xbd400060 else 0xfd400060);
    } else if (lane_access) {
        const src = (first + 1) * 16 + size * it.b;
        if (writing) {
            try x86Narrow(e, size, false, false, src);
            return x86Narrow(e, size, true, true, displacement);
        }
        try e.move(first, .at(first + 1));
        try x86Narrow(e, size, false, true, displacement);
        return x86Narrow(e, size, true, false, first * 16 + size * it.b);
    } else if (writing) {
        try load(e, 0, first + 1);
        try e.emit(&.{ 0xf3, 0x0f, 0x7f, 0x84, 0x06 });
        return e.word(displacement);
    } else {
        if (size == 16 or size == 8) {
            try e.emit(&.{ 0xf3, 0x0f, if (size == 16) 0x6f else 0x7e, 0x84, 0x06 });
        } else if (size == 4) {
            try e.emit(&.{ 0x66, 0x0f, 0x6e, 0x84, 0x06 });
        } else try e.emit(&.{ 0x0f, if (size == 1) 0xb6 else 0xb7, 0x84, 0x06 });
        try e.word(displacement);
        if (size < 4) try e.emit(&.{ 0x66, 0x0f, 0x6e, 0xc0 });
        if (op >= 7 and op <= 10) try broadcast(e, size);
    }
    if (op >= 1 and op <= 6) try extend(e, @as(u32, 1) << @intCast((op - 1) / 2), false, op & 1 != 0);
    try e.storeVector(first);
}

fn laneAccess(e: *Emit, it: w.Inst, spec: ops.Vec, first: u32) E!void {
    const size: u32 = 16 / spec.lanes;
    const signed = it.op == 0x215 or it.op == 0x218;
    const offset = first * 16 + size * it.a;
    if (arm) {
        const lane = armLane(size, it.a);
        try load(e, 0, first);
        if (spec.n == 2) {
            try load(e, 1, first + 1);
            try e.word(0x6e000420 | lane);
            return e.storeVector(first);
        }
        const code: u32 = if (signed) 0x0e002c03 else if (size == 8) 0x4e003c03 else 0x0e003c03;
        try e.word(code | lane);
    } else {
        if (spec.n == 2) {
            try e.load(1, .at(first + 1), size == 8);
            return x86Narrow(e, size, true, false, offset);
        }
        if (size == 8) try e.byte(0x48);
        if (size < 4) try e.emit(&.{ 0x0f, @as(u8, if (signed) 0xbe else 0xb6) + @as(u8, @intCast(size - 1)) }) else try e.byte(0x8b);
        try e.byte(0x87);
        try e.word(offset);
    }
    try e.store(first);
}

fn invert(e: *Emit) E!void {
    if (arm) return e.word(0x6e205800);
    try sse(e, 0x76, 2, 2);
    try sse(e, 0xef, 0, 2);
}
fn shuffle(e: *Emit, indices: Raw) E!void {
    if (arm) {
        try constant(e, 2, indices);
        return e.word(0x4e022000);
    }
    var lo: [16]u8 = @bitCast(indices);
    var hi = lo;
    for (&lo, &hi) |*a, *b| {
        a.* = if (a.* < 16) a.* else 0x80;
        b.* = if (b.* >= 16) b.* - 16 else 0x80;
    }
    try constant(e, 2, @bitCast(lo));
    try sse(e, 0x3800, 0, 2);
    try constant(e, 2, @bitCast(hi));
    try sse(e, 0x3800, 1, 2);
    try sse(e, 0xeb, 0, 1);
}
fn bitwise(e: *Emit, op: u16) E!void {
    if (arm) return e.word(switch (op) {
        0x0e, 0x100 => 0x4e010000,
        0x4d => 0x6e205800,
        0x4e => 0x4e211c00,
        0x4f => 0x4e611c00,
        0x50 => 0x4ea11c00,
        0x51 => 0x6e211c00,
        0x52, 0x109...0x10c => 0x6ee21c20,
        else => unreachable,
    });
    switch (op) {
        0x0e, 0x100 => {
            // Saturating +112 sets the high bit of every out-of-range
            // index. PSHUFB zeros exactly those output bytes.
            try constant(e, 2, 0x70707070707070707070707070707070);
            try sse(e, 0xdc, 1, 2);
            try sse(e, 0x3800, 0, 1);
        },
        0x4d => try invert(e),
        0x4e => try sse(e, 0xdb, 0, 1),
        0x4f => {
            try sse(e, 0xdf, 1, 0);
            try copy(e, 0, 1);
        },
        0x50 => try sse(e, 0xeb, 0, 1),
        0x51 => try sse(e, 0xef, 0, 1),
        0x52, 0x109...0x10c => {
            try sse(e, 0xdb, 0, 2);
            try sse(e, 0xdf, 2, 1);
            try sse(e, 0xeb, 0, 2);
        },
        else => unreachable,
    }
}
fn truth(e: *Emit, op: u16) E!void {
    const any = op == 0x53;
    const k: u32 = if (any) 0 else (op - 0x63) / 32;
    if (arm) {
        if (!any) try e.word(0x4e209800 | (k << 22));
        try e.word(0x6e30a800);
        try e.word(0x0e013c03);
        try e.word(0x7100007f);
        try e.word(if (any) 0x1a9f07e3 else 0x1a9f17e3);
    } else {
        try sse(e, 0xef, 1, 1);
        try sse(e, ([_]u16{ 0x74, 0x75, 0x76, 0x3829 })[k], 0, 1);
        try sse(e, 0xd7, 0, 0);
        if (any) try e.emit(&.{ 0x3d, 0xff, 0xff, 0, 0 }) else try e.emit(&.{ 0x85, 0xc0 });
        try e.emit(&.{ 0x0f, if (any) 0x95 else 0x94, 0xc0, 0x0f, 0xb6, 0xc0 });
    }
}
fn opposite(code: u32) u32 {
    return (code & ~@as(u32, 0x1f03e0)) | ((code & 0x1f0000) >> 11) | ((code & 0x3e0) << 11);
}
fn cmpInt(e: *Emit, op: u16) E!void {
    const wide = op >= 0xd6;
    const k: u32 = if (wide) 3 else (op - 0x23) / 10;
    const pred = if (wide) ([_]u16{ 0, 1, 2, 4, 6, 8 })[op - 0xd6] else (op - 0x23) % 10;
    if (arm) {
        const code: u32 = switch (pred) {
            0, 1 => 0x6e218c00,
            2, 4 => 0x4e213400,
            3, 5 => 0x6e213400,
            6, 8 => 0x4e213c00,
            7, 9 => 0x6e213c00,
            else => unreachable,
        };
        const flip = pred == 2 or pred == 3 or pred == 6 or pred == 7;
        try e.word((if (flip) opposite(code) else code) | (k << 22));
        if (pred == 1) try invert(e);
        return;
    }
    if (pred <= 1) {
        try sse(e, ([_]u16{ 0x74, 0x75, 0x76, 0x3829 })[k], 0, 1);
        if (pred == 1) try invert(e);
        return;
    }
    if (pred & 1 != 0) {
        // Bias each unsigned lane before the signed PCMPGT.
        try constant(e, 2, ([_]Raw{ 0x80808080808080808080808080808080, 0x80008000800080008000800080008000, 0x80000000800000008000000080000000 })[k]);
        try sse(e, 0xef, 0, 2);
        try sse(e, 0xef, 1, 2);
    }
    const flip = pred <= 3 or pred >= 8;
    try sse(e, ([_]u16{ 0x64, 0x65, 0x66, 0x3837 })[k], @intFromBool(flip), @intFromBool(!flip));
    if (flip) try copy(e, 0, 1);
    if (pred >= 6) try invert(e);
}
fn cmpFloat(e: *Emit, op: u16) E!void {
    const wide = op >= 0x47;
    const pred = op - @as(u16, if (wide) 0x47 else 0x41);
    if (arm) {
        const code: u32 = switch (pred) {
            0, 1 => 0x4e21e400,
            2, 3 => 0x6ea1e400,
            4, 5 => 0x6e21e400,
            else => unreachable,
        };
        const flip = pred == 2 or pred == 4;
        try e.word((if (flip) opposite(code) else code) | @as(u32, if (wide) 0x00400000 else 0));
        if (pred == 1) try invert(e);
    } else {
        const flip = pred == 3 or pred == 5;
        if (wide) try e.byte(0x66);
        try e.emit(&.{ 0x0f, 0xc2, if (flip) 0xc8 else 0xc1, ([_]u8{ 0, 4, 1, 1, 2, 2 })[pred] });
        if (flip) try copy(e, 0, 1);
    }
}
fn integer(e: *Emit, op: u16) E!bool {
    const k: u32 = (op - 0x60) / 32;
    const kind = (op - 0x60) % 32;
    if (arm) {
        const code: u32 = switch (kind) {
            0 => 0x4e20b800,
            1 => 0x6e20b800,
            2 => 0x4e205800,
            14 => 0x4e218400,
            15 => 0x4e210c00,
            16 => 0x6e210c00,
            17 => 0x6e218400,
            18 => 0x4e212c00,
            19 => 0x6e212c00,
            21 => if (k == 3) return false else 0x4e219c00,
            22 => 0x4e216c00,
            23 => 0x6e216c00,
            24 => 0x4e216400,
            25 => 0x6e216400,
            27 => 0x6e211400,
            else => return false,
        };
        try e.word(code | (k << 22));
        return true;
    }
    if (kind == 0 and k == 3) {
        try copy(e, 1, 0);
        try shiftImmediate(e, 1, 2, 4, 31);
        try e.emit(&.{ 0x66, 0x0f, 0x70, 0xc9, 0xf5 });
        try sse(e, 0xef, 0, 1);
        try sse(e, 0xfb, 0, 1);
        return true;
    }
    const code: u16 = switch (kind) {
        0 => if (Emit.ssse3 and k != 3) 0x381c + @as(u16, @intCast(k)) else return false,
        1 => {
            try sse(e, 0xef, 1, 1);
            try sse(e, ([_]u16{ 0xf8, 0xf9, 0xfa, 0xfb })[k], 1, 0);
            try copy(e, 0, 1);
            return true;
        },
        14 => ([_]u16{ 0xfc, 0xfd, 0xfe, 0xd4 })[k],
        15 => if (k == 0) 0xec else 0xed,
        16 => if (k == 0) 0xdc else 0xdd,
        17 => ([_]u16{ 0xf8, 0xf9, 0xfa, 0xfb })[k],
        18 => if (k == 0) 0xe8 else 0xe9,
        19 => if (k == 0) 0xd8 else 0xd9,
        21 => if (k == 1) 0xd5 else if (k == 2) 0x3840 else return false,
        22 => ([_]u16{ 0x3838, 0xea, 0x3839 })[k],
        23 => ([_]u16{ 0xda, 0x383a, 0x383b })[k],
        24 => ([_]u16{ 0x383c, 0xee, 0x383d })[k],
        25 => ([_]u16{ 0xde, 0x383e, 0x383f })[k],
        27 => if (k == 0) 0xe0 else 0xe3,
        else => return false,
    };
    if (code >= 0x3838 and !Emit.sse41) return false;
    try sse(e, code, 0, if (kind == 0) 0 else 1);
    return true;
}

pub fn vector(e: *Emit, m: *w.Module, it: w.Inst, sp: u32) E!bool {
    const spec = ops.vector(it.op).?;
    const op = it.op - w.vector;
    const first = sp - spec.n;
    if (spec.lanes != 0) {
        try laneAccess(e, it, spec, first);
        return true;
    }
    if (!arm) {
        if (!Emit.ssse3 and (op == 0x0d or op == 0x0e or op == 0x100)) return false;
        if (!Emit.sse41 and (op == 0xc3 or op == 0xd6 or op == 0xd7)) return false;
        if (!Emit.sse42 and op >= 0xd8 and op <= 0xdb) return false;
    }
    const start = e.bytes.items.len;
    for (0..spec.n) |j| try load(e, @intCast(j), first + @as(u32, @intCast(j)));
    if (!try operation(e, m, it, first)) {
        e.bytes.items.len = start;
        return false;
    }
    switch (op) {
        0x53, 0x63, 0x83, 0xa3, 0xc3, 0x64, 0x84, 0xa4, 0xc4 => try e.store(first),
        else => try e.storeVector(first),
    }
    return true;
}
fn operation(e: *Emit, m: *w.Module, it: w.Inst, first: u32) E!bool {
    const op = it.op - w.vector;
    switch (op) {
        0x0c => try constant(e, 0, m.vectors.items[it.a]),
        0x0d => try shuffle(e, m.vectors.items[it.a]),
        0x0f...0x14 => try broadcast(e, ([_]u32{ 1, 2, 4, 8, 4, 8 })[op - 0x0f]),
        0x23...0x40, 0xd6...0xdb => try cmpInt(e, op),
        0x41...0x4c => try cmpFloat(e, op),
        0x0e, 0x100, 0x4d...0x52, 0x109...0x10c => try bitwise(e, op),
        0x53, 0x63, 0x83, 0xa3, 0xc3 => try truth(e, op),
        0x64, 0x84, 0xa4, 0xc4 => try bitmask(e, op),
        0x6b...0x6d, 0x8b...0x8d, 0xab...0xad, 0xcb...0xcd => try shift(e, op, first),
        0x67...0x6a, 0x74, 0x75, 0x7a, 0x94, 0xe0...0xf7, 0x105...0x108, 0x10d...0x110 => return floats(e, op),
        0x87...0x8a, 0xa7...0xaa, 0xc7...0xca => {
            const index = op - 0x87;
            try extend(e, @as(u32, 1) << @intCast(index / 32), index & 1 != 0, index & 2 == 0);
        },
        0x5e, 0x5f, 0xf8...0xff, 0x101...0x104 => try convert(e, op),
        0x62 => try byteCount(e),
        0x65, 0x66, 0x85, 0x86 => return narrow(e, op),
        0x7c...0x7f => try pairwise(e, op),
        0x82, 0x111 => return q15(e),
        0x9c...0x9f, 0xbc...0xbf, 0xdc...0xdf => return extMultiply(e, op),
        0xba, 0x112, 0x113 => try dot(e, op),
        0xd5 => try multiply64(e),
        0x60, 0x61, 0x6e...0x73, 0x76...0x79, 0x7b, 0x80, 0x81, 0x8e...0x93, 0x95...0x99, 0x9b, 0xa0, 0xa1, 0xae, 0xb1, 0xb5...0xb9, 0xc0, 0xc1, 0xce, 0xd1 => return integer(e, op),
        else => return false,
    }
    return true;
}
fn floats(e: *Emit, op: u16) E!bool {
    const wide = switch (op) {
        0x67...0x6a, 0xe0...0xeb, 0x105, 0x106, 0x10d, 0x10e => false,
        else => true,
    };
    const pred = switch (op) {
        0x67...0x6a => op - 0x67 + 12,
        0x74, 0x75 => op - 0x74 + 12,
        0x7a => 14,
        0x94 => 15,
        0xe0...0xeb => op - 0xe0,
        0xec...0xf7 => op - 0xec,
        0x105...0x108 => 16 + (op - 0x105) % 2,
        0x10d...0x110 => 8 + (op - 0x10d) % 2,
        else => unreachable,
    };
    if (arm) {
        const code: u32 = switch (pred) {
            0 => 0x4ea0f800,
            1 => 0x6ea0f800,
            3 => 0x6ea1f800,
            4 => 0x4e21d400,
            5 => 0x4ea1d400,
            6 => 0x6e21dc00,
            7 => 0x6e21fc00,
            8 => 0x4ea1f400,
            9 => 0x4e21f400,
            10 => 0x6ea1e402,
            11 => opposite(0x6ea1e402),
            12 => 0x4ea18800,
            13 => 0x4e219800,
            14 => 0x4ea19800,
            15 => 0x4e218800,
            16 => 0x4e21cc02,
            17 => 0x4ea1cc02,
            else => unreachable,
        };
        try e.word(code | @as(u32, if (wide) 0x00400000 else 0));
        if (pred == 10 or pred == 11) try e.word(0x6ea21c20);
        if (pred >= 16) try e.word(0x4ea21c40);
    } else switch (pred) {
        0, 1 => {
            const sign: Raw = if (wide) 0x80000000000000008000000000000000 else 0x80000000800000008000000080000000;
            try constant(e, 1, if (pred == 0) ~sign else sign);
            try sse(e, if (pred == 0) 0xdb else 0xef, 0, 1);
        },
        3...7 => {
            if (wide) try e.byte(0x66);
            try e.emit(&.{ 0x0f, ([_]u8{ 0x51, 0x58, 0x5c, 0x59, 0x5e })[pred - 3], if (pred == 3) 0xc0 else 0xc1 });
        },
        8, 9 => try e.sseMinMax(wide, pred == 9),
        10, 11 => {
            // PMIN/PMAX choose lhs on unordered inputs and ties. SSE
            // chooses its second operand, so use the reverse order.
            if (wide) try e.byte(0x66);
            try e.emit(&.{ 0x0f, if (pred == 10) 0x5d else 0x5f, 0xc8 });
            try copy(e, 0, 1);
        },
        12...15 => {
            if (!Emit.sse41) return false;
            try e.emit(&.{ 0x66, 0x0f, 0x3a, if (wide) 9 else 8, 0xc0, ([_]u8{ 2, 1, 3, 0 })[pred - 12] });
        },
        16, 17 => {
            // Relaxed madd permits separate rounded operations.
            if (wide) try e.byte(0x66);
            try e.emit(&.{ 0x0f, 0x59, 0xc1 });
            if (wide) try e.byte(0x66);
            try e.emit(&.{ 0x0f, if (pred == 16) 0x58 else 0x5c, 0xd0 });
            try copy(e, 0, 2);
        },
        else => unreachable,
    }
    return true;
}
// Instructions that can be part of scalar SSA blocks. Keep the active
// vector registers outside v0..v5 / xmm0..xmm5, the fixed temporaries of
// the general SIMD emitter.
pub fn registerOp(code: u16) bool {
    if (code < w.vector) return false;
    return switch (code - w.vector) {
        0x0c, 0x0f...0x14, 0x4d...0x51, 0x6b...0x73, 0x8b...0x93, 0x95, 0xab...0xae, 0xb1, 0xcb...0xce, 0xd1, 0xe4...0xe7, 0xf0...0xf3 => true,
        0xb5 => arm or Emit.sse41,
        else => false,
    };
}

pub fn splat(op: u16, bits: u64) Raw {
    return switch (op) {
        0x0f => @bitCast(@as(@Vector(16, u8), @splat(@truncate(bits)))),
        0x10 => @bitCast(@as(@Vector(8, u16), @splat(@truncate(bits)))),
        0x11, 0x13 => @bitCast(@as(@Vector(4, u32), @splat(@truncate(bits)))),
        0x12, 0x14 => @bitCast(@as(@Vector(2, u64), @splat(bits))),
        else => unreachable,
    };
}

fn registerBinary(e: *Emit, op: u16, dst: u8, left: u8, right: u8) E!bool {
    if (arm) {
        const code: u32 = switch (op) {
            0x4e => 0x4e201c00,
            0x4f => 0x4e601c00,
            0x50 => 0x4ea01c00,
            0x51 => 0x6e201c00,
            0x6e, 0x8e, 0xae, 0xce => 0x4e208400 | (@as(u32, (op - 0x6e) / 32) << 22),
            0x71, 0x91, 0xb1, 0xd1 => 0x6e208400 | (@as(u32, (op - 0x71) / 32) << 22),
            0x95, 0xb5 => 0x4e209c00 | (@as(u32, (op - 0x75) / 32) << 22),
            0xe4...0xe7, 0xf0...0xf3 => ([_]u32{ 0x4e20d400, 0x4ea0d400, 0x6e20dc00, 0x6e20fc00 })[op & 3] | @as(u32, if (op >= 0xf0) 0x00400000 else 0),
            else => return false,
        };
        try e.word(code | (@as(u32, right) << 16) | (@as(u32, left) << 5) | dst);
        return true;
    }
    const opcode: u16 = switch (op) {
        0x4e => 0xdb,
        0x50 => 0xeb,
        0x51 => 0xef,
        0x6e, 0x8e, 0xae, 0xce => ([_]u16{ 0xfc, 0xfd, 0xfe, 0xd4 })[(op - 0x6e) / 32],
        0x71, 0x91, 0xb1, 0xd1 => ([_]u16{ 0xf8, 0xf9, 0xfa, 0xfb })[(op - 0x71) / 32],
        0x95 => 0xd5,
        0xb5 => 0x3840,
        0xe4...0xe7, 0xf0...0xf3 => ([_]u16{ 0x58, 0x5c, 0x59, 0x5e })[op & 3],
        else => return false,
    };
    const prefix: u8 = @intFromBool(op < 0xe4 or op > 0xe7);
    const modrm = 0xc0 | ((dst & 7) << 3) | (right & 7);
    if (@import("std").Target.x86.featureSetHas(@import("builtin").cpu.features, .avx)) {
        // VEX.128 takes independent source and destination registers. The
        // high bits naming the registers are inverted in the prefix.
        const map: u8 = if (opcode > 255) 2 else 1;
        const extensions = 0x40 | ((~dst & 8) << 4) | ((~right & 8) << 2);
        try e.emit(&.{ 0xc4, extensions | map, ((~left & 15) << 3) | prefix, @truncate(opcode), modrm });
    } else {
        if (dst == right and dst != left) return false;
        try e.loadVector(dst, .{ .fp = left });
        if (prefix != 0) try e.byte(0x66);
        const rex = 0x40 | ((dst >> 3) << 2) | (right >> 3);
        if (rex != 0x40) try e.byte(rex);
        try e.byte(0x0f);
        if (opcode > 255) try e.byte(0x38);
        try e.emit(&.{ @truncate(opcode), modrm });
    }
    return true;
}

fn shiftConstant(e: *Emit, op: u16, value: u64, dst: u8, src: u8) E!bool {
    const k: u8 = @intCast((op - 0x6b) / 32);
    const mode = (op - 0x6b) % 32;
    const bits = @as(u32, 8) << @intCast(k);
    const count: u32 = @intCast(value & (bits - 1));
    if (count == 0) {
        try e.loadVector(dst, .{ .fp = src });
        return true;
    }
    if (arm) {
        const code = ([_]u32{ 0x4f005400, 0x4f000400, 0x6f000400 })[mode];
        const imm = if (mode == 0) bits + count else 2 * bits - count;
        try e.word(code | (imm << 16) | (@as(u32, src) << 5) | dst);
    } else {
        if (k == 0 or (k == 3 and mode == 1)) return false;
        try e.loadVector(dst, .{ .fp = src });
        const ext = ([_]u8{ 6, 4, 2 })[mode];
        try e.byte(0x66);
        if (dst >= 8) try e.byte(0x41);
        try e.emit(&.{ 0x0f, 0x70 + k, 0xc0 | (ext << 3) | (dst & 7), @intCast(count) });
    }
    return true;
}

pub fn registerCompute(e: *Emit, code: u16, dst: Emit.Source, x: Emit.Source, y: Emit.Source) E!void {
    const op = code - w.vector;
    if (dst == .fp and x == .fp) {
        if (y == .fp and try registerBinary(e, op, dst.fp, x.fp, y.fp)) return;
        if (y == .constant) switch (op) {
            0x6b...0x6d, 0x8b...0x8d, 0xab...0xad, 0xcb...0xcd => if (try shiftConstant(e, op, y.constant, dst.fp, x.fp)) return,
            else => {},
        };
    }
    if (op >= 0x0f and op <= 0x14) {
        const size = ([_]u32{ 1, 2, 4, 8, 4, 8 })[op - 0x0f];
        try e.floatLoad(0, x, size == 8);
        try broadcast(e, size);
    } else {
        try e.loadVector(0, x);
        switch (op) {
            0x6b...0x6d, 0x8b...0x8d, 0xab...0xad, 0xcb...0xcd => {
                if (y != .constant or !try shiftConstant(e, op, y.constant, 0, 0)) try shiftBy(e, op, y);
            },
            0x4d => try bitwise(e, op),
            else => {
                try e.loadVector(1, y);
                switch (op) {
                    0x4e...0x51 => try bitwise(e, op),
                    0xe4...0xe7, 0xf0...0xf3 => if (!try floats(e, op)) unreachable,
                    else => if (!try integer(e, op)) unreachable,
                }
            },
        }
    }
    if (dst == .slot) try e.storeVector(dst.slot) else try e.loadVector(dst.fp, .{ .fp = 0 });
}

fn shift(e: *Emit, op: u16, first: u32) E!void {
    return shiftBy(e, op, .at(first + 1));
}
fn shiftBy(e: *Emit, op: u16, count: Emit.Source) E!void {
    const k: u32 = (op - 0x6b) / 32;
    const mode = (op - 0x6b) % 32;
    const bytes = @as(u32, 1) << @intCast(k);
    try e.load(0, count, false);
    if (arm) {
        try e.word(0x12000063 | ((2 + k) << 10));
        if (mode != 0) try e.word(0x4b0303e3);
        try e.word(0x4e000c61 | (bytes << 16));
        try e.word(@as(u32, if (mode == 2) 0x6e214400 else 0x4e214400) | (k << 22));
        return;
    }
    try e.emit(&.{ 0x83, 0xe0, @intCast(bytes * 8 - 1), 0x66, 0x0f, 0x6e, 0xc8 });
    if (k == 0) {
        // Unpack to words. Mask overflow from a left shift before
        // packing so the byte result wraps instead of saturating.
        try copy(e, 3, 0);
        try sse(e, 0xef, 2, 2);
        if (mode == 1) try sse(e, 0x64, 2, 0);
        try sse(e, 0x60, 0, 2);
        try sse(e, 0x68, 3, 2);
        const code = ([_]u16{ 0xf1, 0xe1, 0xd1 })[mode];
        try sse(e, code, 0, 1);
        try sse(e, code, 3, 1);
        if (mode == 0) {
            try constant(e, 2, 0x00ff00ff00ff00ff00ff00ff00ff00ff);
            try sse(e, 0xdb, 0, 2);
            try sse(e, 0xdb, 3, 2);
        }
        try sse(e, if (mode == 1) 0x63 else 0x67, 0, 3);
    } else if (k == 3 and mode == 1) {
        try constant(e, 2, 0x80000000000000008000000000000000);
        try sse(e, 0xef, 0, 2);
        try sse(e, 0xd3, 0, 1);
        try sse(e, 0xd3, 2, 1);
        try sse(e, 0xfb, 0, 2);
    } else {
        const code = ([_]u16{ 0xf0, 0xe0, 0xd0 })[mode] + @as(u16, @intCast(k));
        try sse(e, code, 0, 1);
    }
}
fn bitmask(e: *Emit, op: u16) E!void {
    const k: u32 = (op - 0x64) / 32;
    if (arm) {
        const bits = @as(u32, 8) << @intCast(k);
        try e.word(0x4f000400 | ((bits + 1) << 16));
        try constant(e, 1, ([_]Raw{
            0x80402010080402018040201008040201, 0x00800040002000100008000400020001,
            0x00000008000000040000000200000001, 0x00000000000000020000000000000001,
        })[k]);
        try e.word(0x4e211c00);
        if (k == 0) {
            try e.word(0x6e004002);
            try e.word(0x0e31b842);
            try e.word(0x0e31b800);
            try e.word(0x0e013c03);
            try e.word(0x0e013c44);
            try e.word(0x2a042063);
        } else {
            try e.word(([_]u32{ 0, 0x4e71b800, 0x4eb1b800, 0x5ef1b800 })[k]);
            try e.word(0x0e043c03);
        }
    } else {
        if (k < 2) {
            if (k == 1) try sse(e, 0x63, 0, 0);
            try sse(e, 0xd7, 0, 0);
            if (k == 1) try e.emit(&.{ 0x0f, 0xb6, 0xc0 });
        } else {
            if (k == 3) try e.byte(0x66);
            try e.emit(&.{ 0x0f, 0x50, 0xc0 });
        }
    }
}

fn shiftImmediate(e: *Emit, reg: u8, size: u8, op: u8, n: u8) E!void {
    try sse(e, 0x70 + @as(u16, size), op, reg);
    try e.byte(n);
}
fn multiply64(e: *Emit) E!void {
    // Discard the high-high product. Only the low 32 bits of each
    // cross product contribute to the result modulo 2^64.
    if (arm) {
        try e.word(0x4ea00802); // rev64
        try e.word(0x4ea19c42); // mul
        try e.word(0x4ea2bc42); // addp
        try e.word(0x2ea13842); // shll
        try e.word(0x4e801800); // uzp1
        try e.word(0x4e811821);
        try e.word(0x2ea18002); // umlal
        return e.word(0x4ea21c40);
    }
    try copy(e, 2, 0);
    try copy(e, 3, 1);
    try shiftImmediate(e, 2, 3, 2, 32);
    try shiftImmediate(e, 3, 3, 2, 32);
    try sse(e, 0xf4, 2, 1);
    try sse(e, 0xf4, 3, 0);
    try sse(e, 0xd4, 2, 3);
    try shiftImmediate(e, 2, 3, 6, 32);
    try sse(e, 0xf4, 0, 1);
    try sse(e, 0xd4, 0, 2);
}
fn byteCount(e: *Emit) E!void {
    if (arm) return e.word(0x4e205800);
    // Count bits in 2-, 4-, then 8-bit groups using only SSE2.
    try copy(e, 1, 0);
    try shiftImmediate(e, 1, 1, 2, 1);
    try constant(e, 2, 0x55555555555555555555555555555555);
    try sse(e, 0xdb, 1, 2);
    try sse(e, 0xf8, 0, 1);
    try copy(e, 1, 0);
    try shiftImmediate(e, 1, 1, 2, 2);
    try constant(e, 2, 0x33333333333333333333333333333333);
    try sse(e, 0xdb, 0, 2);
    try sse(e, 0xdb, 1, 2);
    try sse(e, 0xfc, 0, 1);
    try copy(e, 1, 0);
    try shiftImmediate(e, 1, 1, 2, 4);
    try sse(e, 0xfc, 0, 1);
    try constant(e, 2, 0x0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f);
    try sse(e, 0xdb, 0, 2);
}
fn narrow(e: *Emit, op: u16) E!bool {
    const bytes = op <= 0x66;
    const signed = op & 1 != 0;
    if (arm) {
        const code: u32 = @as(u32, if (signed) 0x0e214800 else 0x2e212800) | @as(u32, if (bytes) 0 else 0x400000);
        try e.word(code);
        try e.word(code | 0x40000020);
    } else {
        if (!bytes and !signed and !Emit.sse41) return false;
        const code: u16 = if (bytes) (if (signed) 0x63 else 0x67) else if (signed) 0x6b else 0x382b;
        try sse(e, code, 0, 1);
    }
    return true;
}
fn pairwise(e: *Emit, op: u16) E!void {
    const bytes = op < 0x7e;
    const signed = op & 1 == 0;
    if (arm) {
        const code: u32 = if (signed) 0x4e202800 else 0x6e202800;
        return e.word(code | @as(u32, if (bytes) 0 else 0x00400000));
    }
    const bits: u8 = if (bytes) 8 else 16;
    const k: u8 = if (bytes) 1 else 2;
    const right: u8 = if (signed) 4 else 2;
    try copy(e, 1, 0);
    try shiftImmediate(e, 1, k, right, bits);
    try shiftImmediate(e, 0, k, 6, bits);
    try shiftImmediate(e, 0, k, right, bits);
    try sse(e, if (bytes) 0xfd else 0xfe, 0, 1);
}
fn q15(e: *Emit) E!bool {
    if (arm) {
        try e.word(0x6e61b400);
    } else {
        if (!Emit.ssse3) return false;
        try sse(e, 0x380b, 0, 1);
        // PMULHRSW wraps the exceptional product (-1)*(-1).
        try constant(e, 1, 0x80008000800080008000800080008000);
        try sse(e, 0x75, 1, 0);
        try sse(e, 0xef, 0, 1);
    }
    return true;
}
fn extMultiply(e: *Emit, op: u16) E!bool {
    const k: u32 = (op - 0x9c) / 32;
    const high = op & 1 != 0;
    const signed = op & 2 == 0;
    if (arm) {
        var code: u32 = 0x0e21c000 | (k << 22);
        if (high) code |= 0x40000000;
        if (!signed) code |= 0x20000000;
        try e.word(code);
    } else {
        if (!Emit.sse41 and (k == 1 or (k == 2 and signed))) return false;
        const size = @as(u32, 1) << @intCast(k);
        try extend(e, size, high, signed);
        try copy(e, 3, 0);
        try copy(e, 0, 1);
        try extend(e, size, high, signed);
        const mul: u16 = switch (k) {
            0 => 0xd5,
            1 => 0x3840,
            2 => if (signed) 0x3828 else 0xf4,
            else => unreachable,
        };
        try sse(e, mul, 0, 3);
    }
    return true;
}
fn dot(e: *Emit, op: u16) E!void {
    if (arm) {
        if (op == 0xba) {
            try e.word(0x4e61c002);
            try e.word(0x0e61c000);
            return e.word(0x4ea2bc00);
        }
        try e.word(0x4e21c003);
        try e.word(0x0e21c000);
        try e.word(0x4e63bc00);
        if (op == 0x113) {
            try e.word(0x4e606802);
            try e.word(0x4ea21c40);
        }
        return;
    }
    if (op == 0xba) return sse(e, 0xf5, 0, 1);
    // Sign extend both halves separately. Two byte products make one
    // signed word, then adjacent words form a dword in dot_add.
    try copy(e, 3, 0);
    try copy(e, 4, 1);
    try sse(e, 0xef, 5, 5);
    try sse(e, 0x64, 5, 0);
    try sse(e, 0x60, 0, 5);
    try sse(e, 0x68, 3, 5);
    try sse(e, 0xef, 5, 5);
    try sse(e, 0x64, 5, 1);
    try sse(e, 0x60, 1, 5);
    try sse(e, 0x68, 4, 5);
    try sse(e, 0xf5, 0, 1);
    try sse(e, 0xf5, 3, 4);
    inline for (.{ 0, 3 }) |i| {
        try shiftImmediate(e, i, 2, 6, 16);
        try shiftImmediate(e, i, 2, 4, 16);
    }
    try sse(e, 0x6b, 0, 3);
    if (op == 0x113) {
        try constant(e, 1, 0x00010001000100010001000100010001);
        try sse(e, 0xf5, 0, 1);
        try sse(e, 0xfe, 0, 2);
    }
}

fn packedFloat(e: *Emit, wide: bool, code: u8, dst: u8, src: u8) E!void {
    if (wide) try e.byte(0x66);
    try e.emit(&.{ 0x0f, code, 0xc0 | (dst << 3) | src });
}
fn repeatFloat(e: *Emit, reg: u8, wide: bool, x: f64) E!void {
    if (wide) {
        const lanes: [2]f64 = @splat(x);
        try constant(e, reg, @bitCast(lanes));
    } else {
        const lanes: [4]f32 = @splat(@floatCast(x));
        try constant(e, reg, @bitCast(lanes));
    }
}
fn x86Truncate(e: *Emit, wide: bool, uns: bool) E!void {
    try sse(e, 0xef, 1, 1);
    if (uns) {
        try packedFloat(e, wide, 0x5f, 0, 1); // negative values and NaNs to zero
    } else {
        try copy(e, 2, 0);
        try packedFloat(e, wide, 0xc2, 2, 0);
        try e.byte(7); // ordered
        try sse(e, 0xdb, 0, 2);
    }

    // CVTTPS2DQ and CVTTPD2DQ produce INT_MIN on overflow. Compare
    // against the first out-of-range value before narrowing the lanes.
    try repeatFloat(e, 2, wide, if (uns) 0x1p32 else 0x1p31);
    try packedFloat(e, wide, 0xc2, 2, 0);
    try e.byte(2);
    if (wide) try e.emit(&.{ 0x66, 0x0f, 0x70, 0xd2, 0x88, 0xf3, 0x0f, 0x7e, 0xd2 });
    const prefix: u8 = if (wide) 0x66 else 0xf3;
    const code: u8 = if (wide) 0xe6 else 0x5b;
    if (!uns) {
        try e.emit(&.{ prefix, 0x0f, code, 0xc0 });
        return sse(e, 0xef, 0, 2);
    }
    // INT_MIN is also the unsigned high bit. For the upper half,
    // add the remaining low bits obtained after subtracting 2^31.
    try repeatFloat(e, 3, wide, -0x1p31);
    try packedFloat(e, wide, 0x58, 3, 0);
    try packedFloat(e, wide, 0x5f, 3, 1);
    try e.emit(&.{ prefix, 0x0f, code, 0xc0, prefix, 0x0f, code, 0xdb });
    try sse(e, 0xfe, 0, 3);
    try sse(e, 0xeb, 0, 2);
}
fn convert(e: *Emit, opcode: u16) E!void {
    const op = if (opcode >= 0x101) ([_]u16{ 0xf8, 0xf9, 0xfc, 0xfd })[opcode - 0x101] else opcode;
    if (arm) {
        switch (op) {
            0x5e => try e.word(0x0e616800),
            0x5f => try e.word(0x0e617800),
            0xf8 => try e.word(0x4ea1b800),
            0xf9 => try e.word(0x6ea1b800),
            0xfa => try e.word(0x4e21d800),
            0xfb => try e.word(0x6e21d800),
            0xfc => {
                try e.word(0x4ee1b800);
                try e.word(0x0ea14800);
            },
            0xfd => {
                try e.word(0x6ee1b800);
                try e.word(0x2ea14800);
            },
            0xfe => {
                try e.word(0x0f20a400);
                try e.word(0x4e61d800);
            },
            0xff => {
                try e.word(0x2f20a400);
                try e.word(0x6e61d800);
            },
            else => unreachable,
        }
    } else switch (op) {
        0x5e => try sse(e, 0x5a, 0, 0),
        0x5f => try e.emit(&.{ 0x0f, 0x5a, 0xc0 }),
        0xf8, 0xf9, 0xfc, 0xfd => try x86Truncate(e, op >= 0xfc, op & 1 != 0),
        0xfa => try e.emit(&.{ 0x0f, 0x5b, 0xc0 }),
        0xfb => {
            // The two 16-bit halves are exact in binary32. The final
            // addition is the only operation that can round.
            try copy(e, 1, 0);
            try shiftImmediate(e, 1, 2, 2, 16);
            try shiftImmediate(e, 0, 2, 6, 16);
            try shiftImmediate(e, 0, 2, 2, 16);
            try e.emit(&.{ 0x0f, 0x5b, 0xc0, 0x0f, 0x5b, 0xc9 });
            try repeatFloat(e, 2, false, 65536);
            try e.emit(&.{ 0x0f, 0x59, 0xca, 0x0f, 0x58, 0xc1 });
        },
        0xfe => try e.emit(&.{ 0xf3, 0x0f, 0xe6, 0xc0 }),
        0xff => {
            try constant(e, 1, 0x8000000080000000);
            try sse(e, 0xef, 0, 1);
            try e.emit(&.{ 0xf3, 0x0f, 0xe6, 0xc0 });
            try repeatFloat(e, 1, true, 0x1p31);
            try sse(e, 0x58, 0, 1);
        },
        else => unreachable,
    }
}

fn sameFloats(comptime T: type, x: Raw, y: Raw) bool {
    const std = @import("std");
    const a: [128 / @bitSizeOf(T)]T = @bitCast(x);
    const b: @TypeOf(a) = @bitCast(y);
    for (a, b) |p, q| {
        const U = @Int(.unsigned, @bitSizeOf(T));
        if (@as(U, @bitCast(p)) == @as(U, @bitCast(q))) continue;
        if (!std.math.isNan(p) or !std.math.isNan(q)) return false;
    }
    return true;
}
fn equivalent(op: u16, x: Raw, y: Raw) bool {
    if (x == y) return true;
    return switch (op) {
        0x5e, 0x67...0x6a, 0xe3...0xe9, 0x105, 0x106, 0x10d, 0x10e => sameFloats(f32, x, y),
        0x5f, 0x74, 0x75, 0x7a, 0x94, 0xef...0xf5, 0x107, 0x108, 0x10f, 0x110 => sameFloats(f64, x, y),
        else => false,
    };
}
test "native SIMD operations agree with scalar lanes on arbitrary bits" {
    if (comptime !@import("../bytecode.zig").supported) return error.SkipZigTest;
    const std = @import("std");
    const Entry = *const fn ([*]Raw, [*]u8, usize) callconv(.c) u32;
    var m = w.Module{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .source = "" };
    defer m.arena.deinit();
    var prng = std.Random.DefaultPrng.init(0xca9134587);
    const rng = prng.random();
    const shuffle_indices = rng.int(Raw) & 0x1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f1f;
    try m.vectors.append(m.a(), shuffle_indices);
    var e = Emit{ .a = m.a() };
    const edges = [_]Raw{
        0,                                  ~@as(Raw, 0),                       0x80000000000000008000000080000000,
        0x7ff00000000000007fc00000ff800000, 0x7fff80007fff80007fff80007fff8000, 0x00000000000000010000000100000001,
    };
    for (0..0x114) |idx| {
        const op: u16 = @intCast(idx);
        const spec = ops.vector(op + w.vector) orelse continue;
        const it = w.Inst{ .op = op + w.vector, .sp = spec.n, .a = spec.lanes -| 1 };
        e.bytes.clearRetainingCapacity();
        try e.begin();
        if (!try vector(&e, &m, it, it.sp)) {
            // Baseline x86 builds can omit instructions that require an
            // optional ISA extension. Full builds should lower every op.
            try std.testing.expect(!arm and !Emit.sse42);
            continue;
        }
        try e.stop(1);
        const code = try @import("../jit.zig").publish(e.bytes.items);
        defer std.posix.munmap(code);
        const entry: Entry = @ptrCast(@alignCast(code.ptr));
        for (0..128) |trial| {
            const x = if (trial < edges.len) edges[trial] else rng.int(Raw);
            var y = if (trial < edges.len) edges[edges.len - trial - 1] else rng.int(Raw);
            // Exact multiplication avoids a difference between the two
            // permitted rounding strategies for relaxed multiply-add.
            if (op == 0x105 or op == 0x106) y = 0x3f8000003f8000003f8000003f800000;
            if (op == 0x107 or op == 0x108) y = 0x3ff00000000000003ff0000000000000;
            if (op == 0x112 or op == 0x113) y &= 0x3f3f3f3f3f3f3f3f3f3f3f3f3f3f3f3f;
            const z = rng.int(Raw);
            const expected = @import("simd.zig").eval(it, x, y, z, shuffle_indices);
            var slots = [_]Raw{ x, y, z };
            try std.testing.expectEqual(1, entry(&slots, undefined, 0));
            if (!equivalent(op, expected, slots[0])) {
                std.debug.print("opcode 0xfd {x} inputs {x} {x} {x}\n", .{ op, x, y, z });
                return std.testing.expectEqual(expected, slots[0]);
            }
        }
    }
}
