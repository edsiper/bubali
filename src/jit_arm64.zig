//! AArch64 Linux backend. All generated entrypoints use AAPCS64.
//! x19 points at the frame, x20 at its registers, and x21 holds the first
//! non-number tag. x18 and the callee-saved d8..d15 are never touched.
//! SSA values occupy d16..d30, reserving d31 for parallel moves.
const std = @import("std");
const bc = @import("bytecode.zig");
const ViewGuard = @import("jit_view.zig").Guard;
const decision = @import("jit_decision.zig");
const character = @import("jit_character.zig");
const V = bc.Value;
const Index = bc.Index;
const Op = bc.Op;
const Math = @import("math_ops.zig").Operation;
const heap = @import("heap.zig");
const Object = heap.Object;
const loop = @import("jit_loop.zig");
const spill = @import("jit_spill.zig");
const Hooks = @import("jit.zig").Hooks;
const Stub = @import("jit.zig").Stub;
const Patch = struct { at: u32, target: Index };
const Cond = enum(u32) {
    eq,
    ne,
    hs,
    lo,
    mi,
    pl,
    vs,
    vc,
    hi,
    ls,
    ge,
    lt,
    gt,
    le,
    al,
    fn invert(c: Cond) Cond {
        return @fromBackingInt(@intCast(@backingInt(c) ^ 1));
    }
};
const Memory = enum(u32) {
    ldr = 0xf9400000,
    str = 0xf9000000,
    ldrw = 0xb9400000,
    strw = 0xb9000000,
    ldrb = 0x39400000,
    strb = 0x39000000,
    ldrh = 0x79400000,
    ldrd = 0xfd400000,
    strd = 0xfd000000,
};
fn fp(slot: u8) u32 {
    return 16 + @as(u32, slot);
}
fn rn(r: u32) u32 {
    return r << 5;
}
fn rm(r: u32) u32 {
    return r << 16;
}
fn sliceOffset(comptime T: type, comptime field: []const u8) u32 {
    var s: T = undefined;
    return @intCast(@intFromPtr(&@field(s, field)) - @intFromPtr(&s));
}

const Fresh = @import("jit_literal.zig").Fresh;
const shapes = @import("shapes.zig");
const rt = @import("vm.zig");
const constructs = @import("jit_construct.zig");

