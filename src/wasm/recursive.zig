//! A direct machine-code entry for small, purely numeric recursive Wasm
//! functions. Locals and operand slots have fixed registers across all
//! control-flow joins. Each self-call saves just the caller's live prefix.
//! The first observable write is the successful outer return. Depth
//! exhaustion can therefore restart the original function in the VM.
const std = @import("std");
const w = @import("types.zig");
const ops = @import("ops.zig");
const Emit = @import("emit.zig");
const E = Emit.E;
const Source = Emit.Source;
const arm = @import("builtin").cpu.arch == .aarch64;

// The private ABI saves at most eight values plus a return address at
// each level. Keep the bounded native stack independent of VM stack size.
pub const depth = 64;
const limit = 8;

// A direct-mapped table on the outer caller's stack. A completed subtree
// fits when the current budget is at least as large as its original one.
// The sentinel fails this check even for an argument of zero.
const Cell = extern struct {
    key: u32 = 0,
    remaining: u32 = depth + 1,
    result: u64 = 0,
};
const Memo = [16]Cell;
const Entry = *const fn ([*]w.Raw, u32, *Memo) callconv(.c) u32;

comptime {
    std.debug.assert(@sizeOf(Cell) == 16 and @sizeOf(Memo) == 256);
    std.debug.assert(@offsetOf(Cell, "remaining") == 4 and @offsetOf(Cell, "result") == 8);
}

pub fn enter(f: *const w.Function, slots: [*]w.Raw) bool {
    const entry: Entry = @ptrCast(@alignCast(f.native.?.ptr + f.recursive_offset));
    var memo: Memo = undefined;
    if (f.recursive_memo) @memset(&memo, .{});
    return entry(slots, depth, &memo) != 0;
}

fn eligible(f: *const w.Function, sig: w.Signature) bool {
    if (sig.results.len != 1 or f.body.len > 256 or f.handlers.len != 0 or
        f.locals.len + f.max_stack > limit) return false;
    if (sig.results[0] != .i32 and sig.results[0] != .i64) return false;
    for (f.locals) |ty| if (ty != .i32 and ty != .i64) return false;
    var recursive = false;
    for (f.body, 0..) |it, pc| {
        if (it.sp == w.none) return false;
        switch (it.op) {
            1, 2, 4, 5, 0x0b, 0x1a...0x1c, 0x20...0x22, 0x41, 0x42 => {},
            0x0c, 0x0d, 0x0f => if (f.labels[it.a].target <= pc) return false,
            0x10 => {
                if (it.a != f.index) return false;
                recursive = true;
            },
            0x45...0x5a, 0x67...0x8a, 0xa7, 0xac, 0xad, 0xc0...0xc4 => if (!Emit.supported(it.op)) return false,
            else => return false,
        }
    }
    return recursive;
}

fn reg(i: u32) Source {
    std.debug.assert(i < limit);
    return .{ .gpr = Emit.first_gpr + @as(u8, @intCast(i)) };
}

fn ret(e: *Emit) E!void {
    if (arm) return e.word(0xd65f03c0);
    try e.byte(0xc3);
}

fn call(e: *Emit, pc: u32) E!void {
    if (arm) {
        try e.word(0x94000000 | (((pc -% e.pos()) >> 2) & 0x03ffffff));
    } else {
        try e.byte(0xe8);
        try e.word(pc -% e.pos() -% 4);
    }
}