pub const Assembler = struct {
    // Field operations use x0 for both receiver and result.
    pub const ssa_preserves_receiver = false;

    allocator: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,
    patches: std.ArrayList(Patch) = .empty,
    cold: @import("jit_slow.zig") = .{},
    barriers: lowering.Barriers = .{},
    ssa_pins: bool = false,
    single_realm: bool = false,
    fresh: std.ArrayList(struct { at: u32, kind: Fresh }) = .empty,
    hooks: *const Hooks,

    pub fn position(self: *const Assembler) u32 {
        return @intCast(self.bytes.items.len);
    }
    // Code generation appends many short runs. Share the growth
    // path across instruction encodings and keep it out of the hot loop.
    noinline fn growCode(self: *Assembler, n: usize) !void {
        try self.bytes.ensureUnusedCapacity(self.allocator, n);
    }

    inline fn word(self: *Assembler, inst: u32) !void {
        // Any two instruction addresses must fit an unconditional B.
        if (self.bytes.items.len >= 0x07fffff0) return error.CodeTooLarge;
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, inst, .little);
        if (self.bytes.capacity - self.bytes.items.len < 4) {
            @branchHint(.unlikely);
            try self.growCode(4);
        }
        self.bytes.appendSliceAssumeCapacity(&bytes);
    }
    fn loadImm(self: *Assembler, r: u32, source: u64) !void {
        const bits = if (self.hooks.copied) |job| job.translate(source) else source;
        var first = true;
        inline for (0..4) |lane| {
            const half: u32 = @truncate((bits >> (lane * 16)) & 65535);
            if (half != 0 or (lane == 3 and first)) {
                try self.word((if (first) @as(u32, 0xd2800000) else 0xf2800000) | (@as(u32, lane) << 21) | (half << 5) | r);
                first = false;
            }
        }
    }
    fn memory(self: *Assembler, op: Memory, r: u32, base: u32, offset: u32) !void {
        const width: u32 = switch (op) {
            .ldrb, .strb => 1,
            .ldrh => 2,
            .ldrw, .strw => 4,
            else => 8,
        };
        if (offset % width == 0 and offset / width < 4096) {
            try self.word(@backingInt(op) | ((offset / width) << 10) | rn(base) | r);
        } else {
            try self.loadImm(7, offset);
            try self.word(0x8b000000 | rm(7) | rn(base) | 7);
            try self.word(@backingInt(op) | rn(7) | r);
        }
    }
    fn branch(self: *Assembler, c: Cond) !u32 {
        // A conditional jump has only 19 displacement bits. Skip a B so all
        // branches can reach any bytecode label in the image.
        if (c != .al) try self.word(0x54000040 | @backingInt(c.invert()));
        const at = self.position();
        try self.word(0x14000000);
        return at;
    }
    fn patch(self: *Assembler, at: u32, to: u32) void {
        std.mem.writeInt(u32, self.bytes.items[at..][0..4], 0x14000000 | (((to -% at) >> 2) & 0x03ffffff), .little);
    }
    fn jump(self: *Assembler, c: Cond, target: Index) !void {
        try self.patches.append(self.allocator, .{ .at = try self.branch(c), .target = target });
    }
    fn here(self: *Assembler, at: u32) void {
        self.patch(at, self.position());
    }
    fn cmp(self: *Assembler, x: u32, y: u32) !void {
        try self.word(0xeb00001f | rn(x) | rm(y));
    }
    fn cmpImm(self: *Assembler, x: u32, y: u32) !void {
        if (y < 4096) try self.word(0xf100001f | rn(x) | (y << 10)) else {
            try self.loadImm(7, y);
            try self.cmp(x, 7);
        }
    }
    fn fcmp(self: *Assembler, x: u32, y: u32) !void {
        try self.word(0x1e602000 | rn(x) | rm(y));
    }
    fn frame(self: *Assembler, pc: Index) !void {
        try self.word(0xaa1303e0); // mov x0,x19
        try self.loadImm(1, pc);
    }
    fn invoke(self: *Assembler, ptr: usize) !void {
        try self.loadImm(16, ptr);
        try self.word(0xd63f0200);
    }
    fn call(self: *Assembler, stub: Stub, pc: Index) !void {
        try self.frame(pc);
        try self.invoke(@intFromPtr(stub));
    }
    pub fn slow(self: *Assembler, op: Op, pc: Index) !void {
        try self.guardedBuiltin(self.hooks.stubs[@backingInt(op)], pc);
    }
    pub fn knownCall(self: *Assembler, stub: @import("jit.zig").CallSite.StubFn, ins: bc.Inst, site: @import("jit.zig").CallSite, loaded: bool) !void {
        if (loaded) try self.word(0xaa0003e3); // mov x3,x0
        try self.word(0xaa1303e0); // mov x0,x19
        try self.loadImm(1, @bitCast(site));
        try self.loadImm(2, @intFromPtr(ins.callTarget().?));
        if (!loaded) try self.load(3, ins.b);
        if (ins.c == bc.none) try self.word(0x91000aa4) else try self.load(4, ins.c); // add x4,x21,#2
        if (ins.d < 512) {
            try self.word(0x91000285 | (ins.d * 8 << 10)); // add x5,x20,#args
        } else {
            try self.loadImm(5, ins.d * 8);
            try self.word(0x8b050285);
        }
        try self.invoke(@intFromPtr(stub));
        try self.word(0x7100001f);
        try self.jump(.ne, bc.none);
    }

    pub fn guardedBuiltin(self: *Assembler, stub: Stub, pc: Index) !void {
        try self.call(stub, pc);
        try self.word(0x7100001f); // cmp w0,0
        try self.jump(.ne, bc.none);
    }
    pub fn begin(self: *Assembler) !void {
        try self.word(0xd503245f); // bti c
        try self.word(0xa9be53f3); // stp x19,x20,[sp,#-32]!
        try self.word(0xa9017bf5); // stp x21,x30,[sp,#16]
        if (self.hooks.counters) |offsets| {
            try self.word(0xa9bf5ff6); // stp x22,x23,[sp,#-16]!
            try self.memory(.ldr, 23, 0, offsets.vm);
            if (self.hooks.inline_counters) {
                try self.loadImm(22, offsets.stats);
                try self.word(0x8b1602f6); // add x22,x23,x22
            }
        }
        try self.word(0xaa0003f3); // mov x19,x0
        try self.memory(.ldr, 20, 19, self.hooks.regs);
        try self.loadImm(21, V.no.bits);
        try self.word(0xb4000041); // cbz x1,first
        try self.word(0xd61f0020); // br x1 (resume or OSR)
    }
    pub fn finish(self: *Assembler, offsets: []const u32) !void {
        const epilogue = self.position();
        if (self.hooks.counters != null) try self.word(0xa8c15ff6); // ldp x22,x23,[sp],#16
        try self.word(0xa9417bf5);
        try self.word(0xa8c253f3);
        try self.word(0xd65f03c0);
        try self.cold.emit(self);
        try self.barriers.emit(self);
        inline for (@typeInfo(Fresh).@"enum".field_names) |name| try self.allocateFresh(@field(Fresh, name));
        for (self.patches.items) |fixup| self.patch(fixup.at, if (fixup.target == bc.none) epilogue else offsets[fixup.target]);
    }
    pub fn jumpBack(self: *Assembler, target: u32) !void {
        self.patch(try self.branch(.al), target);
    }
    fn switchJump(self: *Assembler, comptime source: u32) !void {
        try self.word(0x10000061); // adr x1, .+12
        try self.word(0x8b000821 | rm(source)); // add x1,x1,source,lsl #2
        try self.word(0xd61f0020); // br x1
    }

    // Every tag is a quiet NaN. The range and round-trip tests
    // reject non-numbers, fractional inputs and out-of-range keys.
    pub fn switchIndex(self: *Assembler, src: recovery.Source, upper: u32) ![2]u32 {
        try self.ssaLoad(src);
        const misses = try self.indexRange(upper);
        try self.switchJump(2);
        return misses;
    }

    pub fn switchTable(self: *Assembler, src: recovery.Source, t: *const @import("jit_switch.zig"), live: u16) !void {
        try self.ssaLoad(src);
        try self.word(0xaa0003e1); // mov x1,x0
        if (live != 0) try self.ssaTemps(live, true);
        if (self.ssa_pins) try self.ssaPreserveReceivers(true);
        try self.loadImm(0, @intFromPtr(t));
        try self.invoke(@intFromPtr(&@import("jit_switch.zig").choose));
        if (self.ssa_pins) try self.ssaPreserveReceivers(false);
        if (live != 0) try self.ssaTemps(live, false);
        try self.switchJump(0);
    }

    pub fn jumpTo(self: *Assembler, target: Index) !void {
        try self.jump(.al, target);
    }
    pub fn backedge(self: *Assembler, tier: bc.Tier, ins: bc.Inst, pc: Index) !void {
        if (tier == .optimized and self.hooks.poll_offset != null) {
            try self.memory(.ldrb, 0, 19, self.hooks.poll_offset.?);
            try self.cmpImm(0, 0);
            try self.jump(.eq, ins.a);
        }
        try self.slow(ins.op, pc);
        try self.jumpTo(ins.a);
    }
    pub fn projectedReturn(self: *Assembler, source: Index) !void {
        if (self.hooks.literal_returns) |hits| try self.count(hits, 1);
        try self.returnValue(.{ .op = .ret, .a = source });
    }

    pub fn returnValue(self: *Assembler, ins: bc.Inst) !void {
        try self.move(0, ins.a);
        try self.loadImm(0, 0);
        try self.jumpTo(bc.none);
    }
    pub fn constant(self: *Assembler, val: V) !void {
        if (val.bits >= V.no.bits and val.bits <= V.empty.bits) {
            // add x0,x21,#tag
            return self.word(0x91000000 | rn(21) | (@as(u32, @intCast(val.bits - V.no.bits)) << 10));
        }
        try self.loadImm(0, val.bits);
    }
    fn floatConstant(self: *Assembler, dst: u32, val: V) !void {
        try self.constant(val);
        try self.word(0x9e670000 | dst); // fmov dN,x0
    }
    fn load(self: *Assembler, r: u32, reg: Index) !void {
        try self.memory(.ldr, r, 20, reg * 8);
    }
    pub fn reloadProperty(self: *Assembler, reg: Index) !void {
        try self.load(0, reg);
    }

    pub fn store(self: *Assembler, reg: Index) !void {
        try self.memory(.str, 0, 20, reg * 8);
    }
    pub fn move(self: *Assembler, dst: Index, src: Index) !void {
        if (dst == src) return;
        try self.load(0, src);
        try self.store(dst);
    }
    pub fn moveFloat(self: *Assembler, dst: u8, src: u8) !void {
        if (dst != src) try self.word(0x1e604000 | rn(fp(src)) | fp(dst));
    }
    pub fn copyParameters(self: *Assembler, count_: Index) !u32 {
        const offset = self.hooks.args_offset.?;
        try self.memory(.ldr, 0, 19, offset + sliceOffset([]const V, "len"));
        try self.cmpImm(0, count_);
        const missing = try self.branch(.lo);
        try self.memory(.ldr, 2, 19, offset + sliceOffset([]const V, "ptr"));
        var i: Index = 0;
        while (i + 1 < count_) : (i += 2) {
            try self.word(0xa9400440 | (i << 15)); // ldp x0,x1,[x2,#8*i]
            try self.word(0xa9000680 | ((3 + i) << 15)); // stp x0,x1,[x20,#8*(3+i)]
        }
        if (i < count_) {
            try self.memory(.ldr, 0, 2, i * 8);
            try self.store(3 + i);
        }
        return missing;
    }

    pub fn callee(self: *Assembler, dst: Index, offset: u32) !void {
        try self.memory(.ldr, 0, 19, offset);
        try self.store(dst);
    }

    pub fn superBase(self: *Assembler, dst: Index, pc: Index, offset: u32) !void {
        try self.memory(.ldr, 0, 19, offset);
        try self.word(0xd340bc00); // untag callee
        try self.memory(.ldr, 0, 0, Object.contextOffset());
        try self.memory(.ldr, 0, 0, @offsetOf(heap.ClosureContext, "home"));
        const invalid = try self.guardLoadedObject();
        try self.memory(.ldr, 0, 0, @offsetOf(Object, "proto"));
        try self.store(dst);
        try self.cold.add(self, &.{invalid}, .get_super, pc, .{});
    }

    pub fn requireObject(self: *Assembler, ins: bc.Inst, pc: Index) !void {
        try self.load(0, ins.a);
        const nullish = try self.ifLoadedNullish();
        try self.cold.add(self, &.{nullish}, .require_object, pc, .{});
    }

    pub fn argumentGet(self: *Assembler, ins: bc.Inst, pc: Index, length: bool) !void {
        const offset = self.hooks.args_offset.?;
        try self.load(0, ins.b);
        try self.word(0x91000aa1); // add x1,x21,#2 (undefined)
        try self.cmp(0, 1);
        const materialized = try self.branch(.ne);
        if (length) {
            try self.memory(.ldr, 0, 19, offset + sliceOffset([]const V, "len"));
            try self.word(0x9e630000); // ucvtf d0,x0
            try self.word(0x9e660000); // fmov x0,d0
            try self.store(ins.a);
            try self.cold.add(self, &.{materialized}, ins.op, pc, .{});
            return;
        }
        const outside, const fraction = try self.exactIndex(ins.c);
        try self.memory(.ldr, 0, 19, offset + sliceOffset([]const V, "len"));
        try self.cmp(2, 0);
        const missing = try self.branch(.hs);
        try self.memory(.ldr, 0, 19, offset + sliceOffset([]const V, "ptr"));
        try self.word(0xf8627800); // ldr x0,[x0,x2,lsl #3]
        try self.store(ins.a);
        try self.cold.add(self, &.{ materialized, outside, fraction, missing }, ins.op, pc, .{});
    }

    pub fn argument(self: *Assembler, ins: bc.Inst) !void {
        const offset = self.hooks.args_offset.?;
        try self.memory(.ldr, 0, 19, offset + sliceOffset([]const V, "len"));
        try self.cmpImm(0, ins.b);
        const missing = try self.branch(.ls);
        try self.memory(.ldr, 0, 19, offset + sliceOffset([]const V, "ptr"));
        try self.memory(.ldr, 0, 0, ins.b * 8);
        const done = try self.branch(.al);
        self.here(missing);
        try self.constant(V.undef);
        self.here(done);
        try self.store(ins.a);
    }
    fn guardGlobal(self: *Assembler, cache: *bc.GlobalCache, write: bool, misses: *std.ArrayList(u32)) !void {
        const g = self.hooks.global.?;
        const a = self.allocator;
        try self.memory(.ldr, 1, 23, g.realm);
        try self.loadImm(2, @intFromPtr(cache));
        try self.memory(.ldr, 3, 2, @offsetOf(bc.GlobalCache, "realm"));
        try self.cmp(1, 3);
        try misses.append(a, try self.branch(.ne));
        try self.memory(.ldr, 1, 1, g.epoch);
        const epoch: u8 = if (write) @offsetOf(bc.GlobalCache, "write_epoch") else @offsetOf(bc.GlobalCache, "epoch");
        try self.memory(.ldr, 3, 2, epoch);
        try self.cmp(1, 3);
        try misses.append(a, try self.branch(.ne));
    }

    pub fn lexicalNumber(self: *Assembler, ins: bc.Inst, pc: Index, p: @import("jit_global.zig").Numeric) !void {
        const g = self.hooks.global.?;
        try self.memory(.ldr, 1, 23, g.realm);
        try self.loadImm(2, @intFromPtr(&p.guard.live_realm));
        try self.memory(.ldr, 3, 2, 0);
        try self.cmp(1, 3);
        const miss = try self.branch(.ne);
        try self.cold.add(self, &.{miss}, ins.op, pc, .{ .builtin = self.hooks.deopt });
        try self.constant(p.value);
        try self.store(ins.a);
        try self.count(self.hooks.lexical_numbers orelse g.hits, 1);
    }

    pub fn global(self: *Assembler, ins: bc.Inst, pc: Index, cache: *bc.GlobalCache) !void {
        const g = self.hooks.global.?;
        var misses: std.ArrayList(u32) = .empty;
        const a = self.allocator;
        try self.guardGlobal(cache, ins.op == .write_global, &misses);
        if (ins.op == .resolve_global) {
            try self.constant(V.yes);
            try self.store(ins.a);
        } else {
            if (ins.op == .write_global) {
                if (ins.c != 0) {
                    try self.load(0, ins.c);
                    try self.cmp(0, 21);
                    try misses.append(a, try self.branch(.eq));
                }
            }
            try self.memory(.ldr, 2, 2, @offsetOf(bc.GlobalCache, "address"));
            if (ins.op == .read_global or ins.op == .typeof_global) {
                try self.memory(.ldr, 0, 2, 0);
                try self.store(ins.a);
            } else {
                try self.load(0, ins.b);
                if (ins.feedback == .unchanged_write) {
                    try self.memory(.ldr, 3, 2, 0);
                    try self.cmp(0, 3);
                    const changed = try self.branch(.ne);
                    try self.cold.add(self, &.{changed}, ins.op, pc, .{ .builtin = self.hooks.deopt });
                    if (self.hooks.unchanged_writes) |hits| try self.count(hits, 1);
                } else try self.memory(.str, 0, 2, 0);
            }
        }
        try self.count(g.hits, 1);
        try self.cold.add(self, misses.items, ins.op, pc, .{});
    }
    pub fn cell(self: *Assembler, ins: bc.Inst, pc: Index) !void {
        const up = ins.op == .read_up or ins.op == .write_up;
        const read = ins.op == .read_up or ins.op == .read_local;
        const slot = if (read) ins.b else ins.a;
        const value = @offsetOf(@import("value.zig").Cell, "value");
        if (up) {
            try self.memory(.ldr, 1, 19, self.hooks.captures_offset.?);
            try self.memory(.ldr, 1, 1, slot * 8);
        } else try self.load(1, slot);
        try self.word(0x9240bc21); // and x1,x1,#0xffffffffffff
        const empty = if (ins.op != .init_local) blk: {
            try self.memory(.ldr, 0, 1, value);
            try self.word(0x910012a2); // add x2,x21,#4 (TDZ sentinel)
            try self.cmp(0, 2);
            break :blk try self.branch(.eq);
        } else null;
        if (read) {
            try self.store(ins.a);
        } else {
            try self.rememberCell(1);
            try self.load(0, ins.b);
            try self.memory(.str, 0, 1, value);
        }
        if (empty) |at| try self.cold.add(self, &.{at}, ins.op, pc, .{});
    }

    pub fn checkLocal(self: *Assembler, ins: bc.Inst, pc: Index, local: Index) !void {
        try self.load(0, local);
        try self.word(0xd1000000 | (4 << 10) | rn(0) | 0); // empty - 4 == false
        try self.cmp(0, 21);
        const empty = try self.branch(.eq);
        try self.move(ins.a, ins.b);
        try self.cold.add(self, &.{empty}, ins.op, pc, .{});
    }
    // The primitive truth helper cannot call JavaScript. Preserve
    // either the live SSA registers or a checked field base across it.
    fn truthValue(self: *Assembler, number: bool, live: u16, sibling: bool) !void {
        var done: [3]u32 = undefined;
        if (!number) {
            try self.word(0xeb150001); // subs x1,x0,x21
            const numeric_value = try self.branch(.lo);
            try self.cmpImm(1, 4);
            const reference = try self.branch(.hi);
            try self.cmpImm(1, 1);
            try self.word(0x1a9f17e0);
            done[0] = try self.branch(.al);
            self.here(reference);
            try self.word(0xd370fc22); // lsr x2,x1,#48
            const Tag = @import("value.zig").Tag;
            try self.cmpImm(2, @backingInt(Tag.object) - @backingInt(Tag.primitive));
            const other = try self.branch(.ne);
            try self.word(0x9240bc00);
            try self.objectFlag(0, 0, "html_dda");
            try self.word(0x52000000); // eor w0,w0,#1
            done[1] = try self.branch(.al);
            self.here(other);
            // Strings, symbols and BigInts need no JS coercion. Only
            // this path spills the SSA values live across the helper.
            if (live != 0) try self.ssaTemps(live, true);
            if (self.ssa_pins) try self.ssaPreserveReceivers(true);
            if (sibling) try self.word(0xa9bf7fe4); // stp x4,xzr,[sp,#-16]!
            try self.invoke(@intFromPtr(&@import("jit.zig").truthy));
            if (sibling) try self.word(0xa8c17fe4); // ldp x4,xzr,[sp],#16
            if (self.ssa_pins) try self.ssaPreserveReceivers(false);
            if (live != 0) try self.ssaTemps(live, false);
            done[2] = try self.branch(.al);
            self.here(numeric_value);
        }
        try self.word(0x9e670000);
        try self.word(0x1e602008); // fcmp d0,#0
        try self.word(0x1a9f07e0); // cset w0,ne
        try self.word(0x1a8063e0); // csel w0,wzr,w0,vs
        if (!number) for (done) |at| self.here(at);
    }

    // The preceding direct read left the tagged value and slot base
    // in registers. Only the primitive truth helper can clobber the base.
    pub fn siblingTest(self: *Assembler, ins: bc.Inst) !void {
        try self.truthValue(false, 0, true);
        try self.cmpImm(0, 0);
        try self.jump(if (ins.op == .if_true) .ne else .eq, ins.b);
    }

    pub fn truthTest(self: *Assembler, ins: bc.Inst, number: bool) !void {
        const src = if (ins.op == .not) ins.b else ins.a;
        try self.load(0, src);
        try self.truthValue(number, 0, false);
        if (ins.op == .not) {
            try self.word(0x52000000);
            try self.word(0xaa150000); // orr x0,x0,x21
            try self.store(ins.a);
        } else {
            try self.cmpImm(0, 0);
            try self.jump(if (ins.op == .if_true) .ne else .eq, ins.b);
        }
    }

    pub fn booleanBranch(self: *Assembler, ins: bc.Inst) !void {
        try self.load(0, ins.a);
        try self.cmp(0, 21);
        try self.jump(if (ins.op == .if_true) .ne else .eq, ins.b);
    }
    /// A numeric lhs compares unordered with every NaN-boxed rhs. On
    /// the tagged path only strings and BigInts need a content comparison.
    fn strictBits(self: *Assembler, live: u16) !void {
        const Tag = @import("value.zig").Tag;
        try self.cmp(0, 21);
        const number = try self.branch(.lo);
        try self.word(0xd370fc02); // lsr x2,x0,#48
        try self.cmpImm(2, @backingInt(Tag.string));
        const string = try self.branch(.eq);
        try self.cmpImm(2, @backingInt(Tag.bigint));
        const integer = try self.branch(.eq);
        try self.cmp(0, 1);
        try self.word(0x1a9f17e0); // cset w0,eq
        const identity = try self.branch(.al);

        self.here(number);
        try self.word(0x9e670000); // fmov d0,x0
        try self.word(0x9e670021); // fmov d1,x1
        try self.fcmp(0, 1);
        try self.word(0x1a9f17e0);
        const numeric_done = try self.branch(.al);

        self.here(string);
        self.here(integer);
        if (live != 0) try self.ssaTemps(live, true);
        try self.invoke(@intFromPtr(&@import("jit.zig").contentsEqual));
        if (live != 0) try self.ssaTemps(live, false);
        self.here(identity);
        self.here(numeric_done);
    }

    const ShortString = @import("jit_equality.zig").ShortString;

    fn stringWord(self: *Assembler, width: u8, offset: u8, bits: u64) !void {
        const load_op: Memory = switch (width) {
            1 => .ldrb,
            2 => .ldrh,
            4 => .ldrw,
            8 => .ldr,
            else => unreachable,
        };
        try self.memory(load_op, 1, 0, offset);
        try self.loadImm(2, bits);
        try self.cmp(1, 2);
    }

    // Retain the comparison flags on a tag, length or content mismatch.
    fn shortStringFlags(self: *Assembler, text: ShortString) !void {
        const val = @import("value.zig");
        const data = @offsetOf(val.String, "data");
        try self.word(0xd370fc02); // lsr x2,x0,#48
        try self.cmpImm(2, @backingInt(val.Tag.string));
        const wrong_tag = try self.branch(.ne);
        try self.word(0x9240bc00); // and x0,x0,#0xffffffffffff
        try self.memory(.ldr, 1, 0, data + sliceOffset([]const u8, "len"));
        try self.cmpImm(1, text.len);
        if (text.len != 0) {
            const wrong_len = try self.branch(.ne);
            try self.memory(.ldr, 0, 0, data + sliceOffset([]const u8, "ptr"));
            try self.stringWord(text.width, 0, text.first);
            if (text.len != text.width) {
                const different = try self.branch(.ne);
                try self.stringWord(text.width, text.len - text.width, text.last);
                self.here(different);
            }
            self.here(wrong_len);
        }
        self.here(wrong_tag);
    }

    pub fn appendName(self: *Assembler, key: recovery.Source, text: ShortString, misses: *std.ArrayList(u32)) !void {
        try self.ssaLoad(key);
        try self.shortStringFlags(text);
        try misses.append(self.allocator, try self.branch(.ne));
    }

    pub fn shortStringEqual(self: *Assembler, ins: bc.Inst, other: Index, text: ShortString, consumer: ?bc.Inst) !void {
        try self.load(0, other);
        try self.shortStringFlags(text);
        try self.equalityFlags(ins, consumer);
    }

    pub fn strictEqual(self: *Assembler, ins: bc.Inst, consumer: ?bc.Inst) !void {
        try self.load(0, ins.b);
        try self.load(1, ins.c);
        try self.strictBits(0);
        if (consumer) |use| {
            const equal = (use.op == .if_true) == (ins.op == .strict_eq);
            try self.word(0x7100001f); // cmp w0,#0
            return self.jump(if (equal) .ne else .eq, use.b);
        }
        if (ins.op == .strict_ne) try self.word(0x52000000);
        try self.word(0xaa150000); // orr x0,x0,x21
        try self.store(ins.a);
    }

    fn typeFlags(self: *Assembler, expected: bc.RuntimeType, live: u16) !Cond {
        switch (expected) {
            .number => {
                try self.cmp(0, 21);
                return .lo;
            },
            .boolean => {
                try self.word(0xcb150000); // sub x0,x0,x21
                try self.cmpImm(0, 1);
                return .ls;
            },
            inline .symbol, .string, .bigint => |kind| {
                try self.word(0xd370fc02);
                try self.cmpImm(2, @backingInt(@field(@import("value.zig").Tag, @tagName(kind))));
            },
            .never => {
                try self.cmp(0, 0);
                return .ne;
            },
            else => {
                if (live != 0) try self.ssaTemps(live, true);
                try self.invoke(@intFromPtr(&@import("jit.zig").runtimeType));
                if (live != 0) try self.ssaTemps(live, false);
                try self.cmpImm(0, @backingInt(expected));
            },
        }
        return .eq;
    }

    pub fn typeOperation(self: *Assembler, ins: bc.Inst) !void {
        try self.load(0, ins.b);
        if (ins.op == .typeof) {
            try self.invoke(@intFromPtr(&@import("jit.zig").typeValue));
        } else {
            const cc = try self.typeFlags(@fromBackingInt(@intCast(ins.c)), 0);
            const result = if (ins.d == 0) cc else cc.invert();
            try self.word(0x9a9506a0 | (@backingInt(result.invert()) << 12));
        }
        try self.store(ins.a);
    }

    pub fn internedEqual(self: *Assembler, ins: bc.Inst, pc: Index, consumer: ?bc.Inst) !void {
        const equality = @import("jit_equality.zig");
        var misses: [6]u32 = undefined;
        try self.load(0, ins.b);
        try self.load(1, ins.c);
        inline for (0..2) |i| {
            try self.word(0xd370fc02 | rn(i)); // lsr x2,xi,#48
            try self.cmpImm(2, @backingInt(@import("value.zig").Tag.string));
            misses[i * 2] = try self.branch(.ne);
            try self.word(0x9240bc00 | rn(i) | @as(u32, i)); // and xi,xi,#0xffffffffffff
            try self.memory(.ldrb, 2, i, equality.interned_offset);
            try self.cmpImm(2, 1);
            misses[i * 2 + 1] = try self.branch(.ne);
        }
        try self.memory(.ldr, 2, 0, equality.ownerOffset());
        try self.cmpImm(2, 0);
        misses[4] = try self.branch(.eq);
        try self.memory(.ldr, 3, 1, equality.ownerOffset());
        try self.cmp(2, 3);
        misses[5] = try self.branch(.ne);
        if (self.hooks.interned_comparisons) |hits| try self.count(hits, 1);
        try self.cmp(0, 1);
        try self.equalityFlags(ins, consumer);
        try self.cold.add(self, &misses, ins.op, pc, .{ .builtin = equality.stringMiss });
    }

    pub fn identityEqual(self: *Assembler, ins: bc.Inst, pc: Index, tag: @import("value.zig").Tag, consumer: ?bc.Inst) !void {
        var misses: [2]u32 = undefined;
        const n: usize = if (@import("jit_equality.zig").strict(ins.op)) 1 else 2;
        try self.load(0, ins.b);
        try self.load(1, ins.c);
        for (0..n) |i| {
            try self.word(0xd370fc02 | rn(@intCast(i))); // lsr x2,xi,#48
            try self.cmpImm(2, @backingInt(tag));
            misses[i] = try self.branch(.ne);
        }
        try self.cmp(0, 1);
        try self.equalityFlags(ins, consumer);
        try self.cold.add(self, misses[0..n], ins.op, pc, .{ .builtin = self.hooks.deopt });
    }

    pub fn capturedNull(self: *Assembler, ins: bc.Inst, pc: Index, slot: Index, consumer: ?bc.Inst) !void {
        try self.load(0, slot);
        try self.loadImm(1, V.nil.bits);
        try self.cmp(0, 1);
        const miss = try self.branch(.ne);
        if (self.hooks.captured_nulls) |hits| try self.count(hits, 1);
        try self.singletonEqual(ins, if (slot == ins.c) ins.b else ins.c, V.nil, false, consumer);
        try self.cold.add(self, &.{miss}, ins.op, pc, .{ .builtin = self.hooks.deopt });
    }

    pub fn singletonEqual(self: *Assembler, ins: bc.Inst, other: Index, literal: V, strict: bool, consumer: ?bc.Inst) !void {
        try self.load(0, other);
        try self.singletonFlags(literal, strict);
        try self.equalityFlags(ins, consumer);
    }

    fn singletonFlags(self: *Assembler, literal: V, strict: bool) !void {
        var object: ?u32 = null;
        if (!strict) {
            try self.word(0xd370fc02);
            try self.cmpImm(2, @backingInt(@import("value.zig").Tag.object));
            const primitive = try self.branch(.ne);
            try self.word(0x9240bc00); // and x0,x0,#0xffffffffffff
            try self.objectFlag(0, 0, "html_dda");
            try self.cmpImm(0, 1);
            object = try self.branch(.al);
            self.here(primitive);
            try self.word(0x927ff800);
        }
        try self.word(0xcb150000);
        try self.cmpImm(0, if (strict) @intCast(literal.bits - V.no.bits) else 2);
        if (object) |at| self.here(at);
    }

    fn equalityFlags(self: *Assembler, ins: bc.Inst, consumer: ?bc.Inst) !void {
        const c: Cond = if (ins.op == .eq or ins.op == .strict_eq) .eq else .ne;
        if (consumer) |use| return self.jump(if (use.op == .if_true) c else c.invert(), use.b);
        try self.word(0x9a9506a0 | (@backingInt(c.invert()) << 12));
        try self.store(ins.a);
    }
    pub fn condition(self: *Assembler, ins: bc.Inst, pc: Index) !void {
        try self.load(0, ins.a);
        try self.word(0xcb150000); // sub x0,x0,x21
        switch (ins.op) {
            .if_defined, .if_nullish, .if_not_nullish => {
                if (ins.op != .if_defined) try self.word(0x927ff800);
                try self.cmpImm(0, 2);
                try self.jump(if (ins.op == .if_nullish) .eq else .ne, ins.b);
            },
            else => {
                try self.cmpImm(0, 1);
                const boolean = try self.branch(.ls);
                try self.call(self.hooks.stubs[@backingInt(ins.op)], pc);
                try self.word(0x7100001f);
                try self.jump(.ne, ins.b);
                const skip = try self.branch(.al);
                self.here(boolean);
                try self.cmpImm(0, 0);
                try self.jump(if (ins.op == .if_true) .ne else .eq, ins.b);
                self.here(skip);
            },
        }
    }
    pub fn guard(self: *Assembler, reg: Index) !u32 {
        try self.load(0, reg);
        try self.cmp(0, 21);
        return self.branch(.hs);
    }
    fn objectGuard(self: *Assembler, reg: Index) !u32 {
        try self.load(0, reg);
        return self.guardLoadedObject();
    }
    fn guardLoadedObject(self: *Assembler) !u32 {
        try self.word(0xd370fc02); // lsr x2,x0,#48
        try self.cmpImm(2, @backingInt(@import("value.zig").Tag.object));
        const failed = try self.branch(.ne);
        try self.word(0xd340bc00); // ubfx x0,x0,#0,#48
        return failed;
    }
    fn exactIndex(self: *Assembler, src: Index) ![2]u32 {
        // Every non-number tag is a quiet NaN. FCVTZS returns zero
        // for that input, but FCMP sets NE on unordered operands.
        try self.load(0, src);
        return self.indexRange(0xffffffff);
    }

    // Keep the original number in x0 and the integral index in x2.
    // FCVTZS maps NaN to zero, which fails the final equality test.
    fn indexRange(self: *Assembler, limit: u32) ![2]u32 {
        try self.word(0x9e670000); // fmov d0,x0
        try self.word(0x9e780002); // fcvtzs x2,d0
        try self.cmpImm(2, limit);
        const outside = try self.branch(.hs);
        try self.word(0x1e65c001); // frintz d1,source
        try self.fcmp(0, 1);
        const fraction = try self.branch(.ne);
        return .{ outside, fraction };
    }

    pub fn indexKey(self: *Assembler, ins: bc.Inst, pc: Index) !void {
        // An unfused numeric key still has to throw at index_key
        // before any later access can observe the converted key.
        try self.load(0, ins.c);
        const nullish = try self.ifLoadedNullish();
        // Unfused index_key keeps the tagged key and never needs a
        // machine integer. Unsigned comparison of the raw bits rejects
        // negative values (including -0), non-finite values and tags.
        // The ordinary handler supplies the canonical zero for -0.
        const bound: u64 = @bitCast(@as(f64, 0xffffffff));
        try self.load(0, ins.b);
        try self.word(0x9e670000); // fmov d0,x0
        try self.loadImm(1, bound);
        try self.cmp(0, 1);
        const outside = try self.branch(.hs);
        try self.word(0x1e65c001); // frintz d1,d0
        try self.fcmp(0, 1);
        const fraction = try self.branch(.ne);
        try self.store(ins.a);
        try self.cold.add(self, &.{ nullish, outside, fraction }, .index_key, pc, .{});
    }
    fn count(self: *Assembler, offset: u32, n: u32) !void {
        if (!self.hooks.inline_counters) return;
        try self.memory(.ldr, 6, 22, offset);
        try self.word(0x91000000 | (n << 10) | rn(6) | 6);
        try self.memory(.str, 6, 22, offset);
    }

    // x0 is the object, w2 is its shape, x3 the key. Leave x4 on the
    // matching entry and preserve all loop counters and region bases.
    fn namedEntry(self: *Assembler, cache: *bc.PropertyCache, check_key: bool, misses: *std.ArrayList(u32)) !void {
        const a = self.allocator;
        if (cache.entries[0].shape == 0) {
            try self.loadImm(4, @intFromPtr(&cache.entries));
            try self.memory(.ldr, 4, 4, 0);
        } else try self.loadImm(4, @intFromPtr(cache.entries));
        try self.word(0x91000000 | ((@sizeOf(bc.PropertyEntry) * bc.PropertyCache.ways) << 10) | rn(4) | 6);
        const probe = self.position();
        try self.memory(.ldrw, 5, 4, @offsetOf(bc.PropertyEntry, "shape"));
        try self.cmp(2, 5);
        const hit = if (!check_key) try self.branch(.eq) else blk: {
            const mismatch = try self.branch(.ne);
            try self.memory(.ldr, 1, 4, @offsetOf(bc.PropertyEntry, "key"));
            try self.cmp(3, 1);
            const match = try self.branch(.eq);
            self.here(mismatch);
            break :blk match;
        };
        try self.cmpImm(5, 0);
        try misses.append(a, try self.branch(.eq));
        try self.word(0x91000000 | (@sizeOf(bc.PropertyEntry) << 10) | rn(4) | 4);
        try self.cmp(4, 6);
        self.patch(try self.branch(.ne), probe);
        try misses.append(a, try self.branch(.al));
        self.here(hit);
    }

    /// Heap.rememberCell without a call. x23 holds the engine. Uses x3 and
    /// possibly x7 for a large engine offset.
    fn rememberCell(self: *Assembler, cell_reg: u32) !void {
        const Cell = @import("value.zig").Cell;
        const list = @offsetOf(@import("vm.zig").Engine, "heap") + @offsetOf(heap.Heap, "old_cells");
        try self.memory(.ldrw, 3, cell_reg, Cell.clean_offset);
        try self.cmpImm(3, 0);
        const listed = try self.branch(.eq);
        try self.memory(.strw, 31, cell_reg, Cell.clean_offset);
        try self.memory(.ldr, 3, 23, list);
        try self.memory(.str, 3, cell_reg, @offsetOf(Cell, "old_next"));
        try self.memory(.str, cell_reg, 23, list);
        self.resolveCall(listed);
    }

    fn objectFlag(self: *Assembler, dst: u32, base: u32, comptime name: []const u8) !void {
        const first = @bitOffsetOf(Object.Flags, name);
        const last = first + @bitSizeOf(@FieldType(Object.Flags, name)) - 1;
        try self.memory(.ldrb, dst, base, @offsetOf(Object, "flags"));
        try self.word(0x53000000 | (first << 16) | (last << 10) | rn(dst) | dst); // ubfx
    }

    fn writeBarrier(self: *Assembler, misses: *std.ArrayList(u32)) !void {
        try self.objectFlag(5, 0, "clean");
        try self.cmpImm(5, 0);
        try misses.append(self.allocator, try self.branch(.ne));
    }

    // X0 can hold the callee from an adjacent property read.
    pub fn guardSingleRealm(self: *Assembler) !u32 {
        try self.memory(.ldrb, 1, 23, @offsetOf(@import("vm.zig").Engine, "switched_realm"));
        try self.cmpImm(1, 0);
        return self.branch(.ne);
    }

    pub fn invalidateCaller(self: *Assembler) !void {
        try self.memory(.ldr, 1, 19, @offsetOf(@import("vm.zig").Frame, "code"));
        try self.memory(.ldrb, 2, 1, @offsetOf(bc.Code, "tiering"));
        try self.loadImm(3, @as(u8, @bitCast(bc.TierState{ .invalidated = true })));
        try self.word(0x2a030042); // orr w2,w2,w3
        try self.memory(.strb, 2, 1, @offsetOf(bc.Code, "tiering"));
    }

    fn sameRealm(self: *Assembler, misses: *std.ArrayList(u32)) !void {
        if (self.single_realm) return;
        try self.memory(.ldr, 2, 0, @offsetOf(Object, "realm"));
        try self.memory(.ldr, 1, 23, self.hooks.global.?.realm);
        try self.cmp(1, 2);
        try misses.append(self.allocator, try self.branch(.ne));
    }

    // The outer inline guard reserves one call. Nested calls must
    // still fit the embedder's current limit, even if it was reduced
    // after compilation. Managed and fuel-limited frames never inline.
    pub fn guardInlineDepth(self: *Assembler, frames: u8, misses: *std.ArrayList(u32)) !void {
        if (frames < 2) return;
        const limit = @offsetOf(rt.Engine, "options") + @offsetOf(rt.Options, "max_call_depth");
        try self.memory(.ldr, 1, 23, @offsetOf(rt.Engine, "call_depth"));
        try self.word(0x91000021 | (@as(u32, frames) << 10)); // add x1,x1,#frames
        try self.memory(.ldr, 2, 23, limit);
        try self.cmp(1, 2);
        try misses.append(self.allocator, try self.branch(.hi));
    }

    pub fn guardInlineTarget(self: *Assembler, code: *const bc.Code, misses: *std.ArrayList(u32)) !void {
        try self.ssaCallee(misses);
        try self.ssaTargetCode(code, misses);
    }

    fn functionKind(self: *Assembler) !void {
        try self.memory(.ldrb, 1, 0, Object.storage_offset);
        try self.cmpImm(1, Object.function_tag);
    }

    pub fn ssaCallee(self: *Assembler, misses: *std.ArrayList(u32)) !void {
        try misses.append(self.allocator, try self.guardLoadedObject());
        try self.functionKind();
        try misses.append(self.allocator, try self.branch(.ne));
        try self.sameRealm(misses);
    }

    // Both comparisons share a single exit in planGuards. A non-function
    // skips the payload read with the unequal flags intact.
    fn compareFunction(self: *Assembler, code: *const bc.Code) !void {
        try self.functionKind();
        const skip = try self.branch(.ne);
        try self.memory(.ldr, 1, 0, Object.codeOffset());
        try self.loadImm(2, @intFromPtr(code));
        try self.cmp(1, 2);
        self.here(skip);
    }

    // Keep the untagged callee live on a mismatch for the next arm.
    pub fn ssaTargetCode(self: *Assembler, code: *const bc.Code, misses: *std.ArrayList(u32)) !void {
        try self.memory(.ldr, 1, 0, Object.codeOffset());
        try self.loadImm(2, @intFromPtr(code));
        try self.cmp(1, 2);
        try misses.append(self.allocator, try self.branch(.ne));
        if (self.hooks.tier_controls) {
            try self.memory(.ldrb, 1, 1, @offsetOf(bc.Code, "tiering"));
            try self.word(0x7200043f); // tst w1,#3
            try misses.append(self.allocator, try self.branch(.ne));
        }
    }

    const ssa = @import("jit_inline.zig");
    const lowering = @import("jit_inline_lower.zig");
    const recovery = @import("jit_resume.zig");

    // D16..D27 are volatile across calls. Keep the first twelve tagged
    // live values there until a guard transfers control to reconstruction.
    pub fn ssaStack(self: *Assembler, bytes: u32, reserve: bool) !void {
        if (bytes == 0) return;
        std.debug.assert(bytes < 4096 and bytes % 16 == 0);
        try self.word((if (reserve) @as(u32, 0xd10003ff) else 0x910003ff) | (bytes << 10));
    }

    pub fn ssaDepth(self: *Assembler, depth: u8, misses: *std.ArrayList(u32)) !void {
        try self.memory(.ldr, 1, 23, @offsetOf(@import("vm.zig").Engine, "call_depth"));
        try self.cmpImm(1, @import("execution.zig").managed_start - @as(u32, depth));
        try misses.append(self.allocator, try self.branch(.hs));
    }

    pub fn ssaLoad(self: *Assembler, source: recovery.Source) !void {
        switch (source) {
            .literal => |v| try self.constant(v),
            .input => |r| try self.load(0, r),
            .global => {
                try self.memory(.ldr, 0, 23, self.hooks.global.?.realm);
                try self.memory(.ldr, 0, 0, @offsetOf(@import("vm.zig").Realm, "global"));
            },
            .spill => |slot| if (slot < lowering.registers) {
                try self.word(0x9e660000 | rn(16 + slot)); // fmov x0,dN
            } else try self.memory(.ldr, 0, 31, (slot - lowering.registers) * 8),
        }
    }

    fn ssaFloat(self: *Assembler, source: recovery.Source, dst: u32) !void {
        switch (source) {
            .literal => |v| try self.floatConstant(dst, v),
            .input => |r| try self.memory(.ldrd, dst, 20, r * 8),
            .spill => |slot| if (slot < lowering.registers) {
                try self.word(0x1e604000 | rn(16 + slot) | dst);
            } else try self.memory(.ldrd, dst, 31, (slot - lowering.registers) * 8),
            .global => unreachable,
        }
    }

    fn ssaOperand(self: *Assembler, value: recovery.Source, scratch: u32) !u32 {
        if (lowering.assignedRegister(value, 16)) |reg| return reg;
        try self.ssaFloat(value, scratch);
        return scratch;
    }

    // Join and loop copies preserve every bit, including tagged NaNs.
    // Avoid a round trip through the integer return register.
    pub fn ssaMove(self: *Assembler, source: recovery.Source, dst: u16) !void {
        if (dst < lowering.registers and source != .global) return self.ssaFloat(source, @intCast(16 + dst));
        if (lowering.assignedRegister(source, 16)) |reg| return self.memory(.strd, reg, 31, (dst - lowering.registers) * 8);
        try self.ssaLoad(source);
        try self.ssaSave(dst, false);
    }

    // Keep the data pointer and proven length in x25 and x26.
    pub fn ssaPreserveBacking(self: *Assembler, at: u32, save: bool) !void {
        try self.memory(if (save) .str else .ldr, 25, 31, at);
        try self.memory(if (save) .str else .ldr, 26, 31, at + 8);
    }

    pub fn ssaNextItem(self: *Assembler) !void {
        try self.word(0x91002339); // add x25,x25,#8
    }

    pub fn ssaSave(self: *Assembler, slot: u16, floating: bool) !void {
        if (slot < lowering.registers) {
            const dst: u32 = slot + 16;
            try self.word((if (floating) @as(u32, 0x1e604000) else 0x9e670000) | dst);
        } else try self.memory(if (floating) .strd else .str, 0, 31, (slot - lowering.registers) * 8);
    }

    fn ssaReceiver(self: *Assembler, src: ?recovery.Source, check: bool, misses: *std.ArrayList(u32)) !void {
        if (src) |value| try self.ssaLoad(value);
        if (check) try misses.append(self.allocator, try self.guardLoadedObject()) else try self.word(0xd340bc00);
    }

    // x1 holds the iterator and x2 the uncommitted index. Keep both
    // unchanged on a shape mismatch so recovery visits this key once.
    pub fn ssaEnumNext(self: *Assembler, cursor: recovery.Source, holder: recovery.Source, misses: *std.ArrayList(u32)) !void {
        const items = Object.items_offset + @offsetOf(std.ArrayList(V), "items");
        try self.ssaReceiver(cursor, false, misses);
        try self.memory(.ldr, 1, 0, Object.payloadOffset(.iterator));
        try self.memory(.ldr, 2, 1, @offsetOf(heap.Iterator, "index"));
        try self.memory(.ldr, 0, 1, @offsetOf(heap.Iterator, "target"));
        try self.word(0xd340bc00); // ubfx x0,x0,#0,#48
        try self.memory(.ldr, 3, 0, items + sliceOffset([]V, "len"));
        try self.cmp(2, 3);
        const done = try self.branch(.hs);
        try self.memory(.ldr, 3, 0, items + sliceOffset([]V, "ptr"));
        try self.ssaReceiver(holder, false, misses);
        try self.memory(.ldrw, 0, 0, @offsetOf(Object, "shape"));
        try self.word(0x1e630000); // ucvtf d0,w0
        try self.word(0x9e660000); // fmov x0,d0
        try self.memory(.ldr, 4, 1, @offsetOf(heap.Iterator, "extra"));
        try self.cmp(0, 4);
        try misses.append(self.allocator, try self.branch(.ne));
        try self.word(0xf8627860); // ldr x0,[x3,x2,lsl #3]
        try self.word(0x91000442); // add x2,x2,#1
        try self.memory(.str, 2, 1, @offsetOf(heap.Iterator, "index"));
        const end = try self.decisionJump();
        self.resolveCall(done);
        try self.loadImm(2, 1);
        try self.memory(.strb, 2, 1, @offsetOf(heap.Iterator, "done"));
        try self.constant(V.undef);
        self.resolveCall(end);
    }

    // All path and shape mismatch branches preserve x0.
    pub fn ssaBase(self: *Assembler, src: ?recovery.Source, check: bool, realm: bool, misses: *std.ArrayList(u32)) !void {
        try self.ssaReceiver(src, check, misses);
        if (realm) try self.sameRealm(misses);
    }

    pub fn ssaVariant(self: *Assembler, shape: u32, misses: *std.ArrayList(u32)) !void {
        try self.memory(.ldrw, 2, 0, @offsetOf(Object, "shape"));
        try self.cmpImm(2, shape);
        try misses.append(self.allocator, try self.branch(.ne));
    }

    // Match the ordinary, extensible flag word, current realm and
    // both global identities before attempting the first write.
    fn appendReceiver(self: *Assembler, misses: *std.ArrayList(u32)) !void {
        const Realm = @import("vm.zig").Realm;
        const transition = @import("jit_transition.zig");
        const off = transition.flags_offset;
        try self.memory(.ldrw, 1, 0, off);
        try self.loadImm(2, transition.ordinaryFlags());
        try self.cmp(1, 2);
        try misses.append(self.allocator, try self.branch(.ne));
        try self.memory(.ldr, 2, 0, @offsetOf(Object, "realm"));
        try self.memory(.ldr, 1, 23, self.hooks.global.?.realm);
        try self.cmp(1, 2);
        try misses.append(self.allocator, try self.branch(.ne));
        try self.word(0xaa0003e2); // mov x2,x0
        try self.word(0xf2e00002 | (@as(u32, @backingInt(@import("value.zig").Tag.object)) << 5)); // movk x2,tag,lsl #48
        inline for (.{ "global", "detached_bindings" }) |key| {
            try self.memory(.ldr, 3, 1, @offsetOf(Realm, key));
            try self.cmp(3, 2);
            try misses.append(self.allocator, try self.branch(.eq));
        }
    }

    pub fn appendGuards(self: *Assembler, base: recovery.Source, misses: *std.ArrayList(u32)) !void {
        try self.ssaReceiver(base, true, misses);
        try self.appendReceiver(misses);
    }

    pub fn ssaAppend(self: *Assembler, base: recovery.Source, input: recovery.Source, fixed: @import("jit_transition.zig").Fixed, misses: *std.ArrayList(u32)) !void {
        const target = fixed.target;
        const layout = @offsetOf(Object, "props") + @offsetOf(heap.Properties, "layout");
        try self.ssaReceiver(base, false, misses);
        if (fixed.guard != .installed) {
            const path = fixed.path.*;
            try self.loadImm(1, @intFromPtr(path.layout));
            try self.memory(.ldr, 2, 0, layout);
            try self.cmp(1, 2);
            try misses.append(self.allocator, try self.branch(.ne));
            if (fixed.versioned) {
                const Layout = @import("shapes.zig").Layout;
                if (fixed.parent_mask != 0) {
                    try self.memory(.ldrw, 1, 1, @offsetOf(Layout, "generic"));
                    try self.loadImm(2, fixed.parent_mask);
                    try self.word(0x6a020021); // ands w1,w1,w2
                    try misses.append(self.allocator, try self.branch(.ne));
                }
                try self.loadImm(1, @intFromPtr(target));
                try self.memory(.ldr, 1, 1, @offsetOf(Layout, "wider"));
                try self.cmpImm(1, 0);
                try misses.append(self.allocator, try self.branch(.ne));
            }

            if (fixed.guard == .path or fixed.guard == .full) {
                const holder = try self.guardLinks(path, misses);
                if (path.depth == 0 or path.links[path.depth - 1] == 0)
                    try self.guardNullTail(holder, misses);
            }
            // Leave enrollment and revision invalidation to baseline.
            // Every exit precedes the first write to the receiver.
            if (fixed.guard != .full) try self.writeBarrier(misses);
            try self.memory(.ldrw, 1, 0, @offsetOf(Object, "header") + @offsetOf(@import("value.zig").Header, "revision"));
            try self.cmpImm(1, 0);
            try misses.append(self.allocator, try self.branch(.ne));
        }
        try self.word(0xaa0003e4); // mov x4,x0
        try self.ssaLoad(input);
        try self.guardInput(fixed.input_guard, misses);
        try self.memory(.ldr, 1, 4, Object.values_offset);
        try self.memory(.str, 0, 1, @intCast((target.names.len - 1) * 8));
        try self.loadImm(1, @intFromPtr(target));
        try self.memory(.str, 1, 4, layout);
        try self.loadImm(1, target.id);
        try self.memory(.strw, 1, 4, @offsetOf(Object, "shape"));
    }

    // Keep the tagged input in x0. Clobbers x1 and x2.
    fn guardInput(self: *Assembler, check: @FieldType(@import("jit_transition.zig").Fixed, "input_guard"), misses: *std.ArrayList(u32)) !void {
        switch (check) {
            .none => {},
            .number => {
                try self.word(0xd370fc02); // lsr x2,x0,#48
                try self.cmpImm(2, @intCast(V.boundary >> 48));
                try misses.append(self.allocator, try self.branch(.hs));
            },
            .small => {
                try self.word(0x9e670000); // fmov d0,x0
                try self.word(0x1e780001); // fcvtzs w1,d0
                try self.word(0x1e620020); // scvtf d0,w1
                try self.loadImm(2, 1 << 30);
                try self.word(0x2b020021); // adds w1,w1,w2
                try misses.append(self.allocator, try self.branch(.mi));
                try self.word(0x9e660002); // fmov x2,d0
                try self.cmp(0, 2);
                try misses.append(self.allocator, try self.branch(.ne));
            },
        }
    }

    fn missIf(self: *Assembler, misses: *std.ArrayList(u32), c: Cond) !void {
        try misses.append(self.allocator, try self.branch(c));
    }
    fn heapAt(comptime name: []const u8) u32 {
        return @offsetOf(rt.Engine, "heap") + @offsetOf(heap.Heap, name);
    }

    pub fn pendingCollection(self: *Assembler, misses: *std.ArrayList(u32)) !void {
        inline for (.{ "gc_requested", "scratch_used" }) |flag| {
            try self.memory(.ldrb, 3, 23, @offsetOf(rt.Engine, flag));
            try self.cmpImm(3, 0);
            try self.missIf(misses, .ne);
        }
        try self.memory(.ldr, 3, 23, heapAt("budget"));
        try self.cmpImm(3, 0);
        try self.missIf(misses, .ne);
        inline for (.{ "external_since_gc", "live" }, .{ "byte_threshold", "threshold" }) |what, limit| {
            try self.memory(.ldr, 3, 23, heapAt(what));
            try self.memory(.ldr, 4, 23, heapAt(limit));
            try self.cmp(3, 4);
            try self.missIf(misses, .hs);
        }
    }

    // x1 holds the operand and x2 the prototype of a receiver. Return the
    // object in x4, or zero before any pool state changes. Uses x0..x11.
    fn allocateFresh(self: *Assembler, comptime kind: Fresh) !void {
        var used = false;
        for (self.fresh.items) |site| if (site.kind == kind) {
            self.patchCall(site.at, self.position());
            used = true;
        };
        if (!used) return;
        var misses: std.ArrayList(u32) = .empty;
        defer misses.deinit(self.allocator);
        try self.memory(.ldr, 3, 23, heapAt("budget"));
        try self.cmpImm(3, 0);
        try self.missIf(&misses, .ne);
        if (kind == .record or kind == .pair) {
            try self.memory(.ldr, 3, 1, @offsetOf(shapes.Layout, "wider"));
            try self.cmpImm(3, 0);
            try self.missIf(&misses, .ne);
        }
        try self.memory(.ldr, 5, 23, @offsetOf(rt.Engine, "realm"));
        try self.memory(.ldr, 3, 23, heapAt("realm"));
        try self.cmp(5, 3);
        try self.missIf(&misses, .ne);
        if (kind != .receiver) {
            const proto: rt.Proto = if (kind == .array) .array else .object;
            try self.memory(.ldr, 2, 5, @offsetOf(rt.Realm, "prototypes") + @as(u32, @backingInt(proto)) * @sizeOf(V));
        }
        try self.takeSlot(comptime kind.pool(), &misses);
        try self.placeFresh(kind);
        const members = heapAt("members") + sliceOffset(@FieldType(heap.Heap, "members"), "ptr");
        try self.memory(.ldr, 3, 23, members);
        try self.word(0xf8287864); // str x4,[x3,x8,lsl #3]
        try self.word(0x91000508); // add x8,x8,#1
        try self.memory(.str, 8, 23, heapAt("live"));
        try self.loadImm(3, 1);
        try self.memory(.strb, 3, 19, @offsetOf(rt.Frame, "needs_poll"));
        try self.word(0xd65f03c0);
        for (misses.items) |at| self.here(at);
        try self.loadImm(4, 0);
        try self.word(0xd65f03c0);
    }

    // Leave the first and last slot of a page to the allocator, which then
    // maintains the page lists. x4 is the slot and x8 the live count.
    fn takeSlot(self: *Assembler, comptime name: []const u8, misses: *std.ArrayList(u32)) !void {
        const pool = @FieldType(heap.Heap, name);
        try self.memory(.ldr, 8, 23, heapAt("live"));
        try self.memory(.ldr, 3, 23, heapAt("members") + sliceOffset(@FieldType(heap.Heap, "members"), "len"));
        try self.cmp(8, 3);
        try self.missIf(misses, .hs);
        try self.memory(.ldr, 6, 23, heapAt(name) + @offsetOf(pool, "available"));
        try self.cmpImm(6, 0);
        try self.missIf(misses, .eq);
        try self.memory(.ldr, 9, 6, pool.pageField("used"));
        try self.word(0xd100052a); // sub x10,x9,#1
        try self.cmpImm(10, pool.slots_per_page - 2);
        try self.missIf(misses, .hs);
        try self.word(0x9100052b); // add x11,x9,#1
        try self.memory(.str, 11, 6, pool.pageField("used"));
        try self.memory(.ldr, 4, 6, pool.pageField("free"));
        try self.cmpImm(4, 0);
        const bump = try self.branch(.eq);
        try self.memory(.ldr, 3, 4, 0);
        try self.memory(.str, 3, 6, pool.pageField("free"));
        try self.memory(.ldr, 3, 6, pool.pageField("holes"));
        try self.word(0xd1000463); // sub x3,x3,#1
        try self.memory(.str, 3, 6, pool.pageField("holes"));
        const taken = try self.branch(.al);
        // Without holes the live count is also the next index.
        self.here(bump);
        try self.loadImm(3, pool.slot_bytes);
        try self.word(0x9b031924); // madd x4,x9,x3,x6
        self.here(taken);
    }

    fn placeFresh(self: *Assembler, comptime kind: Fresh) !void {
        const model = kind.model();
        const flags = @offsetOf(Object, "array_flags");
        comptime std.debug.assert(@offsetOf(Object, "header") == 0 and @sizeOf(@import("value.zig").Header) == 8);
        comptime std.debug.assert(@offsetOf(Object, "flags") == flags + 2 and @offsetOf(Object, "data") == flags + 3);
        try self.loadImm(3, std.mem.readInt(u64, std.mem.asBytes(&model.header), .little));
        try self.memory(.str, 3, 4, 0);
        try self.memory(.str, 5, 4, @offsetOf(Object, "realm"));
        try self.memory(.str, 2, 4, @offsetOf(Object, "proto"));
        const layout_at = @offsetOf(Object, "props") + @offsetOf(heap.Properties, "layout");
        const storage_at = @offsetOf(Object, "props") + @offsetOf(heap.Properties, "storage");
        if (kind == .array) {
            // x1 is the length. All elements fit in the object.
            const list = Object.items_offset + @offsetOf(std.ArrayList(V), "items");
            try self.memory(.ldr, 3, 23, heapAt("shapes_table"));
            try self.loadImm(0, @offsetOf(shapes.Table, "array_root"));
            try self.word(0x8b000063); // add x3,x3,x0
            try self.memory(.str, 3, 4, layout_at);
            try self.word(0x91000083 | (@as(u32, Object.local_offset) << 10)); // add x3,x4,#local
            try self.memory(.str, 3, 4, storage_at);
            try self.memory(.str, 3, 4, list + sliceOffset([]V, "ptr"));
            try self.memory(.str, 1, 4, list + sliceOffset([]V, "len"));
            try self.memory(.strw, 1, 4, Object.lengthOffset());
            try self.loadImm(3, shapes.inline_count);
            try self.memory(.str, 3, 4, Object.items_offset + @offsetOf(std.ArrayList(V), "capacity"));
            if (comptime Fresh.listLock()) |lock| try self.memory(.str, 31, 4, lock);
            try self.loadImm(3, @backingInt(model.data.array.elements));
            try self.memory(.strb, 3, 4, Object.elementsOffset());
            try self.loadImm(3, shapes.array);
        } else if (comptime kind.deferred()) {
            try self.memory(.str, 31, 4, layout_at);
            try self.memory(.str, 1, 4, storage_at);
            try self.loadImm(3, model.shape);
        } else {
            try self.memory(.str, 1, 4, layout_at);
            try self.word(0x91000083 | (Object.payloadOffset(.ordinary) << 10)); // add x3,x4,#fields
            try self.memory(.str, 3, 4, storage_at);
            try self.memory(.ldrw, 3, 1, @offsetOf(shapes.Layout, "id"));
        }
        try self.memory(.strw, 3, 4, @offsetOf(Object, "shape"));
        try self.loadImm(3, std.mem.readInt(u32, std.mem.asBytes(&model)[flags..][0..4], .little));
        try self.memory(.strw, 3, 4, flags);
    }

    /// x4 holds a fresh allocation while its fields are stored.
    pub fn freshSlot(self: *Assembler, kind: Fresh, misses: *std.ArrayList(u32)) !void {
        try self.fresh.append(self.allocator, .{ .at = self.position(), .kind = kind });
        try self.word(0x94000000); // bl, patched after the epilogue
        try self.cmpImm(4, 0);
        try self.missIf(misses, .eq);
    }
    pub fn freshPoint(self: *Assembler, point: *const anyopaque) !void {
        try self.ssaPoint(point);
    }
    pub fn freshCount(self: *Assembler, count_: u32) !void {
        try self.loadImm(1, count_);
    }
    pub fn freshLayout(self: *Assembler, current: *const ?*shapes.Layout, misses: *std.ArrayList(u32)) !void {
        try self.loadImm(3, @intFromPtr(current));
        try self.memory(.ldr, 3, 3, 0);
        try self.cmp(3, 1);
        try self.missIf(misses, .ne);
    }
    pub fn freshFlag(self: *Assembler, flag: *const bool, misses: *std.ArrayList(u32)) !void {
        try self.loadImm(3, @intFromPtr(flag));
        try self.memory(.ldrb, 3, 3, 0);
        try self.cmpImm(3, 0);
        try self.missIf(misses, .ne);
    }
    pub fn freshUndefined(self: *Assembler, source: recovery.Source, misses: *std.ArrayList(u32)) !void {
        try self.ssaLoad(source);
        try self.word(0x91000000 | rn(21) | 3 | (@as(u32, V.undef.bits - V.no.bits) << 10)); // add x3,x21,#undefined
        try self.cmp(0, 3);
        try self.missIf(misses, .ne);
    }
    pub fn freshNumber(self: *Assembler, source: recovery.Source, small: bool, misses: *std.ArrayList(u32)) !void {
        try self.ssaLoad(source);
        try self.guardInput(if (small) .small else .number, misses);
    }
    pub fn freshField(self: *Assembler, base: u32, i: usize, source: recovery.Source) !void {
        try self.ssaLoad(source);
        try self.memory(.str, 0, 4, base + @as(u32, @intCast(i)) * @sizeOf(V));
    }
    pub fn freshValue(self: *Assembler) !void {
        try self.word(0xaa0403e0); // mov x0,x4
        try self.word(0xf2e00000 | (@as(u32, @backingInt(@import("value.zig").Tag.object)) << 5)); // movk x0,#tag,lsl #48
    }

    /// The receiver of a constructor whose body is part of the region. The
    /// target guard proved the closure. Its prototype slot is live.
    pub fn ssaReceiverRecord(self: *Assembler, live: u16, plan: *constructs.Inline, address: usize, misses: *std.ArrayList(u32)) !void {
        const table = if (self.hooks.engine) |vm| (if (vm.heap.budget == null and !vm.options.profile) vm.heap.shapes_table else null) else null;
        if (table == null or self.hooks.counters == null or self.hooks.tier_controls) return self.ssaLeaf(live, @intFromPtr(plan), address, misses);
        const slot = @offsetOf(constructs.Program, "prototype");
        var local: std.ArrayList(u32) = .empty;
        defer local.deinit(self.allocator);
        try self.pendingCollection(&local);
        try self.ssaLoad(plan.callee);
        try self.ssaPoint(&plan.program.instance);
        try self.word(0xd340bc00); // untag the constructor
        try self.memory(.ldr, 3, 0, Object.items_offset + @offsetOf(std.ArrayList(V), "items") + sliceOffset([]V, "len"));
        try self.cmpImm(3, 0);
        try self.missIf(&local, .ne);
        try self.memory(.ldrw, 3, 1, slot + @offsetOf(constructs.Slot, "revision"));
        try self.cmpImm(3, 0); // An unstamped slot proves nothing.
        try self.missIf(&local, .eq);
        try self.memory(.ldrw, 4, 0, @offsetOf(Object, "header") + @offsetOf(@import("value.zig").Header, "revision"));
        try self.cmp(3, 4);
        try self.missIf(&local, .ne);
        try self.memory(.ldr, 3, 1, slot + @offsetOf(constructs.Slot, "address"));
        try self.memory(.ldr, 2, 3, 0);
        try self.word(0xd370fc43); // lsr x3,x2,#48
        try self.cmpImm(3, @backingInt(@import("value.zig").Tag.object));
        try self.missIf(&local, .ne);
        try self.freshPoint(&table.?.root);
        try self.freshSlot(.receiver, &local);
        try self.freshValue();
        const end = try self.branch(.al);
        for (local.items) |at| self.here(at);
        try self.ssaLeaf(live, @intFromPtr(plan), address, misses);
        self.here(end);
    }

    // Keep x0 intact for the next operation. Only a successful arm
    // can replace it with the value read from the live prototype.
    pub fn ssaPrototypeKey(self: *Assembler, misses: *std.ArrayList(u32)) !void {
        const rev = @offsetOf(Object, "header") + @offsetOf(@import("value.zig").Header, "revision");
        try self.memory(.ldr, 4, 0, @offsetOf(Object, "proto"));
        try self.word(0xd370fc82); // lsr x2,x4,#48
        try self.cmpImm(2, @backingInt(@import("value.zig").Tag.object));
        try misses.append(self.allocator, try self.branch(.ne));
        try self.word(0xd340bc84); // ubfx x4,x4,#0,#48
        try self.memory(.ldrw, 1, 4, rev);
        try self.memory(.ldrw, 2, 0, @offsetOf(Object, "shape"));
        try self.word(0xaa018044); // orr x4,x2,x1,lsl #32
    }

    pub fn ssaPrototypeVariant(self: *Assembler, key: u64, misses: *std.ArrayList(u32)) !void {
        try self.loadImm(1, key);
        try self.cmp(4, 1);
        try misses.append(self.allocator, try self.branch(.ne));
    }

    pub fn ssaReadSlot(self: *Assembler, address: usize) !void {
        try self.loadImm(1, address);
        try self.memory(.ldr, 0, 1, 0);
    }

    pub fn ssaLoadMethodLink(self: *Assembler) !void {
        try self.memory(.ldrw, 1, 0, @offsetOf(Object, "shape"));
        try self.memory(.ldr, 0, 0, @offsetOf(Object, "proto"));
    }

    pub fn ssaTestArm(self: *Assembler, base: u32) ![2]u32 {
        try self.memory(.ldr, 2, 31, base);
        try self.cmp(0, 2);
        const wrong_link = try self.branch(.ne);
        try self.memory(.ldr, 2, 31, base + 8);
        try self.cmp(1, 2);
        return .{ wrong_link, try self.branch(.ne) };
    }

    pub fn ssaStageArm(self: *Assembler, base: u32) !void {
        try self.memory(.str, 0, 31, base);
        try self.memory(.str, 1, 31, base + 8);
    }

    pub fn ssaClearMethods(self: *Assembler, base: u32, by_path: bool) !void {
        try self.loadImm(0, if (by_path) std.math.maxInt(u64) else lowering.MethodCache.vacant.bits);
        for (0..lowering.MethodCache.count) |i| {
            try self.memory(.str, if (by_path and i != 0) 31 else 0, 31, base + @as(u32, @intCast(i)) * 8);
        }
    }

    // x8 addresses the key through the lookup and target guards.
    pub fn ssaProbeMethod(self: *Assembler, base: u32, index: lowering.MethodCache.Projection) !u32 {
        if (index != .receiver and index != .validated) try self.word(0xaa0403e0); // mov x0,x4
        const shift: u32 = switch (index) {
            .shape => 0,
            .revision => lowering.MethodCache.revision_shift,
            .receiver, .validated => lowering.MethodCache.shift,
        };
        const end: u32 = shift + std.math.log2_int(u32, lowering.MethodCache.count) - 1;
        const src: u32 = if (index == .shape) 2 else 0; // w2 holds the receiver's shape.
        try self.word(0xd3400008 | (shift << 16) | (end << 10) | rn(src)); // ubfx x8,src,#shift,#width
        try self.word(0x910003e9 | (base << 10)); // add x9,sp,#base
        // Read the key directly from the indexed slot. Only a miss
        // or a lookup that also returns a value needs its address.
        try self.word(0xf8687922); // ldr x2,[x9,x8,lsl #3]
        try self.cmp(0, 2);
        const hit = if (index == .validated) try self.branch(.eq) else null;
        try self.word(0x8b080d28); // add x8,x9,x8,lsl #3 (preserves flags)
        if (hit) |at| return at;
        const miss = try self.branch(.ne);
        try self.memory(.ldr, 0, 8, lowering.MethodCache.values);
        return miss;
    }

    pub fn ssaMethodOrdinal(self: *Assembler) !void {
        try self.memory(.ldrw, 9, 8, lowering.MethodCache.ordinals);
    }

    pub fn ssaMethodIs(self: *Assembler, arm: u8) !u32 {
        try self.cmpImm(9, arm);
        return self.branch(.eq);
    }

    pub fn ssaSetMethodOrdinal(self: *Assembler, arm: u8) !void {
        try self.loadImm(9, arm);
        try self.memory(.strw, 9, 8, lowering.MethodCache.ordinals);
    }

    pub fn ifLoadedNullish(self: *Assembler) !u32 {
        try self.word(0x91000aa1); // add x1,x21,#2
        try self.word(0xcb010001); // sub x1,x0,x1
        try self.cmpImm(1, 1);
        return self.branch(.ls);
    }

    pub fn ssaReloadKey(self: *Assembler) !void {
        try self.memory(.ldr, 0, 8, 0);
    }

    pub fn ssaMethodKey(self: *Assembler) !void {
        try self.memory(.str, 0, 8, 0);
    }

    pub fn ssaMethodValue(self: *Assembler) !void {
        try self.memory(.str, 0, 8, lowering.MethodCache.values);
    }

    pub fn ssaLookupPath(self: *Assembler, table: lowering.PathTable, misses: *std.ArrayList(u32)) !void {
        comptime std.debug.assert(@sizeOf(lowering.PathTable.Entry) == 16);
        // Extract three bits without disturbing the complete key in x4.
        const shift: u32 = if (table.revision) 32 else 1;
        try self.word(0xd3400081 | (shift << 16) | ((shift + 2) << 10)); // ubfx x1,x4,#shift,#3
        try self.loadImm(2, @intFromPtr(table.entries));
        try self.word(0x8b011042); // add x2,x2,x1,lsl #4
        try self.memory(.ldr, 1, 2, 0);
        try self.cmp(4, 1);
        try misses.append(self.allocator, try self.branch(.ne));
        try self.memory(.ldr, 0, 2, 8);
        try self.memory(.ldr, 0, 0, 0);
    }

    pub fn ssaCallLocal(self: *Assembler, target: u32) !void {
        try self.word(0x94000000 | (((target -% self.position()) >> 2) & 0x03ffffff)); // bl
    }

    // Keep x0 available for tagged forwarding. x15, x16 and x17 are
    // volatile across runtime calls and private to a leaf SSA region.
    pub fn ssaPinReceiver(self: *Assembler, pin: u1) !void {
        try self.word(0xd340bc10 | @as(u32, pin)); // ubfx x16/17,x0,#0,#48
    }

    pub fn ssaUseReceiver(self: *Assembler, pin: u1) !void {
        try self.word(0xaa0003e0 | rm(16 + @as(u32, pin))); // mov x0,x16/17
    }

    /// A null pin addresses the caller's slot vector. It is loaded by
    /// the dominating checked field access, never by a loop use.
    pub fn ssaSlot(self: *Assembler, pin: ?u1, capture: bool, offset: u32, write: ?recovery.Source, slot: ?u8) !void {
        const base: u32 = if (pin) |p| 16 + @as(u32, p) else 15;
        if (capture) {
            try self.word(0xd340bc00); // clear tag
            try self.memory(.ldr, base, 0, Object.values_offset);
        }
        if (slot) |id| return self.memory(if (write != null) .strd else .ldrd, 16 + @as(u32, id), base, offset);
        if (write) |v| try self.ssaLoad(v);
        try self.memory(if (write != null) .str else .ldr, 0, base, offset);
    }

    fn ssaPreserveReceivers(self: *Assembler, save: bool) !void {
        if (save) {
            try self.word(0xa9bf7fef); // stp x15,xzr,[sp,#-16]!
            try self.word(0xa9bf47f0); // stp x16,x17,[sp,#-16]!
        } else {
            try self.word(0xa8c147f0); // ldp x16,x17,[sp],#16
            try self.word(0xa8c17fef); // ldp x15,xzr,[sp],#16
        }
    }

    /// Preserve x3 (owner), x0 (value), LR, all pins and all tagged FP registers.
    pub fn ssaRememberLeaf(self: *Assembler) !void {
        const mask = lowering.registerMask(lowering.registers);
        try self.word(0x910002a5 | ((V.empty.bits - V.no.bits) << 10)); // add x5,x21,#4
        try self.cmp(0, 5);
        const immediate = try self.branch(.ls);
        try self.ssaPreserveReceivers(true);
        try self.word(0xa9bf7be0); // stp x0,x30,[sp,#-16]!
        try self.word(0xaa0303e0); // mov x0,x3
        try self.ssaTemps(mask, true);
        try self.invoke(@intFromPtr(&lowering.Barriers.enroll));
        try self.ssaTemps(mask, false);
        try self.word(0xaa0003e3); // mov x3,x0
        try self.word(0xa8c17be0); // ldp x0,x30,[sp],#16
        try self.ssaPreserveReceivers(false);
        self.here(immediate);
        try self.word(0xd65f03c0); // ret
    }

    fn ssaField(self: *Assembler, field: *const ssa.Field, write: ?recovery.Source, slot: ?u8, capture: bool, backing: ?u16, misses: *std.ArrayList(u32)) !void {
        if (field.check_shape) {
            var hits: [bc.PropertyCache.ways]u32 = undefined;
            const n = field.shapes.n;
            try self.memory(.ldrw, 2, 0, @offsetOf(Object, "shape"));
            for (field.shapes.ids[0..n], 0..) |shape, i| {
                try self.cmpImm(2, shape);
                if (i + 1 == n) try misses.append(self.allocator, try self.branch(.ne)) else hits[i] = try self.branch(.eq);
            }
            for (hits[0 .. n - 1]) |hit| self.here(hit);
        }
        const entry = field.entry;
        if (entry.shape == @import("shapes.zig").array) {
            if (field.check_backing) {
                const items = Object.items_offset + @offsetOf(std.ArrayList(V), "items");
                try self.memory(.ldr, 4, 0, items + sliceOffset([]V, "len"));
            }
            if (backing != null) {
                std.debug.assert(field.check_backing);
                const items = Object.items_offset + @offsetOf(std.ArrayList(V), "items");
                try self.memory(.ldr, 25, 0, items + sliceOffset([]V, "ptr"));
            }
            try self.memory(.ldrw, 0, 0, Object.lengthOffset());
            if (field.check_backing) {
                try self.cmp(0, 4);
                try misses.append(self.allocator, try self.branch(.hi));
            }
            if (backing != null) try self.word(0x8b000f3a); // add x26,x25,x0,lsl #3
            try self.word(0x1e630000); // ucvtf d0,w0
            return;
        }
        try self.inspectLayout(write != null, entry.offset, misses);
        if (slot) |id| {
            if (write != null and field.barrier != .none) {
                try self.word(0xaa0003e3); // mov x3,x0
                try self.objectFlag(5, 3, "clean");
                try self.cmpImm(5, 0);
                try self.barriers.add(self, try self.branch(.ne), id);
            }
            const embedded = entry.embedded();
            if (write != null and field.barrier != .none) try self.word(0xaa0303e0); // mov x0,x3
            if (embedded == null) try self.memory(.ldr, 0, 0, Object.values_offset);
            if (capture) try self.word(0xaa0003ef); // mov x15,x0
            return self.memory(if (write != null) .strd else .ldrd, 16 + @as(u32, id), 0, embedded orelse entry.offset);
        }
        const direct = entry.embedded();
        if (write) |v| {
            try self.word(0xaa0003e3); // mov x3,x0
            try self.ssaLoad(v);
            if (field.barrier != .none) {
                try self.objectFlag(5, 3, "clean");
                try self.cmpImm(5, 0);
                try self.barriers.add(self, try self.branch(.ne), null);
            }
            if (direct == null) try self.memory(.ldr, 3, 3, Object.values_offset);
            try self.memory(.str, 0, 3, direct orelse entry.offset);
        } else {
            if (direct == null) try self.memory(.ldr, 0, 0, Object.values_offset);
            if (capture) try self.word(0xaa0003ef); // mov x15,x0
            try self.memory(.ldr, 0, 0, direct orelse entry.offset);
        }
    }

    pub fn ssaBranch(self: *Assembler, src: recovery.Source, yes: bool) !u32 {
        try self.ssaLoad(src);
        try self.cmp(0, 21);
        return self.branch(if (yes) .ne else .eq);
    }

    // Nonobjects cannot be arrays. Dictionary receivers include
    // proxies, so keep their existing call and exception behavior.
    pub fn ssaIsArray(self: *Assembler, source: recovery.Source) !u32 {
        comptime std.debug.assert(shapes.dictionary == 0 and shapes.array == 1);
        try self.ssaLoad(source);
        const primitive = try self.guardLoadedObject();
        try self.memory(.ldrw, 0, 0, @offsetOf(Object, "shape"));
        try self.cmpImm(0, shapes.dictionary);
        const uncertain = try self.branch(.eq);
        try self.cmpImm(0, shapes.array);
        try self.ssaCondition(.eq, null);
        const done = try self.decisionJump();
        self.resolveCall(primitive);
        try self.constant(V.no);
        self.resolveCall(done);
        return uncertain;
    }

    fn ssaBool(self: *Assembler, cond: Cond) !void {
        try self.word(0x1a9f07e0 | (@backingInt(cond.invert()) << 12)); // cset w0,cond
    }

    fn ssaCondition(self: *Assembler, cond: Cond, edge: ?*ssa.Edge) !void {
        if (edge) |e| {
            e.branch = try self.branch(if (e.condition == .no) cond.invert() else cond);
        } else {
            try self.ssaBool(cond);
            try self.word(0xaa150000); // orr x0,x0,x21
        }
    }

    fn ssaPredicate(self: *Assembler, kind: ssa.Test, invert: bool, edge: ?*ssa.Edge, live: u16) !void {
        switch (kind) {
            .truthy => try self.truthValue(false, live, false),
            .nil, .undef => {
                try self.word(if (kind == .nil) 0x91000ea1 else 0x91000aa1); // add x1,x21,#tag
                try self.cmp(0, 1);
                return self.ssaCondition(if (invert) .ne else .eq, edge);
            },
            .nullish, .loosely_null => {
                var other: ?u32 = null;
                if (kind == .loosely_null) {
                    const primitive = try self.guardLoadedObject();
                    try self.objectFlag(0, 0, "html_dda");
                    other = try self.decisionJump();
                    self.here(primitive);
                }
                try self.word(0x91000aa1); // add x1,x21,#2
                try self.word(0xcb010000); // sub x0,x0,x1
                try self.cmpImm(0, 1);
                if (other == null) return self.ssaCondition(if (invert) .hi else .ls, edge);
                try self.ssaBool(.ls);
                self.here(other.?);
            },
        }
        if (edge != null) {
            try self.cmpImm(0, 0);
            return self.ssaCondition(if (invert) .eq else .ne, edge);
        }
        if (invert) try self.word(0x52000000);
        try self.word(0xaa150000); // orr x0,x0,x21
    }

    pub fn ssaMask(self: *Assembler, s: ssa.Step, index: usize, forward: bool, equal: ?V) !lowering.MaskEdge {
        const dst: u32 = @intFromBool(forward);
        try self.word(0xd374fc00 | dst); // lsr xd,x0,#52
        try self.cmpImm(dst, s.mask_exponent);
        const at = try self.branch(.hi);
        const resume_at = self.position();
        if (equal) |value| {
            try self.loadImm(1, value.bits);
            try self.word(0xfa411004); // ccmp x0,x1,#4,ne
            try self.ssaCondition(if (s.invert) .ne else .eq, s.branch);
        } else try self.ssaCondition(if (s.invert) .eq else .ne, s.branch);
        return .{ .at = at, .resume_at = resume_at, .step = index, .forward = forward };
    }

    pub fn ssaWideMask(self: *Assembler, value: recovery.Source, exponent: u16, misses: *std.ArrayList(u32)) !void {
        try self.convertWord(try self.ssaOperand(value, 0), 0, misses);
        // Match the comparison above. Z means the bit is set.
        try self.loadImm(1, @as(u32, 1) << @intCast(exponent - 1023));
        try self.word(0x6a20003f); // bics wzr,w1,w0
    }

    pub fn ssaStep(self: *Assembler, s: ssa.Step, values: []const recovery.Source, misses: *std.ArrayList(u32), input: lowering.Input) !void {
        const loaded = input != .source;
        const a = self.allocator;
        const x = values[s.x];
        const receiver: ?recovery.Source = if (loaded) null else x;
        const y = values[s.y];
        var floating = false;
        switch (s.op) {
            .target => |code| {
                if (!loaded) try self.ssaLoad(x);
                try self.guardInlineTarget(code, misses);
            },
            .object => {
                try self.ssaReceiver(receiver, true, misses);
                try self.memory(.ldrw, 2, 0, @offsetOf(Object, "shape"));
                try self.cmpImm(2, @import("shapes.zig").dictionary);
                try misses.append(a, try self.branch(.eq));
            },
            .same_receiver => {
                if (!loaded) try self.ssaLoad(x);
                try self.word(0xaa0003e1); // mov x1,x0
                try self.ssaLoad(y);
                try self.cmp(0, 1);
                try misses.append(a, try self.branch(if (s.invert) .eq else .ne));
            },
            .string => {
                if (!loaded) try self.ssaLoad(x);
                const cc = try self.typeFlags(.string, 0);
                try misses.append(a, try self.branch(cc.invert()));
            },
            .number, .argument_index => {
                if (!loaded) try self.ssaLoad(x);
                try self.cmp(0, 21);
                try misses.append(a, try self.branch(.hs));
                if (s.op == .argument_index) {
                    try misses.appendSlice(a, &try self.indexRange(s.op.argument_index));
                }
            },
            .primitive => |p| {
                if (p.check) {
                    try self.ssaLoad(x);
                    const cc = try self.typeFlags(ssa.Primitive.expected(p.cache.kind), 0);
                    try misses.append(a, try self.branch(cc.invert()));
                }
                if (p.cache.kind == .length) {
                    try self.ssaLoad(x);
                    try self.word(0xd340bc00);
                    try self.memory(.ldr, 0, 0, @offsetOf(@import("value.zig").String, "length"));
                    try self.word(0x9e630000); // ucvtf d0,x0
                    floating = true;
                } else {
                    var stale: [2]?u32 = @splat(null);
                    try self.primitiveValue(&p.cache, &stale);
                    for (stale) |check| if (check) |at| try misses.append(a, at);
                }
            },
            .bound_argument => |index| {
                try self.ssaLoad(x);
                try self.word(0xd340bc00); // ubfx x0,x0,#0,#48
                const items = Object.items_offset + @offsetOf(std.ArrayList(V), "items");
                try self.memory(.ldr, 0, 0, items + sliceOffset([]V, "ptr"));
                try self.memory(.ldr, 0, 0, index * 8);
            },
            .captured, .store_capture => |index| {
                // In a straight-line expression the capture belongs to
                // the physical frame. An inlined call names its closure.
                if (s.x == 0) {
                    try self.memory(.ldr, 0, 19, self.hooks.captures_offset.?);
                } else {
                    try self.ssaLoad(x);
                    try self.word(0xd340bc00); // ubfx x0,x0,#0,#48
                    try self.memory(.ldr, 0, 0, Object.capturesOffset() + sliceOffset([]V, "ptr"));
                }
                try self.memory(.ldr, 0, 0, index * 8);
                try self.word(0xd340bc00);
                const offset = @offsetOf(@import("value.zig").Cell, "value");
                if (s.op == .store_capture) try self.word(0xaa0003e2); // x2 = cell
                if (!s.checked) {
                    try self.memory(.ldr, 0, 0, offset);
                    try self.word(0x910012a1);
                    try self.cmp(0, 1);
                    try misses.append(a, try self.branch(.eq));
                }
                if (s.op == .store_capture) {
                    try self.rememberCell(2);
                    try self.ssaLoad(y);
                    try self.memory(.str, 0, 2, offset);
                }
            },
            .lexical => |kind| {
                try self.ssaLoad(x);
                try self.word(0xd340bc00);
                try self.memory(.ldr, 0, 0, Object.contextOffset());
                const offset: u32 = if (kind == .receiver) @offsetOf(heap.ClosureContext, "lexical_this") else @offsetOf(heap.ClosureContext, "lexical_target");
                try self.memory(.ldr, 0, 0, offset);
                if (kind == .receiver) {
                    try self.word(0xd370fc01); // lsr x1,x0,#48
                    try self.cmpImm(1, @backingInt(@import("value.zig").Tag.cell));
                    try misses.append(a, try self.branch(.eq));
                }
            },
            .store_global => |slot| {
                // The current realm and write epoch prove both the live
                // address and write permission, including watchpoints.
                try self.ssaLoad(x);
                try self.guardGlobal(slot.cache, true, misses);
                try self.memory(.ldr, 2, 2, @offsetOf(bc.GlobalCache, "address"));
                try self.memory(.str, 0, 2, 0);
            },
            .global => |binding| {
                try self.guardGlobal(binding.cache, false, misses);
                try self.memory(.ldr, 2, 2, @offsetOf(bc.GlobalCache, "address"));
                try self.memory(.ldr, 0, 2, 0);
                if (binding.expected) |bits| {
                    try self.loadImm(5, bits);
                    try self.cmp(0, 5);
                    try misses.append(a, try self.branch(.ne));
                } else {
                    try self.word(0x910012a5); // add x5,x21,#4
                    try self.cmp(0, 5);
                    try misses.append(a, try self.branch(.eq));
                }
            },
            .field, .store => |p| {
                if (input != .prepared) try self.ssaReceiver(receiver, p.check_object, misses);
                try self.ssaField(p, if (s.op == .store) y else null, s.field_register, s.capture_slots, s.backing, misses);
                floating = p.entry.shape == @import("shapes.zig").array;
                if (s.field_register != null and !floating) return;
            },
            .property => |p| {
                if (!p.validated) {
                    if (input != .prepared) try self.ssaBase(receiver, p.check_object, p.check_realm, misses);
                    if (s.result == 0 and s.y != 0) {
                        if (p.check_shape) try self.ssaVariant(p.path.layout.?.id, misses);
                        try self.word(0xaa0003e4); // mov x4,x0
                        try self.ssaLoad(y);
                        try self.memory(.ldr, 2, 4, @offsetOf(Object, "proto"));
                        try self.cmp(0, 2);
                        try self.word(0xaa0403e0); // mov x0,x4, preserves flags
                        try misses.append(a, try self.branch(.ne));
                    } else {
                        _ = if (p.check_shape) try self.guardPath(p.path, misses) else try self.guardLinks(p.path, misses);
                    }
                }
                if (s.result != 0) try self.ssaReadSlot(p.path.address);
            },
            .view => |v| {
                try self.ssaReceiver(receiver, v.check_object, misses);
                if (v.check_kind) {
                    try self.objectFlag(4, 0, "direct_kind");
                    try self.cmpImm(4, @backingInt(v.kind));
                    try misses.append(a, try self.branch(.ne));
                }
                try self.memory(.ldr, 3, 0, Object.payloadOffset(.view));
                const fixed = y.fixedIndex();
                if (fixed) |index| {
                    try self.loadImm(12, index);
                } else {
                    try self.ssaFloat(y, 0);
                    try self.word(0x9e78000c); // fcvtzs x12,d0
                }
                if (!s.checked) {
                    try self.memory(.ldr, 1, 3, @offsetOf(heap.View, "direct_len"));
                    try self.cmp(12, 1);
                    try misses.append(a, try self.branch(.hs));
                    if (fixed == null and !s.integral_key) {
                        try self.word(0x9e620181); // scvtf d1,x12
                        try self.fcmp(0, 1);
                        try misses.append(a, try self.branch(.ne));
                    }
                }
                try self.memory(.ldr, 4, 3, @offsetOf(heap.View, "direct_buffer"));
                if (v.check_kind) {
                    try self.memory(.ldrb, 1, 4, @offsetOf(heap.Buffer, "detached"));
                    try self.cmpImm(1, 0);
                    try misses.append(a, try self.branch(.ne));
                }
                if (v.check_mutable) {
                    try self.memory(.ldrb, 1, 4, @offsetOf(heap.Buffer, "immutable"));
                    try self.cmpImm(1, 0);
                    try misses.append(a, try self.branch(.ne));
                }
                try self.memory(.ldr, 15, 4, @offsetOf(heap.Buffer, "bytes") + sliceOffset([]u8, "ptr"));
                try self.memory(.ldr, 1, 3, @offsetOf(heap.View, "offset"));
                try self.word(0x8b0101ef); // add x15,x15,x1
                if (v.write) try self.ssaFloat(values[s.z], 0);
                try self.arrayAccess(v.kind, 0, v.write, true, 0, null, misses);
                floating = true;
            },
            .keyed, .put_keyed => |access| if (access.absence) |hint| {
                std.debug.assert(s.op == .keyed and !loaded);
                try self.ssaLoad(y);
                try self.loadImm(1, hint.key);
                try self.cmp(0, 1);
                try misses.append(a, try self.branch(.ne));
                try self.ssaBase(x, access.check_object, true, misses);
                try self.pathRead(null, hint.path, misses, &hint.path.own);
            } else if (s.enumeratedRead()) {
                std.debug.assert(!loaded);
                try self.ssaReceiver(values[s.z], false, misses);
                try self.memory(.ldr, 2, 0, Object.payloadOffset(.iterator));
                try self.memory(.ldr, 2, 2, @offsetOf(heap.Iterator, "index"));
                try self.word(0xd1000442); // sub x2,x2,#1
                try self.ssaReceiver(receiver, false, misses);
                try self.memory(.ldr, 0, 0, Object.values_offset);
                try self.word(0xf8627800); // ldr x0,[x0,x2,lsl #3]
            } else {
                std.debug.assert(!loaded);
                const write = s.op == .put_keyed;
                try self.ssaLoad(y);
                try self.word(0xaa0003e3); // mov x3,x0
                try self.ssaReceiver(receiver, access.check_object, misses);
                if (access.dictionary) {
                    try self.dictionarySlot(write, misses);
                } else {
                    try self.keySlot(misses);
                    if (write) try self.guardKeyWrite(misses);
                }
                if (access.check_barrier) try self.writeBarrier(misses);
                if (access.dictionary) {
                    try self.memory(.ldr, 2, 4, heap.DictionarySlot.base() + @offsetOf(heap.DictionarySlot, "address"));
                } else try self.keyAddress();
                if (write) try self.ssaLoad(values[s.z]);
                try self.memory(if (write) .str else .ldr, 0, 2, 0);
            },
            .dense_guard => |minimum| {
                try self.ssaReceiver(receiver, true, misses);
                try self.ssaVariant(@import("shapes.zig").array, misses);
                if (s.backing != null) {
                    const items = Object.items_offset + @offsetOf(std.ArrayList(V), "items");
                    try self.memory(.ldr, 25, 0, items + sliceOffset([]V, "ptr"));
                    try self.memory(.ldr, 26, 0, items + sliceOffset([]V, "len"));
                }
                if (minimum != 0) {
                    const items = Object.items_offset + @offsetOf(std.ArrayList(V), "items");
                    try self.memory(.ldr, 4, 0, items + sliceOffset([]V, "len"));
                    try self.cmpImm(4, minimum);
                    try misses.append(a, try self.branch(.lo));
                }
            },
            .element, .put_element => |access| {
                const holes = if (s.insertion) |edge| &edge.misses else misses;
                const items = Object.items_offset + @offsetOf(std.ArrayList(V), "items");
                // A forwarded base is still in x0. Literal FP loads
                // normally use x0 as a scratch register.
                const fixed = y.fixedIndex();
                var src: u32 = 0;
                if (fixed == null and !s.at_cursor) {
                    if (loaded and y == .literal) {
                        try self.loadImm(2, y.literal.bits);
                        try self.word(0x9e670040); // fmov d0,x2
                    } else src = try self.ssaOperand(y, 0);
                }
                std.debug.assert(s.backing == null or (s.op == .element and s.array_proven and !access.check_object));
                if (s.backing == null) try self.ssaReceiver(receiver, access.check_object, misses);
                if (!s.checked and !s.array_proven) try self.ssaVariant(@import("shapes.zig").array, misses);
                if (s.op == .put_element) {
                    if (self.hooks.tier_controls) try misses.append(a, try self.decisionJump());
                    try self.memory(.ldrh, 2, 0, @offsetOf(Object, "array_flags"));
                    try self.loadImm(3, @import("jit_indexed.zig").Resize.intercepted);
                    try self.word(0x6a03005f); // tst w2,w3
                    try misses.append(a, try self.branch(.ne));
                }
                if (fixed) |index| {
                    try self.loadImm(2, index);
                } else if (!s.at_cursor) {
                    try self.word(0x9e780002 | rn(src)); // fcvtzs x2,src
                    if (!s.checked and !s.integral_key) {
                        // FCMP sets NE for a fractional or unordered key.
                        try self.word(0x1e65c001 | rn(src)); // frintz d1,source
                        try self.fcmp(src, 1);
                        try misses.append(a, try self.branch(.ne));
                    }
                }
                if (!s.checked) {
                    if (s.backing == null) try self.memory(.ldr, 4, 0, items + sliceOffset([]V, "len"));
                    try self.cmp(2, if (s.backing != null) 26 else 4);
                    try holes.append(a, try self.branch(.hs));
                }
                if (s.backing == null) try self.memory(.ldr, 3, 0, items + sliceOffset([]V, "ptr"));
                if (s.at_cursor) {
                    std.debug.assert(s.backing != null and s.checked);
                    try self.memory(.ldr, 0, 25, 0);
                } else if (!s.present or s.op == .element) {
                    const data: u32 = if (s.backing != null) 25 else 3;
                    try self.word(0xf8627800 | rn(data)); // ldr x0,[data,x2,lsl #3]
                }
                if (!s.present) {
                    try self.word(0x910012a5);
                    try self.cmp(0, 5);
                    try holes.append(a, try self.branch(.eq));
                }
                if (s.op == .put_element) {
                    try self.ssaLoad(values[s.z]);
                    try self.word(0xf8227860); // str x0,[x3,x2,lsl #3]
                }
            },
            .reference => {
                if (!loaded) try self.ssaLoad(x);
                try misses.append(a, try self.guardLoadedObject());
            },
            .strict, .checked_eq => compare: {
                if (s.op == .strict) if (ShortString.pair(x, y)) |pair| {
                    try self.ssaLoad(pair.other);
                    try self.shortStringFlags(pair.text);
                    try self.ssaCondition(if (s.invert) .ne else .eq, s.branch);
                    break :compare;
                };
                try self.ssaLoad(y);
                try self.word(0xaa0003e1); // mov x1,x0
                try self.ssaLoad(x);
                if (s.op == .strict) {
                    try self.strictBits(s.live_regs);
                } else {
                    if (s.live_regs != 0) try self.ssaTemps(s.live_regs, true);
                    try self.invoke(s.op.checked_eq);
                    if (s.live_regs != 0) try self.ssaTemps(s.live_regs, false);
                    try self.word(0x7100001f | (@import("jit_equality.zig").miss << 10)); // cmp w0,#miss
                    try misses.append(a, try self.branch(.eq));
                }
                try self.word(0x7100001f); // cmp w0,#0
                try self.ssaCondition(if (s.invert) .eq else .ne, s.branch);
            },
            .type_is => |expected| {
                try self.ssaLoad(x);
                const cc = try self.typeFlags(expected, s.live_regs);
                try self.ssaCondition(if (s.invert) cc.invert() else cc, s.branch);
            },
            .typeof => {
                try self.ssaLoad(x);
                if (s.live_regs != 0) try self.ssaTemps(s.live_regs, true);
                try self.invoke(@intFromPtr(&@import("jit.zig").typeValue));
                if (s.live_regs != 0) try self.ssaTemps(s.live_regs, false);
            },
            .identity => {
                if (!loaded) try self.ssaLoad(x);
                if (y == .literal) {
                    try self.loadImm(3, y.literal.bits);
                } else {
                    try self.word(0xaa0003e3); // mov x3,x0
                    try self.ssaLoad(y);
                }
                try self.cmp(0, 3);
                try self.ssaCondition(if (s.invert) .ne else .eq, s.branch);
            },
            .protector => |which| {
                try self.memory(.ldr, 0, 23, @offsetOf(@import("vm.zig").Engine, "protectors"));
                try self.memory(.ldrb, 0, 0, which.offset());
                try self.cmpImm(0, 0);
                try misses.append(a, try self.branch(.eq));
            },
            .builtin => |rev| {
                if (!loaded) try self.ssaLoad(x);
                try misses.append(a, try self.guardLoadedObject());
                try self.sameRealm(misses);
                try self.memory(.ldrw, 1, 0, @offsetOf(Object, "header") + @offsetOf(@import("value.zig").Header, "revision"));
                try self.cmpImm(1, rev);
                try misses.append(a, try self.branch(.ne));
            },
            .numeric_call => |address| {
                try self.ssaFloat(x, 0);
                try self.ssaFloat(y, 1);
                if (s.live_regs != 0) try self.ssaTemps(s.live_regs, true);
                try self.mathCall(address);
                if (s.live_regs != 0) try self.ssaTemps(s.live_regs, false);
                floating = true;
            },
            .math => |op| {
                try self.ssaFloat(x, 0);
                const rhs = if (op == .imul and y == .literal) @import("text.zig").toUint32(y.literal.asNum()) else null;
                if (op.arity() == 2 and rhs == null) try self.ssaFloat(y, 1);
                try self.directMath(op, 0, 0, 1, rhs);
                floating = true;
            },
            .exit => try misses.append(a, try self.decisionJump()),
            .tail_invoke => unreachable,
            .elided, .tail_transfer, .forwarded_call, .math_forward, .math_invocation, .projected_return, .verified_call, .verified_constructor, .header, .back, .edge, .join, .alternate, .resize, .memo, .dense_sum, .reduction, .construct, .new_literal, .enumeration, .copy_record, .descriptor_store, .concat, .join_read, .transition, .membership, .builtin_op, .replace_literal, .array_method, .metadata, .wide => unreachable,
            .number_truth, .number_select => {
                const src = try self.ssaOperand(x, 0);
                if (s.op == .number_select) {
                    try self.ssaLoad(y);
                    try self.word(0xaa0003e3); // mov x3,x0
                    try self.ssaLoad(values[s.z]);
                }
                // Ordered |x| > 0 excludes both zeros and NaN.
                try self.word(0x1e60c001 | rn(src)); // fabs d1,dN
                try self.word(0x1e602028); // fcmp d1,#0.0
                if (s.op == .number_select)
                    try self.word(0x9a80c060) // csel x0,x3,x0,gt
                else
                    try self.ssaCondition(if (s.invert) .le else .gt, s.branch);
            },
            .select, .literal_select => {
                try self.ssaLoad(y);
                try self.word(0xaa0003e3); // mov x3,x0
                try self.ssaLoad(values[s.z]);
                try self.word(0xaa0003e4); // mov x4,x0
                try self.ssaLoad(x);
                if (s.op == .literal_select) {
                    try self.loadImm(1, s.op.literal_select.bits);
                    try self.cmp(0, 1);
                    try self.word(0x9a840060); // csel x0,x3,x4,eq
                } else {
                    try self.cmp(0, 21);
                    try self.word(0x9a841060); // csel x0,x3,x4,ne
                }
            },
            .prototype => {
                try self.ssaLoad(x);
                try self.word(0xd340bc00); // untag first receiver
                try self.memory(.ldr, 0, 0, @offsetOf(Object, "proto"));
            },
            .copy => return self.ssaMove(x, values[s.result].spill),
            .receiver_test => |test_op| {
                if (!loaded) try self.ssaLoad(x);
                s.branch.?.primitive = .{ .at = try self.guardLoadedObject() };
                // x0 stays untagged on the normal receiver path.
                if (test_op.loose) {
                    try self.objectFlag(1, 0, "html_dda");
                    try self.cmpImm(1, 0);
                    s.branch.?.branch = try self.branch(.ne);
                }
                if (test_op.realm) try self.sameRealm(misses);
            },
            .test_value => |kind| {
                if (!loaded) try self.ssaLoad(x);
                try self.ssaPredicate(kind, s.invert, s.branch, s.live_regs);
            },
            .compare => |op| {
                if (s.backing != null) {
                    std.debug.assert(op == .lt);
                    try self.cmp(25, 26);
                    try self.ssaCondition(.lo, s.branch);
                } else {
                    const lhs = try self.ssaOperand(x, 0);
                    const rhs = try self.ssaOperand(y, 1);
                    try self.fcmp(lhs, rhs);
                    try self.ssaCondition(compareOp(op).?, s.branch);
                }
            },
            .word_test => |op| {
                std.debug.assert(s.mask_exponent == 0);
                const lhs = try self.ssaOperand(x, 0);
                const imm_rhs = if (y == .literal) @import("text.zig").toUint32(y.literal.asNum()) else null;
                const rhs = if (imm_rhs == null and op != .bnot) try self.ssaOperand(y, 1) else 1;
                try self.wordResult(op, lhs, rhs, imm_rhs, true, if (s.before != null) misses else null);
                try self.ssaCondition(if (s.invert) .ne else .eq, s.branch);
            },
            .arithmetic => |op| {
                const dst: u32 = lowering.assignedRegister(values[s.result], 16) orelse 0;
                if (op.bitwise()) {
                    const lhs = if (s.word_input) null else try self.ssaOperand(x, 0);
                    const imm_rhs = if (y == .literal) @import("text.zig").toUint32(y.literal.asNum()) else null;
                    const rhs = if (imm_rhs == null and op != .bnot) try self.ssaOperand(y, 1) else 1;
                    try self.wordResult(op, lhs, rhs, imm_rhs, false, if (s.before != null) misses else null);
                    try self.wordNumber(op, dst);
                } else {
                    const lhs = try self.ssaOperand(x, 0);
                    const rhs = try self.ssaOperand(y, 1);
                    try self.floatOp(op, dst, lhs, rhs);
                }
                if (dst != 0) return;
                floating = true;
            },
        }
        if (s.branch == null and s.result != 0) try self.ssaSave(values[s.result].spill, floating);
    }

    pub fn ssaCount(self: *Assembler, offset: u32) !void {
        try self.count(offset, 1);
    }

    pub fn ssaCheckPrimitive(self: *Assembler, nullish: u32) !void {
        try self.word(0x91000aa1); // add x1,x21,#2
        try self.word(0xcb010000); // sub x0,x0,x1
        try self.cmpImm(0, 1);
        self.patch(try self.branch(.ls), nullish);
    }

    pub fn ssaPoint(self: *Assembler, point: *const anyopaque) !void {
        try self.loadImm(1, @intFromPtr(point));
    }

    fn ssaTemps(self: *Assembler, mask: u16, save: bool) !void {
        const bytes = lowering.registers * 8;
        if (save) try self.ssaStack(bytes, true);
        var live = mask;
        while (live != 0) : (live &= live - 1) {
            const i: u32 = @ctz(live);
            if ((live >> @intCast(i)) & 2 != 0) {
                // STP/LDP Dn,Dn+1,[sp,#8*i]. Keep the same contiguous
                // slots for helper arguments and deoptimization recipes.
                const opcode: u32 = if (save) 0x6d000000 else 0x6d400000;
                try self.word(opcode | (i << 15) | ((17 + i) << 10) | (31 << 5) | (16 + i));
                live &= live - 1;
            } else try self.memory(if (save) .strd else .ldrd, @intCast(16 + i), 31, @intCast(8 * i));
        }
        if (!save) try self.ssaStack(bytes, false);
    }

    fn ssaInvoke(self: *Assembler, live: u16, address: usize) !void {
        try self.ssaTemps(live, true);
        try self.word(0xaa1303e0); // mov x0,x19
        try self.word(0x910003e2); // mov x2,sp
        // The helper's argument already points at the contiguous
        // register and spill area. Save the raw copies below it.
        if (self.ssa_pins) try self.ssaPreserveReceivers(true);
        try self.loadImm(16, address);
        try self.word(0xd63f0200); // blr x16
        if (self.ssa_pins) try self.ssaPreserveReceivers(false);
    }

    pub fn ssaTailInvoke(self: *Assembler, slots: u16, bytes: u32) !void {
        try self.ssaInvoke(lowering.registerMask(slots), @intFromPtr(&recovery.tailInvoke));
        try self.ssaStack(lowering.registers * 8 + bytes, false);
        try self.word(0x7100001f);
        try self.jump(.ne, bc.none);
    }

    pub fn ssaOrdinaryComparator(self: *Assembler) !u32 {
        try self.memory(.ldrb, 9, 19, @offsetOf(@import("vm.zig").Frame, "reusable_comparator"));
        try self.word(0x7100013f);
        return self.branch(.eq);
    }
    pub fn ssaComparatorValue(self: *Assembler, n: u8, dst: u16) !void {
        const off = @import("vm.zig").Frame.scratchOffset("field_slots") + @as(u32, n) * 8;
        try self.memory(.ldr, 0, 19, off);
        try self.ssaSave(dst, false);
    }

    pub fn ssaCancelComparator(self: *Assembler) !void {
        try self.memory(.strb, 31, 19, @offsetOf(@import("vm.zig").Frame, "reusable_comparator"));
    }

    pub fn ssaBailout(self: *Assembler, slots: u16, bytes: u32) !void {
        try self.ssaInvoke(lowering.registerMask(slots), @intFromPtr(&recovery.bailout));
        try self.ssaStack(lowering.registers * 8 + bytes, false);
    }
    // The receiver and position have passed the UTF-16 bounds check.
    // Reload the weak window key and block start on every lookup. The
    // extra unit is the next code unit, or zero at the end of the string.
    fn characterWindow(self: *Assembler, point: bool, miss: *[2]u32) !void {
        const Window = @import("value.zig").CharacterWindow;
        const location = self.hooks.characters.?;
        try self.word(0xaa1703e3); // mov x3,x23
        try self.memory(.ldr, 4, 3, location + @offsetOf(Window, "key"));
        try self.cmp(0, 4);
        miss[0] = try self.branch(.ne);
        try self.memory(.ldr, 4, 3, location + @offsetOf(Window, "start"));
        try self.word(0xcb040021); // sub x1,x1,x4
        try self.cmpImm(1, Window.count);
        miss[1] = try self.branch(.hs);
        try self.loadImm(4, location + @offsetOf(Window, "units"));
        try self.word(0x8b040063); // add x3,x3,x4
        try self.word(0x78617860); // ldrh w0,[x3,x1,lsl #1]
        if (point) {
            try self.word(0x530a7c05); // lsr w5,w0,#10
            try self.cmpImm(5, 0x36);
            const single = try self.branch(.ne);
            try self.word(0x91000426); // add x6,x1,#1
            try self.word(0x78667864); // ldrh w4,[x3,x6,lsl #1]
            try self.word(0x530a7c85); // lsr w5,w4,#10
            try self.cmpImm(5, 0x37);
            const unpaired = try self.branch(.ne);
            try self.word(0x0b002880); // add w0,w4,w0,lsl #10
            try self.loadImm(4, 0x35fdc00);
            try self.word(0x4b040000); // sub w0,w0,w4
            self.here(single);
            self.here(unpaired);
        }
    }

    // fcvtzs implements truncation and converts NaN to position zero.
    // Use the UTF-16 length for bounds, and bytes only on ASCII strings.
    pub fn ssaCharacter(self: *Assembler, recv: recovery.Source, position_arg: recovery.Source, point: bool, leaf_misses: *[3]u32) !void {
        const String = @import("value.zig").String;
        try self.ssaFloat(position_arg, 0);
        try self.ssaLoad(recv);
        try self.word(0xd340bc00); // clear tag
        try self.word(0x9e780001); // fcvtzs x1,d0
        try self.memory(.ldr, 2, 0, @offsetOf(String, "length"));
        try self.memory(.ldr, 3, 0, @offsetOf(String, "data") + sliceOffset([]const u8, "len"));
        try self.cmp(1, 2);
        leaf_misses[0] = try self.branch(.hs);
        try self.cmp(2, 3);
        const wide = try self.branch(.ne);
        try self.memory(.ldr, 2, 0, @offsetOf(String, "data") + sliceOffset([]const u8, "ptr"));
        try self.word(0x38616840); // ldrb w0,[x2,x1]
        const ascii_done = try self.branch(.al);
        self.here(wide);
        try self.characterWindow(point, leaf_misses[1..]);
        self.here(ascii_done);
        try self.word(0x1e630000); // ucvtf d0,w0
    }

    // The caller proved array layout. Only insert into spare, writable
    // storage under a live indexed-prototype protector.
    fn arrayWritable(self: *Assembler, misses: *std.ArrayList(u32)) !void {
        const Resize = @import("jit_indexed.zig").Resize;
        const a = self.allocator;
        try self.memory(.ldr, 1, 23, self.hooks.global.?.realm);
        try self.memory(.ldr, 1, 1, @offsetOf(rt.Realm, "prototypes") + @as(u32, @backingInt(rt.Proto.array)) * @sizeOf(V));
        try self.memory(.ldr, 2, 0, @offsetOf(Object, "proto"));
        try self.cmp(1, 2);
        try misses.append(a, try self.branch(.ne));
        try self.memory(.ldr, 1, 23, @offsetOf(rt.Engine, "protectors"));
        try self.memory(.ldrb, 1, 1, @offsetOf(@import("protectors.zig").State, "no_elements"));
        try self.cmpImm(1, 0);
        try misses.append(a, try self.branch(.eq));
        try self.memory(.ldrh, 1, 0, @offsetOf(Object, "array_flags"));
        try self.loadImm(2, Resize.flags_mask);
        try self.word(0x0a020021); // and w1,w1,w2
        try self.cmpImm(1, Resize.flags_required);
        try misses.append(a, try self.branch(.ne));
        try self.writeBarrier(misses);
        try self.objectFlag(1, 0, "extensible");
        try self.cmpImm(1, 0);
        try misses.append(a, try self.branch(.eq));
        try self.memory(.ldrb, 1, 0, Object.elementsOffset());
        try self.cmpImm(1, @backingInt(Object.Elements.embedded));
        try misses.append(a, try self.branch(.hi));
    }

    // A dominating method lookup can prove the layout and realm.
    // Always recheck the prototype, protector, writability and capacity
    // before committing the elements and both lengths.
    pub fn pushSpare(self: *Assembler, receiver: recovery.Source, input: recovery.Source, validated: bool, misses: *std.ArrayList(u32), push_count: u8) !void {
        std.debug.assert(push_count != 0 and push_count <= @import("jit_builtin.zig").max_push);
        std.debug.assert(push_count == 1 or input == .input);
        const items = Object.items_offset + @offsetOf(std.ArrayList(V), "items");
        const a = self.allocator;
        if (validated) try self.ssaReceiver(receiver, false, misses) else {
            try self.ssaBase(receiver, true, true, misses);
            try self.ssaVariant(@import("shapes.zig").array, misses);
        }
        try self.arrayWritable(misses);
        try self.memory(.ldrw, 2, 0, Object.lengthOffset());
        try self.cmpImm(2, std.math.maxInt(u32) - @as(u32, push_count - 1));
        try misses.append(a, try self.branch(.hs));
        try self.memory(.ldr, 1, 0, items + sliceOffset([]V, "len"));
        try self.cmp(1, 2);
        try misses.append(a, try self.branch(.ne));
        try self.memory(.ldr, 1, 0, Object.items_offset + @offsetOf(std.ArrayList(V), "capacity"));
        if (push_count > 1) try self.word(0x91000043 | (@as(u32, push_count - 1) << 10)); // add x3,x2,#push_count-1
        try self.cmp(1, if (push_count == 1) 2 else 3);
        try misses.append(a, try self.branch(.ls));
        try self.memory(.ldr, 3, 0, items + sliceOffset([]V, "ptr"));
        try self.word(0xaa0003e4); // mov x4,x0
        try self.ssaLoad(input);
        try self.word(0xf8227860); // str x0,[x3,x2,lsl #3]
        try self.word(0x11000442); // add w2,w2,#1
        for (1..push_count) |k| {
            try self.load(0, input.input + @as(u32, @intCast(k)));
            try self.word(0xf8227860); // str x0,[x3,x2,lsl #3]
            try self.word(0x11000442); // add w2,w2,#1
        }

        try self.memory(.strw, 2, 4, Object.lengthOffset());
        try self.memory(.str, 2, 4, items + sliceOffset([]V, "len"));
        try self.word(0x1e630040); // ucvtf d0,w2
        try self.word(0x9e660000); // fmov x0,d0
    }

    // Require an ordinary array with an own value in its final
    // tagged slot. No property lookup, callback or allocation can
    // intervene between the last guard and the two length stores.
    pub fn popPacked(self: *Assembler, receiver: recovery.Source, misses: *std.ArrayList(u32)) !void {
        const Resize = @import("jit_indexed.zig").Resize;
        const items = Object.items_offset + @offsetOf(std.ArrayList(V), "items");
        const a = self.allocator;
        try self.ssaBase(receiver, true, true, misses);
        try self.ssaVariant(@import("shapes.zig").array, misses);
        try self.memory(.ldrh, 1, 0, @offsetOf(Object, "array_flags"));
        try self.loadImm(2, Resize.flags_mask);
        try self.word(0x0a020021); // and w1,w1,w2
        try self.cmpImm(1, Resize.flags_required);
        try misses.append(a, try self.branch(.ne));
        try self.memory(.ldrw, 2, 0, Object.lengthOffset());
        try self.memory(.ldr, 1, 0, items + sliceOffset([]V, "len"));
        try self.cmp(1, 2);
        try misses.append(a, try self.branch(.ne));
        try self.cmpImm(2, 0);
        const exhausted = try self.branch(.eq);
        try self.memory(.ldr, 3, 0, items + sliceOffset([]V, "ptr"));
        try self.word(0x51000442); // sub w2,w2,#1
        try self.word(0xf8627863); // ldr x3,[x3,x2,lsl #3]
        try self.word(0x910012a1); // add x1,x21,#4 (hole)
        try self.cmp(3, 1);
        try misses.append(a, try self.branch(.eq));
        try self.memory(.strw, 2, 0, Object.lengthOffset());
        try self.memory(.str, 2, 0, items + sliceOffset([]V, "len"));
        try self.word(0xaa0303e0); // mov x0,x3

        const done = try self.decisionJump();
        self.resolveCall(exhausted);
        try self.constant(V.undef);
        self.resolveCall(done);
    }

    // The dominating push proved a writable, contiguous, non-empty
    // tail. As in arrays.popPacked, slots past the new length are dead.
    pub fn ssaPopPushed(self: *Assembler, receiver: recovery.Source) !void {
        const items = Object.items_offset + @offsetOf(std.ArrayList(V), "items");
        try self.ssaLoad(receiver);
        try self.word(0xd340bc00); // clear tag
        try self.memory(.ldrw, 1, 0, Object.lengthOffset());
        try self.word(0x51000421); // sub w1,w1,#1
        try self.memory(.strw, 1, 0, Object.lengthOffset());
        try self.memory(.str, 1, 0, items + sliceOffset([]V, "len"));
    }

    pub fn ssaReturnPrivate(self: *Assembler, slot: *V) !void {
        try self.loadImm(1, @intFromPtr(slot));
        try self.memory(.str, 0, 1, 0);
    }

    pub fn ssaLeaf(self: *Assembler, live: u16, plan: usize, address: usize, misses: *std.ArrayList(u32)) !void {
        try self.loadImm(1, plan);
        try self.ssaInvoke(live, address);
        try self.ssaTemps(live, false);
        try self.word(0x910012a1); // add x1,x21,#4 (empty)
        try self.cmp(0, 1);
        try misses.append(self.allocator, try self.branch(.eq));
    }

    pub fn accessor(self: *Assembler, ins: bc.Inst, pc: Index, plan: *const @import("jit_accessor.zig").Plan) !void {
        const a = self.allocator;
        var misses: std.ArrayList(u32) = .empty;
        var checks: [4]u32 = undefined;
        const n = try self.planGuards(ins, true, &checks);
        try misses.appendSlice(a, checks[0..n]);
        try self.guardInlineDepth(plan.frames, &misses);
        try self.sameRealm(&misses);
        try self.load(0, plan.receiver);
        var saved = false;
        for (plan.steps[0..plan.len]) |step| {
            if (!saved) try misses.append(a, try self.guardLoadedObject());
            if (step.invoke != null) try self.word(0xaa0003e8); // mov x8,x0 (method receiver)
            if (step.source != .inherited) {
                try self.memory(.ldrw, 2, 0, @offsetOf(Object, "shape"));
                try self.cmpImm(2, if (step.source == .field) step.source.field.shape else @import("shapes.zig").array);
                try misses.append(a, try self.branch(.ne));
            }
            switch (step.source) {
                .field => |entry| {
                    const direct = entry.embedded();
                    if (direct == null) try self.memory(.ldr, 0, 0, Object.values_offset);
                    try self.memory(.ldr, 0, 0, direct orelse entry.offset);
                },
                .inherited => |path| {
                    try self.sameRealm(&misses);
                    try self.pathEntry(null, path, &misses);
                },
                .length => {
                    try self.memory(.ldrw, 0, 0, Object.lengthOffset());
                    try self.word(0x1e630000); // ucvtf d0,w0
                    try self.word(0x9e660000); // fmov x0,d0
                },
                .element => |key| {
                    const items = Object.items_offset + @offsetOf(std.ArrayList(V), "items");
                    if (key.reg == bc.none) {
                        try self.loadImm(2, key.fixed);
                    } else {
                        try self.load(3, key.reg);
                        try self.cmp(3, 21);
                        try misses.append(a, try self.branch(.hs));
                        try self.word(0x9e670060); // fmov d0,x3
                        try self.word(0x9e780002); // fcvtzs x2,d0
                        try self.word(0x9e620041); // scvtf d1,x2
                        try self.word(0x1e612000); // fcmp d0,d1
                        try misses.append(a, try self.branch(.ne)); // fractional or NaN
                    }
                    if (key.from_end) {
                        try self.memory(.ldrw, 4, 0, Object.lengthOffset());
                        try self.word(0xcb020082); // sub x2,x4,x2
                    }
                    try self.memory(.ldr, 4, 0, items + sliceOffset([]V, "len"));
                    try self.cmp(2, 4);
                    try misses.append(a, try self.branch(.hs));
                    try self.memory(.ldr, 3, 0, items + sliceOffset([]V, "ptr"));
                    try self.word(0xf8627860); // ldr x0,[x3,x2,lsl #3]
                    try self.word(0x910012a5); // add x5,x21,#4
                    try self.cmp(0, 5);
                    try misses.append(a, try self.branch(.eq)); // hole or accessor
                },
            }
            saved = step.invoke != null;
            if (step.invoke) |code| {
                try self.guardInlineTarget(code, &misses);
                try self.word(0xaa0803e0); // mov x0,x8
            }
        }
        try self.store(ins.a);
        try self.count(self.hooks.accessor_hits.?, 1);
        try self.nestedHits(plan.frames, plan.tails);
        for (plan.steps[0..plan.len]) |s| try self.count(if (s.source == .element) self.hooks.element_hits_offset.? else self.hooks.property_hits_offset.?, 1);
        try self.cold.add(self, misses.items, ins.op, pc, .{});
    }

    pub fn characterRead(self: *Assembler, ins: bc.Inst, stub: ?Stub, pc: Index, wrapper: ?*const character.Wrapper) !void {
        const String = @import("value.zig").String;
        const Tag = @import("value.zig").Tag;
        var misses: std.ArrayList(u32) = .empty;
        const a = self.allocator;
        var checks: [4]u32 = undefined;
        const count_checks = try self.planGuards(if (wrapper) |w| w.site else ins, true, &checks);
        try misses.appendSlice(a, checks[0..count_checks]);
        var fractional: ?u32 = null;
        if (wrapper) |w| {
            try self.guardInlineDepth(2, &misses);
            // The wrapper must run in this realm. Check the prototype before
            // reading its cached slot, then check the live method identity.
            var stale: [2]?u32 = @splat(null);
            try self.sameRealm(&misses);
            try self.primitiveValue(&w.cache, &stale);
            try misses.append(a, stale[0].?);
            try misses.append(a, try self.guardLoadedObject());
            try self.memory(.ldrw, 1, 0, @offsetOf(Object, "header") + @offsetOf(@import("value.zig").Header, "revision"));
            try self.cmpImm(1, ins.builtinCall().revision);
            try misses.append(a, try self.branch(.ne));
        }
        if (wrapper != null and wrapper.?.text != null) {
            const options = wrapper.?.layouts();
            var done: [bc.PropertyCache.ways]u32 = undefined;
            try misses.append(a, try self.objectGuard(ins.c));
            try self.memory(.ldrw, 2, 0, @offsetOf(Object, "shape"));
            for (options.items[0..options.len], 0..) |pair, i| {
                const field = pair.text;
                try self.cmpImm(2, field.shape);
                const next = try self.branch(.ne);
                if (field.embedded() == null) try self.memory(.ldr, 0, 0, Object.values_offset);
                if (pair.position) |pos| try self.memory(.ldr, 1, 0, pos.embedded() orelse pos.offset);
                try self.memory(.ldr, 0, 0, field.embedded() orelse field.offset);
                if (i + 1 < options.len) {
                    done[i] = try self.branch(.al);
                    self.here(next);
                } else try misses.append(a, next);
            }
            for (done[0 .. options.len - 1]) |at| self.here(at);
        } else {
            try self.load(0, ins.c);
        }
        try self.word(0xd370fc02); // lsr x2,x0,#48
        try self.cmpImm(2, @backingInt(Tag.string));
        try misses.append(a, try self.branch(.ne));
        try self.word(0xd340bc00); // clear tag
        try self.memory(.ldr, 2, 0, @offsetOf(String, "length"));
        try self.memory(.ldr, 3, 0, @offsetOf(String, "data") + sliceOffset([]const u8, "len"));
        const fixed = if (wrapper) |w| w.fixed else null;
        if (ins.e == 0) try self.loadImm(1, 0) else if (fixed) |pos| {
            try self.loadImm(1, @bitCast(@as(i64, pos)));
        } else {
            if (wrapper == null or wrapper.?.position == null) try self.load(1, ins.d);
            try self.cmp(1, 21);
            try misses.append(a, try self.branch(.hs));
            try self.word(0x9e670020); // fmov d0,x1
            try self.word(0x9e780001); // fcvtzs x1,d0 (NaN -> zero)
            if (wrapper != null and wrapper.?.integerIndex()) {
                try self.word(0x9e620021); // scvtf d1,x1
                try self.word(0x1e612000); // fcmp d0,d1
                fractional = try self.branch(.ne);
            }
        }
        if (ins.builtinCall().intrinsic == .at and ins.e != 0) {
            try self.cmpImm(1, 0);
            try self.word(0x8b020024); // add x4,x1,x2
            try self.word(0x9a814081); // csel x1,x4,x1,mi
        }
        try self.cmp(1, 2);
        const outside = try self.branch(.hs);
        const prefix = if (wrapper) |w| w.prefix else null;
        if (prefix != null or (ins.feedback == .cold and wrapper == null)) try misses.append(a, outside);
        try self.cmp(2, 3);
        const wide = try self.branch(.ne);
        try self.memory(.ldr, 2, 0, @offsetOf(String, "data") + sliceOffset([]const u8, "ptr"));
        try self.word(0x38616840); // ldrb w0,[x2,x1]
        const ascii_done = try self.branch(.al);
        self.here(wide);
        var uncached: [2]u32 = undefined;
        try self.characterWindow(ins.builtinCall().intrinsic == .codePointAt, &uncached);
        try misses.appendSlice(a, &uncached);
        var lookup: u32 = undefined;
        if (ins.builtinCall().intrinsic.returnsCharacter()) {
            // The Latin-1 slots are weak and cleared on each collection.
            try self.cmpImm(0, 256);
            try misses.append(a, try self.branch(.hs));
            lookup = self.position();
            self.here(ascii_done);
            try self.loadImm(2, self.hooks.small_strings.?);
            try self.word(0x8b0202e2); // add x2,x23,x2
            try self.word(0xf8607840); // ldr x0,[x2,x0,lsl #3]
            try self.cmpImm(0, 0);
            try misses.append(a, try self.branch(.eq));
            try self.word(0xf2e00000 | (@as(u32, @backingInt(Tag.string)) << 5)); // movk x0,tag,lsl #48
            try self.store(ins.a);
        } else {
            self.here(ascii_done);
            if (prefix) |limit| {
                try self.cmpImm(0, limit);
                try misses.append(a, try self.branch(.hi));
            }
            try self.word(0x1e630000); // ucvtf d0,w0
            try self.memory(.strd, 0, 20, ins.a * 8);
        }
        if (ins.feedback != .cold and prefix == null) {
            const done = try self.branch(.al);
            self.here(outside);
            if (ins.builtinCall().intrinsic == .charAt) {
                try self.loadImm(0, heap.Heap.empty_slot);
                try self.jumpBack(lookup);
            } else {
                try self.constant(if (ins.builtinCall().intrinsic == .charCodeAt) V.nan else V.undef);
                try self.store(ins.a);
            }
            self.here(done);
        }
        if (wrapper != null) {
            if (ins.feedback == .cold and prefix == null) try self.cold.add(self, &.{outside}, ins.op, pc, .{ .builtin = character.bounds });
            if (fractional) |at| try self.cold.add(self, &.{at}, ins.op, pc, .{ .builtin = character.fractional });
            try self.count(self.hooks.character_wrappers.?, 1);
            if (wrapper.?.site.tail) if (self.hooks.tail_calls) |offset| try self.count(offset, 1);
        }
        try self.count(self.hooks.character_hits.?, 1);
        try self.count(self.hooks.inline_hits.?, 1);
        try self.cold.add(self, misses.items, ins.op, pc, .{ .builtin = stub });
    }

    fn primitiveValue(self: *Assembler, cache: *const bc.PrimitiveCache, stale: *[2]?u32) !void {
        const P = bc.PrimitiveCache;
        const g = self.hooks.global.?;
        try self.memory(.ldr, 1, 23, g.realm);
        const revisions = [_]u32{ cache.revision, cache.parent_revision };
        const fields = [_]u32{ P.offset(cache.kind), P.parent_offset };
        for (revisions, fields, 0..) |revision, offset, i| {
            if (revision == 0) break;
            try self.memory(.ldr, 0, 1, offset);
            try self.word(0xd340bc00);
            try self.memory(.ldrw, 2, 0, @offsetOf(Object, "header") + @offsetOf(@import("value.zig").Header, "revision"));
            try self.cmpImm(2, revision);
            stale[i] = try self.branch(.ne);
        }
        if (cache.address != 0) {
            try self.loadImm(2, cache.address);
            try self.memory(.ldr, 0, 2, 0);
        } else {
            try self.word(0x91000aa0); // undefined
            if (self.hooks.missing_hits) |off| try self.count(off, 1);
        }
    }

    pub fn primitiveRead(self: *Assembler, ins: bc.Inst, cache: *const bc.PrimitiveCache) !u32 {
        const P = bc.PrimitiveCache;
        const tag = P.tag(cache.kind);
        try self.load(0, ins.b);
        const wrong_type = switch (tag) {
            .number => blk: {
                try self.cmp(0, 21);
                break :blk try self.branch(.hs);
            },
            .primitive => blk: {
                try self.word(0xcb150001); // sub x1,x0,x21
                try self.cmpImm(1, 1);
                break :blk try self.branch(.hi);
            },
            else => blk: {
                try self.word(0xd370fc02); // lsr x2,x0,#48
                try self.cmpImm(2, @backingInt(tag));
                break :blk try self.branch(.ne);
            },
        };
        var stale: [2]?u32 = @splat(null);
        if (cache.kind == .length) {
            try self.word(0xd340bc00);
            try self.memory(.ldr, 0, 0, @offsetOf(@import("value.zig").String, "length"));
            try self.word(0x9e630000); // ucvtf d0,x0
            try self.memory(.strd, 0, 20, ins.a * 8);
        } else {
            try self.primitiveValue(cache, &stale);
            try self.store(ins.a);
        }
        try self.count(self.hooks.primitive_hits_offset.?, 1);
        const success = try self.branch(.al);
        self.here(wrong_type);
        for (stale) |check| if (check) |at| self.here(at);
        return success;
    }

    // A path owns no JS values. Compare every live prototype revision
    // before following the recorded slot address, even after collection.
    fn guardPath(self: *Assembler, path: @import("access_path.zig").Path, misses: *std.ArrayList(u32)) !u32 {
        return self.guardObservedPath(path, misses, null);
    }

    fn guardObservedPath(self: *Assembler, path: @import("access_path.zig").Path, misses: *std.ArrayList(u32), own: ?*const u32) !u32 {
        const a = self.allocator;
        const rev = @offsetOf(Object, "header") + @offsetOf(@import("value.zig").Header, "revision");
        std.debug.assert(path.next == null);
        if (path.layout != null and !path.layout.?.external) {
            try self.memory(.ldrw, 2, 0, @offsetOf(Object, "shape"));
            try self.cmpImm(2, path.layout.?.id);
        } else {
            try self.loadImm(1, @intFromPtr(path.layout));
            try self.memory(.ldr, 2, 0, @offsetOf(Object, "props") + @offsetOf(heap.Properties, "layout"));
            try self.cmp(1, 2);
        }
        try misses.append(a, try self.branch(.ne));
        if (path.layout == null) {
            try self.memory(.ldrw, 1, 0, rev);
            if (own) |slot| {
                try self.loadImm(2, @intFromPtr(slot));
                try self.memory(.ldrw, 2, 2, 0);
                try self.cmp(1, 2);
            } else try self.cmpImm(1, path.own);
            try misses.append(a, try self.branch(.ne));
        }
        return self.guardLinks(path, misses);
    }

    fn guardNullTail(self: *Assembler, holder: u32, misses: *std.ArrayList(u32)) !void {
        try self.memory(.ldr, 1, holder, @offsetOf(Object, "proto"));
        try self.word(0x91000ea2); // add x2,x21,#3 (null)
        try self.cmp(1, 2);
        try misses.append(self.allocator, try self.branch(.ne));
    }

    fn guardLinks(self: *Assembler, path: @import("access_path.zig").Path, misses: *std.ArrayList(u32)) !u32 {
        const a = self.allocator;
        const rev = @offsetOf(Object, "header") + @offsetOf(@import("value.zig").Header, "revision");
        var holder: u32 = 0; // Keep x0 intact for alternate paths.
        // replacePrototype invalidates the holder's revision before
        // changing its link. After matching that revision the next
        // link is still an object, though its own revision may differ.
        for (path.links[0..path.depth], 0..) |revision, depth| {
            try self.memory(.ldr, 4, holder, @offsetOf(Object, "proto"));
            holder = 4;
            if (depth == 0 or path.links[depth - 1] == 0) {
                try self.word(0xd370fc82); // lsr x2,x4,#48
                try self.cmpImm(2, @backingInt(@import("value.zig").Tag.object));
                try misses.append(a, try self.branch(.ne));
            }
            try self.word(0xd340bc84); // ubfx x4,x4,#0,#48
            try self.memory(.ldrw, 1, 4, rev);
            try self.cmpImm(1, revision);
            try misses.append(a, try self.branch(.ne));
        }
        return holder;
    }

    fn pathEntry(self: *Assembler, ins: ?bc.Inst, path: @import("access_path.zig").Path, misses: *std.ArrayList(u32)) !void {
        try self.pathRead(ins, path, misses, null);
    }

    fn pathRead(self: *Assembler, ins: ?bc.Inst, path: @import("access_path.zig").Path, misses: *std.ArrayList(u32), own: ?*const u32) !void {
        const holder = try self.guardObservedPath(path, misses, own);
        if (path.address == 0) {
            if (path.depth == 0 or path.links[path.depth - 1] == 0)
                try self.guardNullTail(holder, misses);
            try self.word(0x91000aa0); // add x0,x21,#2 (undefined)
            if (self.hooks.missing_hits) |off| try self.count(off, 1);
        } else {
            try self.loadImm(1, path.address);
            try self.memory(.ldr, 0, 1, 0);
        }
        try self.store((ins orelse return).a);
        try self.count(self.hooks.path_hits.?, 1);
        if (path.depth != 0) if (self.hooks.prototype_hits_offset) |off| try self.count(off, 1);
    }

    pub fn copySibling(self: *Assembler, entry: bc.PropertyEntry) !void {
        try self.memory(.str, 0, 4, entry.embedded() orelse entry.offset);
        try self.count(self.hooks.property_hits_offset.?, 1);
    }

    pub fn readSibling(self: *Assembler, entry: bc.PropertyEntry, dest: Index) !void {
        try self.memory(.ldr, 0, 4, entry.embedded() orelse entry.offset);
        try self.store(dest);
        try self.count(self.hooks.property_hits_offset.?, 1);
    }

    // Developer syntax makes layout migration and a field's first
    // overwrite observable. Let the normal miss path update both.
    fn inspectLayout(self: *Assembler, write: bool, offset: ?u32, misses: *std.ArrayList(u32)) !void {
        if (!self.hooks.tier_controls) return;
        const Layout = @import("shapes.zig").Layout;
        try self.memory(.ldr, 5, 0, @offsetOf(Object, "props") + @offsetOf(heap.Properties, "layout"));
        try self.cmpImm(5, 0);
        try misses.append(self.allocator, try self.branch(.eq));
        try self.memory(.ldr, 6, 5, @offsetOf(Layout, "wider"));
        try self.cmpImm(6, 0);
        try misses.append(self.allocator, try self.branch(.ne));
        if (write) {
            const field = (offset orelse return misses.append(self.allocator, try self.branch(.al))) / @sizeOf(V);
            std.debug.assert(field < @import("shapes.zig").max_fields);
            try self.memory(.ldrb, 5, 5, @offsetOf(Layout, "changed") + field / 8);
            const bit = field % 8;
            try self.word(0xd34000a5 | (bit << 16) | (bit << 10)); // ubfx x5,x5,#bit,#1
            try self.cmpImm(5, 0);
            try misses.append(self.allocator, try self.branch(.eq));
        }
    }

    pub fn ssaShapeRead(self: *Assembler, src: recovery.Source, table: *const bc.ShapeTable, misses: *std.ArrayList(u32)) !void {
        try self.ssaReceiver(src, true, misses);
        try self.memory(.ldrw, 2, 0, @offsetOf(Object, "shape"));
        try self.shapeRead(table, misses);
    }

    fn shapeRead(self: *Assembler, table: *const bc.ShapeTable, misses: *std.ArrayList(u32)) !void {
        try self.word(0xd341fc43); // lsr x3,x2,#1
        try self.loadImm(4, @intFromPtr(table));
        try self.memory(.ldrw, 5, 4, @offsetOf(bc.ShapeTable, "mask"));
        try self.memory(.ldr, 4, 4, @offsetOf(bc.ShapeTable, "data"));
        try self.word(0x8a050063); // and x3,x3,x5
        try self.word(0x8b030883); // add x3,x4,x3,lsl #2
        try self.memory(.ldrw, 4, 3, 0);
        try self.word(0xd3405c83); // ubfx x3,x4,#0,#24 (shape)
        try self.cmp(2, 3);
        try misses.append(self.allocator, try self.branch(.ne));
        try self.word(0xd3587c83); // ubfx x3,x4,#24,#8 (index)
        try self.memory(.ldr, 4, 0, Object.values_offset);
        try self.word(0x8b030c84); // add x4,x4,x3,lsl #3
        try self.memory(.ldr, 0, 4, 0);
    }

    pub fn fixedProperty(self: *Assembler, ins: bc.Inst, pc: Index, entries: []const bc.PropertyEntry, table: ?*const bc.ShapeTable, paths: []const @import("access_path.zig").Path, loaded: bool, key: ?@import("jit.zig").IndexInput, numeric_store: bool, typed_entry: ?*u32, grouped: bool) !void {
        const write = ins.op == .set;
        const base = if (write) ins.a else ins.b;
        const prototype = !write and ins.cache().?.readPrototype().revision != 0;
        var misses: std.ArrayList(u32) = .empty;
        var join: std.ArrayList(u32) = .empty;
        if (key) |k| {
            std.debug.assert(k.named and !write and !loaded);
            try self.loadImm(0, ins.cache().?.key.computed.bits);
            try self.load(1, k.source);
            try self.cmp(0, 1);
            try misses.append(self.allocator, try self.branch(.ne));
            try self.store(k.dest);
        }
        try misses.append(self.allocator, if (loaded) try self.guardLoadedObject() else try self.objectGuard(base));
        if (write and typed_entry == null and !numeric_store) {
            // A field with a numeric history can branch on the
            // value tag instead of forcing all writes to promoted objects
            // through the remembered set. A non-number uses the VM barrier.
            if (entries.len == 1 and @import("jit_field.zig").numericStore(self.hooks.engine, entries[0])) {
                // x0 is the untagged receiver until the store completes.
                try self.load(1, ins.c);
                try self.cmp(1, 21);
                try misses.append(self.allocator, try self.branch(.hs));
            } else try self.writeBarrier(&misses);
        }
        if (entries.len != 0) try self.memory(.ldrw, 2, 0, @offsetOf(Object, "shape"));
        if (table) |t| {
            try self.shapeRead(t, &misses);
            try self.store(ins.a);
        } else for (entries, 0..) |entry, i| {
            try self.cmpImm(2, entry.shape);
            const next = try self.branch(.ne);
            if (entry.shape == @import("shapes.zig").array) {
                std.debug.assert(!write);
                try self.memory(.ldrw, 0, 0, Object.lengthOffset());
                try self.word(0x1e630000); // ucvtf d0,w0
                try self.memory(.strd, 0, 20, ins.a * 8);
            } else {
                try self.inspectLayout(write, entry.offset, &misses);
                const direct = entry.embedded();
                if (direct == null) {
                    try self.memory(.ldr, 4, 0, Object.values_offset);
                } else if (grouped) {
                    try self.word(0xaa0003e4); // mov x4,x0, preserve the object across field loads
                }
                const storage: u32 = if (direct != null) 0 else 4;
                if (typed_entry != null) {
                    try self.memory(.strd, 16, storage, direct orelse entry.offset);
                } else if (write) {
                    try self.load(1, ins.c);
                    try self.memory(.str, 1, storage, direct orelse entry.offset);
                } else {
                    try self.memory(.ldr, 0, storage, direct orelse entry.offset);
                    try self.store(ins.a);
                }
            }
            if (i + 1 < entries.len or paths.len != 0 or prototype) {
                try join.append(self.allocator, try self.branch(.al));
                self.here(next);
            } else try misses.append(self.allocator, next);
        }
        if (paths.len != 0) {
            try self.memory(.ldr, 1, 23, self.hooks.global.?.realm);
            try self.memory(.ldr, 2, 0, @offsetOf(Object, "realm"));
            try self.cmp(1, 2);
            try misses.append(self.allocator, try self.branch(.ne));
            var next_path: std.ArrayList(u32) = .empty;
            for (paths, 0..) |p, i| {
                const last = i + 1 == paths.len and !prototype;
                try self.pathEntry(ins, p, if (last) &misses else &next_path);
                if (!last) {
                    try join.append(self.allocator, try self.branch(.al));
                    for (next_path.items) |at| self.here(at);
                    next_path.clearRetainingCapacity();
                }
            }
        }
        if (prototype) try self.prototypeEntry(ins, &misses);
        for (join.items) |at| self.here(at);
        try self.count(self.hooks.property_hits_offset.?, 1);
        if (typed_entry != null) try self.count(self.hooks.typed_fields.?, 1);
        try self.cold.add(self, misses.items, ins.op, pc, .{ .normalized = if (key) |k| k.resume_offset else null, .store_entry = typed_entry });
    }

    /// Outside a register loop the receiver and index can change on every
    /// access. No element address survives a slow path, call or allocation.
    pub fn typedElement(self: *Assembler, ins: bc.Inst, pc: Index, input: ?@import("jit.zig").IndexInput, fixed: ?ViewGuard) !void {
        var misses: std.ArrayList(u32) = .empty;
        try self.typedAccess(ins, input, null, 0, false, fixed, &misses);
        const write = ins.op == .set;
        if (!write) try self.memory(.strd, 16, 20, ins.a * 8);
        try self.count(self.hooks.typed_hits.?, 1);
        try self.cold.add(self, misses.items, ins.op, pc, .{ .normalized = if (input) |k| k.resume_offset else null, .builtin = if (fixed != null or (input != null and input.?.field_source != bc.none)) self.hooks.deopt else null });
    }

    pub fn typedConditionRead(self: *Assembler, base: Index, kind: bc.Indexed, slot: u8, dst: u8, same_view: bool, guards: *std.ArrayList(u32)) !void {
        try self.typedAccess(.{ .op = .get, .b = base, .indexed = kind }, null, slot, dst, same_view, null, guards);
    }

    pub fn typedConditionHit(self: *Assembler, n: u8) !void {
        try self.count(self.hooks.typed_hits.?, n);
        try self.count(self.hooks.typed_conditions.?, 1);
    }

    // A fused condition already has the numeric key in a floating-point
    // register. Use the same receiver, index, and buffer guards either way.
    fn typedAccess(self: *Assembler, ins: bc.Inst, input: ?@import("jit.zig").IndexInput, slot: ?u8, output: u8, same_view: bool, fixed: ?ViewGuard, misses: *std.ArrayList(u32)) !void {
        const write = ins.op == .set;
        const base = if (write) ins.a else ins.b;
        const key = if (input) |k| k.source else if (write) ins.b else ins.c;
        const a = self.allocator;
        // A second read in the same pure condition can reuse the view
        // and backing address. Always check its own index and bound.
        std.debug.assert(!same_view or (!write and slot != null and input == null));
        if (!same_view) {
            try misses.append(a, try self.objectGuard(base));
            if (fixed) |g| {
                try self.memory(.ldrw, 4, 0, @offsetOf(Object, "header") + @offsetOf(@import("value.zig").Header, "revision"));
                try self.cmpImm(4, g.revision);
            } else {
                try self.objectFlag(4, 0, "direct_kind");
                try self.cmpImm(4, @backingInt(ins.indexed));
            }
            try misses.append(a, try self.branch(.ne));
            if (fixed == null) try self.memory(.ldr, 3, 0, Object.payloadOffset(.view)); // x3 = view
        }
        if (slot) |src| {
            try self.word(0x1e604000 | rn(fp(src))); // fmov d0,dN
        } else {
            if (input == null or !input.?.number) try misses.append(a, try self.guard(key)) else try self.load(0, key);
            try self.word(0x9e670000); // fmov d0,x0
        }
        try self.word(0x9e78000c); // fcvtzs x12,d0
        if (fixed) |g| {
            try self.cmpImm(12, g.length);
        } else {
            try self.memory(.ldr, 1, 3, @offsetOf(heap.View, "direct_len"));
            try self.cmp(12, 1);
        }
        try misses.append(a, try self.branch(.hs));
        if (input != null or slot != null) {
            // Round-trip rejects fractions and NaN, which FCVTZS maps to zero.
            try self.word(0x9e620181); // scvtf d1,x12
            try self.fcmp(0, 1);
            try misses.append(a, try self.branch(.ne));
            if (input) |k| try self.memory(.strd, 0, 20, k.dest * 8);
        }
        if (same_view) return self.arrayAccess(ins.indexed, 0, false, true, fp(output), null, misses);
        if (fixed) |g| try self.loadImm(4, g.buffer) else try self.memory(.ldr, 4, 3, @offsetOf(heap.View, "direct_buffer"));
        try self.memory(.ldrb, 1, 4, @offsetOf(heap.Buffer, "detached"));
        try self.cmpImm(1, 0);
        try misses.append(a, try self.branch(.ne));
        if (write) {
            try self.memory(.ldrb, 1, 4, @offsetOf(heap.Buffer, "immutable"));
            try self.cmpImm(1, 0);
            try misses.append(a, try self.branch(.ne));
            try misses.append(a, try self.guard(ins.c));
            try self.word(0x9e670010); // fmov d16,x0
        }
        try self.memory(.ldr, 15, 4, @offsetOf(heap.Buffer, "bytes") + sliceOffset([]u8, "ptr"));
        if (fixed) |g| {
            if (g.offset != 0) {
                try self.loadImm(1, g.offset);
                try self.word(0x8b0101ef);
            }
        } else {
            try self.memory(.ldr, 1, 3, @offsetOf(heap.View, "offset"));
            try self.word(0x8b0101ef); // add x15,x15,x1
        }
        if (input != null and input.?.field_source != bc.none and ins.indexed == .uint32 and ins.feedback == .signed_element) {
            try self.word(0xb86c79e0); // ldr w0,[x15,x12,lsl #2]
            try self.word(0x7100001f); // cmp w0,#0
            const wide = try self.branch(.mi);
            try self.cold.add(self, &.{wide}, .get, input.?.field_source, .{ .builtin = @import("jit_view.zig").widenWord });
            return self.word(0x1e620010); // scvtf d16,w0
        }
        try self.arrayAccess(ins.indexed, 0, write, true, fp(output), null, misses);
    }

    fn prototypeEntry(self: *Assembler, ins: bc.Inst, misses: *std.ArrayList(u32)) !void {
        if (self.hooks.path_hits != null) {
            if (@import("access_path.zig").Path.inherited(ins)) |path| return self.pathEntry(ins, path, misses);
        }
        const a = self.allocator;
        // A stable static name can check the holder directly. The slot
        // address is weak. Check the live holder's nonzero revision
        // before loading its current value, even on a monomorphic site.
        const link = ins.cache().?.readPrototype().*;
        if (ins.e != 0 and link.revision != 0 and link.address != 0 and link.layout == 0 and !link.descriptor) {
            try self.memory(.ldrw, 2, 0, @offsetOf(Object, "header") + @offsetOf(@import("value.zig").Header, "revision"));
            try self.cmpImm(2, link.revision);
            try misses.append(a, try self.branch(.ne));
            try self.loadImm(0, link.address);
            try self.memory(.ldr, 0, 0, 0);
            try self.store(ins.a);
            return;
        }
        // A null layout selects the own dictionary. Otherwise check
        // the immediate prototype after guarding the receiver layout.
        const Cache = bc.PrototypeCache;
        try self.loadImm(4, @intFromPtr(ins.cache().?.readPrototype()));
        if (ins.e == 0) {
            try self.load(3, ins.c);
            try self.memory(.ldr, 1, 4, @offsetOf(Cache, "key"));
            try self.cmp(3, 1);
            try misses.append(a, try self.branch(.ne));
        }
        try self.memory(.ldr, 1, 4, @offsetOf(Cache, "layout"));
        try self.memory(.ldr, 2, 0, @offsetOf(Object, "props") + @offsetOf(heap.Properties, "layout"));
        try self.cmp(2, 1);
        try misses.append(a, try self.branch(.ne));
        try self.cmpImm(1, 0);
        const own = try self.branch(.eq);
        try self.memory(.ldr, 0, 0, @offsetOf(Object, "proto"));
        try self.word(0xd370fc02);
        try self.cmpImm(2, @backingInt(@import("value.zig").Tag.object));
        try misses.append(a, try self.branch(.ne));
        try self.word(0xd340bc00);
        self.here(own);
        try self.memory(.ldrw, 3, 4, @offsetOf(Cache, "revision"));
        try self.memory(.ldrw, 2, 0, @offsetOf(Object, "header") + @offsetOf(@import("value.zig").Header, "revision"));
        try self.cmpImm(2, 0);
        try misses.append(a, try self.branch(.eq));
        try self.cmp(2, 3);
        try misses.append(a, try self.branch(.ne));
        try self.memory(.ldr, 0, 4, @offsetOf(Cache, "address"));
        try self.memory(.ldr, 0, 0, 0);
        try self.store(ins.a);
        if (!self.hooks.inline_counters) return;
        if (self.hooks.prototype_hits_offset) |off| {
            try self.cmpImm(1, 0);
            const skip = try self.branch(.eq);
            try self.count(off, 1);
            self.here(skip);
        }
    }

    pub fn literalElement(self: *Assembler, ins: bc.Inst, pc: Index, key: @import("jit.zig").IndexInput, index: u32) !void {
        const items = Object.items_offset + @offsetOf(std.ArrayList(V), "items");
        // A numeric storage tag proves the slot is present and hole-free.
        // A write, accessor or deletion first switches representation.
        const tag = try self.objectGuard(ins.b);
        try self.memory(.ldrb, 2, 0, Object.elementsOffset());
        try self.cmpImm(2, @backingInt(@import("jit_indexed.zig").numericStorage(ins.feedback).?));
        const storage = try self.branch(.ne);
        try self.memory(.ldr, 2, 0, items + sliceOffset([]V, "len"));
        try self.cmpImm(2, index);
        const bounds = try self.branch(.ls);
        try self.memory(.ldr, 4, 0, items + sliceOffset([]V, "ptr"));
        try self.move(key.dest, key.source);
        try self.memory(.ldr, 0, 4, index * 8);
        try self.store(ins.a);
        try self.count(self.hooks.element_hits_offset.?, 1);
        try self.count(self.hooks.literal_element_hits.?, 1);
        try self.cold.add(self, &.{ tag, storage, bounds }, .get, pc, .{
            .normalized = key.resume_offset,
            .combined = @import("jit_indexed.zig").numberMiss,
        });
    }

    /// Combine ToPropertyKey and a dense element access. Misses stay
    /// before both operations. Resuming at the second instruction must
    /// skip any conversion the caller has already performed.
    pub fn denseElement(self: *Assembler, ins: bc.Inst, pc: Index, input: @import("jit.zig").IndexInput, numeric_store: bool) !void {
        const write = ins.op == .set;
        const base = if (write) ins.a else ins.b;
        const a = self.allocator;
        var misses: std.ArrayList(u32) = .empty;
        try misses.append(a, try self.objectGuard(base));
        try self.memory(.ldrw, 2, 0, @offsetOf(Object, "shape"));
        try self.cmpImm(2, @import("shapes.zig").array);
        try misses.append(a, try self.branch(.ne));
        if (write and !numeric_store) try self.writeBarrier(&misses);
        try self.load(3, input.source);
        // FCMP reports NE for unordered keys as well as fractions.
        // A fixed entry bypasses the numeric conversion and still
        // needs the separate tag check.
        if (input.fixed != null and !input.number) {
            try self.cmp(3, 21);
            try misses.append(a, try self.branch(.hs));
        }
        var access = ins;
        if (input.direct_return) access.a = 0;
        if (input.fixed) |data| {
            const items = Object.items_offset + @offsetOf(std.ArrayList(V), "items");
            try self.memory(.ldr, 4, 0, items + sliceOffset([]V, "len"));
            try self.cmpImm(4, data.extent);
            try misses.append(a, try self.branch(.ne));
            try self.memory(.ldr, 4, 0, items + sliceOffset([]V, "ptr"));
            try self.memory(.ldr, 4, 4, data.offset);
            try self.constant(data.value);
            try self.cmp(0, 4);
            try misses.append(a, try self.branch(.ne));
            try self.store(0);
            try self.count(self.hooks.element_hits_offset.?, 1);
            if (self.hooks.fixed_elements) |hits| try self.count(hits, 1);
        } else try self.denseAccess(access, input, &misses);
        if (input.direct_return) try self.returnValue(.{ .op = .ret, .a = 0 });
        try self.cold.add(self, misses.items, ins.op, pc, .{
            .normalized = input.resume_offset,
            .combined = input.denseMiss(ins, self.hooks),
        });
    }

    // x0 is the receiver, x2 the index, x4 the destination. Extending
    // the initialized prefix may also extend the JS length. Complete
    // all guards before changing either one.
    fn insertElement(self: *Assembler, misses: *std.ArrayList(u32)) !void {
        const a = self.allocator;
        const items = Object.items_offset + @offsetOf(std.ArrayList(V), "items");
        const len = items + sliceOffset([]V, "len");
        try self.word(0xaa0203e6); // mov x6,x2
        try self.arrayWritable(misses);
        try self.memory(.ldr, 1, 0, len);
        try self.cmp(6, 1);
        const inside = try self.branch(.lo);
        try self.memory(.ldr, 1, 0, Object.items_offset + @offsetOf(std.ArrayList(V), "capacity"));
        try self.cmp(6, 1);
        try misses.append(a, try self.branch(.hs));
        try self.cmpImm(6, std.math.maxInt(u32));
        try misses.append(a, try self.branch(.hs));
        try self.memory(.ldrw, 1, 0, Object.lengthOffset());
        try self.cmp(6, 1);
        try misses.append(a, try self.branch(.hi));
        try self.word(0x910004c6); // add x6,x6,#1 (preserve flags)
        const longer = try self.branch(.lo);
        try self.memory(.strw, 6, 0, Object.lengthOffset());
        self.here(longer);
        try self.memory(.str, 6, 0, len);
        self.here(inside);
        try self.count(@offsetOf(@import("vm.zig").Stats, "indexed_insertions"), 1);
    }

    fn denseAccess(self: *Assembler, ins: bc.Inst, input: ?@import("jit.zig").IndexInput, misses: *std.ArrayList(u32)) !void {
        const write = ins.op == .set;
        const a = self.allocator;
        if (write) {
            // Mirror the x86-64 signed 31-bit round trip. Compare bits
            // to exclude -0, NaN and all non-number tags.
            if (self.hooks.tier_controls) {
                try self.load(4, ins.c);
                try self.word(0x9e670081); // fmov d1,x4
                try self.word(0x9e780025); // fcvtzs x5,d1
                try self.word(0x934078a5); // sbfx x5,x5,#0,#31
                try self.word(0x9e6200a1); // scvtf d1,x5
                try self.word(0x9e660025); // fmov x5,d1
                try self.cmp(4, 5);
                try misses.append(a, try self.branch(.ne));
            }
            try self.memory(.ldrh, 5, 0, @offsetOf(Object, "array_flags"));
            comptime std.debug.assert(@import("jit_indexed.zig").Resize.blocked == 0x4000);
            try self.word(0x721200bf); // tst w5,#0x4000
            try misses.append(a, try self.branch(.ne));
        }
        const items = Object.items_offset + @offsetOf(std.ArrayList(V), "items");
        const insert = input != null and @import("jit_indexed.zig").inlineInsert(ins, self.hooks);
        try self.word(0x9e670060); // fmov d0,x3
        try self.word(0x9e780002); // fcvtzs x2,d0
        if (input != null) {
            try self.word(0x1e65c001); // frintz d1,source
            try self.fcmp(0, 1);
            try misses.append(a, try self.branch(.ne));
        }
        try self.memory(.ldr, 4, 0, items + sliceOffset([]V, "len"));
        try self.cmp(2, 4);
        try misses.append(a, try self.branch(if (insert) .hi else .hs));
        try self.memory(.ldr, 3, 0, items + sliceOffset([]V, "ptr"));
        try self.word(0x8b020c64); // add x4,x3,x2,lsl #3
        const end = if (insert) try self.branch(.eq) else undefined;
        const slot: u32 = if (insert) 1 else 0;
        try self.memory(.ldr, slot, 4, 0);
        try self.word(0x91000000 | (4 << 10) | rn(21) | 5);
        try self.cmp(slot, 5);
        if (insert) {
            const present = try self.branch(.ne);
            self.here(end);
            try self.insertElement(misses);
            self.here(present);
        } else try misses.append(a, try self.branch(.eq));
        if (input) |k| if (!k.direct_return) try self.memory(.strd, 0, 20, k.dest * 8);
        if (write) {
            try self.load(0, ins.c);
            try self.memory(.str, 0, 4, 0);
        } else try self.store(ins.a);
        try self.count(self.hooks.element_hits_offset.?, 1);
    }

    // Check the complete key and a live shape or revision before using
    // the slot. No write precedes a guard failure.
    pub fn runtimeKey(self: *Assembler, ins: bc.Inst, pc: Index, key: @import("jit.zig").IndexInput, numeric_store: bool) !void {
        const write = ins.op == .set;
        var misses: std.ArrayList(u32) = .empty;
        try misses.append(self.allocator, try self.objectGuard(if (write) ins.a else ins.b));
        try self.load(3, key.source);
        const dict = ins.cache().?.dictionary_key and self.hooks.dictionary_hits != null;
        if (dict) try self.dictionarySlot(write, &misses) else try self.keySlot(&misses);
        if (write and !numeric_store) try self.writeBarrier(&misses);
        if (key.source != key.dest) try self.memory(.str, 3, 20, key.dest * 8);
        if (dict) {
            try self.memory(.ldr, 2, 4, heap.DictionarySlot.base() + @offsetOf(heap.DictionarySlot, "address"));
        } else try self.keyAddress();
        if (write) {
            try self.load(1, ins.c);
            try self.memory(.str, 1, 2, 0);
        } else {
            try self.memory(.ldr, 0, 2, 0);
            try self.store(ins.a);
        }
        try self.count(if (dict) self.hooks.dictionary_hits.? else self.hooks.runtime_key_hits.?, 1);
        try self.cold.add(self, misses.items, ins.op, pc, .{ .normalized = key.resume_offset });
    }

    fn keyIndex(self: *Assembler, comptime sets: usize) !void {
        const shift = heap.key_shift;
        comptime std.debug.assert(std.math.isPowerOfTwo(sets));
        const width: comptime_int = @ctz(sets);
        try self.word(0xd3400064 | (shift << 16) | ((shift + width - 1) << 10)); // ubfx x4,x3,#shift,#width
    }

    // Use the key's identity and the receiver's nonzero revision. A
    // write also requires a writable property and no live dependency.
    fn dictionarySlot(self: *Assembler, write: bool, misses: *std.ArrayList(u32)) !void {
        const Slot = heap.DictionarySlot;
        const slots = Slot.base();
        comptime std.debug.assert(Slot.count == 256);
        try self.keyIndex(Slot.count);
        try self.word(0x8b040484); // add x4,x4,x4,lsl #1
        try self.word(0x8b040ee4); // add x4,x23,x4,lsl #3
        try self.memory(.ldr, 5, 4, slots + @offsetOf(Slot, "key"));
        try self.cmp(5, 3);
        try misses.append(self.allocator, try self.branch(.ne));
        try self.memory(.ldrw, 2, 0, @offsetOf(Object, "header") + @offsetOf(@import("value.zig").Header, "revision"));
        try self.cmpImm(2, 0);
        try misses.append(self.allocator, try self.branch(.eq));
        const rev = if (write) @as(u32, @offsetOf(Slot, "write")) else @offsetOf(Slot, "read");
        try self.memory(.ldrw, 5, 4, slots + rev);
        try self.cmp(2, 5);
        try misses.append(self.allocator, try self.branch(.ne));
        if (write) try self.guardKeyWrite(misses);
    }

    fn guardKeyWrite(self: *Assembler, misses: *std.ArrayList(u32)) !void {
        try self.memory(.ldrb, 5, 0, @offsetOf(Object, "array_flags"));
        try self.word(0xd3400000 | (heap.DictionarySlot.watch_bit << 16) | (heap.DictionarySlot.watch_bit << 10) | rn(5) | 5);
        try self.cmpImm(5, 0);
        try misses.append(self.allocator, try self.branch(.ne));
    }

    // x0 holds the untagged object and x3 the tagged key.
    fn keySlot(self: *Assembler, misses: *std.ArrayList(u32)) !void {
        const Slot = heap.KeySlot;
        const slots = Slot.address();
        comptime std.debug.assert(Slot.second < 4096);
        try self.keyIndex(Slot.sets);
        try self.word(0x8b0412e4); // add x4,x23,x4,lsl #4
        try self.memory(.ldrw, 2, 0, @offsetOf(Object, "shape"));
        try self.memory(.ldr, 5, 4, slots + @offsetOf(Slot, "key"));
        try self.cmp(5, 3);
        const second = try self.branch(.ne);
        try self.memory(.ldrw, 5, 4, slots + @offsetOf(Slot, "shape"));
        try self.cmp(2, 5);
        const hit = try self.branch(.eq);
        self.here(second);
        try self.word(0x91000000 | (Slot.second << 10) | rn(4) | 4); // add x4,x4,#second
        try self.memory(.ldr, 5, 4, slots + @offsetOf(Slot, "key"));
        try self.cmp(5, 3);
        try misses.append(self.allocator, try self.branch(.ne));
        try self.memory(.ldrw, 5, 4, slots + @offsetOf(Slot, "shape"));
        try self.cmp(2, 5);
        try misses.append(self.allocator, try self.branch(.ne));
        self.here(hit);
    }

    fn keyAddress(self: *Assembler) !void {
        const Slot = heap.KeySlot;
        const slots = Slot.address();
        comptime std.debug.assert(Slot.count == 256);
        try self.memory(.ldrw, 4, 4, slots + @offsetOf(Slot, "offset"));
        try self.memory(.ldr, 2, 0, Object.values_offset);
        try self.word(0x8b040042); // add x2,x2,x4
    }

    fn readKeySlot(self: *Assembler, misses: *std.ArrayList(u32)) !void {
        try self.keySlot(misses);
        try self.keyAddress();
        try self.memory(.ldr, 0, 2, 0);
    }

    pub fn keyedCall(self: *Assembler, plan: @import("jit_keyed.zig"), misses: *std.ArrayList(u32)) !void {
        // x0 still holds the actual closure after the call-site guard.
        try self.sameRealm(misses);
        switch (plan.key) {
            .parameter => |reg| try self.load(3, reg),
            .capture => |index| {
                try self.memory(.ldr, 3, 0, Object.capturesOffset() + sliceOffset([]V, "ptr"));
                try self.memory(.ldr, 3, 3, index * 8);
                try self.word(0xd340bc63); // ubfx x3,x3,#0,#48
                try self.memory(.ldr, 3, 3, @offsetOf(@import("value.zig").Cell, "value"));
            },
        }
        try misses.append(self.allocator, try self.objectGuard(plan.object));
        if (plan.loose_null) {
            try self.objectFlag(1, 0, "html_dda");
            try self.cmpImm(1, 0);
            try misses.append(self.allocator, try self.branch(.ne));
        }
        try self.readKeySlot(misses);
        try self.count(self.hooks.runtime_key_hits.?, 1);
        try self.count(self.hooks.keyed_calls.?, 1);
    }

    pub fn property(self: *Assembler, ins: bc.Inst, pc: Index) !void {
        const write = ins.op == .set;
        const base = if (write) ins.a else ins.b;
        const key = if (write) ins.b else ins.c;
        const a = self.allocator;
        var misses: std.ArrayList(u32) = .empty;
        try misses.append(a, try self.objectGuard(base));
        if (write) try self.writeBarrier(&misses);
        // x0 = object, w2 = shape, x3 = key.
        try self.memory(.ldrw, 2, 0, @offsetOf(Object, "shape"));
        try self.cmpImm(2, 0);
        const dictionary = try self.branch(.eq);
        if (write) try misses.append(a, dictionary);
        const index = if (ins.e == 0) blk: {
            try self.load(3, key);
            try self.cmp(3, 21);
            break :blk try self.branch(.lo);
        } else null;
        var inherited: std.ArrayList(u32) = .empty;
        try self.namedEntry(ins.cache().?, ins.e == 0, if (write) &misses else &inherited);
        try self.cmpImm(2, @import("shapes.zig").array);
        const length = try self.branch(.eq);
        if (write) try misses.append(a, length);
        try self.inspectLayout(write, null, &misses);
        try self.memory(.ldrw, 5, 4, @offsetOf(bc.PropertyEntry, "offset"));
        try self.memory(.ldr, 4, 0, Object.values_offset);
        try self.word(0x8b050084); // add x4,x4,x5
        // Compact layouts contain writable data fields exclusively.
        if (write) {
            try self.load(0, ins.c);
            try self.memory(.str, 0, 4, 0);
        } else {
            try self.memory(.ldr, 0, 4, 0);
            try self.store(ins.a);
            const loaded = try self.branch(.al);
            self.here(length);
            try self.memory(.ldrw, 0, 0, Object.lengthOffset());
            try self.word(0x1e630000); // ucvtf d0,w0
            try self.memory(.strd, 0, 20, ins.a * 8);
            self.here(loaded);
        }
        const named_count = self.position();
        try self.count(self.hooks.property_hits_offset.?, 1);
        const named_done = try self.branch(.al);
        const indexed_done = if (index) |at| blk: {
            self.here(at);
            try self.cmpImm(2, @import("shapes.zig").array);
            try misses.append(a, try self.branch(.ne));
            try self.denseAccess(ins, null, &misses);
            break :blk try self.branch(.al);
        } else null;
        if (!write) {
            for (inherited.items) |at| self.here(at);
            self.here(dictionary);
            try self.prototypeEntry(ins, &misses);
            self.patch(try self.branch(.al), named_count);
        }
        try self.cold.add(self, misses.items, ins.op, pc, .{});
        self.here(named_done);
        if (indexed_done) |at| self.here(at);
    }

    /// FCVTZS saturates at the signed limits. For exponents 63 through
    /// 83, recover the low 32 bits directly from the stored significand.
    /// Larger magnitudes, NaN and infinities convert to zero.
    fn truncate32(self: *Assembler, src: u32, dst: u32) !void {
        try self.convertWord(src, dst, null);
    }

    fn convertWord(self: *Assembler, src: u32, dst: u32, tag_misses: ?*std.ArrayList(u32)) !void {
        try self.word(0x9e660000 | rn(src) | 9); // fmov x9,dN
        try self.word(0xd374f92a); // ubfx x10,x9,#52,#11
        try self.cmpImm(10, 1086);
        const large = try self.branch(.hs);
        try self.word(0x9e780000 | rn(src) | dst);
        const done = try self.branch(.al);
        self.here(large);
        // Every boxed tag has the all-ones exponent. Only the large
        // lane needs to distinguish it from a genuine Number.
        if (tag_misses) |misses| {
            try self.cmp(9, 21);
            try misses.append(self.allocator, try self.branch(.hs));
        }
        try self.loadImm(dst, 0);
        try self.cmpImm(10, 1107);
        const zero = try self.branch(.hs);
        try self.word(0xd1000000 | (1075 << 10) | rn(10) | 10);
        try self.word(0x1aca2120 | dst); // lsl wN,w9,w10
        try self.cmpImm(9, 0);
        try self.word(0x5a805400 | rm(dst) | rn(dst) | dst); // cneg wN,wN,mi
        self.here(zero);
        self.here(done);
    }

    fn wordResult(self: *Assembler, op: Op, x: ?u32, y: u32, rhs: ?u32, comptime test_only: bool, tag_misses: ?*std.ArrayList(u32)) !void {
        if (x) |src| try self.convertWord(src, 0, tag_misses);
        if (op == .bnot) {
            try self.word(0x2a2003e0); // mvn w0,w0
        } else {
            if (test_only and op == .band) {
                if (rhs) |value| {
                    // Encode one contiguous run of ones as a rotated
                    // 32-bit logical immediate. Zero and -1 are reserved.
                    if (value != 0 and value != 0xffffffff) {
                        const shift: u5 = @intCast(@ctz(value));
                        const bits = value >> shift;
                        if (bits & (bits + 1) == 0) {
                            const r: u32 = @as(u5, 0) -% shift;
                            const s: u32 = @popCount(bits) - 1;
                            return self.word(0x7200001f | (r << 16) | (s << 10)); // tst w0,#mask
                        }
                    }
                }
            }
            if (rhs) |value| try self.loadImm(1, value) else try self.convertWord(y, 1, tag_misses);
            if (test_only and op == .band) return self.word(0x6a01001f); // tst w0,w1
            const inst: u32 = switch (op) {
                .band => 0x0a000000,
                .bor => 0x2a000000,
                .bxor => 0x4a000000,
                .shl => 0x1ac02000,
                .shr => 0x1ac02800,
                .ushr => 0x1ac02400,
                else => unreachable,
            };
            try self.word(inst | rm(1));
        }
        if (test_only) try self.word(0x7100001f); // cmp w0,#0
    }

    fn integerOp(self: *Assembler, op: Op, dst: u32, x: u32, y: u32, rhs: ?u32) !void {
        try self.wordResult(op, x, y, rhs, false, null);
        try self.wordNumber(op, dst);
    }

    fn wordNumber(self: *Assembler, op: Op, dst: u32) !void {
        try self.word((if (op == .ushr) @as(u32, 0x1e630000) else 0x1e620000) | dst);
    }
    /// FP unordered sets NZCV=0011. MI/LS and GT/GE all reject it.
    fn compareOp(op: Op) ?Cond {
        return switch (op) {
            .lt => .mi,
            .le => .ls,
            .gt => .gt,
            .ge => .ge,
            .eq, .strict_eq => .eq,
            .ne, .strict_ne => .ne,
            else => null,
        };
    }
    fn floatOp(self: *Assembler, op: Op, dst: u32, x: u32, y: u32) !void {
        switch (op) {
            .pos, .to_numeric => if (dst != x) try self.word(0x1e604000 | rn(x) | dst),
            .neg => try self.word(0x1e614000 | rn(x) | dst),
            else => {
                const inst: u32 = switch (op) {
                    .add, .inc => 0x1e602800,
                    .sub, .dec => 0x1e603800,
                    .mul => 0x1e600800,
                    .div => 0x1e601800,
                    else => unreachable,
                };
                try self.word(inst | rn(x) | rm(y) | dst);
            },
        }
    }
    pub fn wordInput(self: *Assembler, reg: Index, rhs: bool, misses: *std.ArrayList(u32)) !void {
        const dst: u32 = @intFromBool(rhs);
        try self.memory(.ldrd, 0, 20, reg * 8);
        try self.word(0x1e780000 | dst); // fcvtzs wN,d0
        try self.word(0x1e620001 | rn(dst)); // scvtf d1,wN
        try self.word(0x9e660002); // fmov x2,d0
        try self.word(0x9e660023); // fmov x3,d1
        try self.cmp(2, 3); // compare bits to distinguish both zero signs
        try misses.append(self.allocator, try self.branch(.ne));
    }

    pub fn wordOp(self: *Assembler, step: @import("jit_word.zig").Step, misses: *std.ArrayList(u32)) !void {
        const op = step.op;
        const bits: u32 = @bitCast(step.rhs orelse 0);
        const a = self.allocator;
        if (step.rhs == null and (op == .div or op == .mod)) {
            try self.word(0x7100003f); // cmp w1,#0
            try misses.append(a, try self.branch(.eq));
            if (op == .div) {
                const positive = try self.branch(.pl);
                try self.word(0x7100001f);
                try misses.append(a, try self.branch(.eq));
                self.here(positive);
            } else {
                try self.word(0x7100001f);
                try misses.append(a, try self.branch(.mi));
            }
            try self.word(0x1ac10c02); // sdiv w2,w0,w1
            if (op == .mod) return self.word(0x1b018040); // msub w0,w2,w1,w0
            try self.word(0x9b217c43); // smull x3,w2,w1
            try self.word(0xeb20c07f); // cmp x3,w0,sxtw (overflow or inexact)
            try misses.append(a, try self.branch(.ne));
            return self.word(0x2a0203e0); // mov w0,w2
        }
        if (step.rhs != null) try self.loadImm(1, if (op == .mod or op == .div) bits - 1 else bits);
        switch (op) {
            .add, .sub => {
                try self.word(if (op == .add) 0x2b010000 else 0x6b010000); // adds/subs w0,w0,w1
                try misses.append(a, try self.branch(.vs));
            },
            .mul => {
                if (step.rhs) |rhs| {
                    if (rhs <= 0) {
                        try self.word(0x7100001f); // cmp w0,#0
                        try misses.append(a, try self.branch(if (rhs == 0) .mi else .eq));
                    }
                } else try self.word(0x4a010002); // eor w2,w0,w1
                try self.word(0x9b217c00); // smull x0,w0,w1
                try self.word(0xeb20c01f); // cmp x0,w0,sxtw
                try misses.append(a, try self.branch(.ne));
                if (step.rhs == null) {
                    try self.word(0x7100001f);
                    const nonzero = try self.branch(.ne);
                    try self.word(0x7100005f); // cmp w2,#0
                    try misses.append(a, try self.branch(.mi));
                    self.here(nonzero);
                }
            },
            .div => {
                try self.word(0x6a01001f); // tst w0,w1
                try misses.append(a, try self.branch(.ne));
                try self.word(0x13007c00 | rm(@ctz(bits))); // asr w0,w0,log2(k)
            },
            .mod => {
                try self.word(0x7100001f);
                try misses.append(a, try self.branch(.mi));
                try self.word(0x0a010000);
            },
            .band => try self.word(0x0a010000),
            .bor => try self.word(0x2a010000),
            .bxor => try self.word(0x4a010000),
            .shl => try self.word(0x1ac12000),
            .shr => try self.word(0x1ac12800),
            .ushr => {
                try self.word(0x1ac12400);
                if (step.rhs == null or bits & 31 == 0) {
                    try self.word(0x7100001f);
                    try misses.append(a, try self.branch(.mi));
                }
            },
            else => unreachable,
        }
    }

    pub fn wordCommit(self: *Assembler, dst: Index, chain: bool) !void {
        try self.word(0x1e620000); // scvtf d0,w0
        try self.memory(.strd, 0, 20, dst * 8);
        if (self.hooks.word_hits) |hits| try self.count(hits, 1);
        if (chain) if (self.hooks.word_chains) |hits| try self.count(hits, 1);
    }

    pub fn numeric(self: *Assembler, ins: bc.Inst, pc: Index, known: []bool, immediate: ?u32, consumer: ?bc.Inst, missing: bool) !void {
        const update = ins.op == .inc or ins.op == .dec;
        const unary = update or ins.op == .bnot or ins.op == .neg or ins.op == .pos or ins.op == .to_numeric;
        // With one numeric operand every non-number is an unordered
        // NaN for strict comparison. This proves nothing about its tag.
        const strict_cmp = ins.op == .strict_eq or ins.op == .strict_ne;
        std.debug.assert(!strict_cmp or known[ins.b] or known[ins.c]);
        const left = if (strict_cmp or known[ins.b]) null else try self.guard(ins.b);
        if (!strict_cmp and !missing) known[ins.b] = true;
        const right = if (strict_cmp or unary or known[ins.c]) null else try self.guard(ins.c);
        if (!unary and !strict_cmp and !missing) known[ins.c] = true;
        try self.memory(.ldrd, 0, 20, ins.b * 8);
        if (!unary and immediate == null) try self.memory(.ldrd, 1, 20, ins.c * 8);
        if (update) try self.floatConstant(1, V.int(1));
        if (compareOp(ins.op)) |c| {
            try self.fcmp(0, 1);
            if (consumer) |use| {
                try self.jump(if (use.op == .if_true) c else c.invert(), use.b);
            } else {
                try self.word(0x9a9506a0 | (@backingInt(c.invert()) << 12)); // cinc x0,x21,cond
                try self.store(ins.a);
            }
            known[ins.a] = false;
        } else {
            if (ins.op == .mod or ins.op == .pow) try self.mathCall(@import("arithmetic.zig").numericTarget(ins.op)) else if (ins.op.bitwise()) try self.integerOp(ins.op, 0, 0, 1, immediate) else try self.floatOp(ins.op, 0, 0, 1);
            try self.memory(.strd, 0, 20, ins.a * 8);
            known[ins.a] = true;
        }
        if (missing) return @import("jit_indexed.zig").coldArithmetic(self, ins, pc, left, right);
        if (left != null or right != null) {
            // Neither guard writes the destination. Resume the original
            // bytecode with both inputs still in their frame slots.
            var failures: [2]u32 = undefined;
            var failure_count: usize = 0;
            if (left) |at| {
                failures[failure_count] = at;
                failure_count += 1;
            }
            if (right) |at| {
                failures[failure_count] = at;
                failure_count += 1;
            }

            return self.cold.add(self, failures[0..failure_count], ins.op, pc, .{ .builtin = self.hooks.deopt });
        }
    }

    // Save both words returned in x0,x1 until all region callbacks finish.
    // Then x15..x17 hold stable bases and x14 the shortest length.
    fn arrayRegions(self: *Assembler, p: *const loop.Plan) !void {
        for (p.regions[0..p.num_regions]) |region| {
            try self.frame(region.reg);
            try self.loadImm(2, @bitCast(region.flags));
            try self.loadImm(3, @intFromPtr(region.feedback));
            try self.loadImm(4, region.kinds);
            try self.invoke(@import("execution.zig").arrayRegionEntry(self.hooks.array_region.?, region));
            try self.word(0xa9bf07e0); // stp x0,x1,[sp,#-16]!
        }
        try self.loadImm(14, 0xffffffff);
        var slot = p.num_regions;
        while (slot > 0) {
            slot -= 1;
            if (slot < 3) try self.word(0xa8c107e0 | (15 + @as(u32, slot))) else {
                try self.word(0xa8c107e0);
                try self.memory(.str, 0, 19, self.hooks.region_bases.? + 8 * (slot - 3));
            }
            if (p.regions[slot].dynamic) {
                try self.memory(.str, 1, 19, self.hooks.region_lengths.? + @as(u32, slot) * 8);
                continue;
            }
            try self.cmp(14, 1);
            try self.word(0x9a8191ce); // csel x14,x14,x1,ls
            if (p.regions[slot].flags.bound)
                try self.word(0x9e620000 | rn(1) | fp(p.nodes[p.length].slot));
        }
    }
    // x12 and x13 are the scalar index and end, x5 holds the initial
    // index. No ABI call occurs between pairBegin and pairEnd.
    pub fn pairSeparate(self: *Assembler, dst: u8, ds: u8, src: u8, ss: u8, skip: *std.ArrayList(u32)) !void {
        const x = 15 + @as(u32, dst);
        const y = 15 + @as(u32, src);
        var same: ?u32 = null;
        if (ds == ss) {
            try self.cmp(x, y);
            same = try self.branch(.eq);
        }
        try self.word(0x8b0d0000 | rn(x) | (@as(u32, ds) << 10));
        try self.cmp(y, 0);
        const after = try self.branch(.hs);
        try self.word(0x8b0d0000 | rn(y) | (@as(u32, ss) << 10));
        try self.cmp(x, 0);
        try skip.append(self.allocator, try self.branch(.lo));
        if (same) |at| self.here(at);
        self.here(after);
    }
    pub fn unrollStart(self: *Assembler, p: *const loop.Plan, skip: *[5]u32) !u32 {
        if (!p.counter()) {
            const comparison = p.nodes[p.comparison];
            try self.loadImm(14, 0xffffffff);
            try self.arrayCounter(fp(p.nodes[comparison.left].slot), 12, false, skip[0..2]);
            try self.arrayCounter(fp(p.nodes[comparison.right].slot), 13, comparison.op == .le, skip[2..4]);
        }
        try self.cmp(12, 13);
        skip[4] = try self.branch(.hs);
        try self.word(0xaa0c03e5); // mov x5,x12
        try self.word(0xf240019f); // tst x12,#1
        return self.branch(.ne);
    }
    pub fn unrollStep(self: *Assembler, head: ?u32) !u32 {
        try self.word(0x9100058c); // add x12,x12,#1
        try self.cmp(12, 13);
        const site = try self.branch(if (head != null) .lo else .hs);
        if (head) |pc| self.patch(site, pc);
        return site;
    }
    pub fn unrollStats(self: *Assembler, stats: u32, fields: u8) !void {
        if (!self.hooks.inline_counters) return;
        try self.word(0xcb050180); // sub x0,x12,x5
        try self.memory(.ldr, 6, 22, stats);
        try self.word(0x8b0000c6); // add x6,x6,x0
        try self.memory(.str, 6, 22, stats);
        if (fields != 0) {
            try self.loadImm(1, fields);
            try self.memory(.ldr, 6, 22, self.hooks.property_hits_offset.?);
            try self.word(0x9b011806); // madd x6,x0,x1,x6
            try self.memory(.str, 6, 22, self.hooks.property_hits_offset.?);
        }
    }

    fn exactRegisters(self: *Assembler, save: u16, store_regs: bool) !void {
        if (store_regs) try self.ssaStack(112, true);
        var mask = save;
        while (mask != 0) : (mask &= mask - 1) {
            const slot = @ctz(mask);
            try self.memory(if (store_regs) .strd else .ldrd, fp(slot), 31, @as(u32, slot) * 8);
        }
        for ([_]u32{ 12, 13, 15, 16 }, 0..) |reg, i|
            try self.memory(if (store_regs) .str else .ldr, reg, 31, @intCast(80 + 8 * i));
        if (!store_regs) try self.ssaStack(112, false);
    }

    pub fn exactSum(self: *Assembler, e: @import("jit_exact.zig").Plan, stats: u32) !void {
        try self.word(0x91008180); // add x0,x12,#32
        try self.cmp(0, 13);
        const small = try self.branch(.hi);
        try self.exactRegisters(e.save, true);
        try self.word(0xaa0d03e0); // mov x0,x13
        try self.word(0xaa0c03e1); // mov x1,x12
        try self.word(0xaa0f03e2); // mov x2,x15
        try self.word(if (e.dot) 0xaa1003e3 else 0xaa0f03e3); // mov x3,x16 or x15
        try self.word(0x1e604000 | rn(fp(e.sum))); // fmov d0,sum
        try self.invoke(e.address());
        try self.exactRegisters(e.save, false);
        try self.word(0x9e670020 | fp(e.sum)); // fmov sum,x1
        try self.word(0xaa0c03e5); // mov x5,x12
        try self.word(0xaa0003ec); // mov x12,x0
        try self.vectorProgress(e.counter, false, stats, 0);
        self.here(small);
    }

    pub fn pairBegin(self: *Assembler, skip: *std.ArrayList(u32)) !void {
        try self.word(0x91000580); // add x0,x12,#1
        try self.cmp(0, 13);
        try skip.append(self.allocator, try self.branch(.hs));
        try self.word(0xaa0c03e5);
    }
    pub fn pairBroadcast(self: *Assembler, slot: u8) !void {
        try self.word(0x4e080400 | rn(fp(slot)) | fp(slot));
    }
    pub fn pairIndex(self: *Assembler, index: u8, one: u8) !void {
        try self.floatOp(.add, 31, fp(index), fp(one));
        try self.word(0x6e1807e0 | fp(index)); // mov vI.d[1],v31.d[0]
    }
    pub fn pairMath(self: *Assembler, op: Op, dst: u8, x: u8, y: u8) !void {
        if (op == .neg) return self.word(0x6ee0f800 | rn(fp(x)) | fp(dst));
        const bits: u32 = switch (op) {
            .add => 0x4e60d400,
            .sub => 0x4ee0d400,
            .mul => 0x6e60dc00,
            .div => 0x6e60fc00,
            else => unreachable,
        };
        try self.word(bits | rn(fp(x)) | rm(fp(y)) | fp(dst));
    }
    pub fn pairReduction(self: *Assembler, op: Op, x: u8, y: u8) !void {
        try self.floatOp(op, fp(x), fp(x), fp(y));
        try self.word(0x5e18041f | rn(fp(y))); // mov d31,vY.d[1]
        try self.floatOp(op, fp(x), fp(x), 31);
    }
    fn checkPair(self: *Assembler, scalar_path: *std.ArrayList(u32)) !void {
        try self.word(0x6e31abe0); // uminv b0,v31.16b
        try self.word(0x0e013c00); // umov w0,v0.b[0]
        try self.cmpImm(0, 0);
        try scalar_path.append(self.allocator, try self.branch(.eq));
    }
    fn orderedPair(self: *Assembler, src: u32, scalar_path: *std.ArrayList(u32)) !void {
        try self.word(0x4e60e41f | rn(src) | rm(src));
        try self.checkPair(scalar_path);
    }
    fn pairAddress(self: *Assembler, base: u8, kind: bc.Indexed) !void {
        try self.word(0x8b0c0001 | rn(15 + @as(u32, base)) | (@as(u32, kind.scale()) << 10));
    }
    pub fn pairGet(self: *Assembler, base: u8, kind: bc.Indexed, dst: u8, scalar_path: *std.ArrayList(u32)) !void {
        const d = fp(dst);
        try self.pairAddress(base, kind);
        if (kind.scale() == 3) try self.word(0x3dc00020 | d) else try self.memory(.ldrd, d, 1, 0);
        switch (kind) {
            .float64, .dense => {},
            .float32 => try self.word(0x0e617800 | rn(d) | d),
            .uint32, .int32 => {
                const sign: u32 = if (kind == .uint32) 0x20000000 else 0;
                try self.word(0x0f20a400 | sign | rn(d) | d); // sxtl/uxtl
                return self.word(0x4e61d800 | sign | rn(d) | d); // scvtf/ucvtf
            },
            else => unreachable,
        }
        try self.orderedPair(d, scalar_path);
    }
    pub fn checkBroadcast(self: *Assembler, slot: u8, path: *std.ArrayList(u32)) !void {
        try self.orderedPair(fp(slot), path);
    }
    pub fn pairSet(self: *Assembler, base: u8, kind: bc.Indexed, src: u8, checked: bool, ordered: bool, scalar_path: *std.ArrayList(u32)) !void {
        const d = fp(src);
        try self.pairAddress(base, kind);
        if (kind == .uint32 or kind == .int32) {
            // Require an in-range signed 64-bit conversion, then retain
            // the low 32 bits independently in each lane.
            try self.floatConstant(31, V.num(0x1p63));
            try self.pairBroadcast(15);
            try self.word(0x6ee0efff | rm(d)); // facgt v31.2d,v31.2d,vD.2d
            try self.checkPair(scalar_path);
            try self.word(0x4ee1b81f | rn(d));
            try self.word(0x0ea12bff);
            return self.memory(.strd, 31, 1, 0);
        }
        if (kind == .dense and !checked) {
            try self.word(0x91000000 | (4 << 10) | rn(21) | 2);
            for (0..2) |i| {
                try self.memory(.ldr, 0, 1, @intCast(i * 8));
                try self.cmp(0, 2);
                try scalar_path.append(self.allocator, try self.branch(.eq));
            }
        }
        if (!ordered) try self.orderedPair(d, scalar_path);
        if (kind == .float32) {
            try self.word(0x0e61681f | rn(d));
            return self.memory(.strd, 31, 1, 0);
        }
        try self.word(0x3d800020 | d);
    }
    pub fn pairEnd(self: *Assembler, head: u32, counter: u8, one: u8, uses_index: bool, stats: u32, calls: u8, scalar_path: *std.ArrayList(u32)) !void {
        if (uses_index) {
            try self.pairMath(.add, 15, one, one);
            try self.pairMath(.add, counter, counter, 15);
        }
        try self.word(0x9100098c);
        try self.word(0x91000580);
        try self.cmp(0, 13);
        self.patch(try self.branch(.lo), head);
        for (scalar_path.items) |site| self.here(site);
        try self.vectorProgress(counter, uses_index, stats, calls);
    }

    const SumPlan = @import("jit_reduction.zig").Plan;

    pub fn wideCharacters(self: *Assembler) !u32 {
        try self.memory(.ldrb, 0, 19, self.hooks.region_kinds.?);
        try self.cmpImm(0, @backingInt(bc.Indexed.ascii));
        return self.branch(.ne);
    }

    fn applyWord(self: *Assembler, reg: u32, immediate_reg: u32, op: bc.Op) !void {
        const inst: u32 = switch (op) {
            .add => 0x0b000000,
            .sub => 0x4b000000,
            .band => 0x0a000000,
            .bor => 0x2a000000,
            .bxor => 0x4a000000,
            .shl => 0x1ac02000,
            .shr => 0x1ac02800,
            .ushr => 0x1ac02400,
            else => unreachable,
        };
        try self.word(inst | rm(immediate_reg) | rn(reg) | reg);
    }

    // V0..V3 accumulate every sixteenth byte. Put the seed in the
    // final lane so its weight after the first group is exactly m^16.
    // The validated bounds fit u32, so end - 16 can be compared as i64.
    fn foldBytes(self: *Assembler, m: u32) !u32 {
        const m2 = m *% m;
        const m4 = m2 *% m2;
        const m8 = m4 *% m4;
        try self.word(0xd10041a2); // sub x2,x13,#16
        try self.cmp(12, 2);
        const short = try self.branch(.gt);
        for (0..4) |i| try self.word(0x4f000400 | @as(u32, @intCast(i))); // movi vN.4s,#0
        try self.word(0x4e1c1c23); // mov v3.s[3],w1
        try self.word(0x9c000066); // ldr q6,pc+12
        try self.word(0x9c0000c7); // ldr q7,pc+24
        const start = try self.decisionJump();
        for ([_]u32{ m4, m8, 0, m8 *% m8 }) |factor| try self.word(factor);
        for ([_]u32{ m2 *% m, m2, m, 1 }) |factor| try self.word(factor);
        self.here(start);

        const head = self.position();
        try self.word(0x3cec69e4); // ldr q4,[x15,x12]
        var lane: u32 = 0;
        while (lane < 4) : (lane += 1)
            try self.word(0x4fa68800 | rn(lane) | lane); // mul vN.4s,vN.4s,v6.s[3]
        try self.word(0x2f08a485); // ushll v5.8h,v4.8b,#0
        try self.word(0x6f08a484); // ushll2 v4.8h,v4.16b,#0
        try self.word(0x2e651000); // uaddw v0.4s,v0.4s,v5.4h
        try self.word(0x6e651021); // uaddw2 v1.4s,v1.4s,v5.8h
        try self.word(0x2e641042); // uaddw v2.4s,v2.4s,v4.4h
        try self.word(0x6e641063); // uaddw2 v3.4s,v3.4s,v4.8h
        try self.word(0x9100418c); // add x12,x12,#16
        try self.cmp(12, 2);
        self.patch(try self.branch(.le), head);

        // Collapse the four groups with powers m^4 and m^8, then
        // combine their lanes with the remaining powers m^3 to m^0.
        try self.word(0x6f860001); // mla v1.4s,v0.4s,v6.s[0]
        try self.word(0x6f860043); // mla v3.4s,v2.4s,v6.s[0]
        try self.word(0x6fa60023); // mla v3.4s,v1.4s,v6.s[1]
        try self.word(0x4ea79c63); // mul v3.4s,v3.4s,v7.4s
        try self.word(0x4eb1b860); // addv s0,v3.4s
        try self.word(0x1e260001); // fmov w1,s0
        try self.cmp(12, 13);
        const complete = try self.branch(.eq);
        self.here(short);
        return complete;
    }

    pub fn reduceWords(self: *Assembler, p: @import("jit_word_reduction.zig"), kind: bc.Indexed, stats: u32) !void {
        // Validate the seed before reusing W1 as a 32-bit accumulator.
        try self.cmp(12, 13);
        const empty = try self.branch(.hs);
        const total = fp(p.total);
        const convert: u32 = if (p.unsigned) 0x1e630000 else 0x1e620000;
        try self.word((if (p.unsigned) @as(u32, 0x1e790000) else 0x1e780000) | rn(total) | 1);
        try self.word(convert | rn(1));
        try self.fcmp(total, 0);
        const fraction = try self.branch(.ne);
        try self.word(0xaa0c03e5); // mov x5,x12
        const registers = [_]u32{ 3, 0, 6, 7 };
        const complete = if (p.byteMultiplier(kind)) |m| try self.foldBytes(m) else null;
        const Words = @import("jit_word_reduction.zig");
        comptime std.debug.assert(registers.len == Words.max_constants);
        var constants: [Words.max_steps]u32 = undefined;
        var n_constants: u8 = 0;
        for (p.steps[0..p.len], 0..) |s, i| if (s.immediate()) |bits| {
            constants[i] = registers[n_constants];
            n_constants += 1;
            try self.loadImm(constants[i], bits);
        };
        const head = self.position();
        var retry: ?u32 = null;
        if (kind == .dense) {
            try self.word(0xfc6c79e0); // ldr d0,[x15,x12,lsl #3]
            if (p.exact_item) {
                // Round-trip through i32 before an ordinary add or sub.
                // Both zeros produce the same word. FCMP rejects NaN tags.
                try self.word(0x1e780002); // fcvtzs w2,d0
                try self.word(0x1e620041); // scvtf d1,w2
                try self.fcmp(0, 1);
                retry = try self.branch(.ne);
            } else {
                // Filter out tags, holes and magnitudes >= 2^63 before
                // the saturating conversion. The low word gives ToUint32.
                try self.word(0x9e660004); // fmov x4,d0
                try self.word(0xd374f884); // ubfx x4,x4,#52,#11
                try self.cmpImm(4, 1086);
                retry = try self.branch(.hs);
                try self.word(0x9e780002); // fcvtzs x2,d0
            }
        } else {
            const load_word: u32 = switch (kind) {
                .int8 => 0x38ec7800,
                .uint8, .ascii => 0x386c7800,
                .int16 => 0x78ec7800,
                .uint16 => 0x786c7800,
                .int32, .uint32 => 0xb86c7800,
                else => unreachable,
            };
            try self.word(load_word | rn(15) | 2); // w2 = input[x12]
        }
        if (p.items > 1) try self.word(0x2a0203e4); // mov w4,w2
        var reload = false;
        var scale: ?u32 = null;
        for (p.steps[0..p.len], 0..) |s, i| {
            if (s.constant != null) {
                if (s.immediate() == null) continue;
                if (s.op == .mul) {
                    if (i + 1 < p.len and p.steps[i + 1].op == .add and p.steps[i + 1].constant == null and (i + 2 != p.len or p.wide == null)) {
                        scale = constants[i];
                    } else try self.word(0x1b007c21 | rm(constants[i])); // mul w1,w1,wM
                } else try self.applyWord(1, constants[i], s.op);
                continue;
            }
            if (reload) try self.word(0x2a0403e2); // mov w2,w4
            reload = s.immediate() != null;
            if (reload) try self.applyWord(2, constants[i], s.filter.?.op);
            if (i + 1 == p.len and p.wide != null) {
                const w = p.wide.?;
                try self.word(if (w.state_unsigned) 0x2a0103e1 else 0x93407c21); // mov w1,w1 or sxtw x1,w1
                const ext: u32 = if (w.input_unsigned) 0x4000 else 0xc000;
                try self.word((if (s.op == .add) @as(u32, 0x8b220021) else 0xcb220021) | ext);
            } else if (scale) |m| {
                try self.word(0x1b000821 | rm(m)); // madd w1,w1,wM,w2
                scale = null;
            } else try self.word(switch (s.op) {
                .add => 0x0b020021,
                .sub => 0x4b020021,
                .band => 0x0a020021,
                .bor => 0x2a020021,
                .bxor => 0x4a020021,
                .mul => 0x1b027c21,
                else => unreachable,
            });
        }
        try self.word(0x9100058c); // add x12,x12,#1
        try self.cmp(12, 13);
        self.patch(try self.branch(.lo), head);
        if (complete) |at| self.here(at);
        try self.word((if (p.wide == null) convert else 0x9e620000) | rn(1) | total);
        try self.vectorProgress(p.counter, false, stats, 0);
        if (retry) |at| {
            const done = try self.decisionJump();
            self.here(at);
            // No scalar results have been committed. Restore the index.
            try self.word(0xaa0503ec); // mov x12,x5
            self.here(done);
        }
        self.here(empty);
        self.here(fraction);
    }

    pub fn sumIntegers(self: *Assembler, p: SumPlan, kind: bc.Indexed, stats: u32) !void {
        const scale = kind.scale();
        const signed = kind == .int8 or kind == .int16 or kind == .int32;
        const step = (@as(u32, 16) >> @intCast(scale)) << 10;
        const total = fp(p.sum);
        try self.word(0xaa0c03e5); // mov x5,x12
        try self.word(0xd10001a2 | step); // sub x2,x13,#lanes
        try self.cmp(12, 2);
        const short = try self.branch(.gt);
        var long: ?u32 = null;
        if (scale == 2) {
            try self.cmpImm(13, SumPlan.word_limit);
            long = try self.branch(.hi);
        }
        // The exponent check excludes infinities, NaNs and values whose
        // magnitude is at least 2^52. Round-trip the rest to an integer.
        try self.word(0x9e660000 | rn(total)); // fmov x0,dN
        try self.word(0xd374f801); // ubfx x1,x0,#52,#11
        try self.cmpImm(1, SumPlan.max_exponent);
        const magnitude = try self.branch(.hs);
        try self.word(0x9e780001 | rn(total)); // fcvtzs x1,dN
        try self.word(0x9e620021); // scvtf d1,x1
        try self.fcmp(total, 1);
        const fraction = try self.branch(.ne);
        try self.word(0xaa1f03e3); // mov x3,xzr
        const head = self.position();
        try self.word(0x8b0c01e0 | (@as(u32, scale) << 10)); // add x0,x15,x12,lsl #scale
        try self.word(0x3dc00000); // ldr q0,[x0]
        const op: u32 = if (signed) 0x4e303801 else 0x6e303801;
        try self.word(op | (@as(u32, scale) << 22)); // saddlv or uaddlv
        try self.word(switch (scale) {
            0 => if (signed) 0x4e022c20 else 0x0e023c20, // smov/umov v1.h[0]
            1 => if (signed) 0x4e042c20 else 0x0e043c20, // smov/umov v1.s[0]
            else => 0x9e660020, // fmov x0,d1
        });
        try self.word(0x8b000063); // add x3,x3,x0
        try self.word(0x9100018c | step);
        try self.cmp(12, 2);
        self.patch(try self.branch(.le), head);
        try self.word(0x9e620061); // scvtf d1,x3
        try self.floatOp(.add, total, total, 1);
        try self.vectorProgress(p.counter, false, stats, 0);
        self.here(short);
        self.here(magnitude);
        self.here(fraction);
        if (long) |at| self.here(at);
    }

    fn scanPrefix(self: *Assembler, p: @import("jit_scan.zig").Plan, stats: u32) !void {
        const step = @as(u32, p.lanes()) << 10;
        const shift = @as(u32, p.kind.scale()) << 10;
        try self.word(0xaa0c03e5); // mov x5,x12
        try self.word(0xd10001a2 | step); // sub x2,x13,#lanes
        try self.cmp(12, 2);
        const short = try self.branch(.gt);
        const head = self.position();
        try self.word(0x8b0c01e0 | shift); // add x0,x15,x12,lsl #scale
        try self.word(0x8b0c0201 | shift); // add x1,x16,x12,lsl #scale
        try self.word(0x3dc00000); // ldr q0,[x0]
        try self.word(0x3dc00021); // ldr q1,[x1]
        try self.word(switch (p.kind) {
            .float32 => 0x4e21e400, // fcmeq v0.4s,v0.4s,v1.4s
            .float64 => 0x4e61e400, // fcmeq v0.2d,v0.2d,v1.2d
            else => 0x6e218c00, // cmeq v0.16b,v0.16b,v1.16b
        });
        try self.word(0x6e31a800); // uminv b0,v0.16b
        try self.word(0x0e013c00); // umov w0,v0.b[0]
        try self.cmpImm(0, 255);
        const unequal = try self.branch(.ne);
        try self.word(0x9100018c | step); // add x12,x12,#lanes
        try self.cmp(12, 2);
        self.patch(try self.branch(.le), head);
        self.here(unequal);
        try self.vectorProgress(p.counter, false, stats, 0);
        self.here(short);
    }

    // Keep the original floating-point index (including negative zero)
    // when no group completed. Rebuild it only after advancing.
    fn vectorProgress(self: *Assembler, counter: u8, uses_index: bool, stats: u32, calls: u8) !void {
        try self.word(0xcb050180);
        try self.cmpImm(0, 0);
        const empty = try self.branch(.eq);
        if (self.hooks.inline_counters) {
            if (calls != 0) {
                try self.memory(.ldr, 1, 22, self.hooks.inline_hits.?);
                for (0..calls) |_| try self.word(0x8b000021); // add x1,x1,x0
                try self.memory(.str, 1, 22, self.hooks.inline_hits.?);
            }
            try self.memory(.ldr, 1, 22, stats);
            try self.word(0x8b010000);
            try self.memory(.str, 0, 22, stats);
        }
        if (!uses_index) try self.word(0x9e620180 | fp(counter));
        self.here(empty);
    }

    fn arrayCounter(self: *Assembler, src: u32, dst: u32, inclusive: bool, guards: []u32) !void {
        try self.word(0x9e780000 | rn(src) | dst);
        try self.cmp(dst, 14);
        guards[0] = try self.branch(if (inclusive) .hs else .hi);
        try self.word(0x9e620000 | rn(dst)); // scvtf d0,xN
        try self.fcmp(0, src);
        guards[1] = try self.branch(.ne);
        if (inclusive) try self.word(0x91000400 | rn(dst) | dst);
    }
    fn regionAddress(self: *Assembler, base: Index) !u32 {
        if (base >= 3) try self.memory(.ldr, 14, 19, self.hooks.region_bases.? + 8 * (base - 3));
        return rn(if (base < 3) 15 + base else 14);
    }
    fn denseGuard(self: *Assembler, addr: u32, present: bool, index: u32, bailouts: *std.ArrayList(u32)) !void {
        try self.word(0xf8607800 | addr | (index << 16)); // ldr x0,[base,x12,lsl #3]
        if (present) {
            try self.word(0x91000000 | (4 << 10) | rn(21) | 1);
            try self.cmp(0, 1);
        } else try self.cmp(0, 21);
        try bailouts.append(self.allocator, try self.branch(if (present) .eq else .hs));
    }
    /// Resolve a checked element into x0 and its layout into w2.
    pub fn memberReceiver(self: *Assembler, p: *const loop.Plan, node: loop.Node, bailouts: *std.ArrayList(u32)) (std.mem.Allocator.Error || error{CodeTooLarge})!void {
        if (node.member_parent != 255) {
            try self.memberAddress(p, p.nodes[node.member_parent], bailouts);
            try self.memory(.ldr, 0, 4, 0);
        } else {
            const addr = try self.regionAddress(node.reg);
            try self.word(0xf86c7800 | addr);
        }
        try self.word(0xd370fc02); // lsr x2,x0,#48
        try self.cmpImm(2, @backingInt(@import("value.zig").Tag.object));
        try bailouts.append(self.allocator, try self.branch(.ne));
        try self.word(0xd340bc00);
        try self.memory(.ldrw, 2, 0, @offsetOf(Object, "shape"));
    }

    // Keep x0 live while reading consecutive fields.
    pub fn directMember(self: *Assembler, entry: bc.PropertyEntry, slot: u8, misses: *std.ArrayList(u32)) !void {
        if (entry.embedded()) |offset| {
            try self.memory(.ldr, 4, 0, offset);
        } else {
            try self.memory(.ldr, 4, 0, Object.values_offset);
            try self.memory(.ldr, 4, 4, entry.offset);
        }
        try self.cmp(4, 21);
        try misses.append(self.allocator, try self.branch(.hs));
        try self.word(0x9e670080 | fp(slot)); // fmov dD,x4
    }

    fn memberAddress(self: *Assembler, p: *const loop.Plan, node: loop.Node, bailouts: *std.ArrayList(u32)) (std.mem.Allocator.Error || error{CodeTooLarge})!void {
        try self.memberReceiver(p, node, bailouts);
        try self.cmpImm(2, @import("shapes.zig").array);
        if (node.member_index != 255) {
            try bailouts.append(self.allocator, try self.branch(.ne));
            const items = Object.items_offset + @offsetOf(std.ArrayList(V), "items");
            try self.memory(.ldr, 4, 0, items + sliceOffset([]V, "len"));
            try self.cmpImm(4, node.member_index);
            try bailouts.append(self.allocator, try self.branch(.ls));
            try self.memory(.ldr, 4, 0, items + sliceOffset([]V, "ptr"));
            if (node.member_index != 0) try self.word(0x91000084 | (@as(u32, node.member_index) * 8 << 10));
            return;
        }
        try bailouts.append(self.allocator, try self.branch(.ls));
        try self.loadImm(3, node.value.bits);
        try self.namedEntry(node.member.?, true, bailouts);
        try self.memory(.ldrw, 5, 4, @offsetOf(bc.PropertyEntry, "offset"));
        try self.memory(.ldr, 4, 0, Object.values_offset);
        try self.word(0x8b050084); // add x4,x4,x5
    }

    pub fn elementMember(self: *Assembler, p: *const loop.Plan, node: loop.Node, bailouts: *std.ArrayList(u32)) !void {
        try self.memberAddress(p, node, bailouts);
        if (node.member_next != 255) try self.memory(.str, 4, 19, self.hooks.field_slots.? + @as(u32, node.member_slot) * 8);
        if (node.last == 0) return;
        const d = fp(node.slot);
        try self.memory(.ldr, 0, 4, 0);
        try self.cmp(0, 21);
        if (node.truth_test) {
            const is_numeric = try self.branch(.lo);
            try self.word(0xcb150000); // sub x0,x0,x21
            try self.cmpImm(0, 3);
            try bailouts.append(self.allocator, try self.branch(.hi));
            try self.cmpImm(0, 1);
            try self.word(0x9a9f17e0); // cset x0,eq
            try self.word(0x9e620000 | d); // scvtf dD,x0
            const done = try self.branch(.al);
            self.here(is_numeric);
            try self.word(0x9e670000 | d);
            self.here(done);
        } else {
            try bailouts.append(self.allocator, try self.branch(.hs));
            try self.word(0x9e670000 | d);
        }
    }

    fn arrayAccess(self: *Assembler, kind: bc.Indexed, base: Index, write: bool, checked: bool, d: u32, dynamic: ?u32, bailouts: *std.ArrayList(u32)) !void {
        const addr = try self.regionAddress(base);
        const index: u32 = if (dynamic == null) 12 else 2;
        if (dynamic) |src| {
            try self.word(0x9e780000 | rn(src) | index);
            try self.memory(.ldr, 1, 19, self.hooks.region_lengths.? + base * 8);
            try self.cmp(index, 1);
            try bailouts.append(self.allocator, try self.branch(.hs));
            // A NaN converts to zero. FCMP also rejects it on the round trip.
            try self.word(0x9e620000 | rn(index));
            try self.fcmp(0, src);
            try bailouts.append(self.allocator, try self.branch(.ne));
        }
        if (kind == .map_value) {
            try self.word(0x8b0c0181); // add x1,x12,x12, key/value pairs
            try self.word(0xf8617800 | addr);
            try self.cmp(0, 21);
            try bailouts.append(self.allocator, try self.branch(.hs));
            try self.word(0x9e670000 | d);
        } else if (kind == .dense) {
            if (!checked) try self.denseGuard(addr, write, index, bailouts);
            if (write or checked) {
                const opcode: u32 = if (write) 0xfc2c7800 else 0xfc6c7800;
                try self.word(opcode | addr | d);
            } else try self.word(0x9e670000 | d);
        } else if (kind == .float64 or kind == .float32) {
            if (write) {
                if (kind == .float64) try self.word(0xfc2c7800 | addr | d) else {
                    try self.word(0x1e624000 | rn(d)); // fcvt s0,dN
                    try self.word(0xbc2c7800 | addr);
                }
            } else {
                if (kind == .float64) try self.word(0xfc607800 | (index << 16) | addr | d) else {
                    try self.word(0xbc607800 | (index << 16) | addr);
                    try self.word(0x1e22c000 | d); // fcvt dN,s0
                }
                // Discard all NaN payloads, including those matching tags.
                try self.fcmp(d, d);
                const ordered = try self.branch(.vc);
                try self.floatConstant(d, V.nan);
                self.here(ordered);
            }
        } else if (write) {
            try self.truncate32(d, 0);
            const inst: u32 = switch (kind.scale()) {
                0 => 0x382c7800,
                1 => 0x782c7800,
                2 => 0xb82c7800,
                else => unreachable,
            };
            try self.word(inst | addr);
        } else {
            const inst: u32 = switch (kind) {
                .int8 => 0x38ec7800,
                .uint8, .ascii => 0x386c7800,
                .int16 => 0x78ec7800,
                .uint16 => 0x786c7800,
                .int32, .uint32 => 0xb86c7800,
                else => unreachable,
            };
            try self.word((inst & ~@as(u32, 0x1f0000)) | (index << 16) | addr);
            try self.word((if (kind == .uint32) @as(u32, 0x1e630000) else 0x1e620000) | d);
        }
    }
    fn spillSpace(self: *Assembler, p: *const loop.Plan, release: bool) !void {
        const bytes = spill.bytes(p);
        if (bytes == 0) return;
        const inst: u32 = if (release) 0x910003ff else 0xd10003ff;
        try self.word(inst | (bytes << 10)); // add/sub sp,sp,#bytes
    }
    pub fn spillLoad(self: *Assembler, id: u8, node: loop.Node, dst: u8) !void {
        switch (node.op) {
            .read_local => try self.memory(.ldrd, fp(dst), 20, node.reg * 8),
            .field => {
                try self.memory(.ldr, 0, 19, self.hooks.field_slots.? + node.reg * 8);
                try self.memory(.ldrd, fp(dst), 0, 0);
            },
            .constant => try self.floatConstant(fp(dst), node.value),
            else => try self.memory(.ldrd, fp(dst), 31, @as(u32, id) * 8),
        }
    }
    pub fn spillSave(self: *Assembler, id: u8, src: u8) !void {
        try self.memory(.strd, fp(src), 31, @as(u32, id) * 8);
    }
    pub fn spillPublish(self: *Assembler, reg: Index, src: u8) !void {
        try self.memory(.strd, fp(src), 20, reg * 8);
    }
    fn spillLoop(self: *Assembler, p: *const loop.Plan) !void {
        try self.spillSpace(p, true);
        if (p.deferred_indices.count() != 0) {
            // Zero completed iterations must preserve negative zero.
            // Apply just the completed prefix before either loop exit.
            const start = fp(p.nodes[p.nodes[p.comparison].left].slot);
            try self.word(0x9e620180); // scvtf d0,x12
            try self.fcmp(0, start);
            const skip = try self.branch(.eq);
            try self.word(0x1e603800 | rm(start)); // fsub d0,d0,start
            var slots = p.deferred_indices.iterator(.{});
            while (slots.next()) |s| {
                const reg = fp(@intCast(s));
                try self.word(0x1e602800 | rn(reg) | reg); // fadd reg,reg,d0
            }
            self.resolveCall(skip);
        }
        if (self.hooks.inline_counters and p.num_regions != 0) {
            const counter = p.nodes[p.nodes[p.comparison].left];
            try self.memory(.ldrd, 0, 20, counter.reg * 8);
            try self.word(0x9e780000);
            try self.word(0xcb000182); // sub x2,x12,x0
            try self.loadImm(3, p.accesses);
            try self.word(0x9b037c42); // mul x2,x2,x3
            try self.memory(.ldr, 0, 22, self.hooks.element_hits_offset.?);
            try self.word(0x8b020000);
            try self.memory(.str, 0, 22, self.hooks.element_hits_offset.?);
        }
        for (p.nodes[0..p.len]) |node| {
            if (node.next == 255 or node.slot == 255) continue;
            if (node.op == .field) {
                try self.memory(.ldr, 0, 19, self.hooks.field_slots.? + node.reg * 8);
                try self.memory(.strd, fp(node.slot), 0, 0);
            } else try self.memory(.strd, fp(node.slot), 20, node.reg * 8);
        }
        if (p.output != null) {
            try self.call(self.hooks.commit_output.?, p.head);
            try self.word(0x7100001f);
            try self.jump(.ne, bc.none);
        }
    }

    // planGuards has already checked the actual callee's code. Reload
    // the closure, since different closures may share that code.
    pub fn bindingSlot(self: *Assembler, state: *loop.BindingState, code: *bc.Code, field: loop.Field, slot: u32, number: bool, misses: *std.ArrayList(u32)) !bool {
        const ins = code.insts[field.key];
        const g = self.hooks.global orelse return false;
        if (ins.op == .read_global and ins.b >= code.globals.len) return false;
        const a = self.allocator;
        if (state.source != field.reg) {
            state.* = .{ .source = field.reg };
            try self.load(8, field.reg);
            try self.word(0xd340bd08); // ubfx x8,x8,#0,#48
            try self.memory(.ldr, 9, 23, g.realm);
            try self.memory(.ldr, 2, 8, @offsetOf(Object, "realm"));
            try self.cmp(9, 2);
            try misses.append(a, try self.branch(.ne));
        }
        switch (ins.op) {
            .read_up => {
                if (!state.captures) {
                    try self.memory(.ldr, 10, 8, Object.capturesOffset() + sliceOffset([]V, "ptr"));
                    state.captures = true;
                }
                try self.memory(.ldr, 4, 10, ins.b * 8);
                try self.word(0xd340bc84); // ubfx x4,x4,#0,#48
                try self.word(0x91000000 | (@as(u32, @offsetOf(@import("value.zig").Cell, "value")) << 10) | rn(4) | 4);
            },
            .read_global => {
                if (!state.epoch) {
                    try self.memory(.ldr, 11, 9, g.epoch);
                    state.epoch = true;
                }
                try self.loadImm(2, @intFromPtr(&code.globals[ins.b]));
                try self.memory(.ldr, 3, 2, @offsetOf(bc.GlobalCache, "realm"));
                try self.cmp(9, 3);
                try misses.append(a, try self.branch(.ne));
                try self.memory(.ldr, 3, 2, @offsetOf(bc.GlobalCache, "epoch"));
                try self.cmp(11, 3);
                try misses.append(a, try self.branch(.ne));
                try self.memory(.ldr, 4, 2, @offsetOf(bc.GlobalCache, "address"));
            },
            else => unreachable,
        }
        try self.memory(.ldr, 0, 4, 0);
        if (number) {
            try self.cmp(0, 21);
            try misses.append(a, try self.branch(.hs));
        } else {
            try self.word(0x91000000 | (4 << 10) | rn(21) | 1);
            try self.cmp(0, 1);
            try misses.append(a, try self.branch(.eq));
        }
        try self.memory(.str, 4, 19, self.hooks.field_slots.? + slot * 8);
        if (self.hooks.binding_hits) |off| try self.count(off, 1);
        return true;
    }

    fn callObject(self: *Assembler, field: loop.Field, misses: *std.ArrayList(u32)) !void {
        const a = self.allocator;
        if (field.parent != 255) {
            try self.memory(.ldr, 0, 19, self.hooks.field_slots.? + @as(u32, field.parent) * 8);
            try self.memory(.ldr, 0, 0, 0);
            try self.word(0xd370fc02);
            try self.cmpImm(2, @backingInt(@import("value.zig").Tag.object));
            try misses.append(a, try self.branch(.ne));
            try self.word(0xd340bc00);
        } else try misses.append(a, try self.objectGuard(field.reg));
    }

    pub fn inheritedField(self: *Assembler, field: loop.Field, path: @import("access_path.zig").Path, slot: u32, number: bool, misses: *std.ArrayList(u32)) !void {
        std.debug.assert(!field.write and path.address != 0);
        try self.callObject(field, misses);
        try self.sameRealm(misses);
        _ = try self.guardPath(path, misses);
        try self.loadImm(4, path.address);
        try self.saveCallField(slot, number, misses);
    }

    pub fn fieldReceiver(self: *Assembler, field: loop.Field, write: bool, misses: *std.ArrayList(u32)) !void {
        try self.callObject(field, misses);
        if (write) try self.writeBarrier(misses);
        try self.memory(.ldrw, 2, 0, @offsetOf(Object, "shape"));
    }

    pub fn fieldLayout(self: *Assembler, shape: u32) !u32 {
        try self.cmpImm(2, shape);
        return self.branch(.ne);
    }

    pub fn checkFieldLayout(self: *Assembler, misses: *std.ArrayList(u32)) !void {
        try self.cmpImm(2, @import("shapes.zig").array);
        try misses.append(self.allocator, try self.branch(.ls));
    }

    pub fn fixedSlot(self: *Assembler, entry: bc.PropertyEntry, first: bool, slot: u32, number: bool, misses: *std.ArrayList(u32)) !void {
        const direct = entry.embedded();
        const offset = direct orelse entry.offset;
        std.debug.assert(offset < 4096);
        if (direct == null and first) try self.memory(.ldr, 3, 0, Object.values_offset);
        try self.word(0x91000000 | (offset << 10) | rn(if (direct != null) 0 else 3) | 4);
        try self.saveCallField(slot, number, misses);
    }

    pub fn dynamicSlot(self: *Assembler, field: loop.Field, slot: u32, number: bool, misses: *std.ArrayList(u32)) !void {
        try self.loadImm(3, field.literal.bits);
        try self.namedEntry(field.feedback.?, true, misses);
        try self.memory(.ldrw, 5, 4, @offsetOf(bc.PropertyEntry, "offset"));
        try self.memory(.ldr, 4, 0, Object.values_offset);
        try self.word(0x8b050084); // add x4,x4,x5
        try self.saveCallField(slot, number, misses);
    }

    fn saveCallField(self: *Assembler, slot: u32, number: bool, misses: *std.ArrayList(u32)) !void {
        if (number) {
            // x0, x2 and x3 remain live across the whole receiver group.
            try self.memory(.ldr, 5, 4, 0);
            try self.cmp(5, 21);
            try misses.append(self.allocator, try self.branch(.hs));
        }
        try self.memory(.str, 4, 19, self.hooks.field_slots.? + slot * 8);
    }

    pub fn sharedFields(self: *Assembler, extra: u32) !void {
        if (self.hooks.shared_field_guards) |off| try self.count(off, extra);
    }

    pub fn resolveCall(self: *Assembler, done: u32) void {
        self.here(done);
    }

    pub fn decisionJump(self: *Assembler) !u32 {
        return self.branch(.al);
    }
    pub fn nestedHits(self: *Assembler, n: u8, tails: u8) !void {
        if (tails != 0) if (self.hooks.tail_calls) |offset| {
            try self.count(offset, tails);
        };
        try self.count(self.hooks.inline_hits.?, n);
    }

    pub fn decisionHit(self: *Assembler, fields: u8, tail: bool) !void {
        if (tail) if (self.hooks.tail_calls) |offset| try self.count(offset, 1);
        try self.count(self.hooks.inline_hits.?, 1);
        if (self.hooks.decision_hits) |offset| try self.count(offset, 1);
        if (fields != 0) try self.count(self.hooks.property_hits_offset.?, fields);
    }

    fn decisionLoad(self: *Assembler, input: decision.Input, r: u32) !void {
        switch (input.kind) {
            .literal => try self.loadImm(r, input.value.bits),
            .argument => try self.load(r, input.reg),
            .computed => try self.memory(.ldr, r, 19, self.hooks.region_lengths.? + input.reg * 8),
            .field => {
                try self.memory(.ldr, r, 19, self.hooks.field_slots.? + input.reg * 8);
                try self.memory(.ldr, r, r, 0);
            },
            .receiver => unreachable,
        }
    }
    pub fn decisionStore(self: *Assembler, plan: *const decision.Plan, writes: decision.Writes, result: decision.Input) !void {
        // Keep all old values live in x3..x6 until the last load.
        for (writes.values[0..writes.count], 0..) |id, i| {
            try self.decisionLoad(plan.inputs[id], @intCast(3 + i));
        }
        try self.decisionLoad(result, 0);
        for (writes.slots[0..writes.count], 0..) |slot, i| {
            try self.memory(.ldr, 2, 19, self.hooks.field_slots.? + @as(u32, slot) * 8);
            try self.memory(.str, @intCast(3 + i), 2, 0);
        }
        if (writes.count > 1) if (self.hooks.grouped_stores) |hits| try self.count(hits, 1);
    }

    pub fn decisionResult(self: *Assembler, input: decision.Input) !void {
        try self.decisionLoad(input, 0);
    }

    fn decisionNumber(self: *Assembler, input: decision.Input, x: u32) !void {
        switch (input.kind) {
            .literal => try self.floatConstant(x, input.value),
            .argument => try self.memory(.ldrd, x, 20, input.reg * 8),
            .computed => try self.memory(.ldrd, x, 19, self.hooks.region_lengths.? + input.reg * 8),
            .field => {
                try self.memory(.ldr, 0, 19, self.hooks.field_slots.? + input.reg * 8);
                try self.memory(.ldrd, x, 0, 0);
            },
            .receiver => unreachable,
        }
    }

    pub fn decisionOperands(self: *Assembler, left: decision.Input, right: decision.Input) !void {
        try self.decisionNumber(left, fp(0));
        try self.decisionNumber(right, fp(1));
    }

    pub fn saveDecision(self: *Assembler, index: u32) !void {
        try self.memory(.strd, fp(0), 19, self.hooks.region_lengths.? + 8 * index);
    }

    pub fn decisionBoolean(self: *Assembler, reg: Index, expected: bool, exits: *std.ArrayList(u32)) !void {
        try self.load(0, reg);
        try self.singletonFlags(V.boolean(expected), true);
        try exits.append(self.allocator, try self.branch(.ne));
        try self.count(self.hooks.boolean_guards.?, 1);
    }

    pub fn decisionTag(self: *Assembler, input: decision.Input, tag: @import("value.zig").Tag, exits: *std.ArrayList(u32)) !void {
        try self.decisionResult(input);
        try self.word(0xd370fc02); // lsr x2,x0,#48
        try self.cmpImm(2, @backingInt(tag));
        try exits.append(self.allocator, try self.branch(.ne));
    }

    pub fn decisionIdentity(self: *Assembler, left: decision.Input, right: decision.Input, tag: @import("value.zig").Tag, strict: bool, exits: *std.ArrayList(u32)) !u32 {
        try self.decisionTag(left, tag, exits);
        try self.decisionLoad(right, 1);
        if (!strict) {
            try self.word(0xd370fc22); // lsr x2,x1,#48
            try self.cmpImm(2, @backingInt(tag));
            try exits.append(self.allocator, try self.branch(.ne));
        }
        try self.cmp(0, 1);
        return self.branch(.ne);
    }

    pub fn decisionTest(self: *Assembler, p: *const decision.Plan, predicate: decision.Predicate) !u32 {
        const x = p.inputs[predicate.left];
        if (predicate.numeric(p)) {
            try self.decisionNumber(x, 0);
            try self.decisionNumber(p.inputs[predicate.right], 1);
            try self.fcmp(0, 1);
            return self.branch(compareOp(predicate.op).?.invert());
        }
        try self.decisionLoad(x, 0);
        if (predicate.nullish) {
            try self.singletonFlags(V.nil, false);
            return self.branch(.ne);
        }
        if (predicate.op == .type_is) return self.branch((try self.typeFlags(predicate.expected, 0)).invert());
        if (predicate.op == .if_defined or predicate.op == .if_nullish) {
            try self.word(0xcb150000); // sub x0,x0,x21
            if (predicate.op == .if_nullish) try self.word(0x927ff800);
            try self.cmpImm(0, 2);
            return self.branch(if (predicate.op == .if_defined) .eq else .ne);
        }
        if (predicate.op == .strict_eq) {
            try self.decisionLoad(p.inputs[predicate.right], 1);
            try self.invoke(@intFromPtr(&@import("jit.zig").contentsEqual));
        } else try self.invoke(@intFromPtr(&@import("jit.zig").truthy));
        try self.word(0x7100001f); // cmp w0,#0
        return self.branch(.eq);
    }

    pub fn builtinRealm(self: *Assembler, misses: *std.ArrayList(u32)) !void {
        try self.sameRealm(misses);
    }
    pub fn planGuards(self: *Assembler, call_ins: ?bc.Inst, inlining: bool, guards: []u32) !usize {
        var n: usize = 0;
        try self.memory(.ldrb, 0, 19, if (inlining) self.hooks.inline_allowed.? else self.hooks.limited_offset.?);
        try self.cmpImm(0, 0);
        guards[n] = try self.branch(if (inlining) .eq else .ne);
        n += 1;
        if (call_ins) |ins| {
            guards[n] = try self.objectGuard(ins.b);
            n += 1;
            if (ins.builtinCall().revision != 0) {
                try self.memory(.ldrw, 1, 0, @offsetOf(Object, "header") + @offsetOf(@import("value.zig").Header, "revision"));
                try self.loadImm(2, ins.builtinCall().revision);
                try self.cmp(1, 2);
            } else try self.compareFunction(ins.callTarget().?);
            guards[n] = try self.branch(.ne);
            n += 1;
            if (self.hooks.tier_controls and ins.builtinCall().revision == 0) {
                try self.memory(.ldrb, 1, 1, @offsetOf(bc.Code, "tiering"));
                try self.word(0x7200043f); // tst w1, #3
                guards[n] = try self.branch(.ne);
                n += 1;
            }
        }
        return n;
    }

    fn predicateWord(self: *Assembler, src: u32, dst: u32, misses: *std.ArrayList(u32)) !void {
        // Guard the exponent before FCVTZS can saturate.
        try self.word(0x9e660000 | rn(src) | 9); // fmov x9,dN
        try self.word(0xd374f92a); // ubfx x10,x9,#52,#11
        try self.cmpImm(10, 1086);
        try misses.append(self.allocator, try self.branch(.hs));
        try self.word(0x9e780000 | rn(src) | dst);
    }

    pub fn predicateEdge(self: *Assembler, test_value: @import("jit_predicate.zig").Test, misses: *std.ArrayList(u32)) !u32 {
        try self.decisionNumber(test_value.left, fp(0));
        const cond: Cond = if (test_value.mask) blk: {
            const immediate = test_value.right.kind == .literal;
            if (!immediate) try self.decisionNumber(test_value.right, fp(1));
            try self.predicateWord(fp(0), 0, misses);
            if (immediate) {
                try self.loadImm(1, @import("text.zig").toUint32(test_value.right.value.asNum()));
            } else try self.predicateWord(fp(1), 1, misses);
            try self.word(0x6a01001f); // tst w0,w1
            break :blk if (test_value.op == .eq or test_value.op == .strict_eq) .eq else .ne;
        } else blk: {
            try self.decisionNumber(test_value.right, fp(1));
            try self.fcmp(fp(0), fp(1));
            break :blk compareOp(test_value.op).?;
        };
        return self.branch(if (test_value.when) cond else cond.invert());
    }

    pub fn predicateHit(self: *Assembler, fields: u8, tail: bool, consumed: bool) !void {
        if (fields != 0) try self.count(self.hooks.property_hits_offset.?, fields);
        try self.count(self.hooks.inline_hits.?, 1);
        try self.count(self.hooks.predicate_hits.?, 1);
        if (consumed) if (self.hooks.predicate_branches) |offset| try self.count(offset, 1);
        if (tail) if (self.hooks.tail_calls) |offset| try self.count(offset, 1);
    }

    pub fn numericPlan(self: *Assembler, p: *const loop.Plan, call_ins: ?bc.Inst, pc: Index, success: ?*std.ArrayList(u32), consumer: ?@import("jit_predicate.zig").Consumer) !void {
        var guards: [loop.max_nodes + loop.max_fields + 12]u32 = undefined;
        var bailouts: std.ArrayList(u32) = .empty;
        var n = try self.planGuards(call_ins, call_ins != null or p.num_calls != 0, &guards);
        for (p.distinct[0..p.num_distinct]) |pair| {
            try self.load(0, pair.left);
            try self.load(1, pair.right);
            try self.cmp(0, 1);
            try bailouts.append(self.allocator, try self.branch(.eq));
        }
        for (p.calls[0..p.num_calls]) |c| {
            try self.frame(c.load);
            try self.loadImm(2, c.site);
            try self.invoke(@intFromPtr(self.hooks.loop_target.?));
            try self.word(0x7100001f);
            guards[n] = try self.branch(.ne);
            n += 1;
        }
        var bindings = loop.BindingState{};
        var proofs = loop.FieldGuards.numeric(p);
        for (p.fields[0..p.num_fields], 0..) |field, slot| {
            if (p.constructor != null and field.write) continue;
            if (field.binding and field.parent == 255 and call_ins != null and
                try self.bindingSlot(&bindings, call_ins.?.callTarget().?, field, @intCast(slot), p.nodes[field.initial].must_be_number, &bailouts)) continue;
            bindings = .{};
            if (field.feedback != null) {
                try proofs.emit(self, slot, &bailouts);
                continue;
            }
            try self.frame(field.reg);
            try self.loadImm(2, field.key);
            try self.loadImm(3, field.flags(p, slot));
            try self.invoke(@intFromPtr(self.hooks.field_guard.?));
            try self.word(0x7100001f);
            guards[n] = try self.branch(.ne);
            n += 1;
        }
        if (call_ins != null and success != null and self.hooks.predicate_hits != null) {
            if (@import("jit_predicate.zig").analyze(p)) |plan| {
                return plan.lower(self, p, call_ins.?, guards[0..n], &bailouts, success.?, consumer);
            }
        }
        if (p.descriptor) |descriptor| {
            try self.word(0xaa1303e0); // mov x0,x19
            try self.loadImm(1, @intFromPtr(descriptor));
            try self.invoke(@intFromPtr(self.hooks.prepare_output.?));
            try self.word(0x7100001f);
            guards[n] = try self.branch(.ne);
            n += 1;
        }
        if (p.num_regions != 0) {
            try self.arrayRegions(p);
            if (p.length != 255) {
                try self.cmpImm(14, 0);
                guards[n] = try self.branch(.eq);
                n += 1;
            }
        }
        for (p.nodes[0..p.len]) |node| {
            switch (node.op) {
                .argument, .read_local => {
                    if (call_ins == null or node.must_be_number) {
                        guards[n] = try self.guard(node.reg);
                        n += 1;
                    } else try self.load(0, node.reg);
                    if (node.slot != 255) try self.word(0x9e670000 | fp(node.slot)); // fmov dN,x0
                },
                .field => {
                    if (node.slot == 255) continue;
                    try self.memory(.ldr, 0, 19, self.hooks.field_slots.? + node.reg * 8);
                    try self.memory(.ldrd, fp(node.slot), 0, 0);
                },
                .constant => if (node.slot != 255) try self.floatConstant(fp(node.slot), node.value),
                else => {},
            }
        }
        if (p.counter()) {
            if (p.num_regions == 0) try self.loadImm(14, 0xffffffff);
            const cmp_node = p.nodes[p.comparison];
            if (p.counter_mod) {
                try self.load(0, p.nodes[cmp_node.left].reg);
                try self.cmpImm(0, 0);
                guards[n] = try self.branch(.mi);
                n += 1;
            }
            try self.arrayCounter(fp(p.nodes[cmp_node.left].slot), 12, false, guards[n..]);
            try self.arrayCounter(fp(p.nodes[cmp_node.right].slot), 13, cmp_node.op == .le, guards[n + 2 ..]);
            n += 4;
            if (p.countdown != bc.none) {
                // The do-while body must execute once even at zero.
                try self.cmpImm(13, 0);
                guards[n] = try self.branch(.eq);
                n += 1;
                if (self.hooks.countdown_entries) |off| try self.count(off, 1);
            }
        }
        if (call_ins == null) try self.count(self.hooks.entries_offset.?, 1);
        if (p.spilled) {
            try self.spillSpace(p, false);
            if (self.hooks.spill_entries) |offset| try self.count(offset, 1);
        } else if (call_ins == null) {
            if (self.hooks.scan_iterations) |offset| {
                if (@import("jit_scan.zig").Plan.analyze(p)) |scan| try self.scanPrefix(scan, offset);
            }
            if (self.hooks.word_reductions) |offset| {
                if (@import("jit_word_reduction.zig").analyze(p)) |fold| try fold.emit(self, offset);
            }
            if (self.hooks.sum_iterations) |offset| {
                if (SumPlan.analyze(p)) |sum| try sum.emit(self, offset);
            }
            if (self.hooks.vector_iterations) |offset| {
                if (@import("jit_vector.zig").Plan.analyze(p)) |*vector| try vector.emit(p, self, offset);
            }
            if (self.hooks.unrolled_iterations) |offset| try @import("jit_unroll.zig").emit(p, self, offset);
        }
        const covered = if (call_ins == null) p.coveredWrite() else null;
        if (covered) |slot| {
            try self.cmp(12, 13);
            const empty = try self.branch(.hs);
            const addr = try self.regionAddress(slot);
            try self.denseGuard(addr, true, 12, &bailouts);
            self.resolveCall(empty);
        }
        const head = self.position();
        var exit: u32 = undefined;
        var paired: usize = p.len;
        for (p.nodes[0..p.len], 0..) |value, i| {
            if (value.left == 255 or value.projected or i == paired) continue;
            const op = try spill.Op.prepare(p, self, i);
            const node = op.node;
            const x = fp(op.left.slot);
            const y = fp(op.right.slot);
            if (node.member != null) {
                if (try loop.memberPair(p, i, self, &bailouts)) |second| {
                    paired = second;
                    continue;
                }
                try self.elementMember(p, node, &bailouts);
                continue;
            }
            if (node.op == .get or node.op == .set) {
                const region = p.regions[node.reg];
                if (@popCount(region.kinds) > 1) {
                    var done: [9]u32 = undefined;
                    var size: usize = 0;
                    var kinds = region.kinds;
                    try self.memory(.ldrb, 0, 19, self.hooks.region_kinds.? + node.reg);
                    while (kinds != 0) : (kinds &= kinds - 1) {
                        const k: u8 = @intCast(@ctz(kinds));
                        const last = std.math.isPowerOfTwo(kinds);
                        var next: u32 = undefined;
                        if (!last) {
                            try self.cmpImm(0, k);
                            next = try self.branch(.ne);
                        }
                        try self.arrayAccess(@fromBackingInt(k), node.reg, false, false, fp(node.slot), if (region.dynamic) x else null, &bailouts);
                        if (!last) {
                            done[size] = try self.branch(.al);
                            size += 1;
                            self.here(next);
                        }
                    }
                    for (done[0..size]) |at| self.here(at);
                } else try self.arrayAccess(region.kind, node.reg, node.op == .set, node.checked or (node.op == .set and node.reg == covered), if (node.op == .set) y else fp(node.slot), if (region.dynamic) x else null, &bailouts);
                try op.save(p, self, i);
                continue;
            }
            if (i == p.comparison) {
                if (p.counter()) {
                    try self.cmp(12, 13);
                    exit = try self.branch(.hs);
                    for (p.regions[0..p.num_regions], 0..) |r, slot| {
                        if (r.precheck == .none) continue;
                        const addr = try self.regionAddress(@intCast(slot));
                        try self.denseGuard(addr, r.precheck == .present, 12, &bailouts);
                    }
                } else {
                    try self.fcmp(x, y);
                    exit = try self.branch(compareOp(node.op).?.invert());
                }
                continue;
            }
            if (i == p.exit_test) {
                try self.fcmp(x, y);
                const cond = compareOp(node.op).?;
                try bailouts.append(self.allocator, try self.branch(if (p.exit_on_true) cond else cond.invert()));
                continue;
            }
            if (node.last == 0) continue;
            if (node.op == .if_true) {
                const pred = p.nodes[node.reg];
                try self.fcmp(fp(try spill.load(p, self, pred.left, 13)), fp(try spill.load(p, self, pred.right, 14)));
                if (pred.op == .not) {
                    try self.selectFloat(31, x, y, .ne);
                    try self.selectFloat(fp(node.slot), 31, y, .vc);
                } else try self.selectFloat(fp(node.slot), x, y, compareOp(pred.op).?);
                try op.save(p, self, i);
                continue;
            }
            if (node.op == .mod or node.op == .pow) {
                if (p.divisor(i)) |d| try self.counterRemainder(fp(node.slot), d) else try self.mathOp(p, i, @import("arithmetic.zig").numericTarget(node.op), fp(node.slot), x, y);
                try op.save(p, self, i);
                continue;
            }
            if (node.op == .call) {
                try self.intrinsic(p, i, @fromBackingInt(@intCast(node.reg)), fp(node.slot), x, y);
                continue;
            }
            try op.scalar(p, self);
            try op.save(p, self, i);
        }
        if (call_ins) |ins| {
            if (p.constructor) |program| {
                try self.word(0xd10003ff | ((8 * loop.max_fields) << 10)); // sub sp,sp,#frame_bytes
                try self.word(0x910003e2); // mov x2,sp
                var offset: u32 = 0;
                for (p.fields[0..p.num_fields]) |field| if (field.write) {
                    try self.memory(.strd, fp(p.nodes[field.current].slot), 2, offset);
                    offset += 8;
                };
                try self.word(0xaa1303e0);
                try self.loadImm(1, @intFromPtr(program));
                try self.invoke(@intFromPtr(self.hooks.construct.?));
                try self.word(0x910003ff | ((8 * loop.max_fields) << 10)); // add sp,sp,#frame_bytes
                try self.word(0x7100001f | (@as(u32, @backingInt(bc.Status.failed)) << 10));
                try self.jump(.eq, bc.none);
                try self.word(0x7100001f);
                try bailouts.append(self.allocator, try self.branch(.ne));
            } else {
                for (p.fields[0..p.num_fields], 0..) |field, slot| if (field.write) {
                    try self.memory(.ldr, 0, 19, self.hooks.field_slots.? + @as(u32, @intCast(slot)) * 8);
                    try self.memory(.strd, fp(p.nodes[field.current].slot), 0, 0);
                };
                try self.memory(.strd, fp(p.nodes[p.result].slot), 20, ins.a * 8);
            }
            if (p.field_accesses != 0) try self.count(self.hooks.property_hits_offset.?, p.field_accesses);
            if (p.accesses != 0) try self.count(self.hooks.element_hits_offset.?, p.accesses);
            try self.count(self.hooks.inline_hits.?, 1);
            if (ins.tail and ins.callTarget() != null) if (self.hooks.tail_calls) |offset| try self.count(offset, 1);
            const done = try self.branch(.al);
            for (guards[0..n]) |at| self.here(at);
            for (bailouts.items) |at| self.here(at);
            if (success) |list| try list.append(self.allocator, done) else {
                try self.slow(ins.op, pc);
                self.resolveCall(done);
            }
        } else {
            if (p.num_calls != 0) try self.count(self.hooks.inline_hits.?, p.num_calls);
            if (p.member_writes != 0) for (p.nodes[0..p.len]) |node| {
                if (node.member_next == 255) continue;
                try self.memory(.ldr, 0, 19, self.hooks.field_slots.? + @as(u32, node.member_slot) * 8);
                try self.memory(.strd, fp(p.nodes[node.member_next].slot), 0, 0);
            };
            if (p.field_accesses != 0) try self.count(self.hooks.property_hits_offset.?, p.field_accesses);
            try spill.carry(p, self);
            if (p.counter()) try self.word(0x9100058c); // add x12,x12,#1
            self.patch(try self.branch(.al), head);
            self.here(exit);
            if (p.condition_fields != 0) try self.count(self.hooks.property_hits_offset.?, p.condition_fields);
            if (p.condition_calls != 0) try self.count(self.hooks.inline_hits.?, p.condition_calls);
            if (p.iterator_index != 0) {
                for (bailouts.items) |at| self.here(at);
                try self.spillLoop(p);
                try self.call(self.hooks.iterator_commit.?, p.head);
                try self.word(0x7100001f | (@as(u32, @backingInt(bc.Status.taken)) << 10));
                try self.jump(.eq, p.iterator_exit);
            } else {
                try self.spillLoop(p);
                try self.jumpTo(p.tail + 1);
                if (bailouts.items.len != 0) {
                    for (bailouts.items) |at| self.here(at);
                    try self.spillLoop(p);
                }
            }
            for (guards[0..n]) |at| self.here(at);
        }
    }

    // d16..d21 are argument registers, d16 also holds the result.
    // x11 tracks remaining depth, x8 counts recursive calls. A set carry
    // flag after returning from a child signals a depth failure.
    fn patchCall(self: *Assembler, at: u32, target: u32) void {
        std.mem.writeInt(u32, self.bytes.items[at..][0..4], 0x94000000 | (((target -% at) >> 2) & 0x03ffffff), .little);
    }
    pub fn recursiveStart(self: *Assembler, p: *const @import("jit_function.zig").Plan, guards: *std.ArrayList(u32), memo: ?*@import("jit_function.zig").Memo) !void {
        const a = self.allocator;
        if (p.tail_guard) |tail_info| {
            try self.callLoop(tail_info, &@import("jit_function.zig").TailGuard.check);
        } else {
            try self.frame(p.binding);
            try self.invoke(@intFromPtr(self.hooks.recursive_guard.?));
            try self.word(0x7100001f);
        }
        try guards.append(a, try self.branch(.eq));
        try self.word(0x2a0003eb); // mov w11,w0
        try self.word(0xaa1f03e8); // mov x8,xzr
        const offset = self.hooks.args_offset.?;
        try self.memory(.ldr, 0, 19, offset + sliceOffset([]const V, "len"));
        try self.cmpImm(0, p.params);
        try guards.append(a, try self.branch(.lo));
        try self.memory(.ldr, 1, 19, offset + sliceOffset([]const V, "ptr"));
        for (0..p.params) |i| {
            const arg: u8 = @intCast(i);
            try self.memory(.ldr, 0, 1, arg * 8);
            try self.cmp(0, 21);
            try guards.append(a, try self.branch(.hs));
            try self.word(0x9e670000 | fp(arg));
        }
        if (memo) |table| try self.loadImm(13, @intFromPtr(&table.entries));
        const root = try self.branch(.al);
        try guards.append(a, try self.branch(.hs));
        try self.memory(.strd, fp(0), 20, 0);
        if (self.hooks.inline_counters) {
            try self.memory(.ldr, 0, 22, self.hooks.recursive_hits.?);
            try self.word(0x8b080000);
            try self.memory(.str, 0, 22, self.hooks.recursive_hits.?);
            if (p.tail_guard != null) if (self.hooks.tail_calls) |counter| {
                try self.memory(.ldr, 0, 22, counter);
                try self.word(0x8b080000);
                try self.memory(.str, 0, 22, counter);
            };
        }
        try self.loadImm(0, 0);
        try self.jumpTo(bc.none);
        self.patchCall(root, self.position());
    }
    pub fn recursiveEnter(self: *Assembler) !void {
        try self.word(0xf100056b); // subs x11,x11,#1
        try self.word(0x54000062); // b.hs ok
        try self.word(0xeb0b017f); // cmp x11,x11 (set carry)
        try self.word(0xd65f03c0);
    }
    pub fn recursiveProbe(self: *Assembler) !void {
        // x13 = table, x11 = remaining calls. Return the longest path
        // below a completed invocation in w12, including cache hits.
        try self.word(0x1e780001 | rn(fp(0))); // fcvtzs w1,dN
        try self.word(0x12001421); // and w1,w1,#63
        try self.word(0x0b010421); // add w1,w1,w1,lsl #1
        try self.word(0x8b010da2); // add x2,x13,x1,lsl #3
        try self.word(0x9e660003 | rn(fp(0))); // fmov x3,dN
        try self.memory(.ldr, 4, 2, 0);
        try self.cmp(3, 4);
        const miss = try self.branch(.ne);
        try self.memory(.ldrw, 12, 2, 16);
        try self.word(0x6b0c017f); // cmp w11,w12
        const depth = try self.branch(.lo);
        try self.memory(.ldrd, fp(0), 2, 8);
        if (self.hooks.memo_hits) |hits| try self.count(hits, 1);
        try self.word(0xb100056b); // adds x11,x11,#1
        try self.word(0xd65f03c0);
        self.here(miss);
        self.here(depth);
        try self.word(0xa9be0fe2); // stp x2,x3,[sp,#-32]!
        try self.memory(.str, 31, 31, 16); // depth starts at zero
    }
    pub fn recursiveConstant(self: *Assembler, dst: u8, val: V) !void {
        try self.floatConstant(fp(dst), val);
    }
    pub fn recursiveOp(self: *Assembler, op: Op, dst: u8, x: u8, y: u8) !void {
        if (op.bitwise()) return self.integerOp(op, fp(dst), fp(x), fp(y), null);
        if (op == .inc or op == .dec) try self.floatConstant(31, V.int(1));
        try self.floatOp(op, fp(dst), fp(x), fp(y));
    }
    pub fn recursiveBranch(self: *Assembler, op: Op, x: u8, y: u8, on_true: bool) !u32 {
        try self.fcmp(fp(x), fp(y));
        const c = compareOp(op).?;
        return self.branch(if (on_true) c else c.invert());
    }
    pub fn recursivePatch(self: *Assembler, at: u32, target: u32) void {
        self.patch(at, target);
    }
    pub fn recursiveJump(self: *Assembler) !u32 {
        return self.branch(.al);
    }

    fn recursiveBytes(mask: u16) u32 {
        return (@as(u32, @popCount(mask)) / 2 + 1) * 16;
    }
    fn recursiveSpills(self: *Assembler, mask: u16, write: bool) !void {
        var pending = mask;
        var offset: u32 = 8;
        while (pending != 0) : (pending &= pending - 1) {
            try self.memory(if (write) .strd else .ldrd, fp(@ctz(pending)), 31, offset);
            offset += 8;
        }
    }
    pub fn recursiveSave(self: *Assembler, mask: u16) !void {
        try self.word(0xd10003ff | (recursiveBytes(mask) << 10)); // sub sp,sp,bytes
        try self.memory(.str, 30, 31, 0);
        try self.recursiveSpills(mask, true);
    }
    // Tail edges share the recursion count and never push a return address.
    pub fn recursiveTail(self: *Assembler) !void {
        if (self.hooks.inline_counters) try self.word(0x91000508); // add x8,x8,#1
    }
    pub fn recursiveCall(self: *Assembler, head: u32, mask: u16, memo: bool) !void {
        try self.word(0x91000508); // add x8,x8,#1
        self.patchCall(try self.branch(.al), head);
        try self.recursiveSpills(mask, false);
        try self.memory(.ldr, 30, 31, 0);
        try self.word(0x910003ff | (recursiveBytes(mask) << 10));
        if (memo) {
            try self.word(0x54000063); // b.lo ok
            try self.word(0x910083ff); // discard incomplete entry, preserve carry
            try self.word(0xd65f03c0);
            try self.word(0x1100058c); // add w12,w12,#1
            try self.memory(.ldrw, 2, 31, 16);
            try self.word(0x6b02019f); // cmp w12,w2
            try self.word(0x1a82218c); // csel w12,w12,w2,hs
            try self.memory(.strw, 12, 31, 16);
        } else {
            try self.word(0x54000043); // b.lo ok
            try self.word(0xd65f03c0); // ret
        }
    }
    pub fn recursiveReturn(self: *Assembler, src: u8, memo: bool) !void {
        try self.moveFloat(0, src);
        if (memo) {
            try self.memory(.ldrw, 12, 31, 16);
            try self.word(0xa8c20fe2); // ldp x2,x3,[sp],#32
            try self.memory(.str, 3, 2, 0);
            try self.memory(.strd, fp(0), 2, 8);
            try self.memory(.strw, 12, 2, 16);
        }
        try self.word(0xb100056b); // adds x11,x11,#1 (clear carry)
        try self.word(0xd65f03c0);
    }

    fn selectFloat(self: *Assembler, dst: u32, x: u32, y: u32, c: Cond) !void {
        try self.word(0x1e600c00 | (@backingInt(c) << 12) | rm(y) | rn(x) | dst);
    }
    fn intrinsic(self: *Assembler, p: *const loop.Plan, i: usize, op: Math, dst: u32, x: u32, y: u32) !void {
        if (op.direct()) return self.directMath(op, dst, x, y, null);
        return self.mathOp(p, i, op.address(), dst, x, y);
    }

    // SSA and numeric plans use different scratch registers but the
    // same conversion, NaN and signed-zero rules.
    fn directMath(self: *Assembler, op: Math, dst: u32, x: u32, y: u32, rhs: ?u32) !void {
        switch (op) {
            .abs, .sqrt, .floor, .ceil, .trunc => {
                const base: u32 = switch (op) {
                    .abs => 0x1e60c000, // fabs
                    .sqrt => 0x1e61c000, // fsqrt
                    .floor => 0x1e654000, // frintm
                    .ceil => 0x1e64c000, // frintp
                    .trunc => 0x1e65c000, // frintz
                    else => unreachable,
                };
                try self.word(base | rn(x) | dst);
            },
            .fround => {
                try self.word(0x1e624000 | rn(x) | dst);
                try self.word(0x1e22c000 | rn(dst) | dst);
            },
            .min, .max => {
                const base: u32 = if (op == .min) 0x1e605800 else 0x1e604800;
                try self.word(base | rm(y) | rn(x) | dst); // fmin/fmax propagate NaNs
            },
            .imul, .clz32 => {
                try self.truncate32(x, 0);
                if (op == .imul) {
                    if (rhs) |value| try self.loadImm(1, value) else try self.truncate32(y, 1);
                    try self.word(0x1b017c00); // mul w0,w0,w1
                } else try self.word(0x5ac01000); // clz w0,w0
                try self.word(0x1e620000 | dst); // scvtf dN,w0
            },
            else => unreachable,
        }
    }

    fn mathCall(self: *Assembler, target: usize) !void {
        if (@import("math_ops.zig").Powers.target(target)) |cached| {
            try self.word(0xaa1303e0); // mov x0,x19
            try self.invoke(cached);
        } else try self.invoke(target);
    }

    fn mathOp(self: *Assembler, p: *const loop.Plan, i: usize, target: usize, dst: u32, x: u32, y: u32) !void {
        const mask = p.liveAcross(i);
        const bytes = recursiveBytes(mask);
        if (p.counter()) {
            try self.word(0xa9bf37ec);
            try self.word(0xa9bf3fee);
            try self.word(0xa9bf47f0);
        }
        if (mask != 0) {
            try self.word(0xd10003ff | (bytes << 10));
            try self.recursiveSpills(mask, true);
        }
        try self.word(0x1e604000 | rn(x));
        try self.word(0x1e604000 | rn(y) | 1);
        try self.mathCall(target);
        try self.word(0x1e604000 | dst);
        if (mask != 0) {
            try self.recursiveSpills(mask, false);
            try self.word(0x910003ff | (bytes << 10));
        }
        if (p.counter()) {
            try self.word(0xa8c147f0);
            try self.word(0xa8c13fee);
            try self.word(0xa8c137ec);
        }
    }
    fn counterRemainder(self: *Assembler, dst: u32, d: u32) !void {
        if (std.math.isPowerOfTwo(d)) {
            try self.loadImm(3, d - 1);
            try self.word(0x0a030180); // and w0,w12,w3
        } else {
            try self.loadImm(3, @as(u64, std.math.maxInt(u64)) / d + 1);
            try self.word(0x9bc37d82); // umulh x2,x12,x3
            try self.loadImm(3, d);
            try self.word(0x1b03b040); // msub w0,w2,w3,w12
        }
        try self.word(0x1e630000 | dst);
    }

    const Word = @import("jit_integer.zig").Operand;
    fn gp(slot: u8) u32 {
        return ([_]u32{ 14, 15, 16, 17, 12, 13 })[slot];
    }
    pub fn nonUnit(self: *Assembler, slot: u8) !u32 {
        try self.word(0x1e6e1000); // fmov d0, #1.0
        try self.fcmp(fp(slot), 0);
        return self.branch(.ne);
    }

    pub fn scalar(self: *Assembler, node: loop.Node, lhs: loop.Node, rhs: loop.Node) !void {
        if (node.op.bitwise()) {
            const immediate = if (rhs.op == .constant) @import("text.zig").toUint32(rhs.value.asNum()) else null;
            return self.integerOp(node.op, fp(node.slot), fp(lhs.slot), fp(rhs.slot), immediate);
        }
        try self.floatOp(node.op, fp(node.slot), fp(lhs.slot), fp(rhs.slot));
    }
    pub fn scalarStart(self: *Assembler) !void {
        try self.leafStart();
        try self.word(0xaa0003eb); // mov x11,x0
    }
    pub fn scalarInput(self: *Assembler, slot: u8, value: ?V) !void {
        if (value) |v| return self.floatConstant(fp(slot), v);
        try self.memory(.ldrd, fp(slot), 11, @as(u32, slot) * 8);
    }
    pub fn scalarResult(self: *Assembler, dst: u8, src: u8) !void {
        try self.memory(.strd, fp(src), 11, @as(u32, dst) * 8);
    }
    pub fn scalarReturn(self: *Assembler) !void {
        try self.word(0xd65f03c0);
    }

    /// BigInt leaf ABI: x0 is the unboxed slot array. x1 is the
    /// remaining iteration count. Each checked operation ends in B.VS.
    fn callLoop(self: *Assembler, p: anytype, hook: anytype) !void {
        try self.word(0xaa1303e0);
        try self.loadImm(1, if (@TypeOf(p) == u64) p else @intFromPtr(p));
        try self.invoke(@intFromPtr(hook));
        try self.word(0x7100001f);
    }
    pub fn branchBuiltin(self: *Assembler, p: u64, hook: anytype, end: Index) !void {
        try self.callLoop(p, hook);
        try self.word(0x7100001f | (@as(u32, @backingInt(bc.Status.taken)) << 10));
        try self.jump(.eq, end);
        try self.word(0x7100001f);
        try self.jump(.ne, bc.none);
    }
    pub fn programCall(self: *Assembler, p: anytype, hook: anytype) !void {
        try self.callLoop(p, hook);
        try self.jump(.ne, bc.none);
    }
    pub fn guardLoop(self: *Assembler, p: anytype, hook: anytype) !u32 {
        try self.callLoop(p, hook);
        return self.branch(.ne);
    }
    pub fn loopStub(self: *Assembler, p: anytype, hook: anytype, end: Index) !u32 {
        try self.callLoop(p, hook);
        try self.jump(.eq, end);
        try self.word(0x7100001f | (@as(u32, @backingInt(bc.Status.failed)) << 10));
        try self.jump(.eq, bc.none);
        return self.branch(.al);
    }
    const state_ir = @import("jit_state.zig");

    // x0 is the private state. A local-only loop receives the frame's
    // register base in x1 until it starts counting completed iterations.
    pub fn stateReject(self: *Assembler) !void {
        try self.word(0x12800000); // mov w0,#-1
        try self.word(0xd65f03c0);
    }
    pub fn stateConstant(self: *Assembler, slot: u8, n: i32) !void {
        try self.loadImm(2, @bitCast(@as(i64, n)));
        try self.stateSave(slot);
    }
    pub fn stateInitialized(self: *Assembler, reg: Index, reject: u32) !void {
        try self.memory(.ldr, 2, 1, reg * 8);
        try self.loadImm(3, V.empty.bits);
        try self.cmp(2, 3);
        self.patch(try self.branch(.eq), reject);
    }
    pub fn stateInput(self: *Assembler, slot: u8, reg: Index, reject: u32) !void {
        // A bit-exact signed i32 round trip also rules out negative zero.
        try self.memory(.ldr, 3, 1, reg * 8);
        try self.word(0x9e670060); // fmov d0,x3
        try self.word(0x1e780002); // fcvtzs w2,d0
        try self.word(0x1e620041); // scvtf d1,w2
        try self.word(0x9e660024); // fmov x4,d1
        try self.cmp(3, 4);
        self.patch(try self.branch(.ne), reject);
        try self.word(0x93407c42); // sxtw x2,w2
        try self.stateSave(slot);
    }
    pub fn stateView(self: *Assembler, slot: u8, reg: Index, kind: bc.Indexed, reject: u32) !void {
        try self.memory(.ldrh, 3, 1, reg * 8 + 6);
        try self.cmpImm(3, @backingInt(@import("value.zig").Tag.object));
        self.patch(try self.branch(.ne), reject);
        try self.memory(.ldr, 3, 1, reg * 8);
        try self.word(0x9240bc63); // and x3,x3,#0xffffffffffff
        try self.objectFlag(4, 3, "direct_kind");
        try self.cmpImm(4, @backingInt(kind));
        self.patch(try self.branch(.ne), reject);
        try self.memory(.ldr, 3, 3, Object.payloadOffset(.view));
        try self.memory(.ldr, 4, 3, @offsetOf(heap.View, "direct_buffer"));
        inline for (.{ "detached", "immutable" }) |field| {
            try self.memory(.ldrb, 5, 4, @offsetOf(heap.Buffer, field));
            try self.cmpImm(5, 0);
            self.patch(try self.branch(.ne), reject);
        }
        try self.memory(.ldr, 2, 4, @offsetOf(heap.Buffer, "bytes") + sliceOffset([]u8, "ptr"));
        try self.memory(.ldr, 5, 3, @offsetOf(heap.View, "offset"));
        try self.word(0x8b050042); // add x2,x2,x5
        try self.stateSave(slot);
        try self.memory(.ldr, 2, 3, @offsetOf(heap.View, "direct_len"));
        try self.memory(.str, 2, 0, state_ir.lengthOffset(slot));
    }
    pub fn stateReady(self: *Assembler) !void {
        try self.word(0x2a1f03e1); // mov w1,wzr
    }

    // x8 through x15 are caller-saved. The leaf makes no calls.
    pub const state_registers = 8;
    fn stateRead(self: *Assembler, reg: u32, slot: u8) !void {
        if (slot == state_ir.accumulator) {
            std.debug.assert(reg == 2);
            return;
        }
        if (slot >= state_ir.register_base)
            return self.word(0xaa0003e0 | rm(8 + (slot - state_ir.register_base)) | reg);
        try self.memory(.ldr, reg, 0, state_ir.offset(slot));
    }
    fn stateSave(self: *Assembler, slot: u8) !void {
        if (slot == state_ir.accumulator) return;
        if (slot >= state_ir.register_base)
            return self.word(0xaa0203e0 | @as(u32, 8 + (slot - state_ir.register_base)));
        try self.memory(.str, 2, 0, state_ir.offset(slot));
    }
    pub fn stateMove(self: *Assembler, dst: u8, src: u8) !void {
        if (src == state_ir.accumulator) return self.stateSave(dst);
        if (dst == state_ir.accumulator) return self.stateRead(2, src);
        const base = state_ir.register_base;
        if (dst >= base) {
            if (src != dst) try self.stateRead(8 + (dst - base), src);
            return;
        }
        if (src >= base) return self.memory(.str, 8 + (src - base), 0, state_ir.offset(dst));
        try self.stateRead(2, src);
        try self.stateSave(dst);
    }
    fn stateCondition(op: Op) Cond {
        return switch (op) {
            .lt => .lt,
            .le => .le,
            .gt => .gt,
            .ge => .ge,
            .eq, .strict_eq => .eq,
            .ne, .strict_ne => .ne,
            else => unreachable,
        };
    }
    pub fn stateCompare(self: *Assembler, op: Op, x: u8, y: u8, immediate: ?i32, on_true: bool) !u32 {
        try self.stateRead(2, x);
        if (std.math.cast(u12, immediate orelse -1)) |n| {
            try self.cmpImm(2, n);
        } else {
            try self.stateRead(3, y);
            try self.cmp(2, 3);
        }
        const cond = stateCondition(op);
        return self.branch(if (on_true) cond else cond.invert());
    }
    pub fn stateBinary(self: *Assembler, op: Op, dest: u8, x: u8, y: u8, immediate: ?i32) !void {
        try self.stateRead(2, x);
        if (immediate) |n| switch (op) {
            .add, .sub => if (@abs(n) < 4096) {
                const base: u32 = if ((n < 0) == (op == .sub)) 0x91000042 else 0xd1000042;
                try self.word(base | (@abs(n) << 10));
                return self.stateSave(dest);
            },
            .shl, .shr, .ushr => {
                const amount = @as(u32, @bitCast(n)) & 31;
                // UBFM and SBFM encode fixed shifts of the low 32 bits.
                try self.word(switch (op) {
                    .shl => 0x53000042 | (((32 - amount) & 31) << 16) | ((31 - amount) << 10),
                    .shr => 0x13007c42 | (amount << 16),
                    else => 0x53007c42 | (amount << 16),
                });
                if (op != .ushr) try self.word(0x93407c42); // sxtw x2,w2
                return self.stateSave(dest);
            },
            .bor, .bxor => if (n == 0) {
                try self.word(0x93407c42); // sxtw x2,w2
                return self.stateSave(dest);
            },
            else => {},
        };
        try self.stateRead(3, y);
        switch (op) {
            .add => try self.word(0x8b030042),
            .sub => try self.word(0xcb030042),
            .band, .bor, .bxor, .shl, .shr, .ushr => {
                try self.word(switch (op) {
                    .band => 0x0a030042,
                    .bor => 0x2a030042,
                    .bxor => 0x4a030042,
                    .shl => 0x1ac32042,
                    .shr => 0x1ac32842,
                    .ushr => 0x1ac32442,
                    else => unreachable,
                });
                if (op != .ushr) try self.word(0x93407c42); // sxtw x2,w2
            },
            else => {
                const cond = stateCondition(op);
                try self.cmp(2, 3);
                try self.word(0x1a9f07e2 | (@backingInt(cond.invert()) << 12)); // cset w2,cond
            },
        }
        try self.stateSave(dest);
    }
    pub fn stateFits(self: *Assembler, id: u8) !u32 {
        try self.stateRead(2, id);
        try self.word(0x93407c43); // sxtw x3,w2
        try self.cmp(2, 3);
        return self.branch(.ne);
    }
    pub fn stateBound(self: *Assembler, view: u8, index: u8) !u32 {
        try self.stateRead(2, index);
        try self.memory(.ldr, 3, 0, state_ir.lengthOffset(view));
        try self.cmp(2, 3);
        return self.branch(.hs);
    }
    pub fn stateLoad(self: *Assembler, view: u8, dest: u8, kind: bc.Indexed) !void {
        try self.stateRead(3, view);
        try self.word(switch (kind) {
            .int8 => 0x38a26862,
            .uint8 => 0x38626862,
            .int16 => 0x78a27862,
            .uint16 => 0x78627862,
            .int32 => 0xb8a27862,
            .uint32 => 0xb8627862,
            else => unreachable,
        });
        try self.stateSave(dest);
    }
    pub fn stateStore(self: *Assembler, view: u8, index: u8, value: u8, kind: bc.Indexed) !void {
        try self.stateRead(2, index);
        try self.stateRead(3, view);
        try self.stateRead(4, value);
        try self.word(switch (kind) {
            .int8, .uint8 => 0x38226864,
            .int16, .uint16 => 0x78227864,
            .int32, .uint32 => 0xb8227864,
            else => unreachable,
        });
    }
    pub fn stateBranch(self: *Assembler, id: u8, on_true: bool) !u32 {
        try self.stateRead(2, id);
        try self.cmpImm(2, 0);
        return self.branch(if (on_true) .ne else .eq);
    }
    pub fn stateDone(self: *Assembler) !void {
        try self.word(0x11000420); // add w0,w1,#1
        try self.word(0xd65f03c0);
    }
    pub fn stateTrip(self: *Assembler) !void {
        try self.word(0x11000421); // add w1,w1,#1
    }
    pub fn stateContinue(self: *Assembler, done: u32, head: u32, outputs: anytype) !void {
        try self.cmpImm(1, state_ir.budget);
        self.patch(try self.branch(.lo), head);
        try outputs.publish(self);
        try self.stateExit();
        self.here(done);
        try outputs.publish(self);
        try self.word(0x2a0103e0); // mov w0,w1
        try self.word(0xd65f03c0);
    }
    pub fn stateExit(self: *Assembler) !void {
        try self.word(0x2a2103e0); // mvn w0,w1
        try self.word(0xd65f03c0);
    }

    const Rows = @import("jit_rows.zig");
    const RowState = Rows.State;
    // x0 holds the state, x1..4 the indices, x5..10 the array bases,
    // x11 the stride and x12 the limit. d0..3 carry the four sums.
    pub fn rowsStart(self: *Assembler, n: u8, comptime lanes: usize) !void {
        std.debug.assert(lanes <= 4);
        try self.memory(.ldr, 11, 0, @offsetOf(RowState, "stride"));
        try self.memory(.ldr, 12, 0, @offsetOf(RowState, "width"));
        try self.loadImm(1, 0);
        for (0..n) |i| {
            const k: u32 = @intCast(i);
            try self.memory(.ldr, 5 + k, 0, @offsetOf(RowState, "ptrs") + k * 8);
        }
        for (0..lanes) |i| {
            const k: u32 = @intCast(i);
            if (i > 0) try self.word(0x8b000000 | rm(11) | rn(k) | (k + 1));
            try self.memory(.ldrd, k, 0, @offsetOf(RowState, "sums") + k * 8);
        }
    }
    pub fn rowStage(self: *Assembler, lane: u8, op: Op, rhs: u8, reverse: bool) !void {
        if (rhs < Rows.max_arrays) {
            try self.word(0xfc607800 | rm(lane + 1) | rn(5 + rhs) | 4);
        } else try self.memory(.ldrd, 4, 0, @offsetOf(RowState, "factors") + @as(u32, rhs - Rows.max_arrays) * 8);
        try self.floatOp(op, lane, if (reverse) 4 else lane, if (reverse) lane else 4);
    }
    pub fn rowWrite(self: *Assembler, lane: u8, dest: u8) !void {
        const idx = lane + 1;
        try self.word(0xfc207800 | rm(idx) | rn(5 + dest) | lane);
        try self.word(0x91000400 | rn(idx) | idx);
    }
    pub fn rowsRepeat(self: *Assembler, head: u32) !void {
        try self.cmp(1, 12);
        self.patch(try self.branch(.lo), head);
    }
    pub fn rowsReturn(self: *Assembler, comptime lanes: usize) !void {
        try self.memory(.strd, lanes - 1, 0, @offsetOf(RowState, "sums") + 8 * (lanes - 1));
        try self.word(0xd65f03c0);
    }
    pub fn leafStart(self: *Assembler) !void {
        try self.word(0xd503245f);
    }
    pub fn seriesOp(self: *Assembler, op: Op, dst: u8, x: u8, y: u8) !void {
        try self.memory(.ldr, 1, 0, @as(u32, x) * 8);
        if (op != .neg) try self.memory(.ldr, 2, 0, @as(u32, y) * 8);
        try self.word(switch (op) {
            .add => 0x8b020021, // add x1,x1,x2
            .sub => 0xcb020021,
            .mul => 0x9b027c21,
            .neg => 0xcb0103e1,
            else => unreachable,
        });
        try self.memory(.str, 1, 0, @as(u32, dst) * 8);
    }

    pub fn bigintOp(self: *Assembler, op: Op, dst: u8, x: u8, y: u8, increment: bool) !?u32 {
        for (0..4) |i| {
            const offset = @as(u32, @intCast(i)) * 8;
            if (op == .neg) try self.loadImm(2, 0) else try self.memory(.ldr, 2, 0, @as(u32, x) * 32 + offset);
            if (increment) try self.loadImm(3, @intFromBool(i == 0)) else if (op != .bnot) try self.memory(.ldr, 3, 0, @as(u32, if (op == .neg) x else y) * 32 + offset);
            try self.word(switch (op) {
                .add => if (i == 0) 0xab030042 else 0xba030042,
                .sub, .neg => if (i == 0) 0xeb030042 else 0xfa030042,
                .band => 0x8a030042,
                .bor => 0xaa030042,
                .bxor => 0xca030042,
                .bnot => 0xaa2203e2,
                else => unreachable,
            });
            try self.memory(.str, 2, 0, @as(u32, dst) * 32 + offset);
        }
        return if (op == .add or op == .sub or op == .neg) try self.branch(.vs) else null;
    }
    pub fn bigintCopy(self: *Assembler, dst: u8, src: u8) !void {
        inline for (0..4) |i| try self.memory(.ldr, 2 + i, 0, @as(u32, src) * 32 + 8 * @as(u32, i));
        inline for (0..4) |i| try self.memory(.str, 2 + i, 0, @as(u32, dst) * 32 + 8 * @as(u32, i));
    }
    pub fn bigintBackedge(self: *Assembler, head: u32) !void {
        try self.word(0xf1000421);
        self.patch(try self.branch(.ne), head);
    }
    pub fn bigintReturn(self: *Assembler) !void {
        try self.word(0xaa0103e0);
        try self.word(0xd65f03c0);
    }

    pub fn integerStart(self: *Assembler, guards: *std.ArrayList(u32)) !void {
        try self.memory(.ldrb, 0, 19, self.hooks.limited_offset.?);
        try self.cmpImm(0, 0);
        try guards.append(self.allocator, try self.branch(.ne));
    }
    pub fn integerInput(self: *Assembler, slot: u8, reg: Index, unsigned: bool, guards: *std.ArrayList(u32)) !void {
        try self.memory(.ldrd, 0, 20, reg * 8);
        try self.word((if (unsigned) @as(u32, 0x1e790000) else 0x1e780000) | gp(slot));
        try self.word((if (unsigned) @as(u32, 0x1e630000) else 0x1e620000) | rn(gp(slot)) | 1);
        try self.fcmp(0, 1);
        try guards.append(self.allocator, try self.branch(.ne));
    }
    pub fn integerMove(self: *Assembler, slot: u8, src: Word) !void {
        switch (src) {
            .imm => |value| try self.loadImm(gp(slot), value),
            .slot => |from| if (from != slot) try self.word(0x2a0003e0 | rm(gp(from)) | gp(slot)),
        }
    }
    pub fn integerCheck(self: *Assembler, inclusive: bool, target: Index, guards: *std.ArrayList(u32)) !void {
        if (inclusive) {
            try self.cmpImm(13, 0xffffffff);
            try guards.append(self.allocator, try self.branch(.eq));
        }
        try self.count(self.hooks.entries_offset.?, 1);
        try self.count(self.hooks.integer_entries.?, 1);
        try self.word(0x6b0d019f);
        try self.jump(if (inclusive) .hi else .hs, target);
    }
    fn operand(self: *Assembler, x: Word, scratch: u32) !u32 {
        if (x == .slot) return gp(x.slot);
        if (x.imm == 0) return 31;
        try self.loadImm(scratch, x.imm);
        return scratch;
    }
    pub fn integerInstruction(self: *Assembler, op: Op, slot: u8, x: Word, y: Word) !void {
        const left = try self.operand(x, 0);
        const dst = gp(slot);
        if (op == .neg or op == .bnot) {
            try self.word((if (op == .neg) @as(u32, 0x4b0003e0) else 0x2a2003e0) | rm(left) | dst);
            return;
        }
        if (y == .imm and y.imm == 0 and (op == .bor or op == .bxor or op == .add or op == .sub or op == .shl or op == .shr or op == .ushr)) {
            if (left != dst) try self.word(0x2a0003e0 | rm(left) | dst);
            return;
        }
        const right = try self.operand(y, 1);
        const opbits: u32 = switch (op) {
            .band => 0x0a000000,
            .bor => 0x2a000000,
            .bxor => 0x4a000000,
            .shl => 0x1ac02000,
            .shr => 0x1ac02800,
            .ushr => 0x1ac02400,
            .mul => 0x1b007c00,
            .add => 0x0b000000,
            .sub => 0x4b000000,
            else => unreachable,
        };
        try self.word(opbits | rm(right) | rn(left) | dst);
    }
    pub fn integerBackedge(self: *Assembler, inclusive: bool, head: u32) !void {
        try self.word(0x1100058c);
        try self.word(0x6b0d019f);
        self.patch(try self.branch(if (inclusive) .ls else .lo), head);
    }
    pub fn integerSpill(self: *Assembler, slot: u8, reg: Index, unsigned: bool) !void {
        try self.word((if (unsigned) @as(u32, 0x1e630000) else 0x1e620000) | rn(gp(slot)));
        try self.memory(.strd, 0, 20, reg * 8);
    }
};

test "SSA spill pairs preserve sparse live register offsets in both directions" {
    const hooks = Hooks{ .regs = 0, .stubs = undefined, .deopt = undefined };
    var as = Assembler{ .allocator = std.testing.allocator, .hooks = &hooks };
    defer as.bytes.deinit(as.allocator);
    const mask = 0xc13; // d16, d17, d20, d26, d27
    try as.ssaTemps(mask, true);
    try as.ssaTemps(mask, false);
    try std.testing.expectEqual(8 * 4, as.position());
    for ([_]u32{ 0x6d0047f0, 0xfd0013f4, 0x6d056ffa }, 0..) |store, i| {
        const offset = 4 * (i + 1);
        try std.testing.expectEqual(store, std.mem.readInt(u32, as.bytes.items[offset..][0..4], .little));
        try std.testing.expectEqual(store | 0x400000, std.mem.readInt(u32, as.bytes.items[offset + 12 ..][0..4], .little));
    }
}