// x86-64 uses r8..r15. Save the nonvolatile subset once at the public
// entry. AArch64 uses x5..x12 and pairs x30 with the first prefix word.
fn save(e: *Emit, first: u32, end: u32, restore: bool) E!void {
    if (arm) {
        const count = (end - first + 2) / 2;
        for (0..count) |i| {
            const k: u32 = @intCast((if (restore) count - 1 - i else i) * 2);
            const a: u32 = if (k == 0) 30 else reg(first + k - 1).gpr;
            const b: u32 = if (first + k < end) reg(first + k).gpr else 31;
            // stp a,b,[sp,#-16]! / ldp a,b,[sp],#16
            const op: u32 = if (restore) 0xa8c103e0 else 0xa9bf03e0;
            try e.word(op | (b << 10) | a);
        }
    } else {
        for (first..end) |i| {
            const k: u8 = @intCast(if (restore) end - 1 - (i - first) else i);
            try e.emit(&.{ 0x41, (if (restore) @as(u8, 0x58) else 0x50) + k });
        }
    }
}

fn testDepth(e: *Emit) E!void {
    if (arm) return e.word(0x7100003f); // cmp w1,#0
    try e.emit(&.{ 0x85, 0xf6 }); // test esi,esi
}

fn recurse(e: *Emit, args: u32, where: u32, failed: u32) E!void {
    try save(e, 0, where, false);
    for (0..args) |i| {
        const k: u32 = @intCast(i);
        try e.copyTo(reg(k), reg(where + k));
    }
    if (arm) try e.word(0x51000421) else try e.emit(&.{ 0xff, 0xce });
    try call(e, 0);
    try save(e, 0, where, true);
    // A zero remaining depth propagates unchanged to the outer entry.
    try testDepth(e);
    try e.jump(.eq, failed);
    if (arm) try e.word(0x11000421) else try e.emit(&.{ 0xff, 0xc6 });
    try e.saveInt(reg(where));
}

fn transfer(e: *Emit, base: u32, l: w.Label, sp: u32) E!void {
    if (l.arity > sp or l.height > sp - l.arity) return error.TooLarge;
    for (0..l.arity) |i| {
        const k: u32 = @intCast(i);
        try e.copyTo(reg(base + l.height + k), reg(base + sp - l.arity + k));
    }
    try e.jump(.always, l.target);
}

// eligible() established purity and ruled out traps. Only branching
// recursion benefits. Leave local 0 intact so its register still holds
// the key at every successful return.
fn canReuse(f: *const w.Function, sig: w.Signature) bool {
    if (sig.params.len != 1 or sig.params[0] != .i32) return false;
    var calls: usize = 0;
    for (f.body) |it| switch (it.op) {
        0x21, 0x22 => if (it.a == 0) return false,
        0x10 => calls += 1,
        else => {},
    };
    return calls >= 2;
}

// The third argument (rdx or x2) stays live across all private calls.
// Integer operations use only the first two scratch registers.
fn cellAddress(e: *Emit) E!void {
    if (arm) {
        try e.word(0x12000ca4); // and w4,w5,#15
        try e.word(0x8b041044); // add x4,x2,x4,lsl #4
    } else {
        try e.emit(&.{ 0x44, 0x89, 0xc1 }); // mov ecx,r8d
        try e.emit(&.{ 0x83, 0xe1, 15, 0xc1, 0xe1, 4 }); // and ecx,15 / shl ecx,4
    }
}

fn probe(e: *Emit) E!void {
    try cellAddress(e);
    if (arm) {
        try e.word(0xb9400083); // ldr w3,[x4]
        try e.word(0x6b05007f); // cmp w3,w5
    } else try e.emit(&.{ 0x44, 0x39, 0x04, 0x0a }); // cmp [rdx+rcx],r8d
    const miss = try e.skip(.ne);
    if (arm) {
        try e.word(0xb9400483); // ldr w3,[x4,#4]
        try e.word(0x6b01007f); // cmp w3,w1
    } else try e.emit(&.{ 0x39, 0x74, 0x0a, 4 }); // cmp [rdx+rcx+4],esi
    const deep = try e.skip(.ordered_gt);
    if (arm) {
        try e.word(0xf9400483); // ldr x3,[x4,#8]
    } else try e.emit(&.{ 0x48, 0x8b, 0x44, 0x0a, 8 }); // mov rax,[rdx+rcx+8]
    try ret(e);
    e.bind(miss);
    e.bind(deep);
}

fn remember(e: *Emit) E!void {
    try cellAddress(e);
    if (arm) {
        try e.word(0x29000485); // stp w5,w1,[x4]
        try e.word(0xf9000483); // str x3,[x4,#8]
    } else {
        try e.emit(&.{ 0x44, 0x89, 0x04, 0x0a }); // mov [rdx+rcx],r8d
        try e.emit(&.{ 0x89, 0x74, 0x0a, 4 }); // mov [rdx+rcx+4],esi
        try e.emit(&.{ 0x48, 0x89, 0x44, 0x0a, 8 }); // mov [rdx+rcx+8],rax
    }
}

pub fn append(out: *Emit, m: *const w.Module, f: *w.Function) E!u32 {
    const sig = m.signature(f.index);
    if (!eligible(f, sig)) return w.none;
    var gen = Emit{ .a = out.a };
    const e = &gen;
    const base: u32 = @intCast(f.locals.len);
    const args: u32 = @intCast(sig.params.len);
    const wide = sig.results[0] == .i64;
    const failed: u32 = @intCast(f.body.len + 1);
    var labels: [258]u32 = undefined;
    try testDepth(e);
    try e.jump(.eq, failed);
    const use_memo = canReuse(f, sig);
    if (use_memo) try probe(e);
    for (args..base) |i| try e.copyTo(reg(@intCast(i)), .{ .constant = 0 });
    for (f.body, 0..) |it, i| {
        labels[i] = e.pos();
        const sp = base + it.sp;
        switch (it.op) {
            1, 2, 0x0b, 0x1a => {},
            4 => {
                try e.testZero(reg(sp - 1), false);
                try e.jump(.eq, it.a);
            },
            5 => try e.jump(.always, it.a),
            0x0c, 0x0f => try transfer(e, base, f.labels[it.a], it.sp),
            0x0d => {
                try e.testZero(reg(sp - 1), false);
                const skip = try e.skip(.eq);
                try transfer(e, base, f.labels[it.a], it.sp - 1);
                e.bind(skip);
            },
            0x10 => try recurse(e, args, sp - args, failed),
            0x1b, 0x1c => {
                try e.testZero(reg(sp - 1), false);
                const skip = try e.skip(.ne);
                try e.copyTo(reg(sp - 3), reg(sp - 2));
                e.bind(skip);
            },
            0x20 => try e.copyTo(reg(sp), reg(it.a)),
            0x21, 0x22 => try e.copyTo(reg(it.a), reg(sp - 1)),
            0x41, 0x42 => try e.copyTo(reg(sp), .{ .constant = it.imm }),
            else => {
                const first = sp - @as(u32, if (ops.num(it.op).binary) 2 else 1);
                try e.numberTo(it.op, reg(first), reg(first), reg(sp - 1));
            },
        }
    }
    labels[f.body.len] = e.pos();
    try e.load(0, reg(base), wide);
    if (use_memo) try remember(e);
    labels[failed] = e.pos();
    try ret(e);
    try e.finish(labels[0 .. failed + 1]);

    // Entry receives the VM's slots, permitted depth and private table.
    const entry = e.pos();
    try e.begin();
    const saved: u32 = if (arm) 0 else @max(4, base + f.max_stack);
    const first: u32 = if (arm) 0 else 4;
    try save(e, first, saved, false);
    for (0..args) |i| try e.copyTo(reg(@intCast(i)), .at(@intCast(i)));
    try call(e, 0);
    try save(e, first, saved, true);
    try testDepth(e);
    const miss = try e.skip(.eq);
    try e.store(base);
    try e.stop(1);
    e.bind(miss);
    try e.stop(0);
    const offset = out.pos();
    try out.emit(e.bytes.items);
    f.recursive_memo = use_memo;
    return offset + entry;
}
