//! Native x86-64 System V backend. Baseline lowers control flow and register
//! operations directly and calls runtime stubs for operations with JS semantics.
//! The second tier specializes arithmetic using feedback. Guards exit *before*
//! the operation so no prior effects are replayed on a type change.
const std = @import("std");
const bc = @import("bytecode.zig");
const ViewGuard = @import("jit_view.zig").Guard;
const decision = @import("jit_decision.zig");
const character = @import("jit_character.zig");
const V = bc.Value;
const Index = bc.Index;
const Allocator = std.mem.Allocator;
const Op = bc.Op;
const memory_layout = @import("heap.zig");
const Object = memory_layout.Object;
const loop = @import("jit_loop.zig");
const spill = @import("jit_spill.zig");
const LoopPlan = loop.Plan;
const Math = @import("math_ops.zig").Operation;

const Hooks = @import("jit.zig").Hooks;
const Stub = @import("jit.zig").Stub;
const Patch = struct { at: u32, target: Index };

pub const Assembler = struct {
    // A field operation leaves the untagged receiver in rdx.
    pub const ssa_preserves_receiver = true;

    allocator: Allocator,
    bytes: std.ArrayList(u8) = .empty,
    patches: std.ArrayList(Patch) = .empty,
    unordered_paths: std.ArrayList(UnorderedPath) = .empty,
    // A linked list of unresolved rel32 calls per floating-point source.
    // The placeholder holds the previous offset until finish().
    word_overflow: [16]u32 = @splat(0),
    records: [2]u32 = @splat(0),
    fresh: [@typeInfo(@import("jit_literal.zig").Fresh).@"enum".field_names.len]u32 = @splat(0),
    proofs: [2]u32 = @splat(0),
    forwarded_offset: u32 = 0,
    cold: @import("jit_slow.zig") = .{},
    barriers: lowering.Barriers = .{},
    ssa_pins: bool = false,
    single_realm: bool = false,
    hooks: *const Hooks,

    pub fn position(self: *const Assembler) u32 {
        return @intCast(self.bytes.items.len);
    }

    // Code generation appends many short runs. Share the growth
    // path across instruction encodings and keep it out of the hot loop.
    noinline fn growCode(self: *Assembler, n: usize) !void {
        try self.bytes.ensureUnusedCapacity(self.allocator, n);
    }

    inline fn emit(self: *Assembler, data: []const u8) !void {
        if (self.bytes.capacity - self.bytes.items.len < data.len) {
            @branchHint(.unlikely);
            try self.growCode(data.len);
        }
        self.bytes.appendSliceAssumeCapacity(data);
    }

    noinline fn imm(self: *Assembler, comptime T: type, val: T) !void {
        var buf: [@sizeOf(T)]u8 = undefined;
        const word = if (T == u64) (if (self.hooks.copied) |job| job.translate(val) else val) else val;
        std.mem.writeInt(T, &buf, word, .little);
        try self.emit(&buf);
    }

    fn branch(self: *Assembler, bytes: []const u8) !u32 {
        try self.emit(bytes);
        const at = self.position();
        try self.imm(u32, 0);
        return at;
    }

    fn patch(self: *Assembler, at: u32, target: u32) void {
        std.mem.writeInt(u32, self.bytes.items[at..][0..4], target -% (at + 4), .little);
    }

    fn jump(self: *Assembler, bytes: []const u8, target: Index) !void {
        try self.patches.append(self.allocator, .{ .at = try self.branch(bytes), .target = target });
    }

    /// Encode the ModR/M operand [rbx + 8 * reg + extra] using the
    /// shortest displacement. Slots 0..15 include all their tag bytes.
    fn frameSlot(self: *Assembler, field: u8, reg: Index, extra: u32) !void {
        try self.memSlot(field, 3, reg * 8 + extra);
    }

    fn memSlot(self: *Assembler, field: u8, base: u8, displacement: u32) !void {
        std.debug.assert(base < 8 and base != 4 and base != 5);
        const rm = (field << 3) | base;
        if (displacement == 0) {
            try self.emit(&.{rm});
        } else if (displacement <= 127) {
            try self.emit(&.{ 0x40 | rm, @intCast(displacement) });
        } else {
            try self.emit(&.{0x80 | rm});
            try self.imm(u32, displacement);
        }
    }

    // The physical Frame lives in r12. Its SIB has no index.
    fn callFrame(self: *Assembler, field: u8, displacement: u32) !void {
        const rm = (field << 3) | 4;
        if (displacement <= 127) {
            try self.emit(&.{ 0x40 | rm, 0x24, @intCast(displacement) });
        } else {
            try self.emit(&.{ 0x80 | rm, 0x24 });
            try self.imm(u32, displacement);
        }
    }
    fn load(self: *Assembler, reg: Index) !void {
        try self.emit(&.{ 0x48, 0x8b });
        try self.frameSlot(0, reg, 0);
    }

    pub fn reloadProperty(self: *Assembler, reg: Index) !void {
        try self.load(reg);
    }

    pub fn store(self: *Assembler, reg: Index) !void {
        try self.emit(&.{ 0x48, 0x89 });
        try self.frameSlot(0, reg, 0);
    }

    pub fn constant(self: *Assembler, val: V) !void {
        if (val.bits >= V.no.bits and val.bits <= V.empty.bits) {
            // r13 is the pinned false tag throughout a JS activation.
            return self.emit(&.{ 0x49, 0x8d, 0x45, @intCast(val.bits - V.no.bits) });
        }
        try self.immRax(val.bits);
    }

    // A write to eax clears the upper half of rax. Low addresses of
    // runtime helpers can use the same short encoding as small constants.
    fn immRax(self: *Assembler, bits: u64) !void {
        if (bits <= std.math.maxInt(u32)) {
            try self.emit(&.{0xb8});
            return self.imm(u32, @intCast(bits));
        }
        try self.emit(&.{ 0x48, 0xb8 }); // movabs rax, imm64
        try self.imm(u64, bits);
    }

    pub fn move(self: *Assembler, dst: Index, src: Index) !void {
        if (dst == src) return;
        try self.load(src);
        try self.store(dst);
    }

    fn call(self: *Assembler, stub: Stub, pc: Index) !void {
        try self.emit(&.{ 0x4c, 0x89, 0xe7, 0xbe }); // mov rdi, r12; mov esi, pc
        try self.imm(u32, pc);
        try self.immRax(@intFromPtr(stub));
        try self.emit(&.{ 0xff, 0xd0 }); // call rax
    }

    pub fn slow(self: *Assembler, op: Op, pc: Index) !void {
        try self.guardedBuiltin(self.hooks.stubs[@backingInt(op)], pc);
    }
    pub fn knownCall(self: *Assembler, stub: @import("jit.zig").CallSite.StubFn, ins: bc.Inst, site: @import("jit.zig").CallSite, loaded: bool) !void {
        try self.emit(&.{ 0x4c, 0x89, 0xe7, 0x48, 0xbe }); // rdi = frame, rsi = site
        try self.imm(u64, @bitCast(site));
        try self.emit(&.{ 0x48, 0xba }); // rdx = expected code
        try self.imm(u64, @intFromPtr(ins.callTarget().?));
        if (loaded) {
            try self.emit(&.{ 0x48, 0x89, 0xc1 }); // mov rcx,rax
        } else {
            try self.emit(&.{ 0x48, 0x8b });
            try self.frameSlot(1, ins.b, 0);
        }
        if (ins.c == bc.none) {
            try self.emit(&.{ 0x4d, 0x8d, 0x45, 2 }); // r8 = undefined
        } else {
            try self.emit(&.{ 0x4c, 0x8b });
            try self.frameSlot(0, ins.c, 0);
        }
        try self.emit(&.{ 0x4c, 0x8d });
        try self.frameSlot(1, ins.d, 0);
        try self.immRax(@intFromPtr(stub));
        try self.emit(&.{ 0xff, 0xd0, 0x85, 0xc0 });
        try self.jump(&.{ 0x0f, 0x85 }, bc.none);
    }
    pub fn guardedBuiltin(self: *Assembler, stub: Stub, pc: Index) !void {
        try self.call(stub, pc);
        try self.emit(&.{ 0x85, 0xc0 }); // nonzero status returns to the VM
        try self.jump(&.{ 0x0f, 0x85 }, bc.none);
    }

    pub fn guard(self: *Assembler, reg: Index) !u32 {
        // R13 holds the first non-number tag for the entire activation.
        // Read the same width as the preceding store to the frame slot.
        comptime std.debug.assert(V.no.bits == V.boundary);
        try self.emit(&.{ 0x4c, 0x39 }); // cmp [rbx+slot],r13
        try self.frameSlot(5, reg, 0);
        return self.branch(&.{ 0x0f, 0x83 }); // jae
    }

    /// ToInt32 on an unboxed double. EAX contains the result, ECX and
    /// EDX are scratch. CVTTSD2SI truncates any value fitting in i64, so
    /// its low word handles fractions and wraparound in a single step.
    fn truncate32(self: *Assembler, src: u8) !void {
        try self.convertWord(src, null);
    }

    fn convertWord(self: *Assembler, src: u8, tag_misses: ?*std.ArrayList(u32)) !void {
        try self.emit(&.{ 0xf2, if (src >= 8) 0x49 else 0x48, 0x0f, 0x2c, 0xc0 | (src & 7) }); // cvttsd2si rax,xmm
        try self.emit(&.{ 0x48, 0x83, 0xf8, 1 }); // cmp rax,1 sets OF iff INT64_MIN
        try self.emit(&.{ 0x71, if (tag_misses != null) 14 else 5, 0xe8 }); // jno short, call slow conversion
        const at = self.position();
        try self.imm(u32, self.word_overflow[src]);
        self.word_overflow[src] = at;
        // The shared leaf leaves the original bits in RDX. Every tag is
        // a quiet NaN and reaches this point. Numeric NaNs, infinities
        // and out-of-range doubles use the regular wrapped result.
        if (tag_misses) |misses| {
            try self.emit(&.{ 0x4c, 0x39, 0xea }); // cmp rdx,r13
            try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x83 }));
        }
    }

    // This leaf only touches the same scratch registers as truncate32.
    // Share it across ordinary arithmetic, fused tests and loop bodies.
    fn wordOverflow(self: *Assembler, src: u8) !void {
        // Out-of-range, infinity and NaN yield the same sentinel. Values
        // with exponent 63..83 can still have nonzero integral low bits.
        try self.emit(&.{ 0x66, if (src >= 8) 0x4c else 0x48, 0x0f, 0x7e, 0xc2 | ((src & 7) << 3) }); // movq rdx,xmm
        try self.emit(&.{ 0x48, 0x89, 0xd1, 0x48, 0xc1, 0xe9, 52, 0x81, 0xe1 }); // rcx = exponent
        try self.imm(u32, 0x7ff);
        try self.emit(&.{ 0x81, 0xf9 });
        try self.imm(u32, 1107);
        const zero = try self.branch(&.{ 0x0f, 0x83 });
        try self.emit(&.{ 0x81, 0xe9 });
        try self.imm(u32, 1075);
        try self.emit(&.{ 0x89, 0xd0, 0xd3, 0xe0, 0x48, 0x85, 0xd2, 0x79, 2, 0xf7, 0xd8 }); // shift, conditionally negate
        self.patch(zero, self.position());
        try self.emit(&.{0xc3});
    }

    fn wordResult(self: *Assembler, op: Op, x: ?u8, y: u8, constant_rhs: ?u32, comptime test_only: bool, tag_misses: ?*std.ArrayList(u32)) !void {
        if (constant_rhs == null and op != .bnot) {
            try self.convertWord(y, tag_misses);
            try self.emit(&.{ 0x41, 0x89, 0xc0 }); // r8d = rhs
        }
        if (x) |src| try self.convertWord(src, tag_misses);
        if (test_only and op == .band) {
            if (constant_rhs) |mask| {
                if (mask <= 255) return self.emit(&.{ 0xa8, @intCast(mask) }); // test al,imm8
                try self.emit(&.{0xa9}); // test eax,imm32
                return self.imm(u32, mask);
            }
            return self.emit(&.{ 0x44, 0x85, 0xc0 }); // test eax,r8d
        }
        if (op == .bnot) {
            try self.emit(&.{ 0xf7, 0xd0 });
        } else if (constant_rhs) |rhs| {
            switch (op) {
                .band, .bor, .bxor => {
                    if (op == .band or rhs != 0) {
                        try self.emit(&.{switch (op) {
                            .band => @as(u8, 0x25),
                            .bor => 0x0d,
                            else => 0x35,
                        }});
                        try self.imm(u32, rhs);
                    }
                },
                .shl, .shr, .ushr => try self.emit(&.{ 0xc1, if (op == .shl) 0xe0 else if (op == .shr) 0xf8 else 0xe8, @intCast(rhs & 31) }),
                else => unreachable,
            }
        } else switch (op) {
            .band => try self.emit(&.{ 0x44, 0x21, 0xc0 }),
            .bor => try self.emit(&.{ 0x44, 0x09, 0xc0 }),
            .bxor => try self.emit(&.{ 0x44, 0x31, 0xc0 }),
            .shl, .shr, .ushr => try self.emit(&.{ 0x44, 0x89, 0xc1, 0xd3, if (op == .shl) 0xe0 else if (op == .shr) 0xf8 else 0xe8 }),
            else => unreachable,
        }
        // OR and XOR set ZF unless a zero immediate was elided.
        // A shift with a zero count leaves the previous flags intact.
        if (test_only and ((op != .bor and op != .bxor) or constant_rhs == 0))
            try self.emit(&.{ 0x85, 0xc0 }); // test eax,eax
    }

    fn integerOp(self: *Assembler, op: Op, dst: u8, x: u8, y: u8, constant_rhs: ?u32) !void {
        try self.wordResult(op, x, y, constant_rhs, false, null);
        try self.wordNumber(op, dst);
    }

    fn wordNumber(self: *Assembler, op: Op, dst: u8) !void {
        try self.sse(0x66, 0xef, dst, dst); // pxor breaks the partial-register dependency
        if (op == .ushr) {
            try self.emit(&.{ 0x89, 0xc0, 0xf2, if (dst >= 8) 0x4c else 0x48, 0x0f, 0x2a, 0xc0 | ((dst & 7) << 3) });
        } else try self.sse(0xf2, 0x2a, dst, 0); // cvtsi2sd xmm,eax
    }

    // An exact round trip to binary64 guards unboxing, including tags,
    // NaNs, signed zero and the ambiguous 0x80000000 conversion sentinel.
    pub fn wordInput(self: *Assembler, reg: Index, rhs: bool, misses: *std.ArrayList(u32)) !void {
        const dst: u8 = @intFromBool(rhs); // eax or ecx
        try self.emit(&.{ 0xf2, 0x0f, 0x2c });
        try self.frameSlot(dst, reg, 0);
        try self.emit(&.{ 0xf2, 0x0f, 0x2a, 0xc0 | dst }); // cvtsi2sd xmm0,r32
        try self.emit(&.{ 0x66, 0x48, 0x0f, 0x7e, 0xc2 }); // movq rdx,xmm0
        try self.emit(&.{ 0x48, 0x3b });
        try self.frameSlot(2, reg, 0);
        try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
    }

    pub fn wordOp(self: *Assembler, step: @import("jit_word.zig").Step, misses: *std.ArrayList(u32)) !void {
        const a = self.allocator;
        const op = step.op;
        const bits: u32 = @bitCast(step.rhs orelse 0);
        if (step.rhs == null and (op == .div or op == .mod)) {
            try self.emit(&.{ 0x85, 0xc9 }); // test ecx,ecx
            try misses.append(a, try self.branch(&.{ 0x0f, 0x84 }));
            if (op == .div) {
                // Check for -0 and the only signed division overflow
                // before issuing IDIV, which would trap on INT_MIN / -1.
                const positive = try self.branch(&.{ 0x0f, 0x89 });
                try self.emit(&.{ 0x85, 0xc0 });
                try misses.append(a, try self.branch(&.{ 0x0f, 0x84 }));
                try self.emit(&.{ 0x83, 0xf9, 0xff }); // cmp ecx,-1
                const normal = try self.branch(&.{ 0x0f, 0x85 });
                try self.emit(&.{ 0x3d, 0, 0, 0, 0x80 }); // cmp eax,INT_MIN
                try misses.append(a, try self.branch(&.{ 0x0f, 0x84 }));
                self.patch(normal, self.position());
                self.patch(positive, self.position());
            } else {
                try self.emit(&.{ 0x85, 0xc0 });
                try misses.append(a, try self.branch(&.{ 0x0f, 0x88 }));
            }
            try self.emit(&.{ 0x99, 0xf7, 0xf9 }); // cdq; idiv ecx
            if (op == .mod) return self.emit(&.{ 0x89, 0xd0 });
            try self.emit(&.{ 0x85, 0xd2 });
            return misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
        }
        switch (op) {
            .add, .sub, .band, .bor, .bxor => {
                const opcode: u8 = switch (op) {
                    .add => 0x01,
                    .sub => 0x29,
                    .band => 0x21,
                    .bor => 0x09,
                    .bxor => 0x31,
                    else => unreachable,
                };
                if (step.rhs != null) {
                    try self.emit(&.{opcode + 4});
                    try self.imm(u32, bits);
                } else try self.emit(&.{ opcode, 0xc8 }); // eax,ecx
                if (op == .add or op == .sub) try misses.append(a, try self.branch(&.{ 0x0f, 0x80 })); // jo
            },
            .mul => {
                if (step.rhs) |rhs| {
                    if (rhs <= 0) {
                        try self.emit(&.{ 0x85, 0xc0 }); // test eax,eax
                        try misses.append(a, try self.branch(&.{ 0x0f, if (rhs == 0) 0x88 else 0x84 }));
                    }
                    try self.emit(&.{ 0x69, 0xc0 }); // imul eax,eax,k
                    try self.imm(u32, bits);
                    try misses.append(a, try self.branch(&.{ 0x0f, 0x80 }));
                } else {
                    try self.emit(&.{ 0x89, 0xc2, 0x31, 0xca }); // edx = lhs ^ rhs
                    try self.emit(&.{ 0x0f, 0xaf, 0xc1 }); // imul eax,ecx
                    try misses.append(a, try self.branch(&.{ 0x0f, 0x80 }));
                    try self.emit(&.{ 0x85, 0xc0, 0x75, 8, 0x85, 0xd2 }); // nonzero result or same signs
                    try misses.append(a, try self.branch(&.{ 0x0f, 0x88 })); // js (negative zero)
                }
            },
            .div => {
                try self.emit(&.{0xa9}); // test eax,k-1
                try self.imm(u32, bits - 1);
                try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
                try self.emit(&.{ 0xc1, 0xf8, @intCast(@ctz(bits)) }); // sar eax,log2(k)
            },
            .mod => {
                try self.emit(&.{ 0x85, 0xc0 });
                try misses.append(a, try self.branch(&.{ 0x0f, 0x88 }));
                try self.emit(&.{0x25});
                try self.imm(u32, bits - 1);
            },
            .shl, .shr, .ushr => {
                try self.emit(&.{ if (step.rhs != null) 0xc1 else 0xd3, if (op == .shl) 0xe0 else if (op == .shr) 0xf8 else 0xe8 });
                if (step.rhs != null) try self.emit(&.{@intCast(bits & 31)});
                if (op == .ushr and (step.rhs == null or bits & 31 == 0)) {
                    try self.emit(&.{ 0x85, 0xc0 });
                    try misses.append(a, try self.branch(&.{ 0x0f, 0x88 }));
                }
            },
            else => unreachable,
        }
    }

    pub fn wordCommit(self: *Assembler, dst: Index, chain: bool) !void {
        try self.emit(&.{ 0xf2, 0x0f, 0x2a, 0xc0 });
        try self.xmmMemory(0x11, 0, dst);
        if (self.hooks.word_hits) |hits| try self.count(hits);
        if (chain) if (self.hooks.word_chains) |hits| try self.count(hits);
    }

    const UnorderedPath = struct {
        at: u32,
        pc: Index,
        left: Index,
        right: Index,
        branch: Index,
        resume_at: u32,
    };

    // Every non-number is an unordered operand. Keep the tag tests
    // on that edge. A numeric NaN is distinct from a tagged value and
    // must reach the same successor as the original comparison.
    fn numericJump(self: *Assembler, ins: bc.Inst, use: bc.Inst, pc: Index, known: []bool) !void {
        const reverse = ins.op == .lt or ins.op == .le;
        try self.xmmMemory(0x10, 0, if (reverse) ins.c else ins.b);
        try self.emit(&.{ 0x66, 0x0f, 0x2e });
        try self.frameSlot(0, if (reverse) ins.b else ins.c, 0);
        const at = try self.branch(&.{ 0x0f, 0x8a }); // jp
        const cc: u8 = switch (ins.op) {
            .lt, .gt => 0x87,
            .le, .ge => 0x83,
            .eq => 0x84,
            .ne => 0x85,
            else => unreachable,
        };
        try self.jump(&.{ 0x0f, if (use.op == .if_true) cc else cc ^ 1 }, use.b);
        // On the unordered edge only != is true for two numbers.
        // A tag instead resumes the original operation with both inputs.
        const take = (ins.op == .ne) == (use.op == .if_true);
        try self.unordered_paths.append(self.allocator, .{
            .at = at,
            .pc = pc,
            .left = if (known[ins.b]) bc.none else ins.b,
            .right = if (known[ins.c] or ins.c == ins.b) bc.none else ins.c,
            .branch = if (take) use.b else bc.none,
            .resume_at = self.position(),
        });
        known[ins.b] = true;
        known[ins.c] = true;
        known[ins.a] = false;
    }

    fn checkUnordered(self: *Assembler, p: UnorderedPath) !void {
        self.patch(p.at, self.position());
        const l = if (p.left != bc.none) try self.guard(p.left) else null;
        const r = if (p.right != bc.none) try self.guard(p.right) else null;
        if (p.branch == bc.none) try self.jumpBack(p.resume_at) else try self.jumpTo(p.branch);
        if (l) |at| self.patch(at, self.position());
        if (r) |at| self.patch(at, self.position());
        try self.call(self.hooks.deopt, p.pc);
        try self.jumpTo(bc.none);
    }

    pub fn numeric(self: *Assembler, ins: bc.Inst, pc: Index, known: []bool, immediate: ?u32, consumer: ?bc.Inst, missing: bool) !void {
        const update = ins.op == .inc or ins.op == .dec;
        const unary = update or ins.op == .bnot or ins.op == .neg or ins.op == .pos or ins.op == .to_numeric;
        // With one numeric operand every non-number is an unordered
        // NaN for strict comparison. This proves nothing about its tag.
        const strict_cmp = ins.op == .strict_eq or ins.op == .strict_ne;
        std.debug.assert(!strict_cmp or known[ins.b] or known[ins.c]);
        if (consumer) |use| {
            if (!missing and !strict_cmp and (!known[ins.b] or !known[ins.c])) {
                return self.numericJump(ins, use, pc, known);
            }
        }
        const left_guard = if (strict_cmp or known[ins.b]) null else try self.guard(ins.b);
        if (!strict_cmp and !missing) known[ins.b] = true;
        const right_guard = if (strict_cmp or unary or known[ins.c]) null else try self.guard(ins.c);
        if (!unary and !strict_cmp and !missing) known[ins.c] = true;
        var is_number = true;
        if (ins.op == .mod or ins.op == .pow) {
            try self.xmmMemory(0x10, 0, ins.b);
            try self.xmmMemory(0x10, 1, ins.c);
            try self.mathCall(@import("arithmetic.zig").numericTarget(ins.op));
            try self.xmmMemory(0x11, 0, ins.a);
        } else if (ins.op.bitwise()) {
            try self.xmmMemory(0x10, 0, ins.b);
            if (!unary and immediate == null) try self.xmmMemory(0x10, 1, ins.c);
            try self.integerOp(ins.op, 0, 0, 1, immediate);
            try self.xmmMemory(0x11, 0, ins.a);
        } else if (update) {
            try self.xmmMemory(0x10, 0, ins.b);
            try self.xmmConstant(1, V.int(1));
            try self.sse(0xf2, if (ins.op == .inc) 0x58 else 0x5c, 0, 1);
            try self.xmmMemory(0x11, 0, ins.a);
        } else if (unary) {
            try self.load(ins.b);
            if (ins.op == .neg) try self.emit(&.{ 0x48, 0x0f, 0xba, 0xf8, 63 }); // btc rax, 63
            try self.store(ins.a);
        } else {
            const reverse = ins.op == .lt or ins.op == .le;
            try self.emit(&.{ 0xf2, 0x0f, 0x10 });
            try self.frameSlot(0, if (reverse) ins.c else ins.b, 0);
            switch (ins.op) {
                .add, .sub, .mul, .div => {
                    const opcode: u8 = switch (ins.op) {
                        .add => 0x58,
                        .sub => 0x5c,
                        .mul => 0x59,
                        .div => 0x5e,
                        else => unreachable,
                    };
                    try self.emit(&.{ 0xf2, 0x0f, opcode });
                    try self.frameSlot(0, ins.c, 0);
                    try self.emit(&.{ 0xf2, 0x0f, 0x11 });
                    try self.frameSlot(0, ins.a, 0);
                },
                else => {
                    is_number = false;
                    try self.emit(&.{ 0x66, 0x0f, 0x2e });
                    try self.frameSlot(0, if (reverse) ins.b else ins.c, 0);
                    if (consumer) |use| {
                        const cc = try self.comparisonCondition(ins.op);
                        try self.jump(&.{ 0x0f, if (use.op == .if_true) cc else cc ^ 1 }, use.b);
                    } else {
                        try self.emit(&.{ 0x4c, 0x89, 0xe8 }); // mov rax, r13 (false)
                        // Unordered (NaN) has PF=CF=ZF=1. Never treat it as equal.
                        try self.emit(switch (ins.op) {
                            .gt, .lt => &.{ 0x0f, 0x97, 0xc0 }, // seta al
                            .ge, .le => &.{ 0x0f, 0x93, 0xc0 }, // setae al
                            .eq, .strict_eq => &.{ 0x0f, 0x94, 0xc0, 0x0f, 0x9b, 0xc1, 0x20, 0xc8 },
                            .ne, .strict_ne => &.{ 0x0f, 0x95, 0xc0, 0x0f, 0x9a, 0xc1, 0x08, 0xc8 },
                            else => unreachable,
                        });
                        try self.store(ins.a);
                    }
                },
            }
        }
        known[ins.a] = is_number;
        if (missing) return @import("jit_indexed.zig").coldArithmetic(self, ins, pc, left_guard, right_guard);
        if (left_guard != null or right_guard != null) {
            // Neither guard writes the destination. Resume the original
            // bytecode with both inputs still in their frame slots.
            var failures: [2]u32 = undefined;
            var failure_count: usize = 0;
            if (left_guard) |at| {
                failures[failure_count] = at;
                failure_count += 1;
            }
            if (right_guard) |at| {
                failures[failure_count] = at;
                failure_count += 1;
            }

            return self.cold.add(self, failures[0..failure_count], ins.op, pc, .{ .builtin = self.hooks.deopt });
        }
    }

    fn sliceOffset(comptime T: type, comptime field: []const u8) u32 {
        var slice: T = undefined;
        return @intCast(@intFromPtr(&@field(slice, field)) - @intFromPtr(&slice));
    }

    // r15 already holds the VM. Address counters relative to it so r14
    // can strip heap tags in one instruction, even in instrumented code.
    fn counterOffset(self: *Assembler, offset: u32) !void {
        try self.imm(u32, self.hooks.counters.?.stats + offset);
    }

    fn untag(self: *Assembler, comptime reg: u3) !void {
        if (self.hooks.counters != null) {
            // R14 holds the tag bits. ANDN also clears non-object tags.
            const cpu = @import("builtin").cpu;
            if (comptime std.Target.x86.featureSetHas(cpu.features, .bmi)) {
                try self.emit(&.{ 0xc4, 0xe2, 0x88, 0xf2, 0xc0 + @as(u8, reg) * 9 });
            } else {
                try self.emit(&.{ 0x48, 0xc1, 0xe0 + @as(u8, reg), 16, 0x48, 0xc1, 0xe8 + @as(u8, reg), 16 });
            }
        } else {
            try self.emit(&.{ 0x48, 0xc1, 0xe0 + @as(u8, reg), 16, 0x48, 0xc1, 0xe8 + @as(u8, reg), 16 });
        }
    }

    fn count(self: *Assembler, offset: u32) !void {
        if (!self.hooks.inline_counters) return;
        try self.emit(&.{ 0x49, 0xff, 0x87 }); // inc qword ptr [r15+stats+offset]
        try self.counterOffset(offset);
    }

    pub fn copyParameters(self: *Assembler, count_: Index) !u32 {
        const offset = self.hooks.args_offset.?;
        try self.emit(&.{ 0x49, 0x83 }); // cmp [r12+args.len], count
        try self.callFrame(7, offset + sliceOffset([]const V, "len"));
        try self.emit(&.{@intCast(count_)});
        const missing = try self.branch(&.{ 0x0f, 0x82 }); // jb
        try self.emit(&.{ 0x49, 0x8b }); // mov rcx,[r12+args.ptr]
        try self.callFrame(1, offset + sliceOffset([]const V, "ptr"));
        var i: Index = 0;
        while (i + 1 < count_) : (i += 2) {
            try self.emit(&.{ 0xf3, 0x0f, 0x6f }); // movdqu xmm0,[rcx+i*8]
            try self.memSlot(0, 1, i * 8);
            try self.emit(&.{ 0xf3, 0x0f, 0x7f });
            try self.frameSlot(0, 3 + i, 0);
        }
        if (i < count_) {
            try self.emit(&.{ 0x48, 0x8b });
            try self.memSlot(0, 1, i * 8);
            try self.store(3 + i);
        }
        return missing;
    }

    fn loadCallee(self: *Assembler, offset: u32) !void {
        try self.emit(&.{ 0x49, 0x8b, 0x84, 0x24 }); // mov rax,[r12+callee]
        try self.imm(u32, offset);
    }

    pub fn callee(self: *Assembler, dst: Index, offset: u32) !void {
        try self.loadCallee(offset);
        try self.store(dst);
    }

    pub fn superBase(self: *Assembler, dst: Index, pc: Index, offset: u32) !void {
        try self.loadCallee(offset);
        try self.untag(0);
        try self.emit(&.{ 0x48, 0x8b });
        try self.memSlot(0, 0, Object.contextOffset());
        try self.emit(&.{ 0x48, 0x8b });
        try self.memSlot(0, 0, @offsetOf(memory_layout.ClosureContext, "home"));
        const invalid = try self.guardLoadedObject();
        try self.emit(&.{ 0x48, 0x8b });
        try self.memSlot(0, 0, @offsetOf(Object, "proto"));
        try self.store(dst);
        try self.cold.add(self, &.{invalid}, .get_super, pc, .{});
    }

    pub fn requireObject(self: *Assembler, ins: bc.Inst, pc: Index) !void {
        try self.load(ins.a);
        const nullish = try self.ifLoadedNullish();
        try self.cold.add(self, &.{nullish}, .require_object, pc, .{});
    }

    pub fn argumentGet(self: *Assembler, ins: bc.Inst, pc: Index, length: bool) !void {
        const offset = self.hooks.args_offset.?;
        try self.constant(V.undef);
        try self.emit(&.{ 0x48, 0x39 });
        try self.frameSlot(0, ins.b, 0);
        const materialized = try self.branch(&.{ 0x0f, 0x85 });
        if (length) {
            try self.emit(&.{ 0x66, 0x0f, 0xef, 0xc0, 0xf2, 0x49, 0x0f, 0x2a }); // cvtsi2sd xmm0,[r12+args.len]
            try self.callFrame(0, offset + sliceOffset([]const V, "len"));
            try self.xmmMemory(0x11, 0, ins.a);
            try self.cold.add(self, &.{materialized}, ins.op, pc, .{});
            return;
        }
        const outside, const fraction = try self.exactIndex(ins.c);
        try self.emit(&.{ 0x49, 0x3b }); // cmp rcx,[r12+args.len]
        try self.callFrame(1, offset + sliceOffset([]const V, "len"));
        const missing = try self.branch(&.{ 0x0f, 0x83 });
        try self.emit(&.{ 0x49, 0x8b });
        try self.callFrame(0, offset + sliceOffset([]const V, "ptr"));
        try self.emit(&.{ 0x48, 0x8b, 0x04, 0xc8 }); // mov rax,[rax+8*rcx]
        try self.store(ins.a);
        try self.cold.add(self, &.{ materialized, outside, fraction, missing }, ins.op, pc, .{});
    }

    pub fn argument(self: *Assembler, ins: bc.Inst) !void {
        const offset = self.hooks.args_offset.?;
        try self.emit(&.{ 0x49, 0x81 }); // cmp [r12+args.len], index
        try self.callFrame(7, offset + sliceOffset([]const V, "len"));
        try self.imm(u32, ins.b);
        const missing = try self.branch(&.{ 0x0f, 0x86 });
        try self.emit(&.{ 0x49, 0x8b });
        try self.callFrame(0, offset + sliceOffset([]const V, "ptr"));
        try self.emit(&.{ 0x48, 0x8b, 0x80 }); // mov rax, [args.ptr+8*index]
        try self.imm(u32, ins.b * 8);
        const done = try self.branch(&.{0xe9});
        self.patch(missing, self.position());
        try self.constant(V.undef);
        self.patch(done, self.position());
        try self.store(ins.a);
    }

    // RCX already holds the converted index. Check fractional
    // inputs independently of that conversion. The unsigned bound
    // still rejects both negative numbers and the CVTT sentinel.
    fn exactKeyFlags(self: *Assembler, src: u8) !void {
        std.debug.assert(src != 1);
        if (comptime std.Target.x86.featureSetHas(@import("builtin").cpu.features, .sse4_1)) {
            try self.emit(&.{0x66});
            try self.rex(1, src);
            try self.emit(&.{ 0x0f, 0x3a, 0x0b, 0xc8 | (src & 7), 11 }); // roundsd xmm1,src,trunc
        } else {
            try self.emit(&.{ 0xf2, 0x48, 0x0f, 0x2a, 0xc9 }); // cvtsi2sd xmm1,rcx
        }
        try self.sse(0x66, 0x2e, src, 1);
    }

    fn exactIndex(self: *Assembler, src: Index) ![2]u32 {
        // Every non-number tag is a quiet NaN. The signed conversion
        // returns INT64_MIN, excluded by the unsigned index limit.
        try self.xmmMemory(0x10, 0, src);
        return self.indexRange(0xffffffff);
    }

    // Convert xmm0 to an index in rcx. The unsigned bound rejects
    // negatives and failed conversions. Compare with the truncated
    // value to exclude fractions.
    fn indexRange(self: *Assembler, limit: u32) ![2]u32 {
        try self.emit(&.{ 0xf2, 0x48, 0x0f, 0x2c, 0xc8 }); // cvttsd2si rcx,xmm0
        if (limit <= 127) {
            try self.emit(&.{ 0x48, 0x83, 0xf9, @intCast(limit) }); // cmp rcx,imm8
        } else {
            try self.emit(&.{0xba});
            try self.imm(u32, limit);
            try self.emit(&.{ 0x48, 0x39, 0xd1 });
        }
        const outside = try self.branch(&.{ 0x0f, 0x83 });
        try self.exactKeyFlags(0);
        const fraction = try self.branch(&.{ 0x0f, 0x85 });
        return .{ outside, fraction };
    }

    pub fn indexKey(self: *Assembler, ins: bc.Inst, pc: Index) !void {
        // An unfused numeric key still has to throw at index_key
        // before any later access can observe the converted key.
        try self.load(ins.c);
        const nullish = try self.ifLoadedNullish();
        // Unfused index_key keeps the tagged key and never needs a
        // machine integer. Unsigned comparison of the raw bits rejects
        // negative values (including -0), non-finite values and tags.
        // The ordinary handler supplies the canonical zero for -0.
        const bound: u64 = @bitCast(@as(f64, 0xffffffff));
        if (comptime std.Target.x86.featureSetHas(@import("builtin").cpu.features, .sse4_1)) {
            try self.load(ins.b);
            try self.emit(&.{ 0x48, 0xb9 });
            try self.imm(u64, bound);
            try self.emit(&.{ 0x48, 0x39, 0xc8 }); // cmp rax,rcx
            const outside = try self.branch(&.{ 0x0f, 0x83 });
            try self.emit(&.{ 0x66, 0x48, 0x0f, 0x6e, 0xc0 });
            try self.exactKeyFlags(0);
            const fraction = try self.branch(&.{ 0x0f, 0x85 });
            if (ins.a != ins.b) try self.store(ins.a);
            try self.cold.add(self, &.{ nullish, outside, fraction }, .index_key, pc, .{});
            return;
        }
        const outside, const fraction = try self.exactIndex(ins.b);
        try self.move(ins.a, ins.b);
        try self.cold.add(self, &.{ nullish, outside, fraction }, .index_key, pc, .{});
    }

    // rdx is the object, ecx is its shape. Leave r8 on the matching
    // entry and preserve all loop counters and region bases.
    fn namedEntry(self: *Assembler, cache: *bc.PropertyCache, key: Index, literal: ?V, misses: *std.ArrayList(u32)) !void {
        const a = self.allocator;
        // Cache entries hold a literal key, shape, and byte displacement.
        // The receiver can change even on a hit.
        try self.emit(&.{ 0x49, 0xb8 }); // movabs r8, site
        // A cold site can acquire its own array after this image is
        // published. Only embed a stable address for a trained site.
        const pending = cache.entries[0].shape == 0;
        if (pending) {
            try self.imm(u64, @intFromPtr(&cache.entries));
            try self.emit(&.{ 0x4d, 0x8b, 0x00 });
        } else try self.imm(u64, @intFromPtr(cache.entries));
        const probe = self.position();
        try self.emit(&.{ 0x41, 0x3b, 0x48, @offsetOf(bc.PropertyEntry, "shape") });
        const hit = if (key == bc.none) try self.branch(&.{ 0x0f, 0x84 }) else blk: {
            const mismatch = try self.branch(&.{ 0x0f, 0x85 });
            if (literal) |v| try self.constant(v) else try self.load(key);
            try self.emit(&.{ 0x49, 0x3b, 0x00 }); // cmp rax,[r8]
            const match = try self.branch(&.{ 0x0f, 0x84 });
            self.patch(mismatch, self.position());
            break :blk match;
        };
        try self.emit(&.{ 0x41, 0x83, 0x78, @offsetOf(bc.PropertyEntry, "shape"), 0 });
        try misses.append(a, try self.branch(&.{ 0x0f, 0x84 }));
        try self.emit(&.{ 0x49, 0x83, 0xc0, @sizeOf(bc.PropertyEntry), 0x48, 0xb8 }); // add r8,16; movabs rax,end
        const span = @sizeOf(@TypeOf(cache.entries.*));
        if (pending) {
            try self.imm(u64, @intFromPtr(&cache.entries));
            try self.emit(&.{ 0x48, 0x8b, 0x00, 0x48, 0x83, 0xc0, span });
        } else try self.imm(u64, @intFromPtr(cache.entries) + span);
        try self.emit(&.{ 0x49, 0x39, 0xc0 }); // cmp r8,rax
        self.patch(try self.branch(&.{ 0x0f, 0x85 }), probe);
        try misses.append(a, try self.branch(&.{0xe9}));
        self.patch(hit, self.position());
    }

    /// Polymorphic inline caches for ordinary data properties and a
    /// separate indexed path for dense arrays. Every failed precondition
    /// goes to the complete operation before doing a store.
    // A clean old object must be enrolled before the first tagged store.
    /// Heap.rememberCell without a call. Both registers are among the
    /// first eight, and r15 holds the engine.
    fn rememberCell(self: *Assembler, cell_reg: u8, scratch: u8) !void {
        const Cell = @import("value.zig").Cell;
        const list = @offsetOf(@import("vm.zig").Engine, "heap") + @offsetOf(memory_layout.Heap, "old_cells");
        try self.emit(&.{0x83}); // cmp dword [cell+revision],0
        try self.memSlot(7, cell_reg, Cell.clean_offset);
        try self.emit(&.{0});
        const listed = try self.branch(&.{ 0x0f, 0x84 });
        try self.emit(&.{0xc7}); // mov dword [cell+revision],0
        try self.memSlot(0, cell_reg, Cell.clean_offset);
        try self.imm(u32, 0);
        try self.emit(&.{ 0x49, 0x8b, 0x87 | scratch << 3 }); // mov scratch,[r15+list]
        try self.imm(u32, list);
        try self.emit(&.{ 0x48, 0x89 });
        try self.memSlot(scratch, cell_reg, @offsetOf(Cell, "old_next"));
        try self.emit(&.{ 0x49, 0x89, 0x87 | cell_reg << 3 }); // mov [r15+list],cell
        try self.imm(u32, list);
        self.resolveCall(listed);
    }

    fn testFlag(self: *Assembler, base: u8, comptime field: []const u8) !void {
        try self.emit(&.{0xf6});
        try self.memSlot(0, base, @offsetOf(Object, "flags"));
        try self.emit(&.{Object.flagMask(field)});
    }

    // Load just the view kind. GC bookkeeping and Object.preventExtensions
    // can change the low bits while leaving the indexed guard valid.
    fn guardViewKind(self: *Assembler, kind: bc.Indexed) !void {
        comptime std.debug.assert(Object.kind_shift + @bitSizeOf(@FieldType(Object.Flags, "direct_kind")) == 8);
        try self.emit(&.{ 0x0f, 0xb6 });
        try self.memSlot(0, 2, @offsetOf(Object, "flags"));
        try self.emit(&.{ 0xc0, 0xe8, Object.kind_shift, 0x3c, @backingInt(kind) }); // shr al,4 and cmp al,kind
    }

    fn writeBarrier(self: *Assembler, misses: *std.ArrayList(u32)) !void {
        try self.testFlag(2, "clean");
        try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
    }

    /// Validate the callee after argument evaluation. The immutable string
    /// identity, UTF-16 bounds, and block offset guard the decoded view.
    fn objectResult(self: *Assembler, misses: *std.ArrayList(u32)) !void {
        try misses.append(self.allocator, try self.guardLoadedObject());
    }

    fn guardLoadedObject(self: *Assembler) !u32 {
        // The unsigned subtraction borrows for every other tag.
        // On success RAX contains the low 48 address bits.
        if (self.hooks.counters != null) {
            try self.emit(&.{ 0x4c, 0x29, 0xf0 });
            return self.branch(&.{ 0x0f, 0x82 });
        }
        // Sign-extend the tag so the comparison takes an 8-bit immediate.
        const tag = @backingInt(@import("value.zig").Tag.object);
        comptime std.debug.assert(tag >= 0xff80);
        try self.emit(&.{ 0x48, 0x89, 0xc1, 0x48, 0xc1, 0xf9, 48, 0x83, 0xf9, @truncate(tag) });
        const primitive = try self.branch(&.{ 0x0f, 0x85 });
        try self.untag(0);
        return primitive;
    }

    // RAX can hold the callee from an adjacent property read.
    pub fn guardSingleRealm(self: *Assembler) !u32 {
        try self.emit(&.{ 0x41, 0x80, 0xbf });
        try self.imm(u32, @offsetOf(@import("vm.zig").Engine, "switched_realm"));
        try self.emit(&.{0});
        return self.branch(&.{ 0x0f, 0x85 });
    }

    pub fn invalidateCaller(self: *Assembler) !void {
        try self.emit(&.{ 0x49, 0x8b }); // mov rcx,[r12+Frame.code]
        try self.callFrame(1, @offsetOf(@import("vm.zig").Frame, "code"));
        try self.emit(&.{ 0x80, 0x89 }); // or byte [rcx+tiering],invalidated
        try self.imm(u32, @offsetOf(bc.Code, "tiering"));
        try self.emit(&.{@bitCast(bc.TierState{ .invalidated = true })});
    }

    fn sameRealm(self: *Assembler, comptime base: u8, misses: *std.ArrayList(u32)) !void {
        if (self.single_realm) return;
        try self.emit(&.{ 0x49, 0x8b, 0x8f });
        try self.imm(u32, self.hooks.global.?.realm);
        try self.emit(&.{ 0x48, 0x39 });
        try self.memSlot(1, base, @offsetOf(Object, "realm"));
        try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
    }

    // The outer inline guard reserves one call. Nested calls must
    // still fit the embedder's current limit, even if it was reduced
    // after compilation. Managed and fuel-limited frames never inline.
    pub fn guardInlineDepth(self: *Assembler, frames: u8, misses: *std.ArrayList(u32)) !void {
        if (frames < 2) return;
        const rt = @import("vm.zig");
        const limit = @offsetOf(rt.Engine, "options") + @offsetOf(rt.Options, "max_call_depth");
        try self.emit(&.{ 0x49, 0x8b, 0x8f }); // mov rcx,[r15+call_depth]
        try self.imm(u32, @offsetOf(rt.Engine, "call_depth"));
        try self.emit(&.{ 0x48, 0x83, 0xc1, frames, 0x49, 0x3b, 0x8f }); // add rcx,frames; cmp rcx,[r15+limit]
        try self.imm(u32, limit);
        try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x87 }));
    }

    pub fn guardInlineTarget(self: *Assembler, code: *const bc.Code, misses: *std.ArrayList(u32)) !void {
        try self.ssaCallee(misses);
        try self.ssaTargetCode(code, misses);
    }

    fn functionKind(self: *Assembler) !void {
        comptime std.debug.assert(Object.storage_offset < 128);
        try self.emit(&.{ 0x80, 0x78, Object.storage_offset, Object.function_tag });
    }

    pub fn ssaCallee(self: *Assembler, misses: *std.ArrayList(u32)) !void {
        try self.objectResult(misses);
        try self.functionKind();
        try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
        try self.sameRealm(0, misses);
    }

    // Both comparisons share a single exit in planGuards. A non-function
    // skips the payload read with the unequal flags intact.
    fn compareFunction(self: *Assembler) !void {
        try self.functionKind();
        const skip = try self.branch(&.{ 0x0f, 0x85 });
        try self.emit(&.{ 0x48, 0x39 });
        try self.memSlot(1, 0, Object.codeOffset());
        self.patch(skip, self.position());
    }

    // Keep the untagged callee live on a mismatch for the next arm.
    pub fn ssaTargetCode(self: *Assembler, code: *const bc.Code, misses: *std.ArrayList(u32)) !void {
        try self.emit(&.{ 0x48, 0xb9 });
        try self.imm(u64, @intFromPtr(code));
        try self.emit(&.{ 0x48, 0x39 });
        try self.memSlot(1, 0, Object.codeOffset());
        try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
        if (self.hooks.tier_controls) {
            try self.emit(&.{ 0xf6, 0x81 });
            try self.imm(u32, @offsetOf(bc.Code, "tiering"));
            try self.emit(&.{3});
            try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
        }
    }

    const ssa = @import("jit_inline.zig");
    const lowering = @import("jit_inline_lower.zig");
    const recovery = @import("jit_resume.zig");

    // XMM4..15 hold tagged values across a region. Keep the hotter path
    // free of stack traffic when that is enough to cover all live values.
    pub fn ssaStack(self: *Assembler, bytes: u32, reserve: bool) !void {
        if (bytes == 0) return;
        if (bytes <= 127) return self.emit(&.{ 0x48, 0x83, if (reserve) 0xec else 0xc4, @intCast(bytes) });
        try self.emit(&.{ 0x48, 0x81, if (reserve) 0xec else 0xc4 });
        try self.imm(u32, bytes);
    }

    pub fn ssaDepth(self: *Assembler, depth: u8, misses: *std.ArrayList(u32)) !void {
        try self.emit(&.{ 0x49, 0x81, 0xbf });
        try self.imm(u32, @offsetOf(@import("vm.zig").Engine, "call_depth"));
        try self.imm(u32, @import("execution.zig").managed_start - @as(u32, depth));
        try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x83 }));
    }

    fn ssaBits(self: *Assembler, xmm: u8, to_rax: bool) !void {
        try self.emit(&.{ 0x66, if (xmm < 8) 0x48 else 0x4c, 0x0f, if (to_rax) 0x7e else 0x6e, 0xc0 | ((xmm & 7) << 3) });
    }

    pub fn ssaLoad(self: *Assembler, source: recovery.Source) !void {
        switch (source) {
            .literal => |v| try self.constant(v),
            .input => |r| try self.load(r),
            .global => {
                try self.emit(&.{ 0x49, 0x8b, 0x87 });
                try self.imm(u32, self.hooks.global.?.realm);
                try self.emit(&.{ 0x48, 0x8b });
                try self.memSlot(0, 0, @offsetOf(@import("vm.zig").Realm, "global"));
            },
            .spill => |slot| if (slot < lowering.registers) {
                try self.ssaBits(@intCast(4 + slot), true);
            } else {
                try self.emit(&.{ 0x48, 0x8b });
                try self.stackAddress(0, (slot - lowering.registers) * 8);
            },
        }
    }

    fn ssaFloat(self: *Assembler, source: recovery.Source, dst: u8) !void {
        switch (source) {
            .literal => |v| try self.xmmConstant(dst, v),
            .input => |r| try self.xmmMemory(0x10, dst, r),
            .spill => |slot| if (slot < lowering.registers) {
                try self.moveFloat(dst, @intCast(4 + slot));
            } else try self.stackSlot(0x10, @intCast(slot - lowering.registers), dst),
            .global => unreachable,
        }
    }

    fn ssaOperand(self: *Assembler, value: recovery.Source, scratch: u8) !u8 {
        if (lowering.assignedRegister(value, 4)) |reg| return reg;
        try self.ssaFloat(value, scratch);
        return scratch;
    }

    // Join and loop copies preserve every bit, including tagged NaNs.
    // Avoid a round trip through the integer return register.
    pub fn ssaMove(self: *Assembler, source: recovery.Source, dst: u16) !void {
        if (dst < lowering.registers and source != .global) return self.ssaFloat(source, @intCast(4 + dst));
        if (lowering.assignedRegister(source, 4)) |reg| return self.stackSlot(0x11, @intCast(dst - lowering.registers), reg);
        try self.ssaLoad(source);
        try self.ssaSave(dst, false);
    }

    // RBP holds the data pointer. The next word holds the proven length.
    pub fn ssaPreserveBacking(self: *Assembler, at: u32, save: bool) !void {
        try self.emit(&.{ 0x48, if (save) @as(u8, 0x89) else 0x8b });
        try self.stackAddress(5, at);
    }

    pub fn ssaNextItem(self: *Assembler) !void {
        try self.emit(&.{ 0x48, 0x83, 0xc5, 0x08 }); // add rbp,8
    }

    pub fn ssaSave(self: *Assembler, slot: u16, fp: bool) !void {
        if (slot < lowering.registers) {
            const dst: u8 = @intCast(slot + 4);
            if (fp) try self.moveFloat(dst, 0) else try self.ssaBits(dst, false);
        } else if (fp) {
            try self.stackSlot(0x11, @intCast(slot - lowering.registers), 0);
        } else {
            try self.emit(&.{ 0x48, 0x89 });
            try self.stackAddress(0, (slot - lowering.registers) * 8);
        }
    }

    fn ssaReceiver(self: *Assembler, src: ?recovery.Source, check: bool, misses: *std.ArrayList(u32)) !void {
        if (self.hooks.counters != null) {
            if (src != null and src.? == .input) {
                try self.emit(&.{ 0x48, 0x8b });
                try self.frameSlot(2, src.?.input, 0);
            } else if (src != null and src.? == .spill) {
                const slot = src.?.spill;
                if (slot < lowering.registers) {
                    const x: u8 = @intCast(4 + slot);
                    try self.emit(&.{ 0x66, if (x >= 8) 0x4c else 0x48, 0x0f, 0x7e, 0xc2 | ((x & 7) << 3) });
                } else {
                    try self.emit(&.{ 0x48, 0x8b });
                    try self.stackAddress(2, (slot - lowering.registers) * 8);
                }
            } else {
                if (src) |value| try self.ssaLoad(value);
                try self.emit(&.{ 0x48, 0x89, 0xc2 });
            }
            try self.emit(&.{ 0x4c, 0x29, 0xf2 });
            if (check) try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x82 }));
            return;
        }
        if (src) |value| try self.ssaLoad(value);
        if (check) try self.objectResult(misses) else try self.untag(0);
        try self.emit(&.{ 0x48, 0x89, 0xc2 }); // rdx = receiver
    }

    // Keep the cursor in rdi and its index in rcx. Only advance after
    // checking that the next key still names an enumerable own property.
    pub fn ssaEnumNext(self: *Assembler, cursor: recovery.Source, holder: recovery.Source, misses: *std.ArrayList(u32)) !void {
        try self.ssaReceiver(cursor, false, misses);
        try self.enumStep(holder, misses, null);
    }

    // The SSA version already has a verified holder. A bytecode next
    // can load it from the private iterator after guarding its storage.
    fn enumStep(self: *Assembler, holder: ?recovery.Source, misses: *std.ArrayList(u32), ins: ?bc.Inst) !void {
        const items = Object.items_offset + @offsetOf(std.ArrayList(V), "items");
        try self.emit(&.{ 0x48, 0x8b });
        try self.memSlot(7, 2, Object.payloadOffset(.iterator));
        try self.emit(&.{ 0x48, 0x8b });
        try self.memSlot(1, 7, @offsetOf(memory_layout.Iterator, "index"));
        try self.emit(&.{ 0x48, 0x8b });
        try self.memSlot(0, 7, @offsetOf(memory_layout.Iterator, "target"));
        try self.untag(0);
        try self.emit(&.{ 0x48, 0x3b });
        try self.memSlot(1, 0, items + sliceOffset([]V, "len"));
        const done = try self.branch(&.{ 0x0f, 0x83 });
        try self.emit(&.{ 0x48, 0x8b });
        try self.memSlot(6, 0, items + sliceOffset([]V, "ptr"));
        if (holder) |input| {
            try self.ssaReceiver(input, false, misses);
        } else {
            try self.emit(&.{ 0x48, 0x8b });
            try self.memSlot(2, 7, @offsetOf(memory_layout.Iterator, "next_method"));
            try self.untag(2);
        }
        try self.emit(&.{0x8b});
        try self.memSlot(0, 2, @offsetOf(Object, "shape"));
        try self.emit(&.{ 0xf2, 0x48, 0x0f, 0x2a, 0xc0 }); // cvtsi2sd xmm0,rax
        try self.emit(&.{ 0x66, 0x48, 0x0f, 0x7e, 0xc0 }); // movq rax,xmm0
        try self.emit(&.{ 0x48, 0x39 });
        try self.memSlot(0, 7, @offsetOf(memory_layout.Iterator, "extra"));
        try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
        try self.emit(&.{ 0x48, 0x8b, 0x04, 0xce }); // mov rax,[rsi+rcx*8]
        try self.emit(&.{ 0x48, 0xff });
        try self.memSlot(0, 7, @offsetOf(memory_layout.Iterator, "index"));
        if (ins) |op| {
            try self.store(op.a);
            try self.constant(V.no);
            try self.store(op.c);
        }
        const end = try self.decisionJump();
        self.resolveCall(done);
        try self.emit(&.{0xc6});
        try self.memSlot(0, 7, @offsetOf(memory_layout.Iterator, "done"));
        try self.emit(&.{1});
        try self.constant(V.undef);
        if (ins) |op| {
            try self.store(op.a);
            try self.constant(V.yes);
            try self.store(op.c);
        }
        self.resolveCall(end);
    }

    pub fn recordKeys(self: *Assembler, ins: bc.Inst, pc: Index) !void {
        var misses: std.ArrayList(u32) = .empty;
        defer misses.deinit(self.allocator);
        try self.ssaReceiver(.{ .input = ins.b }, true, &misses);
        try self.emit(&.{ 0x80, 0x7a, Object.storage_offset, @backingInt(@import("value.zig").Header.Storage.record_keys) });
        try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));

        try self.enumStep(null, &misses, ins);
        const complete = try self.decisionJump();
        for (misses.items) |at| self.resolveCall(at);
        try self.slow(.next, pc);
        self.resolveCall(complete);
    }

    fn ssaShape(self: *Assembler, id: u32) !void {
        try self.emit(&.{0x81});
        try self.memSlot(7, 2, @offsetOf(Object, "shape"));
        try self.imm(u32, id);
    }

    // All path and shape mismatch branches preserve rdx.
    pub fn ssaBase(self: *Assembler, src: ?recovery.Source, check: bool, realm: bool, misses: *std.ArrayList(u32)) !void {
        try self.ssaReceiver(src, check, misses);
        if (realm) try self.sameRealm(2, misses);
    }

    pub fn ssaVariant(self: *Assembler, shape: u32, misses: *std.ArrayList(u32)) !void {
        try self.ssaShape(shape);
        try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
    }

    // A layout alone does not prove an extensible ordinary object.
    // Match a fresh flag word, excluding clean, observed or batched
    // slots. Check the current realm and both global identities as
    // the general transition helper does.
    fn appendReceiver(self: *Assembler, misses: *std.ArrayList(u32)) !void {
        const Realm = @import("vm.zig").Realm;
        const transition = @import("jit_transition.zig");
        const off = transition.flags_offset;
        try self.emit(&.{0x81});
        try self.memSlot(7, 2, off);
        try self.imm(u32, transition.ordinaryFlags());
        try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
        try self.emit(&.{ 0x49, 0x8b, 0x8f }); // mov rcx,[r15+realm]
        try self.imm(u32, self.hooks.global.?.realm);
        try self.emit(&.{ 0x48, 0x39 });
        try self.memSlot(1, 2, @offsetOf(Object, "realm"));
        try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
        try self.emit(&.{ 0x4a, 0x8d, 0x04, 0x32 }); // lea rax,[rdx+r14]
        inline for (.{ "global", "detached_bindings" }) |key| {
            try self.emit(&.{ 0x48, 0x39 });
            try self.memSlot(0, 1, @offsetOf(Realm, key));
            try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x84 }));
        }
    }

    pub fn appendGuards(self: *Assembler, base: recovery.Source, misses: *std.ArrayList(u32)) !void {
        try self.ssaReceiver(base, true, misses);
        try self.appendReceiver(misses);
    }

    fn guardInput(self: *Assembler, input_check: @FieldType(@import("jit_transition.zig").Fixed, "input_guard"), misses: *std.ArrayList(u32)) !void {
        switch (input_check) {
            .none => {},
            .number => {
                try self.emit(&.{ 0x4c, 0x39, 0xe8 }); // cmp rax,r13
                try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x83 }));
            },
            .small => {
                // Reject out-of-range values before comparing the round
                // trip bit for bit, including the two signs of zero.
                try self.emit(&.{ 0x66, 0x48, 0x0f, 0x6e, 0xc0 }); // movq xmm0,rax
                try self.emit(&.{ 0xf2, 0x0f, 0x2c, 0xc8 }); // cvttsd2si ecx,xmm0
                try self.emit(&.{ 0xf2, 0x0f, 0x2a, 0xc1 }); // cvtsi2sd xmm0,ecx
                try self.emit(&.{ 0x81, 0xc1, 0, 0, 0, 0x40 }); // add ecx,1<<30
                try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x88 }));
                try self.emit(&.{ 0x66, 0x48, 0x0f, 0x7e, 0xc1 }); // movq rcx,xmm0
                try self.emit(&.{ 0x48, 0x39, 0xc1 }); // cmp rcx,rax
                try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
            },
        }
    }

    pub fn ssaAppend(self: *Assembler, base: recovery.Source, input: recovery.Source, fixed: @import("jit_transition.zig").Fixed, misses: *std.ArrayList(u32)) !void {
        const target = fixed.target;
        const layout = @offsetOf(Object, "props") + @offsetOf(memory_layout.Properties, "layout");
        try self.ssaReceiver(base, false, misses);
        if (fixed.guard != .installed) {
            const path = fixed.path.*;
            try self.emit(&.{ 0x48, 0xb8 });
            try self.imm(u64, @intFromPtr(path.layout));
            try self.emit(&.{ 0x48, 0x39 });
            try self.memSlot(0, 2, layout);
            try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
            if (fixed.versioned) {
                // RAX still holds the parent's layout. The new layout's
                // numeric mask stays fixed until a wider version appears.
                const Layout = @import("shapes.zig").Layout;
                if (fixed.parent_mask != 0) {
                    try self.emit(&.{0xf7}); // test dword [rax+generic], mask
                    try self.memSlot(0, 0, @offsetOf(Layout, "generic"));
                    try self.imm(u32, fixed.parent_mask);
                    try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
                }
                try self.immRax(@intFromPtr(target));
                try self.emit(&.{ 0x48, 0x83 }); // cmp qword [rax+wider], 0
                try self.memSlot(7, 0, @offsetOf(Layout, "wider"));
                try self.emit(&.{0});
                try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
            }

            if (fixed.guard == .path or fixed.guard == .full) {
                const holder = try self.guardLinks(path, misses);
                if (path.depth == 0 or path.links[path.depth - 1] == 0)
                    try self.guardNullTail(holder, misses);
            }
            // Leave enrollment and revision invalidation to baseline.
            // Every exit precedes the first write to the receiver.
            if (fixed.guard != .full) try self.writeBarrier(misses);
            try self.emit(&.{0x83});
            try self.memSlot(7, 2, @offsetOf(Object, "header") + @offsetOf(@import("value.zig").Header, "revision"));
            try self.emit(&.{0});
            try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
        }
        try self.ssaLoad(input);
        try self.guardInput(fixed.input_guard, misses);
        try self.emit(&.{ 0x48, 0x8b });
        try self.memSlot(7, 2, Object.values_offset);
        try self.emit(&.{ 0x48, 0x89 });
        try self.memSlot(0, 7, @intCast((target.names.len - 1) * 8));
        try self.emit(&.{ 0x48, 0xb8 });
        try self.imm(u64, @intFromPtr(target));
        try self.emit(&.{ 0x48, 0x89 });
        try self.memSlot(0, 2, layout);
        try self.emit(&.{0xc7});
        try self.memSlot(0, 2, @offsetOf(Object, "shape"));
        try self.imm(u32, target.id);
    }

    // Keep the receiver in RDX and the combined key in RAX until a
    // complete match allows a load from the guarded live slot.
    pub fn ssaPrototypeKey(self: *Assembler, misses: *std.ArrayList(u32)) !void {
        const rev = @offsetOf(Object, "header") + @offsetOf(@import("value.zig").Header, "revision");
        try self.emit(&.{ 0x48, 0x8b });
        try self.memSlot(0, 2, @offsetOf(Object, "proto"));
        try self.objectResult(misses);
        try self.emit(&.{0x8b});
        try self.memSlot(0, 0, rev); // eax = prototype revision
        try self.emit(&.{0x8b});
        try self.memSlot(1, 2, @offsetOf(Object, "shape"));
        try self.emit(&.{ 0x48, 0xc1, 0xe0, 32, 0x48, 0x09, 0xc8 }); // shl rax,32, or rax,rcx
    }

    pub fn ssaPrototypeVariant(self: *Assembler, key: u64, misses: *std.ArrayList(u32)) !void {
        try self.emit(&.{ 0x48, 0xb9 });
        try self.imm(u64, key);
        try self.emit(&.{ 0x48, 0x39, 0xc8 });
        try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
    }

    pub fn ssaReadSlot(self: *Assembler, address: usize) !void {
        try self.emit(&.{ 0x48, 0xa1 });
        try self.imm(u64, address);
    }

    pub fn ssaLoadMethodLink(self: *Assembler) !void {
        try self.emit(&.{ 0x48, 0x8b });
        try self.memSlot(0, 2, @offsetOf(Object, "proto"));
        try self.emit(&.{0x8b});
        try self.memSlot(1, 2, @offsetOf(Object, "shape"));
    }

    pub fn ssaTestArm(self: *Assembler, base: u32) ![2]u32 {
        try self.emit(&.{ 0x48, 0x39 }); // cmp [rsp+base],rax
        try self.stackAddress(0, base);
        const wrong_link = try self.branch(&.{ 0x0f, 0x85 });
        try self.emit(&.{0x39}); // cmp [rsp+base+8],ecx
        try self.stackAddress(1, base + 8);
        return .{ wrong_link, try self.branch(&.{ 0x0f, 0x85 }) };
    }

    pub fn ssaStageArm(self: *Assembler, base: u32) !void {
        try self.emit(&.{ 0x48, 0x89 });
        try self.stackAddress(0, base);
        try self.emit(&.{ 0x48, 0x89 });
        try self.stackAddress(1, base + 8);
    }

    pub fn ssaClearMethods(self: *Assembler, base: u32, by_path: bool) !void {
        try self.constant(if (by_path) .{ .bits = std.math.maxInt(u64) } else lowering.MethodCache.vacant);
        for (0..lowering.MethodCache.count) |i| {
            if (by_path and i == 1) try self.emit(&.{ 0x31, 0xc0 }); // xor eax,eax
            try self.emit(&.{ 0x48, 0x89 }); // mov [rsp+disp],rax
            try self.stackAddress(0, base + @as(u32, @intCast(i)) * 8);
        }
    }

    // R8 addresses the key through the lookup and target guards.
    pub fn ssaProbeMethod(self: *Assembler, base: u32, index: lowering.MethodCache.Projection) !u32 {
        switch (index) {
            .shape => {}, // ssaPrototypeKey left the receiver's shape in ecx.
            .revision => try self.emit(&.{ 0x48, 0x89, 0xc1, 0x48, 0xc1, 0xe9, lowering.MethodCache.revision_shift }),
            .receiver, .validated => {
                comptime std.debug.assert(lowering.MethodCache.shift + std.math.log2_int(u32, lowering.MethodCache.count) <= 32);
                try self.emit(&.{ 0x89, 0xc1, 0xc1, 0xe9, lowering.MethodCache.shift }); // mov ecx,eax; shr ecx,shift
            },
        }
        try self.emit(&.{ 0x83, 0xe1, lowering.MethodCache.count - 1 });
        // A proof hit needs only the key. Fold its address into the
        // comparison and form a slot pointer only to publish a miss.
        const hit: ?u32 = if (index == .validated) blk: {
            try self.emit(&.{ 0x48, 0x39, 0x84, 0xcc }); // cmp [rsp+rcx*8+base],rax
            try self.imm(u32, base);
            break :blk try self.branch(&.{ 0x0f, 0x84 });
        } else null;
        try self.emit(&.{ 0x4c, 0x8d, 0x84, 0xcc }); // lea r8,[rsp+rcx*8+base]
        try self.imm(u32, base);
        if (hit) |at| return at;
        try self.emit(&.{ 0x49, 0x39, 0x00 }); // cmp [r8],rax
        const miss = try self.branch(&.{ 0x0f, 0x85 });
        try self.emit(&.{ 0x49, 0x8b, 0x80 }); // mov rax,[r8+values]
        try self.imm(u32, lowering.MethodCache.values);
        return miss;
    }

    pub fn ssaMethodOrdinal(self: *Assembler) !void {
        try self.emit(&.{ 0x41, 0x8b, 0x88 }); // mov ecx,[r8+ordinals]
        try self.imm(u32, lowering.MethodCache.ordinals);
    }

    pub fn ssaMethodIs(self: *Assembler, arm: u8) !u32 {
        try self.emit(&.{ 0x83, 0xf9, arm });
        return self.branch(&.{ 0x0f, 0x84 });
    }

    pub fn ssaSetMethodOrdinal(self: *Assembler, arm: u8) !void {
        try self.emit(&.{ 0x41, 0xc7, 0x80 });
        try self.imm(u32, lowering.MethodCache.ordinals);
        try self.imm(u32, arm);
    }

    pub fn ifLoadedNullish(self: *Assembler) !u32 {
        // Unsigned (rax - undefined) <= 1, preserving the indexed value.
        try self.emit(&.{ 0x49, 0x8d, 0x55, 0x02, 0x48, 0x89, 0xc1, 0x48, 0x29, 0xd1, 0x48, 0x83, 0xf9, 1 });
        return self.branch(&.{ 0x0f, 0x86 });
    }

    pub fn ssaReloadKey(self: *Assembler) !void {
        try self.emit(&.{ 0x49, 0x8b, 0x00 }); // mov rax,[r8]
    }

    pub fn ssaMethodKey(self: *Assembler) !void {
        try self.emit(&.{ 0x49, 0x89, 0x00 }); // mov [r8],rax
    }

    pub fn ssaMethodValue(self: *Assembler) !void {
        try self.emit(&.{ 0x49, 0x89, 0x80 });
        try self.imm(u32, lowering.MethodCache.values);
    }

    pub fn ssaLookupPath(self: *Assembler, table: lowering.PathTable, misses: *std.ArrayList(u32)) !void {
        comptime std.debug.assert(@sizeOf(lowering.PathTable.Entry) == 16);
        // RAX is the complete key. Keep RDX as the original receiver.
        if (table.revision) {
            try self.emit(&.{ 0x48, 0x89, 0xc7, 0x48, 0xc1, 0xef, 28 }); // mov rdi,rax and shr rdi,28
        } else {
            try self.emit(&.{ 0x89, 0xc7, 0xc1, 0xe7, 3 }); // mov edi,eax and shl edi,3
        }
        try self.emit(&.{ 0x83, 0xe7, 0x70, 0x48, 0xb9 }); // and edi,7*16 and movabs rcx,table
        try self.imm(u64, @intFromPtr(table.entries));
        try self.emit(&.{ 0x48, 0x39, 0x04, 0x39 }); // cmp [rcx+rdi],rax
        try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
        try self.emit(&.{ 0x48, 0x8b, 0x44, 0x39, 8, 0x48, 0x8b, 0x00 }); // load the checked slot, then its current value
    }

    pub fn ssaCallLocal(self: *Assembler, target: u32) !void {
        self.patch(try self.branch(&.{0xe8}), target);
    }

    // R10 and R11 are reserved throughout leaf SSA regions. Preserve
    // RAX for tagged forwarding and RDX for adjacent field accesses.
    pub fn ssaPinReceiver(self: *Assembler, pin: u1) !void {
        std.debug.assert(self.hooks.counters != null);
        try self.emit(&.{ 0x49, 0x89, 0xc2 + @as(u8, pin) }); // mov r10/11,rax
        try self.emit(&.{ 0x4d, 0x29, 0xf2 + @as(u8, pin) }); // sub r10/11,r14
    }

    pub fn ssaUseReceiver(self: *Assembler, pin: u1) !void {
        try self.emit(&.{ 0x4c, 0x89, if (pin == 0) 0xd2 else 0xda }); // mov rdx,r10/11
    }

    fn fieldRegister(self: *Assembler, slot: u8, base: u8, offset: u32, write: bool) !void {
        const reg = 4 + slot;
        try self.emit(&.{0xf2});
        try self.rex(reg, base);
        try self.emit(&.{ 0x0f, if (write) 0x11 else 0x10 }); // movsd
        try self.memSlot(reg & 7, base & 7, offset);
    }

    /// A null pin addresses the caller's slot vector. It is loaded by
    /// the dominating checked field access, never by a loop use.
    pub fn ssaSlot(self: *Assembler, pin: ?u1, capture: bool, offset: u32, write: ?recovery.Source, slot: ?u8) !void {
        const base: u8 = if (pin) |p| 2 + @as(u8, p) else 1; // r10, r11 or r9 with REX.R/B
        if (capture) {
            try self.untag(0);
            try self.emit(&.{ 0x4c, 0x8b });
            try self.memSlot(base, 0, Object.values_offset);
        }
        if (slot) |id| return self.fieldRegister(id, base + 8, offset, write != null);
        if (write) |v| try self.ssaLoad(v);
        try self.emit(&.{ 0x49, if (write != null) 0x89 else 0x8b });
        try self.memSlot(0, base, offset);
    }

    fn ssaPreserveReceivers(self: *Assembler, save: bool) !void {
        if (save) {
            try self.emit(&.{ 0x41, 0x51, 0x41, 0x51, 0x41, 0x52, 0x41, 0x53 }); // push r9 twice and r10,r11
        } else {
            try self.emit(&.{ 0x41, 0x5b, 0x41, 0x5a, 0x41, 0x59, 0x41, 0x59 }); // pop r11, r10 and r9 twice
        }
    }

    /// Preserve RDX (owner), RAX (value), all pins and all tagged XMM registers.
    /// Pushing the value also restores SysV alignment for the native call.
    pub fn ssaRememberLeaf(self: *Assembler) !void {
        const mask = lowering.registerMask(lowering.registers);
        try self.emit(&.{ 0x49, 0x8d, 0x4d, V.empty.bits - V.no.bits, 0x48, 0x39, 0xc8 }); // lea rcx,[r13+4], cmp rax,rcx
        const immediate = try self.branch(&.{ 0x0f, 0x86 });
        try self.ssaPreserveReceivers(true);
        try self.emit(&.{ 0x50, 0x48, 0x89, 0xd7 }); // push rax, mov rdi,rdx
        try self.ssaTemps(mask, true);
        try self.immRax(@intFromPtr(&lowering.Barriers.enroll));
        try self.emit(&.{ 0xff, 0xd0 });
        try self.ssaTemps(mask, false);
        try self.emit(&.{ 0x48, 0x89, 0xc2, 0x58 }); // mov rdx,rax, pop rax
        try self.ssaPreserveReceivers(false);
        self.resolveCall(immediate);
        try self.emit(&.{0xc3});
    }

    fn ssaField(self: *Assembler, field: *const ssa.Field, write: ?recovery.Source, slot: ?u8, capture: bool, backing: ?u16, misses: *std.ArrayList(u32)) !void {
        if (field.check_shape) {
            var hits: [bc.PropertyCache.ways]u32 = undefined;
            const n = field.shapes.n;
            for (field.shapes.ids[0..n], 0..) |shape, i| {
                try self.ssaShape(shape);
                if (i + 1 == n) try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 })) else hits[i] = try self.branch(&.{ 0x0f, 0x84 });
            }
            for (hits[0 .. n - 1]) |hit| self.resolveCall(hit);
        }
        const entry = field.entry;
        if (entry.shape == @import("shapes.zig").array) {
            try self.emit(&.{0x8b});
            try self.memSlot(0, 2, Object.lengthOffset());
            if (field.check_backing) {
                const items = Object.items_offset + @offsetOf(std.ArrayList(V), "items");
                try self.emit(&.{ 0x48, 0x3b }); // cmp rax, [rdx+items.len]
                try self.memSlot(0, 2, items + sliceOffset([]V, "len"));
                try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x87 })); // ja
            }
            if (backing) |offset| {
                std.debug.assert(field.check_backing);
                const items = Object.items_offset + @offsetOf(std.ArrayList(V), "items");
                try self.emit(&.{ 0x48, 0x8b });
                try self.memSlot(5, 2, items + sliceOffset([]V, "ptr"));
                try self.emit(&.{ 0x48, 0x8d, 0x7c, 0xc5, 0x00 }); // lea rdi,[rbp+rax*8]
                try self.emit(&.{ 0x48, 0x89 });
                try self.stackAddress(7, offset + 8);
            }
            try self.emit(&.{ 0xf2, 0x48, 0x0f, 0x2a, 0xc0 });
            return;
        }
        try self.inspectLayout(write != null, entry.offset, misses);
        if (slot) |id| {
            const embedded = entry.embedded();
            if (embedded == null) {
                try self.emit(&.{ 0x48, 0x8b });
                try self.memSlot(7, 2, Object.values_offset);
                if (capture) try self.emit(&.{ 0x49, 0x89, 0xf9 }); // mov r9,rdi
            }
            try self.fieldRegister(id, if (embedded != null) 2 else 7, embedded orelse entry.offset, write != null);
            if (write != null and field.barrier != .none) {
                try self.testFlag(2, "clean");
                try self.barriers.add(self, try self.branch(&.{ 0x0f, 0x85 }), id);
            }
            return;
        }
        if (write) |v| try self.ssaLoad(v);
        const direct = entry.embedded();
        if (direct == null) {
            try self.emit(&.{ 0x48, 0x8b });
            try self.memSlot(7, 2, Object.values_offset);
            if (capture) try self.emit(&.{ 0x49, 0x89, 0xf9 }); // mov r9,rdi
        }
        try self.emit(&.{ 0x48, if (write != null) 0x89 else 0x8b });
        try self.memSlot(0, if (direct != null) 2 else 7, direct orelse entry.offset);
        if (write != null and field.barrier != .none) {
            try self.testFlag(2, "clean");
            try self.barriers.add(self, try self.branch(&.{ 0x0f, 0x85 }), null);
        }
    }

    pub fn ssaBranch(self: *Assembler, src: recovery.Source, yes: bool) !u32 {
        try self.ssaLoad(src);
        try self.emit(&.{ 0x4c, 0x39, 0xe8 });
        return self.branch(&.{ 0x0f, if (yes) 0x85 else 0x84 });
    }

    // Nonobjects cannot be arrays. Dictionary receivers include
    // proxies, so keep their existing call and exception behavior.
    pub fn ssaIsArray(self: *Assembler, source: recovery.Source) !u32 {
        const shapes = @import("shapes.zig");
        comptime std.debug.assert(shapes.dictionary == 0 and shapes.array == 1);
        try self.ssaLoad(source);
        const primitive = try self.guardLoadedObject();
        try self.emit(&.{0x8b});
        try self.memSlot(0, 0, @offsetOf(Object, "shape"));
        try self.emit(&.{ 0x85, 0xc0 }); // test eax,eax
        const uncertain = try self.branch(&.{ 0x0f, 0x84 });
        try self.emit(&.{ 0x83, 0xf8, shapes.array });
        try self.ssaCondition(4, false, null);
        const done = try self.decisionJump();
        self.resolveCall(primitive);
        try self.constant(V.no);
        self.resolveCall(done);
        return uncertain;
    }

    fn ssaBool(self: *Assembler, invert: bool) !void {
        if (invert) try self.emit(&.{ 0x34, 1 });
        try self.emit(&.{ 0x0f, 0xb6, 0xc0, 0x4c, 0x09, 0xe8 }); // boolean tag | al
    }

    // The low nibble selects the same condition in SETcc and Jcc.
    fn ssaCondition(self: *Assembler, cc: u8, invert: bool, edge: ?*ssa.Edge) !void {
        const test_cc = cc ^ @as(u8, @intFromBool(invert));
        if (edge) |e| {
            e.branch = try self.branch(&.{ 0x0f, 0x80 | (test_cc ^ @as(u8, @intFromBool(e.condition == .no))) });
        } else {
            try self.emit(&.{ 0x0f, 0x90 | test_cc, 0xc0 });
            try self.ssaBool(false);
        }
    }

    fn ssaTestBit(self: *Assembler, invert: bool, edge: ?*ssa.Edge) !void {
        if (edge == null) return self.ssaBool(invert);
        try self.emit(&.{ 0x84, 0xc0 }); // test al,al
        try self.ssaCondition(5, invert, edge);
    }

    fn ssaPredicate(self: *Assembler, kind: ssa.Test, invert: bool, edge: ?*ssa.Edge, live: u16) !void {
        switch (kind) {
            .truthy => try self.truthValue(false, live, false),
            .nil, .undef => {
                try self.emit(&.{ 0x49, 0x8d, 0x4d, if (kind == .nil) 3 else 2, 0x48, 0x39, 0xc8 });
                return self.ssaCondition(4, invert, edge);
            },
            .nullish, .loosely_null => {
                var other: ?u32 = null;
                if (kind == .loosely_null) {
                    try self.emit(&.{ 0x48, 0x89, 0xc1, 0x48, 0xc1, 0xe9, 48, 0x81, 0xf9 });
                    try self.imm(u32, @backingInt(@import("value.zig").Tag.object));
                    const primitive = try self.branch(&.{ 0x0f, 0x85 });
                    try self.untag(0);
                    try self.emit(&.{ 0x0f, 0xb6 });
                    try self.memSlot(0, 0, @offsetOf(Object, "flags"));
                    comptime std.debug.assert(Object.flagMask("html_dda") == 1);
                    try self.emit(&.{ 0x24, 1 });
                    other = try self.decisionJump();
                    self.resolveCall(primitive);
                }
                try self.emit(&.{ 0x49, 0x8d, 0x4d, 2, 0x48, 0x29, 0xc8, 0x48, 0x83, 0xf8, 1 });
                if (other == null) return self.ssaCondition(6, invert, edge);
                try self.emit(&.{ 0x0f, 0x96, 0xc0 });
                self.resolveCall(other.?);
            },
        }
        try self.ssaTestBit(invert, edge);
    }

    fn ssaCompare(self: *Assembler, op: Op, x: u8, y: u8, edge: ?*ssa.Edge) !void {
        if (x == y) {
            const cond: u8 = switch (op) {
                .eq, .strict_eq, .ge, .le => 11, // ordered
                .ne, .strict_ne => 10, // unordered
                else => 0,
            };
            if (cond != 0) {
                try self.sse(0x66, 0x2e, x, y);
                return self.ssaCondition(cond, false, edge);
            }
        }
        const cc = try self.compareFlags(op, x, y);
        try self.ssaCondition(cc & 15, false, edge);
    }

    pub fn ssaMask(self: *Assembler, s: ssa.Step, index: usize, forward: bool, equal: ?V) !lowering.MaskEdge {
        if (forward) {
            try self.emit(&.{ 0x48, 0x89, 0xc1, 0x48, 0xc1, 0xe9, 52, 0x81, 0xf9 }); // mov rcx,rax and compare the exponent
        } else try self.emit(&.{ 0x48, 0xc1, 0xe8, 52, 0x3d }); // shr rax,52 and cmp eax,imm32
        try self.imm(u32, s.mask_exponent);
        const at = try self.branch(&.{ 0x0f, 0x87 });
        const resume_at = self.position();
        if (equal) |value| {
            try self.emit(&.{ 0x48, 0xba });
            try self.imm(u64, value.bits);
            try self.emit(&.{ 0x48, 0x0f, 0x44, 0xc2, 0x48, 0x39, 0xd0 }); // cmove rax,rdx; cmp rax,rdx
            try self.ssaCondition(4, s.invert, s.branch);
        } else try self.ssaCondition(5, s.invert, s.branch);
        return .{ .at = at, .resume_at = resume_at, .step = index, .forward = forward };
    }

    pub fn ssaWideMask(self: *Assembler, value: recovery.Source, exponent: u16, misses: *std.ArrayList(u32)) !void {
        try self.convertWord(try self.ssaOperand(value, 0), misses);
        // Match the comparison above. ZF means the bit is set.
        try self.emit(&.{ 0xf7, 0xd0, 0xa9 }); // not eax, test eax,mask
        try self.imm(u32, @as(u32, 1) << @intCast(exponent - 1023));
    }

    pub fn ssaStep(self: *Assembler, s: ssa.Step, values: []const recovery.Source, misses: *std.ArrayList(u32), input: lowering.Input) !void {
        const loaded = input != .source;
        const a = self.allocator;
        const x = values[s.x];
        const receiver: ?recovery.Source = if (loaded) null else x;
        const y = values[s.y];
        var fp = false;
        switch (s.op) {
            .target => |code| {
                if (!loaded) try self.ssaLoad(x);
                try self.guardInlineTarget(code, misses);
            },
            .object => {
                try self.ssaReceiver(receiver, true, misses);
                // Synthetic eval environments are dictionary objects. The
                // generic call converts that special receiver to undefined.
                try self.ssaShape(@import("shapes.zig").dictionary);
                try misses.append(a, try self.branch(&.{ 0x0f, 0x84 }));
            },
            .same_receiver => {
                if (!loaded) try self.ssaLoad(x);
                try self.emit(&.{ 0x48, 0x89, 0xc1 }); // mov rcx,rax
                try self.ssaLoad(y);
                try self.emit(&.{ 0x48, 0x39, 0xc8 }); // cmp rax,rcx
                try misses.append(a, try self.branch(&.{ 0x0f, if (s.invert) 0x84 else 0x85 }));
            },
            .string => {
                if (!loaded) try self.ssaLoad(x);
                const cc = try self.typeFlags(.string, 0);
                try misses.append(a, try self.branch(&.{ 0x0f, cc ^ 1 }));
            },
            .number, .argument_index => {
                if (!loaded) try self.ssaLoad(x);
                try self.emit(&.{ 0x4c, 0x39, 0xe8 }); // cmp rax,r13
                try misses.append(a, try self.branch(&.{ 0x0f, 0x83 }));
                if (s.op == .argument_index) {
                    try self.emit(&.{ 0x66, 0x48, 0x0f, 0x6e, 0xc0 }); // movq xmm0,rax
                    try misses.appendSlice(a, &try self.indexRange(s.op.argument_index));
                }
            },
            .primitive => |p| {
                if (p.check) {
                    try self.ssaLoad(x);
                    const cc = try self.typeFlags(ssa.Primitive.expected(p.cache.kind), 0);
                    try misses.append(a, try self.branch(&.{ 0x0f, cc ^ 1 }));
                }
                if (p.cache.kind == .length) {
                    try self.ssaLoad(x);
                    try self.untag(0);
                    try self.emit(&.{ 0x48, 0x8b, 0x80 });
                    try self.imm(u32, @offsetOf(@import("value.zig").String, "length"));
                    try self.emit(&.{ 0xf2, 0x48, 0x0f, 0x2a, 0xc0 });
                    fp = true;
                } else {
                    var stale: [2]?u32 = @splat(null);
                    try self.primitiveValue(&p.cache, &stale);
                    for (stale) |check| if (check) |at| try misses.append(a, at);
                }
            },
            .bound_argument => |index| {
                try self.ssaLoad(x);
                try self.untag(0);
                const items = Object.items_offset + @offsetOf(std.ArrayList(V), "items");
                for ([_]u32{ items + sliceOffset([]V, "ptr"), index * 8 }) |offset| {
                    try self.emit(&.{ 0x48, 0x8b });
                    try self.memSlot(0, 0, offset);
                }
            },
            .captured, .store_capture => |index| {
                // In a straight-line expression the capture belongs to
                // the physical frame. An inlined call names its closure.
                if (s.x == 0) {
                    try self.emit(&.{ 0x49, 0x8b });
                    try self.callFrame(0, self.hooks.captures_offset.?);
                } else {
                    try self.ssaLoad(x);
                    try self.untag(0);
                    try self.emit(&.{ 0x48, 0x8b });
                    try self.memSlot(0, 0, Object.capturesOffset() + sliceOffset([]V, "ptr"));
                }
                try self.emit(&.{ 0x48, 0x8b });
                try self.memSlot(0, 0, index * 8);
                try self.untag(0);
                const offset = @offsetOf(@import("value.zig").Cell, "value");
                if (s.op == .store_capture) try self.emit(&.{ 0x48, 0x89, 0xc2 }); // rdx = cell
                if (!s.checked) {
                    try self.emit(&.{ 0x48, 0x8b });
                    try self.memSlot(0, 0, offset);
                    try self.emit(&.{ 0x49, 0x8d, 0x4d, 4, 0x48, 0x39, 0xc8 });
                    try misses.append(a, try self.branch(&.{ 0x0f, 0x84 }));
                }
                if (s.op == .store_capture) {
                    try self.rememberCell(2, 1);
                    try self.ssaLoad(y);
                    try self.emit(&.{ 0x48, 0x89 });
                    try self.memSlot(0, 2, offset);
                }
            },
            .lexical => |kind| {
                try self.ssaLoad(x);
                try self.untag(0);
                try self.emit(&.{ 0x48, 0x8b });
                try self.memSlot(0, 0, Object.contextOffset());
                const Closure = memory_layout.ClosureContext;
                const offset: u32 = if (kind == .receiver) @offsetOf(Closure, "lexical_this") else @offsetOf(Closure, "lexical_target");
                if (kind == .receiver) {
                    try self.emit(&.{ 0x66, 0x81 });
                    try self.memSlot(7, 0, offset + 6);
                    try self.imm(u16, @backingInt(@import("value.zig").Tag.cell));
                    try misses.append(a, try self.branch(&.{ 0x0f, 0x84 }));
                }
                try self.emit(&.{ 0x48, 0x8b });
                try self.memSlot(0, 0, offset);
            },
            .store_global => |slot| {
                // The current realm and write epoch prove both the live
                // address and write permission, including watchpoints.
                try self.ssaLoad(x);
                try self.guardGlobal(slot.cache, true, misses);
                try self.emit(&.{ 0x48, 0x8b, 0x52, @offsetOf(bc.GlobalCache, "address"), 0x48, 0x89, 0x02 });
            },
            .global => |binding| {
                try self.guardGlobal(binding.cache, false, misses);
                try self.emit(&.{ 0x48, 0x8b, 0x52, @offsetOf(bc.GlobalCache, "address"), 0x48, 0x8b, 0x02 });
                if (binding.expected) |bits| {
                    try self.emit(&.{ 0x48, 0xb9 });
                    try self.imm(u64, bits);
                    try self.emit(&.{ 0x48, 0x39, 0xc8 });
                    try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
                } else {
                    try self.emit(&.{ 0x49, 0x8d, 0x4d, 4, 0x48, 0x39, 0xc8 });
                    try misses.append(a, try self.branch(&.{ 0x0f, 0x84 }));
                }
            },
            .field, .store => |p| {
                if (input != .prepared) try self.ssaReceiver(receiver, p.check_object, misses);
                try self.ssaField(p, if (s.op == .store) y else null, s.field_register, s.capture_slots, s.backing, misses);
                fp = p.entry.shape == @import("shapes.zig").array;
                if (s.field_register != null and !fp) return;
            },
            .property => |p| {
                if (!p.validated) {
                    if (input != .prepared) try self.ssaBase(receiver, p.check_object, p.check_realm, misses);
                    if (s.result == 0 and s.y != 0) {
                        if (p.check_shape) try self.ssaVariant(p.path.layout.?.id, misses);
                        try self.ssaLoad(y);
                        try self.emit(&.{ 0x48, 0x39 }); // cmp [rdx+proto],rax
                        try self.memSlot(0, 2, @offsetOf(Object, "proto"));
                        try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
                    } else {
                        _ = if (p.check_shape) try self.guardPath(p.path, misses) else try self.guardLinks(p.path, misses);
                    }
                }
                if (s.result != 0) try self.ssaReadSlot(p.path.address);
            },
            .view => |v| {
                const View = memory_layout.View;
                const Buffer = memory_layout.Buffer;
                try self.ssaReceiver(receiver, v.check_object, misses);
                if (v.check_kind) {
                    try self.guardViewKind(v.kind);
                    try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
                }
                try self.emit(&.{ 0x48, 0x8b });
                try self.memSlot(2, 2, Object.payloadOffset(.view));
                const fixed = y.fixedIndex();
                if (fixed) |index| {
                    try self.emit(&.{0xbe}); // mov esi,index
                    try self.imm(u32, index);
                } else {
                    try self.ssaFloat(y, 0);
                    try self.emit(&.{ 0xf2, 0x48, 0x0f, 0x2c, 0xf0 }); // cvttsd2si rsi,xmm0
                }
                if (!s.checked) {
                    try self.emit(&.{ 0x48, 0x3b });
                    try self.memSlot(6, 2, @offsetOf(View, "direct_len"));
                    try misses.append(a, try self.branch(&.{ 0x0f, 0x83 }));
                    if (fixed == null and !s.integral_key) {
                        try self.emit(&.{ 0xf2, 0x48, 0x0f, 0x2a, 0xce, 0x66, 0x0f, 0x2e, 0xc1 });
                        try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
                    }
                }
                try self.emit(&.{ 0x4c, 0x8b });
                try self.memSlot(0, 2, @offsetOf(View, "direct_buffer"));
                if (v.check_kind) {
                    try self.emit(&.{ 0x41, 0x80, 0xb8 });
                    try self.imm(u32, @offsetOf(Buffer, "detached"));
                    try self.emit(&.{0});
                    try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
                }
                if (v.check_mutable) {
                    try self.emit(&.{ 0x41, 0x80, 0xb8 });
                    try self.imm(u32, @offsetOf(Buffer, "immutable"));
                    try self.emit(&.{0});
                    try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
                }
                try self.emit(&.{ 0x4d, 0x8b, 0x88 }); // r9 = buffer bytes
                try self.imm(u32, @offsetOf(Buffer, "bytes") + sliceOffset([]u8, "ptr"));
                try self.emit(&.{ 0x4c, 0x03 });
                try self.memSlot(1, 2, @offsetOf(View, "offset"));
                if (v.write) try self.ssaFloat(values[s.z], 0);
                if (v.write and v.kind == .float32) {
                    // The register-loop emitter uses XMM15 as scratch.
                    // That slot may hold a live SSA value here.
                    try self.sse(0xf2, 0x5a, 0, 0);
                    try self.emit(&.{ 0xf3, 0x41, 0x0f, 0x11, 0x04, 0xb1 });
                } else try self.arrayAccess(v.kind, 0, v.write, true, 0, null, misses);
                fp = true;
            },
            .keyed, .put_keyed => |access| if (access.absence) |hint| {
                std.debug.assert(s.op == .keyed and !loaded);
                try self.ssaLoad(y);
                try self.emit(&.{ 0x48, 0xba });
                try self.imm(u64, hint.key);
                try self.emit(&.{ 0x48, 0x39, 0xd0 });
                try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
                try self.ssaBase(x, access.check_object, true, misses);
                try self.pathRead(null, hint.path, misses, &hint.path.own);
            } else if (s.enumeratedRead()) {
                try self.ssaReceiver(receiver, false, misses);
                try self.ssaLoad(values[s.z]);
                try self.untag(0);
                try self.emit(&.{ 0x48, 0x8b });
                try self.memSlot(0, 0, Object.payloadOffset(.iterator));
                try self.emit(&.{ 0x48, 0x8b });
                try self.memSlot(0, 0, @offsetOf(memory_layout.Iterator, "index"));
                try self.emit(&.{ 0x48, 0x8b });
                try self.memSlot(2, 2, Object.values_offset);
                try self.emit(&.{ 0x48, 0x8b, 0x44, 0xc2, 0xf8 }); // rax = slots[index-1]
            } else {
                const write = s.op == .put_keyed;
                try self.ssaReceiver(receiver, access.check_object, misses);
                try self.ssaLoad(y);
                if (access.dictionary) {
                    try self.dictionarySlot(write, misses);
                } else {
                    try self.keySlot(misses);
                    if (write) try self.guardKeyWrite(misses);
                }
                if (access.check_barrier) try self.writeBarrier(misses);
                if (access.dictionary) {
                    try self.emit(&.{ 0x48, 0x8b, 0x57, @offsetOf(memory_layout.DictionarySlot, "address") });
                    if (write) try self.ssaLoad(values[s.z]);
                    try self.emit(&.{ 0x48, if (write) @as(u8, 0x89) else 0x8b, 0x02 });
                } else {
                    try self.keyAddress();
                    if (write) try self.ssaLoad(values[s.z]);
                    try self.emit(&.{ 0x48, if (write) @as(u8, 0x89) else 0x8b, 0x04, 0x0a });
                }
            },
            .dense_guard => |minimum| {
                try self.ssaReceiver(receiver, true, misses);
                try self.ssaVariant(@import("shapes.zig").array, misses);
                if (s.backing) |slot| {
                    const items = Object.items_offset + @offsetOf(std.ArrayList(V), "items");
                    try self.emit(&.{ 0x48, 0x8b });
                    try self.memSlot(5, 2, items + sliceOffset([]V, "ptr"));
                    try self.emit(&.{ 0x48, 0x8b });
                    try self.memSlot(7, 2, items + sliceOffset([]V, "len"));
                    try self.emit(&.{ 0x48, 0x89 });
                    try self.stackAddress(7, slot + 8);
                }
                if (minimum != 0) {
                    const items = Object.items_offset + @offsetOf(std.ArrayList(V), "items");
                    try self.emit(&.{ 0x48, 0x81 });
                    try self.memSlot(7, 2, items + sliceOffset([]V, "len"));
                    try self.imm(u32, minimum);
                    try misses.append(a, try self.branch(&.{ 0x0f, 0x82 }));
                }
            },
            .element, .put_element => |access| {
                const holes = if (s.insertion) |edge| &edge.misses else misses;
                const items = Object.items_offset + @offsetOf(std.ArrayList(V), "items");
                std.debug.assert(s.backing == null or (s.op == .element and s.array_proven and !access.check_object));
                if (s.backing == null) try self.ssaReceiver(receiver, access.check_object, misses);
                if (!s.checked and !s.array_proven) try self.ssaVariant(@import("shapes.zig").array, misses);
                if (s.op == .put_element) {
                    // Numeric writes need no remembered-set edge. Frozen,
                    // shared, watched and developer-observed arrays use the VM.
                    if (self.hooks.tier_controls) try misses.append(a, try self.decisionJump());
                    try self.emit(&.{ 0x66, 0xf7 });
                    try self.memSlot(0, 2, @offsetOf(Object, "array_flags"));
                    try self.imm(u16, @import("jit_indexed.zig").Resize.intercepted);
                    try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
                }
                if (y.fixedIndex()) |index| {
                    try self.emit(&.{0xb9}); // mov ecx,index
                    try self.imm(u32, index);
                } else if (!s.at_cursor) {
                    const src = try self.ssaOperand(y, 0);
                    try self.emit(&.{ 0xf2, if (src < 8) 0x48 else 0x49, 0x0f, 0x2c, 0xc8 | (src & 7) }); // cvttsd2si rcx,src
                    if (!s.checked and !s.integral_key) {
                        // Unordered sets ZF. CVTTSD2SI also returns
                        // INT64_MIN in that case, so the unsigned bounds
                        // check below rejects NaNs and all tagged keys.
                        try self.exactKeyFlags(src);
                        try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
                    }
                }
                if (!s.checked) {
                    try self.emit(&.{ 0x48, 0x3b });
                    if (s.backing) |slot|
                        try self.stackAddress(1, slot + 8)
                    else
                        try self.memSlot(1, 2, items + sliceOffset([]V, "len"));
                    try holes.append(a, try self.branch(&.{ 0x0f, 0x83 }));
                }
                if (s.at_cursor) {
                    std.debug.assert(s.backing != null and s.checked);
                    try self.emit(&.{ 0x48, 0x8b, 0x45, 0x00 }); // mov rax,[rbp]
                } else if (s.backing != null) {
                    try self.emit(&.{ 0x48, 0x8b, 0x44, 0xcd, 0x00 }); // mov rax,[rbp+rcx*8]
                } else {
                    try self.emit(&.{ 0x48, 0x8b });
                    try self.memSlot(7, 2, items + sliceOffset([]V, "ptr"));
                    if (!s.present or s.op == .element) try self.emit(&.{ 0x48, 0x8b, 0x04, 0xcf });
                }
                if (!s.present) {
                    try self.emit(&.{ 0x49, 0x8d, 0x55, 4, 0x48, 0x39, 0xd0 }); // rdx = hole
                    try holes.append(a, try self.branch(&.{ 0x0f, 0x84 }));
                }
                if (s.op == .put_element) {
                    try self.ssaLoad(values[s.z]);
                    try self.emit(&.{ 0x48, 0x89, 0x04, 0xcf });
                }
            },
            .reference => {
                if (!loaded) try self.ssaLoad(x);
                try self.objectResult(misses);
            },
            .strict, .checked_eq => compare: {
                if (s.op == .strict) if (ShortString.pair(x, y)) |pair| {
                    try self.ssaLoad(pair.other);
                    try self.shortStringFlags(pair.text);
                    try self.ssaCondition(4, s.invert, s.branch);
                    break :compare;
                };
                try self.ssaLoad(x);
                try self.emit(&.{ 0x48, 0x89, 0xc7 }); // mov rdi,rax
                try self.ssaLoad(y);
                try self.emit(&.{ 0x48, 0x89, 0xc6 }); // mov rsi,rax
                if (s.op == .strict) {
                    try self.strictBits(s.live_regs);
                } else {
                    if (s.live_regs != 0) try self.ssaTemps(s.live_regs, true);
                    try self.immRax(s.op.checked_eq);
                    try self.emit(&.{ 0xff, 0xd0 });
                    if (s.live_regs != 0) try self.ssaTemps(s.live_regs, false);
                    try self.emit(&.{ 0x83, 0xf8, @import("jit_equality.zig").miss });
                    try misses.append(a, try self.branch(&.{ 0x0f, 0x84 }));
                }
                try self.ssaTestBit(s.invert, s.branch);
            },
            .type_is => |expected| {
                try self.ssaLoad(x);
                const cc = try self.typeFlags(expected, s.live_regs);
                try self.ssaCondition(cc & 15, s.invert, s.branch);
            },
            .typeof => {
                try self.ssaLoad(x);
                if (s.live_regs != 0) try self.ssaTemps(s.live_regs, true);
                try self.emit(&.{ 0x48, 0x89, 0xc7 });
                try self.immRax(@intFromPtr(&@import("jit.zig").typeValue));
                try self.emit(&.{ 0xff, 0xd0 });
                if (s.live_regs != 0) try self.ssaTemps(s.live_regs, false);
            },
            .identity => {
                if (!loaded) try self.ssaLoad(x);
                if (y == .literal) {
                    try self.emit(&.{ 0x48, 0xba }); // movabs rdx, bits
                    try self.imm(u64, y.literal.bits);
                } else {
                    try self.emit(&.{ 0x48, 0x89, 0xc2 });
                    try self.ssaLoad(y);
                }
                try self.emit(&.{ 0x48, 0x39, 0xd0 });
                try self.ssaCondition(4, s.invert, s.branch);
            },
            .protector => |which| {
                try self.emit(&.{ 0x49, 0x8b, 0x87 }); // mov rax,[r15+protectors]
                try self.imm(u32, @offsetOf(@import("vm.zig").Engine, "protectors"));
                try self.emit(&.{ 0x80, 0xb8 });
                try self.imm(u32, which.offset());
                try self.emit(&.{0});
                try misses.append(a, try self.branch(&.{ 0x0f, 0x84 }));
            },
            .builtin => |rev| {
                if (!loaded) try self.ssaLoad(x);
                try self.objectResult(misses);
                try self.sameRealm(0, misses);
                try self.emit(&.{0x81});
                try self.memSlot(7, 0, @offsetOf(Object, "header") + @offsetOf(@import("value.zig").Header, "revision"));
                try self.imm(u32, rev);
                try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
            },
            .numeric_call => |address| {
                try self.ssaFloat(x, 0);
                try self.ssaFloat(y, 1);
                if (s.live_regs != 0) try self.ssaTemps(s.live_regs, true);
                try self.mathCall(address);
                if (s.live_regs != 0) try self.ssaTemps(s.live_regs, false);
                fp = true;
            },
            .math => |op| {
                try self.ssaFloat(x, 0);
                const rhs = if (op == .imul and y == .literal) @import("text.zig").toUint32(y.literal.asNum()) else null;
                if (op.arity() == 2 and rhs == null) try self.ssaFloat(y, 1);
                try self.directMath(op, 0, 0, 1, rhs, 1);
                fp = true;
            },
            .exit => try misses.append(a, try self.decisionJump()),
            .tail_invoke => unreachable,
            .elided, .tail_transfer, .forwarded_call, .math_forward, .math_invocation, .projected_return, .verified_call, .verified_constructor, .header, .back, .edge, .join, .alternate, .resize, .memo, .dense_sum, .reduction, .construct, .new_literal, .enumeration, .copy_record, .descriptor_store, .concat, .join_read, .transition, .membership, .builtin_op, .replace_literal, .array_method, .metadata, .wide => unreachable,
            .number_truth, .number_select => {
                const src = try self.ssaOperand(x, 0);
                if (s.op == .number_select) {
                    try self.ssaLoad(y);
                    try self.emit(&.{ 0x48, 0x89, 0xc2 }); // rdx = true arm
                    if (values[s.z] == .literal and values[s.z].literal.bits == 0)
                        try self.emit(&.{ 0x31, 0xc0 })
                    else
                        try self.ssaLoad(values[s.z]);
                }
                // ZF is set for either signed zero and for unordered.
                try self.sse(0x66, 0xef, 1, 1);
                try self.sse(0x66, 0x2e, src, 1);
                if (s.op == .number_select)
                    try self.emit(&.{ 0x48, 0x0f, 0x45, 0xc2 }) // cmovne rax,rdx
                else
                    try self.ssaCondition(5, s.invert, s.branch);
            },
            .select, .literal_select => {
                try self.ssaLoad(y);
                try self.emit(&.{ 0x48, 0x89, 0xc2 }); // mov rdx,rax
                try self.ssaLoad(values[s.z]);
                try self.emit(&.{ 0x48, 0x89, 0xc1 }); // mov rcx,rax
                try self.ssaLoad(x);
                if (s.op == .literal_select) {
                    try self.emit(&.{ 0x48, 0xbe }); // movabs rsi,literal
                    try self.imm(u64, s.op.literal_select.bits);
                    try self.emit(&.{ 0x48, 0x39, 0xf0, 0x48, 0x89, 0xd0, 0x48, 0x0f, 0x45, 0xc1 }); // cmp rax,rsi; mov rax,rdx; cmovne rax,rcx
                } else {
                    try self.emit(&.{ 0x4c, 0x39, 0xe8, 0x48, 0x89, 0xd0, 0x48, 0x0f, 0x44, 0xc1 }); // cmp rax,false; mov rax,rdx; cmove rax,rcx
                }
            },
            .prototype => {
                try self.ssaLoad(x);
                try self.untag(0);
                try self.emit(&.{ 0x48, 0x8b });
                try self.memSlot(0, 0, @offsetOf(Object, "proto"));
            },
            .copy => return self.ssaMove(x, values[s.result].spill),
            .receiver_test => |test_op| {
                if (!loaded) try self.ssaLoad(x);
                s.branch.?.primitive = .{ .at = try self.guardLoadedObject() };
                try self.emit(&.{ 0x48, 0x89, 0xc2 }); // rdx = prepared receiver
                if (test_op.loose) {
                    try self.testFlag(2, "html_dda");
                    s.branch.?.branch = try self.branch(&.{ 0x0f, 0x85 });
                }
                if (test_op.realm) try self.sameRealm(2, misses);
            },
            .test_value => |kind| {
                if (!loaded) try self.ssaLoad(x);
                try self.ssaPredicate(kind, s.invert, s.branch, s.live_regs);
            },
            .compare => |op| {
                if (s.backing) |slot| {
                    std.debug.assert(op == .lt);
                    try self.emit(&.{ 0x48, 0x3b });
                    try self.stackAddress(5, slot + 8);
                    try self.ssaCondition(2, false, s.branch); // unsigned below
                } else {
                    const lhs = try self.ssaOperand(x, 0);
                    const rhs = try self.ssaOperand(y, 1);
                    try self.ssaCompare(op, lhs, rhs, s.branch);
                }
            },
            .word_test => |op| {
                std.debug.assert(s.mask_exponent == 0);
                const lhs = try self.ssaOperand(x, 0);
                const imm_rhs = if (y == .literal) @import("text.zig").toUint32(y.literal.asNum()) else null;
                const rhs = if (imm_rhs == null and op != .bnot) try self.ssaOperand(y, 1) else 1;
                try self.wordResult(op, lhs, rhs, imm_rhs, true, if (s.before != null) misses else null);
                try self.ssaCondition(4, s.invert, s.branch);
            },
            .arithmetic => |op| {
                const dst: u8 = lowering.assignedRegister(values[s.result], 4) orelse 0;
                if (op.bitwise()) {
                    const lhs = if (s.word_input) null else try self.ssaOperand(x, 0);
                    const imm_rhs = if (y == .literal) @import("text.zig").toUint32(y.literal.asNum()) else null;
                    const rhs = if (imm_rhs == null and op != .bnot) try self.ssaOperand(y, 1) else 1;
                    try self.wordResult(op, lhs, rhs, imm_rhs, false, if (s.before != null) misses else null);
                    try self.wordNumber(op, dst);
                } else {
                    // Scalar SSE overwrites its left operand. Protect a
                    // dying right operand that shares the result slot.
                    const rhs = try self.ssaOperand(y, 1);
                    const out = if (dst == rhs) 0 else dst;
                    try self.ssaFloat(x, out);
                    try self.sse(0xf2, switch (op) {
                        .add => 0x58,
                        .sub => 0x5c,
                        .mul => 0x59,
                        .div => 0x5e,
                        else => unreachable,
                    }, out, rhs);
                    try self.moveFloat(dst, out);
                }
                if (dst != 0) return;
                fp = true;
            },
        }
        if (s.branch == null and s.result != 0) try self.ssaSave(values[s.result].spill, fp);
    }

    pub fn ssaCount(self: *Assembler, offset: u32) !void {
        try self.count(offset);
    }

    pub fn ssaCheckPrimitive(self: *Assembler, nullish: u32) !void {
        // Undo the subtracting guard before testing the primitive.
        if (self.hooks.counters != null) try self.emit(&.{ 0x4c, 0x01, 0xf0 });
        // Unsigned (value - undefined) <= 1 also includes null.
        try self.emit(&.{ 0x49, 0x8d, 0x4d, 2, 0x48, 0x29, 0xc8, 0x48, 0x83, 0xf8, 1 });
        self.patch(try self.branch(&.{ 0x0f, 0x86 }), nullish);
    }

    pub fn ssaPoint(self: *Assembler, point: *const anyopaque) !void {
        try self.emit(&.{ 0x48, 0xbe }); // mov rsi,point
        try self.imm(u64, @intFromPtr(point));
    }

    fn ssaTemps(self: *Assembler, mask: u16, save: bool) !void {
        const bytes = lowering.registers * 8;
        if (save) try self.ssaStack(bytes, true);
        var live = mask;
        while (live != 0) : (live &= live - 1) {
            const i: u32 = @ctz(live);
            try self.stackSlot(if (save) 0x11 else 0x10, @intCast(i), @intCast(4 + i));
        }
        if (!save) try self.ssaStack(bytes, false);
    }

    fn ssaInvoke(self: *Assembler, live: u16, address: usize) !void {
        try self.ssaTemps(live, true);
        try self.emit(&.{ 0x4c, 0x89, 0xe7, 0x48, 0x89, 0xe2 }); // rdi = frame, rdx = rsp
        // The helper's argument already points at the contiguous
        // register and spill area. Save the raw copies below it.
        try self.immRax(address);
        if (self.ssa_pins) try self.ssaPreserveReceivers(true);
        try self.emit(&.{ 0xff, 0xd0 });
        if (self.ssa_pins) try self.ssaPreserveReceivers(false);
    }

    pub fn ssaTailInvoke(self: *Assembler, slots: u16, bytes: u32) !void {
        try self.ssaInvoke(lowering.registerMask(slots), @intFromPtr(&recovery.tailInvoke));
        try self.ssaStack(lowering.registers * 8 + bytes, false);
        try self.emit(&.{ 0x85, 0xc0 });
        try self.jump(&.{ 0x0f, 0x85 }, bc.none);
    }

    pub fn ssaOrdinaryComparator(self: *Assembler) !u32 {
        try self.emit(&.{ 0x41, 0x80 });
        try self.callFrame(7, @offsetOf(@import("vm.zig").Frame, "reusable_comparator"));
        try self.emit(&.{0});
        return self.branch(&.{ 0x0f, 0x84 });
    }

    pub fn ssaComparatorValue(self: *Assembler, n: u8, dst: u16) !void {
        const off = @import("vm.zig").Frame.scratchOffset("field_slots") + @as(u32, n) * 8;
        try self.emit(&.{ 0x49, 0x8b, 0x84, 0x24 });
        try self.imm(u32, off);
        try self.ssaSave(dst, false);
    }

    pub fn ssaCancelComparator(self: *Assembler) !void {
        try self.emit(&.{ 0x41, 0xc6 });
        try self.callFrame(0, @offsetOf(@import("vm.zig").Frame, "reusable_comparator"));
        try self.emit(&.{0});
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
        try self.emit(&.{ 0x4c, 0x89, 0xfa }); // mov rdx,r15
        try self.emit(&.{ 0x48, 0x39, 0x82 });
        try self.imm(u32, location + @offsetOf(Window, "key"));
        miss[0] = try self.branch(&.{ 0x0f, 0x85 });
        try self.emit(&.{ 0x48, 0x2b, 0x8a }); // rcx -= block start
        try self.imm(u32, location + @offsetOf(Window, "start"));
        try self.emit(&.{ 0x48, 0x81, 0xf9 });
        try self.imm(u32, Window.count);
        miss[1] = try self.branch(&.{ 0x0f, 0x83 });
        const units = location + @offsetOf(Window, "units");
        try self.emit(&.{ 0x0f, 0xb7, 0x84, 0x4a }); // movzx eax,word [rdx+2*rcx+units]
        try self.imm(u32, units);
        if (point) {
            try self.emit(&.{ 0x89, 0xc7, 0xc1, 0xef, 10, 0x83, 0xff, 0x36 });
            const single = try self.branch(&.{ 0x0f, 0x85 });
            try self.emit(&.{ 0x0f, 0xb7, 0xbc, 0x4a });
            try self.imm(u32, units + 2);
            try self.emit(&.{ 0x89, 0xfe, 0xc1, 0xee, 10, 0x83, 0xfe, 0x37 });
            const unpaired = try self.branch(&.{ 0x0f, 0x85 });
            try self.emit(&.{ 0xc1, 0xe0, 10, 0x01, 0xf8, 0x2d });
            try self.imm(u32, 0x35fdc00); // (high << 10) + low - bias
            self.patch(single, self.position());
            self.patch(unpaired, self.position());
        }
    }

    // The SSA string and number proofs dominate this read. An unsigned
    // check also routes negative, NaN and overflow indices to the leaf.
    pub fn ssaCharacter(self: *Assembler, recv: recovery.Source, position_arg: recovery.Source, point: bool, leaf_misses: *[3]u32) !void {
        const String = @import("value.zig").String;
        try self.ssaFloat(position_arg, 0);
        try self.ssaLoad(recv);
        try self.untag(0);
        try self.emit(&.{ 0xf2, 0x48, 0x0f, 0x2c, 0xc8 }); // cvttsd2si rcx,xmm0
        try self.emit(&.{ 0x48, 0x8b, 0x90 });
        try self.imm(u32, @offsetOf(String, "length"));
        try self.emit(&.{ 0x48, 0x39, 0xd1 }); // cmp rcx,rdx
        leaf_misses[0] = try self.branch(&.{ 0x0f, 0x83 });
        try self.emit(&.{ 0x48, 0x3b, 0x90 });
        try self.imm(u32, @offsetOf(String, "data") + sliceOffset([]const u8, "len"));
        const wide = try self.branch(&.{ 0x0f, 0x85 });
        try self.emit(&.{ 0x48, 0x8b, 0x80 });
        try self.imm(u32, @offsetOf(String, "data") + sliceOffset([]const u8, "ptr"));
        try self.emit(&.{ 0x0f, 0xb6, 0x04, 0x08 });
        const ascii_done = try self.branch(&.{0xe9});
        self.patch(wide, self.position());
        try self.characterWindow(point, leaf_misses[1..]);
        self.patch(ascii_done, self.position());
        try self.emit(&.{ 0xf2, 0x0f, 0x2a, 0xc0 }); // cvtsi2sd xmm0,eax
    }

    // The caller proved array layout. Only insert into spare, writable
    // storage under a live indexed-prototype protector.
    fn arrayWritable(self: *Assembler, misses: *std.ArrayList(u32)) !void {
        const rt = @import("vm.zig");
        const Resize = @import("jit_indexed.zig").Resize;
        const a = self.allocator;
        try self.emit(&.{ 0x49, 0x8b, 0x8f });
        try self.imm(u32, self.hooks.global.?.realm);
        try self.emit(&.{ 0x48, 0x8b });
        try self.memSlot(1, 1, @offsetOf(rt.Realm, "prototypes") + @as(u32, @backingInt(rt.Proto.array)) * @sizeOf(V));
        try self.emit(&.{ 0x48, 0x39 });
        try self.memSlot(1, 2, @offsetOf(Object, "proto"));
        try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
        try self.emit(&.{ 0x49, 0x8b, 0x87 });
        try self.imm(u32, @offsetOf(rt.Engine, "protectors"));
        try self.emit(&.{0x80});
        try self.memSlot(7, 0, @offsetOf(@import("protectors.zig").State, "no_elements"));
        try self.emit(&.{0});
        try misses.append(a, try self.branch(&.{ 0x0f, 0x84 }));
        try self.emit(&.{ 0x0f, 0xb7 });
        try self.memSlot(1, 2, @offsetOf(Object, "array_flags"));
        try self.emit(&.{ 0x81, 0xe1 });
        try self.imm(u32, Resize.flags_mask);
        try self.emit(&.{ 0x81, 0xf9 }); // cmp ecx, required flags
        try self.imm(u32, Resize.flags_required);
        try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
        try self.writeBarrier(misses);
        try self.testFlag(2, "extensible");
        try misses.append(a, try self.branch(&.{ 0x0f, 0x84 }));
        try self.emit(&.{0x80});
        try self.memSlot(7, 2, Object.elementsOffset());
        try self.emit(&.{@backingInt(Object.Elements.embedded)});
        try misses.append(a, try self.branch(&.{ 0x0f, 0x87 }));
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
        try self.emit(&.{0x8b});
        try self.memSlot(1, 2, Object.lengthOffset());
        try self.emit(&.{ 0x83, 0xf9, 0 -% push_count }); // cmp ecx,-push_count
        try misses.append(a, try self.branch(&.{ 0x0f, 0x83 }));
        try self.emit(&.{ 0x48, 0x39 });
        try self.memSlot(1, 2, items + sliceOffset([]V, "len"));
        try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
        if (push_count > 1) try self.emit(&.{ 0x48, 0x8d, 0x41, push_count - 1 }); // lea rax,[rcx+push_count-1]
        try self.emit(&.{ 0x48, 0x39 });
        try self.memSlot(if (push_count == 1) 1 else 0, 2, Object.items_offset + @offsetOf(std.ArrayList(V), "capacity"));
        try misses.append(a, try self.branch(&.{ 0x0f, 0x86 }));
        try self.ssaLoad(input);
        try self.emit(&.{ 0x48, 0x8b });
        try self.memSlot(7, 2, items + sliceOffset([]V, "ptr"));
        try self.emit(&.{ 0x48, 0x89, 0x04, 0xcf }); // mov [rdi+rcx*8],rax
        for (1..push_count) |k| {
            try self.load(input.input + @as(u32, @intCast(k)));
            try self.emit(&.{ 0x48, 0x89, 0x44, 0xcf, @intCast(k * 8) });
        }
        if (push_count == 1) try self.emit(&.{ 0xff, 0xc1 }) else try self.emit(&.{ 0x83, 0xc1, push_count });
        try self.emit(&.{0x89});
        try self.memSlot(1, 2, Object.lengthOffset());
        try self.emit(&.{ 0x48, 0x89 });
        try self.memSlot(1, 2, items + sliceOffset([]V, "len"));
        try self.emit(&.{ 0xf2, 0x48, 0x0f, 0x2a, 0xc1, 0x66, 0x48, 0x0f, 0x7e, 0xc0 });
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
        try self.emit(&.{ 0x0f, 0xb7 });
        try self.memSlot(1, 2, @offsetOf(Object, "array_flags"));
        try self.emit(&.{ 0x81, 0xe1 });
        try self.imm(u32, Resize.flags_mask);
        try self.emit(&.{ 0x81, 0xf9 });
        try self.imm(u32, Resize.flags_required);
        try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
        try self.emit(&.{0x8b});
        try self.memSlot(1, 2, Object.lengthOffset());
        try self.emit(&.{ 0x48, 0x39 });
        try self.memSlot(1, 2, items + sliceOffset([]V, "len"));
        try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
        try self.emit(&.{ 0x85, 0xc9 }); // test ecx,ecx
        const exhausted = try self.branch(&.{ 0x0f, 0x84 });
        try self.emit(&.{ 0xff, 0xc9, 0x48, 0x8b }); // dec ecx; mov rdi,items.ptr
        try self.memSlot(7, 2, items + sliceOffset([]V, "ptr"));
        try self.emit(&.{ 0x48, 0x8b, 0x04, 0xcf }); // mov rax,[rdi+rcx*8]
        try self.emit(&.{ 0x49, 0x8d, 0x7d, 4, 0x48, 0x39, 0xf8 }); // cmp rax,hole
        try misses.append(a, try self.branch(&.{ 0x0f, 0x84 }));
        try self.emit(&.{0x89});
        try self.memSlot(1, 2, Object.lengthOffset());
        try self.emit(&.{ 0x48, 0x89 });
        try self.memSlot(1, 2, items + sliceOffset([]V, "len"));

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
        try self.untag(0);
        try self.emit(&.{0x8b});
        try self.memSlot(1, 0, Object.lengthOffset());
        try self.emit(&.{ 0xff, 0xc9, 0x89 }); // dec ecx and store the new length
        try self.memSlot(1, 0, Object.lengthOffset());
        try self.emit(&.{ 0x48, 0x89 });
        try self.memSlot(1, 0, items + sliceOffset([]V, "len"));
    }

    pub fn ssaReturnPrivate(self: *Assembler, slot: *V) !void {
        try self.emit(&.{ 0x48, 0xa3 }); // movabs [spare],rax
        try self.imm(u64, @intFromPtr(slot));
    }

    const constructs = @import("jit_construct.zig");

    // RSI points to the cached constructor plan. A guarded address
    // belongs to a live owner only after its nonzero revision matches.
    fn cacheLoad(self: *Assembler, reg: u8, offset: u32) !void {
        try self.emit(&.{ 0x48, 0x8b });
        try self.memSlot(reg, 6, offset);
    }

    fn missIf(self: *Assembler, local: *std.ArrayList(u32), cc: u8) !void {
        try local.append(self.allocator, try self.branch(&.{ 0x0f, cc }));
    }

    fn guardRevision(self: *Assembler, base: u8, offset: u32, local: *std.ArrayList(u32)) !void {
        const rev = @offsetOf(Object, "header") + @offsetOf(@import("value.zig").Header, "revision");
        try self.emit(&.{0x8b});
        try self.memSlot(1, base, rev);
        try self.emit(&.{0x3b});
        try self.memSlot(1, 6, offset);
        try self.missIf(local, 0x85);
    }

    pub noinline fn pendingCollection(self: *Assembler, local: *std.ArrayList(u32)) !void {
        const vm = @import("vm.zig").Engine;
        const heap = memory_layout.Heap;
        inline for (.{ "gc_requested", "scratch_used" }) |flag| {
            try self.emit(&.{ 0x41, 0x80, 0xbf });
            try self.imm(u32, @offsetOf(vm, flag));
            try self.imm(u8, 0);
            try self.missIf(local, 0x85);
        }
        try self.emit(&.{ 0x49, 0x83, 0xbf });
        try self.imm(u32, @offsetOf(vm, "heap") + @offsetOf(heap, "budget"));
        try self.imm(u8, 0);
        try self.missIf(local, 0x85);
        inline for (.{ "external_since_gc", "live" }, .{ "byte_threshold", "threshold" }) |what, limit| {
            try self.emit(&.{ 0x49, 0x8b, 0x8f });
            try self.imm(u32, @offsetOf(vm, "heap") + @offsetOf(heap, what));
            try self.emit(&.{ 0x49, 0x3b, 0x8f });
            try self.imm(u32, @offsetOf(vm, "heap") + @offsetOf(heap, limit));
            try self.missIf(local, 0x83);
        }
    }

    // This leaf receives the tagged constructor in RAX. The SSA target
    // guard has already verified the active realm and reserved call depth.
    // On success RAX and RDX hold the tagged prototype. Carry transfers
    // the caller to the ordinary helper to refresh missing feedback.
    noinline fn checkPrototype(self: *Assembler, forwarded: bool) !void {
        var failures: std.ArrayList(u32) = .empty;
        defer failures.deinit(self.allocator);
        const local = &failures;
        try self.untag(0);
        try self.pendingCollection(local);
        try self.emit(&.{0x80});
        try self.memSlot(7, 6, @offsetOf(constructs.Program, "pair"));
        try self.imm(u8, 0);
        try self.missIf(local, 0x84);
        try self.emit(&.{ 0x48, 0x83 });
        try self.memSlot(7, 0, Object.items_offset + @offsetOf(std.ArrayList(V), "items") + sliceOffset([]V, "len"));
        try self.imm(u8, 0);
        try self.missIf(local, 0x85);
        try self.guardRevision(0, @offsetOf(constructs.Program, "prototype") + @offsetOf(constructs.Slot, "revision"), local);
        try self.cacheLoad(1, @offsetOf(constructs.Program, "prototype") + @offsetOf(constructs.Slot, "address"));
        try self.emit(&.{ 0x48, 0x8b, 0x01, 0x48, 0x89, 0xc2 });
        try self.objectResult(local);
        try self.guardRevision(0, @offsetOf(constructs.Program, "revisions"), local);
        try self.emit(&.{ 0x48, 0x8b });
        try self.memSlot(0, 0, @offsetOf(Object, "proto"));
        try self.untag(0);
        try self.guardRevision(0, @offsetOf(constructs.Program, "revisions") + 4, local);
        if (forwarded) {
            const disp = self.forwarded_offset;
            try self.cacheLoad(1, disp + @offsetOf(constructs.Forward, "method") + @offsetOf(constructs.Slot, "address"));
            try self.emit(&.{ 0x48, 0x8b, 0x01 });
            try self.objectResult(local);
            try self.guardRevision(0, disp + @offsetOf(constructs.Forward, "method_revision"), local);
            try self.cacheLoad(1, disp + @offsetOf(constructs.Forward, "code"));
            try self.emit(&.{ 0xf6, 0x81 });
            try self.imm(u32, @offsetOf(bc.Code, "tiering"));
            comptime std.debug.assert(@backingInt(@as(@FieldType(bc.TierState, "request"), .normal)) == 0);
            try self.imm(u8, std.math.maxInt(@Int(.unsigned, @bitSizeOf(@FieldType(bc.TierState, "request")))) << @bitOffsetOf(bc.TierState, "request"));
            try self.missIf(local, 0x85);
            try self.emit(&.{ 0x49, 0x8b, 0x87 });
            try self.imm(u32, @offsetOf(@import("vm.zig").Engine, "protectors"));
            try self.emit(&.{0x80});
            try self.memSlot(7, 0, @offsetOf(@import("protectors.zig").State, "function_apply"));
            try self.imm(u8, 0);
            try self.missIf(local, 0x84);
        }

        try self.emit(&.{ 0x48, 0x89, 0xd0, 0xf8, 0xc3 }); // mov rax,rdx, clc, ret
        for (failures.items) |at| self.patch(at, self.position());
        try self.emit(&.{ 0xf9, 0xc3 });
    }

    fn checkConstructor(self: *Assembler, value: recovery.Source, p: *const constructs.Program, expected: u32, tail: u32, local: *std.ArrayList(u32)) !void {
        try self.ssaLoad(value);
        try self.ssaPoint(p);
        const i = @intFromBool(p.forwarded != null);
        if (p.forwarded) |*forward| self.forwarded_offset = @intCast(@intFromPtr(forward) - @intFromPtr(p));
        try self.emit(&.{0xe8});
        const at = self.position();
        try self.imm(u32, self.proofs[i]);
        self.proofs[i] = at;
        try self.missIf(local, 0x82);
        if (tail != 0) {
            try self.emit(&.{ 0x48, 0xb9 });
            try self.imm(u64, (@as(u64, tail) << 32) | expected);
            try self.emit(&.{ 0x48, 0x3b });
            try self.memSlot(1, 6, @offsetOf(constructs.Program, "revisions"));
            try self.missIf(local, 0x85);
        } else if (expected != 0) {
            try self.emit(&.{0x81});
            try self.memSlot(7, 6, @offsetOf(constructs.Program, "revisions"));
            try self.imm(u32, expected);
            try self.missIf(local, 0x85);
        }
    }
    // The equivalent Zig helper records these events independent
    // of the optional inline counters. Update only after all checks.
    fn countInstance(self: *Assembler, p: *const constructs.Program) !void {
        const Stats = @import("vm.zig").Stats;
        try self.emit(&.{ 0x49, 0xff, 0x87 });
        try self.counterOffset(@offsetOf(Stats, "constructor_hits"));
        if (p.forwarded != null) {
            try self.emit(&.{ 0x49, 0xff, 0x87 });
            try self.counterOffset(@offsetOf(Stats, "forwarded_constructors"));
        }
    }

    pub fn ssaVirtual(self: *Assembler, live: u16, site: *constructs.Inline, check: ?*constructs.Inline.CheckDiscard, address: usize, misses: *std.ArrayList(u32)) !void {
        const plan = if (check) |task_check| @intFromPtr(task_check) else @intFromPtr(site);
        if (self.hooks.counters == null or site.prior_result != null or self.hooks.tier_controls)
            return self.ssaLeaf(live, plan, address, misses);
        var local: std.ArrayList(u32) = .empty;
        defer local.deinit(self.allocator);
        const links = if (check) |task_check| task_check.links else [2]u32{ site.expected_revision, 0 };
        const nested = site.parents.len != 0;
        try self.checkConstructor(site.callee, &site.program.instance, if (nested) 0 else links[0], if (nested) 0 else links[1], &local);
        if (nested) {
            std.debug.assert(check != null and site.parents.len == 1);
            try self.checkConstructor(site.parents[0].callee, &site.parents[0].program, links[0], links[1], &local);
        }
        if (check != null or address == @intFromPtr(&constructs.Inline.validate)) {
            try self.countInstance(&site.program.instance);
            if (nested) try self.countInstance(&site.parents[0].program);
        }
        const end = try self.branch(&.{0xe9});
        for (local.items) |at| self.patch(at, self.position());
        try self.ssaLeaf(live, plan, address, misses);
        self.patch(end, self.position());
    }

    const record_vm = @import("vm.zig");
    const RecordHeap = memory_layout.Heap;
    const RecordEngine = record_vm.Engine;
    const RecordLayout = @import("shapes.zig").Layout;

    fn vmPlace(self: *Assembler, op: []const u8, comptime name: []const u8) !void {
        try self.emit(op);
        try self.imm(u32, @offsetOf(RecordEngine, name));
    }

    fn heapPlace(self: *Assembler, op: []const u8, comptime name: []const u8) !void {
        try self.emit(op);
        try self.imm(u32, @offsetOf(RecordEngine, "heap") + @offsetOf(RecordHeap, name));
    }

    // RDX = tagged prototype, RSI = instance plan. Return RAX = receiver
    // with CF clear. Bail out before taking storage on all cold paths.
    noinline fn allocateRecord(self: *Assembler) !void {
        var failures: std.ArrayList(u32) = .empty;
        defer failures.deinit(self.allocator);
        const fail = &failures;
        // Only an earlier construction can leave a pending poll.
        // A fresh prototype check has just tested the same conditions,
        // with no intervening allocation or runtime call.
        if (self.records[0] != 0) {
            self.bindChain(self.records[0]);
            try self.pendingCollection(fail);
        }
        self.bindChain(self.records[1]);
        // Keep layout feedback changes, heap pressure and budgets on the
        // normal path.
        try self.emit(&.{0x80});
        try self.memSlot(7, 6, @offsetOf(constructs.Program, "inline_record"));
        try self.imm(u8, 0);
        try self.missIf(fail, 0x84);
        try self.cacheLoad(1, @offsetOf(constructs.Program, "layout"));
        try self.emit(&.{ 0x48, 0x83 });
        try self.memSlot(7, 1, @offsetOf(RecordLayout, "wider"));
        try self.imm(u8, 0);
        try self.missIf(fail, 0x85);
        try self.vmPlace(&.{ 0x49, 0x8b, 0xbf }, "realm");
        try self.heapPlace(&.{ 0x49, 0x3b, 0xbf }, "realm");
        try self.missIf(fail, 0x85);
        try self.emit(&.{ 0x48, 0x3b });
        try self.memSlot(2, 7, @offsetOf(record_vm.Realm, "prototypes") + @as(u32, @backingInt(record_vm.Proto.object)) * @sizeOf(V));
        try self.missIf(fail, 0x84);

        try self.cacheLoad(6, @offsetOf(constructs.Program, "layout"));
        try self.placeRecord(.record, fail);
        for (failures.items) |at| self.resolveCall(at);
        try self.emit(&.{ 0xf9, 0xc3 });
    }

    // Both literal and constructor fast paths reserve an interior
    // slot. RDI, RDX and RSI still hold the realm, prototype and
    // layout. A miss leaves the heap untouched.
    fn takeSlot(self: *Assembler, comptime kind: []const u8, fail: *std.ArrayList(u32)) !void {
        const pool = @FieldType(RecordHeap, kind);
        try self.heapPlace(&.{ 0x49, 0x8b, 0x87 }, "live");
        const members = @offsetOf(RecordEngine, "heap") + @offsetOf(RecordHeap, "members");
        try self.emit(&.{ 0x49, 0x3b, 0x87 });
        try self.imm(u32, members + sliceOffset(@FieldType(RecordHeap, "members"), "len"));
        try self.missIf(fail, 0x83);
        // Leave the first and final slot in a page to the normal allocator
        // so the available and spare page lists never need a native edit.
        try self.emit(&.{ 0x4d, 0x8b, 0x87 });
        try self.imm(u32, @offsetOf(RecordEngine, "heap") + @offsetOf(RecordHeap, kind) + @offsetOf(pool, "available"));
        try self.emit(&.{ 0x4d, 0x85, 0xc0 });
        try self.missIf(fail, 0x84);
        try self.emit(&.{ 0x49, 0x8b });
        try self.memSlot(1, 0, pool.pageField("used"));
        try self.emit(&.{ 0x48, 0xff, 0xc9, 0x48, 0x81, 0xf9 });
        try self.imm(u32, pool.slots_per_page - 2);
        try self.missIf(fail, 0x83);
        try self.emit(&.{ 0x49, 0xff });
        try self.memSlot(0, 0, pool.pageField("used"));
        try self.emit(&.{ 0x49, 0x8b });
        try self.memSlot(0, 0, pool.pageField("free"));
        try self.emit(&.{ 0x48, 0x85, 0xc0 });
        const bump = try self.branch(&.{ 0x0f, 0x84 });
        try self.emit(&.{ 0x48, 0x8b, 0x08, 0x49, 0x89 });
        try self.memSlot(1, 0, pool.pageField("free"));
        try self.emit(&.{ 0x49, 0xff });
        try self.memSlot(1, 0, pool.pageField("holes")); // decq [r8+holes]
        const taken = try self.branch(&.{0xe9});
        self.resolveCall(bump);
        // No free slots to recycle. RCX still holds used - 1 from
        // the page boundary check. The old count is the next index.
        try self.emit(&.{ 0x48, 0x8d, 0x41, 0x01 }); // lea rax,[rcx+1]
        try self.emit(&.{ 0x48, 0x69, 0xc0 });
        try self.imm(u32, pool.slot_bytes);
        try self.emit(&.{ 0x4c, 0x01, 0xc0 });
        self.resolveCall(taken);
    }

    fn publishSlot(self: *Assembler) !void {
        const members = @offsetOf(RecordEngine, "heap") + @offsetOf(RecordHeap, "members");
        try self.emit(&.{ 0x49, 0x8b, 0xbf });
        try self.imm(u32, members + sliceOffset(@FieldType(RecordHeap, "members"), "ptr"));
        try self.heapPlace(&.{ 0x49, 0x8b, 0x8f }, "live");
        try self.emit(&.{ 0x48, 0x89, 0x04, 0xcf });
        try self.heapPlace(&.{ 0x49, 0xff, 0x87 }, "live");
        try self.emit(&.{ 0x41, 0xc6, 0x84, 0x24 });
        try self.imm(u32, @offsetOf(record_vm.Frame, "needs_poll"));
        try self.imm(u8, 1);
        try self.emit(&.{ 0xf8, 0xc3 });
    }

    const Fresh = @import("jit_literal.zig").Fresh;

    // RSI holds the operand and RDX the prototype of a receiver. Return
    // RAX with CF clear. No pool state changes on a miss.
    fn allocateFresh(self: *Assembler, comptime kind: Fresh) !void {
        var failures: std.ArrayList(u32) = .empty;
        defer failures.deinit(self.allocator);
        self.bindChain(self.fresh[@backingInt(kind)]);
        try self.heapPlace(&.{ 0x49, 0x83, 0xbf }, "budget");
        try self.imm(u8, 0);
        try self.missIf(&failures, 0x85);
        if (kind == .record or kind == .pair) {
            try self.emit(&.{ 0x48, 0x83 }); // cmp qword [rsi+wider],0
            try self.memSlot(7, 6, @offsetOf(RecordLayout, "wider"));
            try self.imm(u8, 0);
            try self.missIf(&failures, 0x85);
        }
        try self.vmPlace(&.{ 0x49, 0x8b, 0xbf }, "realm");
        try self.heapPlace(&.{ 0x49, 0x3b, 0xbf }, "realm");
        try self.missIf(&failures, 0x85);
        if (kind != .receiver) {
            const proto: record_vm.Proto = if (kind == .array) .array else .object;
            try self.emit(&.{ 0x48, 0x8b });
            try self.memSlot(2, 7, @offsetOf(record_vm.Realm, "prototypes") + @as(u32, @backingInt(proto)) * @sizeOf(V));
        }
        try self.placeRecord(kind, &failures);
        for (failures.items) |at| self.resolveCall(at);
        try self.emit(&.{ 0xf9, 0xc3 });
    }

    /// RDI holds a fresh allocation while its fields are stored.
    pub fn freshSlot(self: *Assembler, kind: Fresh, misses: *std.ArrayList(u32)) !void {
        try self.emit(&.{0xe8});
        const at = self.position();
        const chain = &self.fresh[@backingInt(kind)];
        try self.imm(u32, chain.*);
        chain.* = at;
        try self.missIf(misses, 0x82);
        try self.emit(&.{ 0x48, 0x89, 0xc7 }); // mov rdi,rax
    }
    pub fn freshPoint(self: *Assembler, point: *const anyopaque) !void {
        try self.ssaPoint(point);
    }
    pub fn freshCount(self: *Assembler, count_: u32) !void {
        try self.emit(&.{0xbe}); // mov esi,count
        try self.imm(u32, count_);
    }
    pub fn freshLayout(self: *Assembler, current: *const ?*RecordLayout, misses: *std.ArrayList(u32)) !void {
        try self.immRax(@intFromPtr(current));
        try self.emit(&.{ 0x48, 0x39, 0x30 }); // cmp [rax],rsi
        try self.missIf(misses, 0x85);
    }
    pub fn freshFlag(self: *Assembler, flag: *const bool, misses: *std.ArrayList(u32)) !void {
        try self.immRax(@intFromPtr(flag));
        try self.emit(&.{ 0x80, 0x38, 0 }); // cmp byte [rax],0
        try self.missIf(misses, 0x85);
    }
    pub fn freshUndefined(self: *Assembler, source: recovery.Source, misses: *std.ArrayList(u32)) !void {
        try self.ssaLoad(source);
        try self.emit(&.{ 0x49, 0x8d, 0x4d, V.undef.bits - V.no.bits, 0x48, 0x39, 0xc8 });
        try self.missIf(misses, 0x85);
    }
    pub fn freshNumber(self: *Assembler, source: recovery.Source, small: bool, misses: *std.ArrayList(u32)) !void {
        try self.ssaLoad(source);
        try self.guardInput(if (small) .small else .number, misses);
    }
    pub fn freshField(self: *Assembler, base: u32, i: usize, source: recovery.Source) !void {
        try self.ssaLoad(source);
        try self.emit(&.{ 0x48, 0x89 });
        try self.memSlot(0, 7, base + @as(u32, @intCast(i)) * @sizeOf(V));
    }
    pub fn freshValue(self: *Assembler) !void {
        try self.emit(&.{ 0x48, 0x89, 0xf8, 0x4c, 0x09, 0xf0 }); // mov rax,rdi; or rax,r14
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
        try self.untag(0);
        try self.emit(&.{ 0x48, 0x83 });
        try self.memSlot(7, 0, Object.items_offset + @offsetOf(std.ArrayList(V), "items") + sliceOffset([]V, "len"));
        try self.imm(u8, 0);
        try self.missIf(&local, 0x85);
        try self.emit(&.{0x83}); // An unstamped slot proves nothing.
        try self.memSlot(7, 6, slot + @offsetOf(constructs.Slot, "revision"));
        try self.imm(u8, 0);
        try self.missIf(&local, 0x84);
        try self.guardRevision(0, slot + @offsetOf(constructs.Slot, "revision"), &local);
        try self.cacheLoad(1, slot + @offsetOf(constructs.Slot, "address"));
        try self.emit(&.{ 0x48, 0x8b, 0x01, 0x48, 0x89, 0xc2 }); // rax = rdx = prototype
        try self.objectResult(&local);
        try self.freshPoint(&table.?.root);
        try self.freshSlot(.receiver, &local);
        try self.freshValue();
        const end = try self.branch(&.{0xe9});
        for (local.items) |at| self.resolveCall(at);
        try self.ssaLeaf(live, @intFromPtr(plan), address, misses);
        self.resolveCall(end);
    }

    fn placeRecord(self: *Assembler, comptime kind: Fresh, fail: *std.ArrayList(u32)) !void {
        try self.takeSlot(comptime kind.pool(), fail);
        const model = kind.model();
        const h = @offsetOf(Object, "header");
        const a = @offsetOf(Object, "array_flags");
        comptime {
            std.debug.assert(h == 0 and @sizeOf(@import("value.zig").Header) == 8);
            std.debug.assert(@offsetOf(Object, "flags") == a + 2 and @offsetOf(Object, "data") == a + 3);
        }
        try self.emit(&.{ 0x48, 0xb9 });
        try self.emit(std.mem.asBytes(&model.header));
        try self.emit(&.{ 0x48, 0x89, 0x08 });
        try self.emit(&.{ 0x48, 0x89 });
        try self.memSlot(7, 0, @offsetOf(Object, "realm"));
        try self.emit(&.{ 0x48, 0x89 });
        try self.memSlot(2, 0, @offsetOf(Object, "proto"));
        const layout_at = @offsetOf(Object, "props") + @offsetOf(memory_layout.Properties, "layout");
        const storage_at = @offsetOf(Object, "props") + @offsetOf(memory_layout.Properties, "storage");
        if (kind == .array) {
            // RSI is the length. All elements fit in the object.
            const list = Object.items_offset + @offsetOf(std.ArrayList(V), "items");
            try self.heapPlace(&.{ 0x49, 0x8b, 0x8f }, "shapes_table");
            try self.emit(&.{ 0x48, 0x81, 0xc1 });
            try self.imm(u32, @offsetOf(@import("shapes.zig").Table, "array_root"));
            try self.emit(&.{ 0x48, 0x89 });
            try self.memSlot(1, 0, layout_at);
            try self.emit(&.{ 0x48, 0x8d });
            try self.memSlot(2, 0, Object.local_offset);
            inline for (.{ storage_at, list + sliceOffset([]V, "ptr") }) |at| {
                try self.emit(&.{ 0x48, 0x89 });
                try self.memSlot(2, 0, at);
            }
            try self.emit(&.{ 0x48, 0x89 });
            try self.memSlot(6, 0, list + sliceOffset([]V, "len"));
            try self.emit(&.{0x89});
            try self.memSlot(6, 0, Object.lengthOffset());
            try self.emit(&.{ 0x48, 0xc7 });
            try self.memSlot(0, 0, Object.items_offset + @offsetOf(std.ArrayList(V), "capacity"));
            try self.imm(u32, @import("shapes.zig").inline_count);
            if (comptime Fresh.listLock()) |lock| {
                try self.emit(&.{ 0x48, 0xc7 });
                try self.memSlot(0, 0, lock);
                try self.imm(u32, 0);
            }
            try self.emit(&.{0xc6});
            try self.memSlot(0, 0, Object.elementsOffset());
            try self.imm(u8, @backingInt(model.data.array.elements));
            try self.emit(&.{0xc7});
            try self.memSlot(0, 0, @offsetOf(Object, "shape"));
            try self.imm(u32, @import("shapes.zig").array);
        } else if (comptime kind.deferred()) {
            try self.emit(&.{ 0x48, 0xc7 });
            try self.memSlot(0, 0, layout_at);
            try self.imm(u32, 0);
            try self.emit(&.{ 0x48, 0x89 });
            try self.memSlot(6, 0, storage_at);
            try self.emit(&.{0xc7});
            try self.memSlot(0, 0, @offsetOf(Object, "shape"));
            try self.imm(u32, model.shape);
        } else {
            try self.emit(&.{ 0x48, 0x89, 0xf1 }); // mov rcx,rsi
            try self.emit(&.{ 0x48, 0x89 });
            try self.memSlot(1, 0, @offsetOf(Object, "props") + @offsetOf(memory_layout.Properties, "layout"));
            try self.emit(&.{ 0x48, 0x8d });
            try self.memSlot(2, 0, Object.payloadOffset(.ordinary));
            try self.emit(&.{ 0x48, 0x89 });
            try self.memSlot(2, 0, @offsetOf(Object, "props") + @offsetOf(memory_layout.Properties, "storage"));
            try self.emit(&.{0x8b});
            try self.memSlot(1, 1, @offsetOf(RecordLayout, "id"));
            try self.emit(&.{0x89});
            try self.memSlot(1, 0, @offsetOf(Object, "shape"));
        }
        try self.emit(&.{0xc7});
        try self.memSlot(0, 0, a);
        try self.emit(std.mem.asBytes(&model)[a .. a + 4]);
        try self.publishSlot();
    }

    // Keep the bump allocation, index insertion and field stores in one
    // region. After taking a slot no guard, call or collection may
    // intervene before the last field has been initialized.
    pub fn ssaRecord(self: *Assembler, live: u16, plan: *constructs.Inline, address: usize, misses: *std.ArrayList(u32)) !void {
        if (self.hooks.counters == null or self.hooks.tier_controls or plan.program != .instance or
            plan.parents.len != 0 or plan.literal != null or plan.program.instance.sparse or
            plan.program.instance.count < 2 or plan.program.instance.count > @import("shapes.zig").record_capacity)
            return self.ssaLeaf(live, @intFromPtr(plan), address, misses);
        const p = &plan.program.instance;
        var local: std.ArrayList(u32) = .empty;
        defer local.deinit(self.allocator);
        if (plan.prior_result) |prior| {
            try self.ssaLoad(prior);
            if (!plan.prior_is_prototype) {
                try self.untag(0);
                try self.emit(&.{ 0x48, 0x8b });
                try self.memSlot(0, 0, @offsetOf(Object, "proto"));
            }
            try self.ssaPoint(p);
        } else try self.checkConstructor(plan.callee, p, 0, 0, &local);
        try self.emit(&.{ 0x48, 0x89, 0xc2, 0xe8 });
        const at = self.position();
        const chain = @intFromBool(plan.prior_result == null);
        try self.imm(u32, self.records[chain]);
        self.records[chain] = at;
        try self.missIf(&local, 0x82);
        try self.emit(&.{ 0x48, 0x89, 0xc7 });
        for (0..p.count) |i| {
            const source = plan.fields.at(i);
            const off = Object.payloadOffset(.ordinary) + @as(u32, @intCast(i)) * 8;
            if (source == .spill and source.spill < lowering.registers)
                try self.fieldRegister(@intCast(source.spill), 7, off, true)
            else {
                try self.ssaLoad(source);
                try self.emit(&.{ 0x48, 0x89 });
                try self.memSlot(0, 7, off);
            }
        }
        try self.immRax((@as(u64, @backingInt(@import("value.zig").Tag.object)) << 48));
        try self.emit(&.{ 0x48, 0x09, 0xf8 });
        try self.countInstance(p);
        const end = try self.branch(&.{0xe9});
        for (local.items) |fix| self.resolveCall(fix);
        try self.ssaLeaf(live, @intFromPtr(plan), address, misses);
        self.resolveCall(end);
    }
    pub fn ssaLeaf(self: *Assembler, live: u16, plan: usize, address: usize, misses: *std.ArrayList(u32)) !void {
        try self.emit(&.{ 0x48, 0xbe }); // mov rsi,plan
        try self.imm(u64, plan);
        try self.ssaInvoke(live, address);
        try self.ssaTemps(live, false);
        try self.emit(&.{ 0x49, 0x8d, 0x4d, 4, 0x48, 0x39, 0xc8 }); // cmp rax,empty
        try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x84 }));
    }

    pub fn accessor(self: *Assembler, ins: bc.Inst, pc: Index, plan: *const @import("jit_accessor.zig").Plan) !void {
        const a = self.allocator;
        var misses: std.ArrayList(u32) = .empty;
        var checks: [4]u32 = undefined;
        const n = try self.planGuards(ins, true, &checks);
        try misses.appendSlice(a, checks[0..n]);
        try self.guardInlineDepth(plan.frames, &misses);
        try self.sameRealm(0, &misses);
        try self.load(plan.receiver);
        var saved = false;
        for (plan.steps[0..plan.len]) |step| {
            // rdx remains the live receiver across a method identity check.
            if (!saved) {
                try self.objectResult(&misses);
                try self.emit(&.{ 0x48, 0x89, 0xc2 }); // mov rdx,rax
            }
            if (step.source != .inherited) {
                try self.emit(&.{0x81});
                try self.memSlot(7, 2, @offsetOf(Object, "shape"));
                try self.imm(u32, if (step.source == .field) step.source.field.shape else @import("shapes.zig").array);
                try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
            }
            switch (step.source) {
                .field => |entry| {
                    const direct = entry.embedded();
                    if (direct == null) {
                        try self.emit(&.{ 0x48, 0x8b });
                        try self.memSlot(7, 2, Object.values_offset);
                    }
                    try self.emit(&.{ 0x48, 0x8b });
                    try self.memSlot(0, if (direct != null) 2 else 7, direct orelse entry.offset);
                },
                .inherited => |path| {
                    try self.sameRealm(2, &misses);
                    try self.pathEntry(null, path, &misses);
                },
                .length => {
                    try self.emit(&.{0x8b});
                    try self.memSlot(0, 2, Object.lengthOffset());
                    try self.emit(&.{ 0xf2, 0x48, 0x0f, 0x2a, 0xc0, 0x66, 0x48, 0x0f, 0x7e, 0xc0 });
                },
                .element => |key| {
                    const items = Object.items_offset + @offsetOf(std.ArrayList(V), "items");
                    if (key.reg == bc.none) {
                        try self.emit(&.{0xb9}); // mov ecx,immediate
                        try self.imm(u32, key.fixed);
                    } else {
                        try misses.append(a, try self.guard(key.reg));
                        try self.xmmMemory(0x10, 0, key.reg);
                        try self.emit(&.{ 0xf2, 0x48, 0x0f, 0x2c, 0xc8 });
                        try self.emit(&.{ 0xf2, 0x48, 0x0f, 0x2a, 0xc9, 0x66, 0x0f, 0x2e, 0xc1 });
                        try misses.append(a, try self.branch(&.{ 0x0f, 0x85 })); // fractional
                    }
                    if (key.from_end) {
                        try self.emit(&.{0x8b});
                        try self.memSlot(0, 2, Object.lengthOffset());
                        try self.emit(&.{ 0x48, 0x29, 0xc8, 0x48, 0x89, 0xc1 }); // rcx = length - index
                    }
                    try self.emit(&.{ 0x48, 0x3b });
                    try self.memSlot(1, 2, items + sliceOffset([]V, "len"));
                    try misses.append(a, try self.branch(&.{ 0x0f, 0x83 })); // also rejects NaN's INT64_MIN
                    try self.emit(&.{ 0x48, 0x8b });
                    try self.memSlot(7, 2, items + sliceOffset([]V, "ptr"));
                    try self.emit(&.{ 0x48, 0x8b, 0x04, 0xcf }); // mov rax,[rdi+rcx*8]
                    try self.emit(&.{ 0x49, 0x8d, 0x4d, 4, 0x48, 0x39, 0xc8 });
                    try misses.append(a, try self.branch(&.{ 0x0f, 0x84 })); // hole or accessor
                },
            }
            saved = step.invoke != null;
            if (step.invoke) |code| {
                try self.guardInlineTarget(code, &misses);
            }
        }
        try self.store(ins.a);
        try self.count(self.hooks.accessor_hits.?);
        try self.nestedHits(plan.frames, plan.tails);
        for (plan.steps[0..plan.len]) |s| try self.count(if (s.source == .element) self.hooks.element_hits_offset.? else self.hooks.property_hits_offset.?);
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
            try self.sameRealm(0, &misses);
            try self.primitiveValue(&w.cache, &stale);
            try misses.append(a, stale[0].?);
            try self.objectResult(&misses);
            try self.emit(&.{ 0x81, 0xb8 });
            try self.imm(u32, @offsetOf(Object, "header") + @offsetOf(@import("value.zig").Header, "revision"));
            try self.imm(u32, ins.builtinCall().revision);
            try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
        }
        if (wrapper != null and wrapper.?.text != null) {
            const options = wrapper.?.layouts();
            var done: [bc.PropertyCache.ways]u32 = undefined;
            try self.load(ins.c);
            try self.objectResult(&misses);
            for (options.items[0..options.len], 0..) |pair, i| {
                const field = pair.text;
                try self.emit(&.{0x81});
                try self.memSlot(7, 0, @offsetOf(Object, "shape"));
                try self.imm(u32, field.shape);
                const next = try self.branch(&.{ 0x0f, 0x85 });
                const base: u8 = if (field.embedded() == null) 7 else 0;
                if (base == 7) {
                    try self.emit(&.{ 0x48, 0x8b });
                    try self.memSlot(7, 0, Object.values_offset);
                }
                if (pair.position) |pos| {
                    try self.emit(&.{ 0x48, 0x8b });
                    try self.memSlot(2, base, pos.embedded() orelse pos.offset);
                    try self.emit(&.{ 0x66, 0x48, 0x0f, 0x6e, 0xc2 }); // movq xmm0,rdx
                    try self.emit(&.{ 0x48, 0xc1, 0xea, 48, 0x81, 0xfa });
                    try self.imm(u32, @intCast(V.boundary >> 48));
                    try misses.append(a, try self.branch(&.{ 0x0f, 0x83 }));
                }
                try self.emit(&.{ 0x48, 0x8b });
                try self.memSlot(0, base, field.embedded() orelse field.offset);
                if (i + 1 < options.len) {
                    done[i] = try self.branch(&.{0xe9});
                    self.patch(next, self.position());
                } else try misses.append(a, next);
            }
            for (done[0 .. options.len - 1]) |at| self.patch(at, self.position());
            try self.emit(&.{ 0x48, 0x89, 0xc1, 0x48, 0xc1, 0xe9, 48, 0x81, 0xf9 });
            try self.imm(u32, @backingInt(Tag.string));
            try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
        } else {
            try self.emit(&.{ 0x66, 0x81 });
            try self.frameSlot(7, ins.c, 6);
            try self.imm(u16, @backingInt(Tag.string));
            try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
            try self.load(ins.c);
        }
        try self.untag(0);
        try self.emit(&.{ 0x48, 0x8b, 0x90 });
        try self.imm(u32, @offsetOf(String, "length"));
        const fixed = if (wrapper) |w| w.fixed else null;
        if (ins.e == 0) try self.emit(&.{ 0x31, 0xc9 }) else if (fixed) |pos| {
            try self.emit(&.{ 0x48, 0xc7, 0xc1 }); // mov rcx,sign_extended_imm32
            try self.imm(i32, pos);
        } else {
            if (wrapper == null or wrapper.?.position == null) {
                try misses.append(a, try self.guard(ins.d));
                try self.xmmMemory(0x10, 0, ins.d);
            }
            try self.emit(&.{ 0xf2, 0x48, 0x0f, 0x2c, 0xc8 }); // cvttsd2si rcx,xmm0
            if (wrapper != null and wrapper.?.integerIndex()) {
                try self.emit(&.{ 0xf2, 0x48, 0x0f, 0x2a, 0xc9 }); // cvtsi2sd xmm1,rcx
                try self.emit(&.{ 0x66, 0x0f, 0x2e, 0xc1 });
                fractional = try self.branch(&.{ 0x0f, 0x85 });
            }
        }
        if (ins.builtinCall().intrinsic == .at and ins.e != 0) {
            try self.emit(&.{ 0x48, 0x85, 0xc9 }); // test rcx,rcx
            const positive = try self.branch(&.{ 0x0f, 0x89 });
            try self.emit(&.{ 0x48, 0x01, 0xd1 }); // add rcx,rdx
            self.patch(positive, self.position());
        }
        try self.emit(&.{ 0x48, 0x39, 0xd1 }); // unsigned also catches negatives and NaN
        const outside = try self.branch(&.{ 0x0f, 0x83 });
        const prefix = if (wrapper) |w| w.prefix else null;
        if (prefix != null or (ins.feedback == .cold and wrapper == null)) try misses.append(a, outside);
        try self.emit(&.{ 0x48, 0x3b, 0x90 });
        try self.imm(u32, @offsetOf(String, "data") + sliceOffset([]const u8, "len"));
        const wide = try self.branch(&.{ 0x0f, 0x85 });
        try self.emit(&.{ 0x48, 0x8b, 0x80 });
        try self.imm(u32, @offsetOf(String, "data") + sliceOffset([]const u8, "ptr"));
        try self.emit(&.{ 0x0f, 0xb6, 0x04, 0x08 });
        const ascii_done = try self.branch(&.{0xe9});
        self.patch(wide, self.position());
        var uncached: [2]u32 = undefined;
        try self.characterWindow(ins.builtinCall().intrinsic == .codePointAt, &uncached);
        try misses.appendSlice(a, &uncached);
        var lookup: u32 = undefined;
        if (ins.builtinCall().intrinsic.returnsCharacter()) {
            // Heap.shortKey assigns each Latin-1 unit its own weak entry.
            // Load it afresh so a collection never leaves a pointer in code.
            try self.emit(&.{ 0x3d, 0, 1, 0, 0 }); // cmp eax,256
            try misses.append(a, try self.branch(&.{ 0x0f, 0x83 }));
            lookup = self.position();
            self.patch(ascii_done, lookup);
            try self.emit(&.{ 0x49, 0x8b, 0x84, 0xc7 }); // mov rax,[r15+rax*8+table]
            try self.imm(u32, self.hooks.small_strings.?);
            try self.emit(&.{ 0x48, 0x85, 0xc0 });
            try misses.append(a, try self.branch(&.{ 0x0f, 0x84 }));
            try self.emit(&.{ 0x48, 0xb9 });
            try self.imm(u64, @as(u64, @backingInt(Tag.string)) << 48);
            try self.emit(&.{ 0x48, 0x09, 0xc8 });
            try self.store(ins.a);
        } else {
            self.patch(ascii_done, self.position());
            if (prefix) |limit| {
                try self.emit(&.{0x3d}); // cmp eax,limit
                try self.imm(u32, limit);
                try misses.append(a, try self.branch(&.{ 0x0f, 0x87 }));
            }
            try self.emit(&.{ 0xf2, 0x0f, 0x2a, 0xc0 });
            try self.xmmMemory(0x11, 0, ins.a);
        }
        if (ins.feedback != .cold and prefix == null) {
            const done = try self.branch(&.{0xe9});
            self.patch(outside, self.position());
            if (ins.e != 0 and fixed == null) {
                // cvttsd2si uses the same sentinel for NaN and overflow.
                // Only NaN needs to retry as position zero.
                try self.emit(&.{ 0x66, 0x0f, 0x2e, 0xc0 }); // ucomisd xmm0,xmm0
                try misses.append(a, try self.branch(&.{ 0x0f, 0x8a }));
            }
            if (ins.builtinCall().intrinsic == .charAt) {
                try self.emit(&.{0xb8});
                try self.imm(u32, memory_layout.Heap.empty_slot);
                try self.jumpBack(lookup);
            } else {
                try self.constant(if (ins.builtinCall().intrinsic == .charCodeAt) V.nan else V.undef);
                try self.store(ins.a);
            }
            self.patch(done, self.position());
        }
        if (wrapper != null) {
            if (ins.feedback == .cold and prefix == null) try self.cold.add(self, &.{outside}, ins.op, pc, .{ .builtin = character.bounds });
            if (fractional) |at| try self.cold.add(self, &.{at}, ins.op, pc, .{ .builtin = character.fractional });
            try self.count(self.hooks.character_wrappers.?);
            if (wrapper.?.site.tail) if (self.hooks.tail_calls) |offset| try self.count(offset);
        }
        try self.count(self.hooks.character_hits.?);
        try self.count(self.hooks.inline_hits.?);
        try self.cold.add(self, misses.items, ins.op, pc, .{ .builtin = stub });
    }

    fn primitiveValue(self: *Assembler, cache: *const bc.PrimitiveCache, stale: *[2]?u32) !void {
        const P = bc.PrimitiveCache;
        const g = self.hooks.global.?;
        try self.emit(&.{ 0x49, 0x8b, 0x8f }); // rcx = vm.realm
        try self.imm(u32, g.realm);
        const revisions = [_]u32{ cache.revision, cache.parent_revision };
        const fields = [_]u32{ P.offset(cache.kind), P.parent_offset };
        for (revisions, fields, 0..) |revision, offset, i| {
            if (revision == 0) break;
            try self.emit(&.{ 0x48, 0x8b, 0x81 });
            try self.imm(u32, offset);
            try self.untag(0);
            try self.emit(&.{ 0x81, 0xb8 });
            try self.imm(u32, @offsetOf(Object, "header") + @offsetOf(@import("value.zig").Header, "revision"));
            try self.imm(u32, revision);
            stale[i] = try self.branch(&.{ 0x0f, 0x85 });
        }
        if (cache.address != 0) {
            try self.emit(&.{ 0x48, 0xa1 }); // mov rax,[moffs64]
            try self.imm(u64, cache.address);
        } else {
            try self.emit(&.{ 0x49, 0x8d, 0x45, 2 }); // undefined
            if (self.hooks.missing_hits) |off| try self.count(off);
        }
    }

    pub fn primitiveRead(self: *Assembler, ins: bc.Inst, cache: *const bc.PrimitiveCache) !u32 {
        const P = bc.PrimitiveCache;
        const tag = P.tag(cache.kind);
        const wrong_type = switch (tag) {
            .number => blk: {
                try self.load(ins.b);
                try self.emit(&.{ 0x4c, 0x39, 0xe8 }); // cmp rax,r13
                break :blk try self.branch(&.{ 0x0f, 0x83 });
            },
            .primitive => blk: {
                try self.load(ins.b);
                try self.emit(&.{ 0x4c, 0x29, 0xe8, 0x48, 0x83, 0xf8, 1 }); // value-false <= 1
                break :blk try self.branch(&.{ 0x0f, 0x87 });
            },
            else => blk: {
                try self.emit(&.{ 0x66, 0x81 });
                try self.frameSlot(7, ins.b, 6);
                try self.imm(u16, @backingInt(tag));
                break :blk try self.branch(&.{ 0x0f, 0x85 });
            },
        };
        var stale: [2]?u32 = @splat(null);
        if (cache.kind == .length) {
            try self.load(ins.b);
            try self.untag(0);
            try self.emit(&.{ 0x48, 0x8b, 0x80 });
            try self.imm(u32, @offsetOf(@import("value.zig").String, "length"));
            try self.emit(&.{ 0xf2, 0x48, 0x0f, 0x2a, 0xc0 });
            try self.xmmMemory(0x11, 0, ins.a);
        } else {
            try self.primitiveValue(cache, &stale);
            try self.store(ins.a);
        }
        try self.count(self.hooks.primitive_hits_offset.?);
        const success = try self.branch(&.{0xe9});
        self.patch(wrong_type, self.position());
        for (stale) |check| if (check) |at| self.patch(at, self.position());
        return success;
    }

    // A path owns no JS values. Compare every live prototype revision
    // before following the recorded slot address, even after collection.
    fn guardPath(self: *Assembler, path: @import("access_path.zig").Path, misses: *std.ArrayList(u32)) !u8 {
        return self.guardObservedPath(path, misses, null);
    }

    fn guardObservedPath(self: *Assembler, path: @import("access_path.zig").Path, misses: *std.ArrayList(u32), own: ?*const u32) !u8 {
        const a = self.allocator;
        const rev = @offsetOf(Object, "header") + @offsetOf(@import("value.zig").Header, "revision");
        std.debug.assert(path.next == null);
        if (path.layout != null and !path.layout.?.external) {
            try self.emit(&.{0x81});
            try self.memSlot(7, 2, @offsetOf(Object, "shape"));
            try self.imm(u32, path.layout.?.id);
        } else {
            try self.emit(&.{ 0x48, 0xb8 });
            try self.imm(u64, @intFromPtr(path.layout));
            try self.emit(&.{ 0x48, 0x39 });
            try self.memSlot(0, 2, @offsetOf(Object, "props") + @offsetOf(memory_layout.Properties, "layout"));
        }
        try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
        if (path.layout == null) {
            if (own) |slot| {
                try self.emit(&.{0xa1}); // mov eax,[moffs64]
                try self.imm(u64, @intFromPtr(slot));
                try self.emit(&.{0x39});
                try self.memSlot(0, 2, rev);
            } else {
                try self.emit(&.{0x81});
                try self.memSlot(7, 2, rev);
                try self.imm(u32, path.own);
            }
            try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
        }
        return self.guardLinks(path, misses);
    }

    fn guardNullTail(self: *Assembler, holder: u8, misses: *std.ArrayList(u32)) !void {
        try self.emit(&.{ 0x49, 0x8d, 0x45, 3, 0x48, 0x39 });
        try self.memSlot(0, holder, @offsetOf(Object, "proto"));
        try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
    }

    fn guardLinks(self: *Assembler, path: @import("access_path.zig").Path, misses: *std.ArrayList(u32)) !u8 {
        const a = self.allocator;
        const rev = @offsetOf(Object, "header") + @offsetOf(@import("value.zig").Header, "revision");
        // Walk directly from the receiver on the first link. Keep rdx
        // intact so a miss can try another path for the same receiver.
        var holder: u8 = 2; // rdx
        // replacePrototype invalidates the holder's revision before
        // changing its link. After matching that revision the next
        // link is still an object, though its own revision may differ.
        for (path.links[0..path.depth], 0..) |revision, depth| {
            const needs_tag = depth == 0 or path.links[depth - 1] == 0;
            if (self.hooks.counters != null) {
                try self.emit(&.{ 0x48, 0x8b });
                try self.memSlot(7, holder, @offsetOf(Object, "proto"));
                holder = 7;
                try self.emit(&.{ 0x4c, 0x29, 0xf7 });
                if (needs_tag) try misses.append(a, try self.branch(&.{ 0x0f, 0x82 }));
            } else {
                if (needs_tag) {
                    try self.emit(&.{ 0x66, 0x81 });
                    try self.memSlot(7, holder, @offsetOf(Object, "proto") + 6);
                    try self.imm(u16, @backingInt(@import("value.zig").Tag.object));
                    try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
                }
                try self.emit(&.{ 0x48, 0x8b });
                try self.memSlot(7, holder, @offsetOf(Object, "proto"));
                holder = 7; // rdi
                try self.untag(7);
            }
            try self.emit(&.{0x81});
            try self.memSlot(7, holder, rev);
            try self.imm(u32, revision);
            try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
        }
        return holder;
    }

    fn pathEntry(self: *Assembler, ins: ?bc.Inst, path: @import("access_path.zig").Path, misses: *std.ArrayList(u32)) !void {
        try self.pathRead(ins, path, misses, null);
    }

    fn pathRead(self: *Assembler, ins: ?bc.Inst, path: @import("access_path.zig").Path, misses: *std.ArrayList(u32), own: ?*const u32) !void {
        const holder = try self.guardObservedPath(path, misses, own);
        if (path.address == 0) {
            // Replacing a prototype does not change the holder's shape.
            if (path.depth == 0 or path.links[path.depth - 1] == 0)
                try self.guardNullTail(holder, misses);
            try self.emit(&.{ 0x49, 0x8d, 0x45, 2 }); // rax = undefined
            if (self.hooks.missing_hits) |off| try self.count(off);
        } else {
            try self.emit(&.{ 0x48, 0xa1 }); // mov rax, [moffs64]
            try self.imm(u64, path.address);
        }
        try self.store((ins orelse return).a);
        try self.count(self.hooks.path_hits.?);
        if (path.depth != 0) if (self.hooks.prototype_hits_offset) |off| try self.count(off);
    }

    // A static key and immutable shape determine the displacement.
    // Use the receiver directly for embedded fields. Old-object stores still need a barrier.
    // The checked object remains in rdx and external storage in rdi.
    pub fn copySibling(self: *Assembler, entry: bc.PropertyEntry) !void {
        const offset = entry.embedded();
        try self.emit(&.{ 0x48, 0x89 });
        try self.memSlot(0, if (offset != null) 2 else 7, offset orelse entry.offset);
        try self.count(self.hooks.property_hits_offset.?);
    }

    pub fn readSibling(self: *Assembler, entry: bc.PropertyEntry, dest: Index) !void {
        const inline_offset = entry.embedded();
        try self.emit(&.{ 0x48, 0x8b });
        try self.memSlot(0, if (inline_offset != null) 2 else 7, inline_offset orelse entry.offset);
        try self.store(dest);
        try self.count(self.hooks.property_hits_offset.?);
    }

    // Developer syntax makes layout migration and a field's first
    // overwrite observable. Let the normal miss path update both.
    fn inspectLayout(self: *Assembler, write: bool, offset: ?u32, misses: *std.ArrayList(u32)) !void {
        if (!self.hooks.tier_controls) return;
        const Layout = @import("shapes.zig").Layout;
        try self.emit(&.{ 0x48, 0x8b });
        try self.memSlot(0, 2, @offsetOf(Object, "props") + @offsetOf(memory_layout.Properties, "layout"));
        try self.emit(&.{ 0x48, 0x85, 0xc0 });
        try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x84 }));
        try self.emit(&.{ 0x48, 0x83 });
        try self.memSlot(7, 0, @offsetOf(Layout, "wider"));
        try self.emit(&.{0});
        try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
        if (write) {
            const field = (offset orelse return misses.append(self.allocator, try self.branch(&.{0xe9}))) / @sizeOf(V);
            std.debug.assert(field < @import("shapes.zig").max_fields);
            try self.emit(&.{0xf6}); // test byte [rax+changed], mask
            try self.memSlot(0, 0, @offsetOf(Layout, "changed") + field / 8);
            try self.emit(&.{@as(u8, 1) << @intCast(field % 8)});
            try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x84 }));
        }
    }

    pub fn ssaShapeRead(self: *Assembler, src: recovery.Source, table: *const bc.ShapeTable, misses: *std.ArrayList(u32)) !void {
        try self.ssaReceiver(src, true, misses);
        try self.emit(&.{0x8b});
        try self.memSlot(1, 2, @offsetOf(Object, "shape"));
        try self.shapeRead(table, misses);
    }

    fn shapeRead(self: *Assembler, table: *const bc.ShapeTable, misses: *std.ArrayList(u32)) !void {
        try self.emit(&.{ 0x89, 0xc8, 0xd1, 0xe8 }); // eax = shape >> 1
        try self.emit(&.{ 0x49, 0xb8 });
        try self.imm(u64, @intFromPtr(table));
        try self.emit(&.{ 0x41, 0x23, 0x80 }); // and eax,[r8+mask]
        try self.imm(u32, @offsetOf(bc.ShapeTable, "mask"));
        try self.emit(&.{ 0x4d, 0x8b, 0x80 }); // mov r8,[r8+data]
        try self.imm(u32, @offsetOf(bc.ShapeTable, "data"));
        // XOR compares the 24-bit ID while preserving the index in
        // the high byte. Reload the slots from the current receiver.
        try self.emit(&.{ 0x41, 0x8b, 0x04, 0x80, 0x31, 0xc8, 0xa9, 0xff, 0xff, 0xff, 0 });
        try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
        try self.emit(&.{ 0xc1, 0xe8, 24, 0x48, 0x8b, 0xba });
        try self.imm(u32, Object.values_offset);
        try self.emit(&.{ 0x48, 0x8b, 0x04, 0xc7 });
    }

    pub fn fixedProperty(self: *Assembler, ins: bc.Inst, pc: Index, entries: []const bc.PropertyEntry, table: ?*const bc.ShapeTable, paths: []const @import("access_path.zig").Path, loaded: bool, key: ?@import("jit.zig").IndexInput, numeric_store: bool, typed_entry: ?*u32, _: bool) !void {
        const write = ins.op == .set;
        const base = if (write) ins.a else ins.b;
        const prototype = !write and ins.cache().?.readPrototype().revision != 0;
        var misses: std.ArrayList(u32) = .empty;
        var join: std.ArrayList(u32) = .empty;
        if (key) |k| {
            std.debug.assert(k.named and !write and !loaded);
            try self.constant(ins.cache().?.key.computed);
            try self.emit(&.{ 0x48, 0x3b });
            try self.frameSlot(0, k.source, 0);
            try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
            try self.store(k.dest);
        }
        if (loaded) {
            // A forwarded property result is still tagged in RAX.
            try self.ssaReceiver(null, true, &misses);
        } else try self.keyReceiver(base, &misses);
        if (entries.len > 1) {
            try self.emit(&.{0x8b});
            try self.memSlot(1, 2, @offsetOf(Object, "shape"));
        }
        if (write and typed_entry == null and !numeric_store) {
            // A field with a numeric history can branch on the
            // value tag instead of forcing all writes to promoted objects
            // through the remembered set. A non-number uses the VM barrier.
            if (entries.len == 1 and @import("jit_field.zig").numericStore(self.hooks.engine, entries[0])) {
                try misses.append(self.allocator, try self.guard(ins.c));
            } else try self.writeBarrier(&misses);
        }
        if (table) |t| {
            try self.shapeRead(t, &misses);
            try self.store(ins.a);
        } else for (entries, 0..) |entry, i| {
            // A monomorphic cache needs just a single memory comparison.
            try self.emit(&.{0x81});
            if (entries.len == 1) try self.memSlot(7, 2, @offsetOf(Object, "shape")) else try self.emit(&.{0xf9});
            try self.imm(u32, entry.shape);
            const next = try self.branch(&.{ 0x0f, 0x85 });
            if (entry.shape == @import("shapes.zig").array) {
                std.debug.assert(!write);
                try self.emit(&.{ 0x8b, 0x82 });
                try self.imm(u32, Object.lengthOffset());
                try self.emit(&.{ 0xf2, 0x48, 0x0f, 0x2a, 0xc0 });
                try self.xmmMemory(0x11, 0, ins.a);
            } else {
                try self.inspectLayout(write, entry.offset, &misses);
                const direct = entry.embedded();
                if (direct == null) {
                    try self.emit(&.{ 0x48, 0x8b });
                    try self.memSlot(7, 2, Object.values_offset); // rdi = slots
                }
                if (typed_entry != null) {
                    try self.emit(&.{ 0xf2, 0x0f, 0x11 }); // movsd [object+slot],xmm0
                } else {
                    if (write) try self.load(ins.c);
                    try self.emit(&.{ 0x48, if (write) @as(u8, 0x89) else 0x8b });
                }
                try self.memSlot(0, if (direct != null) 2 else 7, direct orelse entry.offset);
                if (!write) try self.store(ins.a);
            }
            if (i + 1 < entries.len or paths.len != 0 or prototype) {
                try join.append(self.allocator, try self.branch(&.{0xe9}));
                self.patch(next, self.position());
            } else try misses.append(self.allocator, next);
        }
        if (paths.len != 0) {
            try self.emit(&.{ 0x49, 0x8b, 0x87 });
            try self.imm(u32, self.hooks.global.?.realm);
            try self.emit(&.{ 0x48, 0x39, 0x82 });
            try self.imm(u32, @offsetOf(Object, "realm"));
            try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
            var next_path: std.ArrayList(u32) = .empty;
            for (paths, 0..) |p, i| {
                const last = i + 1 == paths.len and !prototype;
                try self.pathEntry(ins, p, if (last) &misses else &next_path);
                if (!last) {
                    try join.append(self.allocator, try self.branch(&.{0xe9}));
                    for (next_path.items) |at| self.patch(at, self.position());
                    next_path.clearRetainingCapacity();
                }
            }
        }
        if (prototype) try self.prototypeEntry(ins, &misses);
        for (join.items) |at| self.patch(at, self.position());
        try self.count(self.hooks.property_hits_offset.?);
        if (typed_entry != null) try self.count(self.hooks.typed_fields.?);
        try self.cold.add(self, misses.items, ins.op, pc, .{ .normalized = if (key) |k| k.resume_offset else null, .store_entry = typed_entry });
    }

    /// Outside a register loop the receiver and index can change on every
    /// access. No element address survives a slow path, call or allocation.
    pub fn typedElement(self: *Assembler, ins: bc.Inst, pc: Index, input: ?@import("jit.zig").IndexInput, fixed: ?ViewGuard) !void {
        var misses: std.ArrayList(u32) = .empty;
        try self.typedAccess(ins, input, null, 0, false, fixed, &misses);
        const write = ins.op == .set;
        if (!write) try self.xmmMemory(0x11, 0, ins.a);
        try self.count(self.hooks.typed_hits.?);
        try self.cold.add(self, misses.items, ins.op, pc, .{ .normalized = if (input) |k| k.resume_offset else null, .builtin = if (fixed != null or (input != null and input.?.field_source != bc.none)) self.hooks.deopt else null });
    }

    pub fn typedConditionRead(self: *Assembler, base: Index, kind: bc.Indexed, slot: u8, dst: u8, same_view: bool, guards: *std.ArrayList(u32)) !void {
        try self.typedAccess(.{ .op = .get, .b = base, .indexed = kind }, null, slot, dst, same_view, null, guards);
    }

    pub fn typedConditionHit(self: *Assembler, n: u8) !void {
        if (!self.hooks.inline_counters) return;
        try self.emit(&.{ 0x49, 0x83, 0x87 });
        try self.counterOffset(self.hooks.typed_hits.?);
        try self.emit(&.{n});
        try self.count(self.hooks.typed_conditions.?);
    }

    // A fused condition already has the numeric key in a floating-point
    // register. Use the same receiver, index, and buffer guards either way.
    fn typedAccess(self: *Assembler, ins: bc.Inst, input: ?@import("jit.zig").IndexInput, slot: ?u8, output: u8, same_view: bool, fixed: ?ViewGuard, misses: *std.ArrayList(u32)) !void {
        const write = ins.op == .set;
        const base = if (write) ins.a else ins.b;
        const key = if (input) |k| k.source else if (write) ins.b else ins.c;
        const a = self.allocator;
        const View = memory_layout.View;
        const Buffer = memory_layout.Buffer;
        // A second read in the same pure condition can reuse the view
        // and backing address. Always check its own index and bound.
        std.debug.assert(!same_view or (!write and slot != null and input == null));
        if (!same_view) {
            try self.emit(&.{ 0x66, 0x81 });
            try self.frameSlot(7, base, 6);
            try self.imm(u16, @backingInt(@import("value.zig").Tag.object));
            try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
            try self.emit(&.{ 0x48, 0x8b });
            try self.frameSlot(2, base, 0);
            try self.untag(2);
            if (fixed) |g| {
                try self.emit(&.{ 0x81, 0xba }); // cmp [rdx + revision], expected
                try self.imm(u32, @offsetOf(Object, "header") + @offsetOf(@import("value.zig").Header, "revision"));
                try self.imm(u32, g.revision);
            } else {
                try self.guardViewKind(ins.indexed);
            }
            try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
            if (slot == null and (input == null or !input.?.number)) try misses.append(a, try self.guard(key));
            if (write) try misses.append(a, try self.guard(ins.c));
            if (fixed == null) {
                try self.emit(&.{ 0x48, 0x8b, 0x92 }); // rdx = view
                try self.imm(u32, Object.payloadOffset(.view));
            }
        }
        if (slot) |src| try self.moveFloat(0, src) else try self.xmmMemory(0x10, 0, key);
        try self.emit(&.{ 0xf2, 0x48, 0x0f, 0x2c, 0xf0 }); // rsi = normalized numeric index
        if (fixed) |g| {
            try self.emit(&.{ 0x48, 0x81, 0xfe }); // cmp rsi, length
            try self.imm(u32, g.length);
        } else {
            try self.emit(&.{ 0x48, 0x3b, 0xb2 });
            try self.imm(u32, @offsetOf(View, "direct_len"));
        }
        try misses.append(a, try self.branch(&.{ 0x0f, 0x83 }));
        if (input != null or slot != null) {
            // The unsigned bound rejected nonfinite inputs and negatives.
            try self.emit(&.{ 0xf2, 0x48, 0x0f, 0x2a, 0xce, 0x66, 0x0f, 0x2e, 0xc1 }); // cvtsi2sd xmm1,rsi; ucomisd xmm0,xmm1
            try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
            if (input) |k| try self.xmmMemory(0x11, 0, k.dest);
        }
        if (same_view) return self.arrayAccess(ins.indexed, 0, false, true, output, null, misses);
        if (fixed) |g| {
            try self.emit(&.{ 0x49, 0xb8 }); // mov r8, buffer
            try self.imm(u64, g.buffer);
        } else {
            try self.emit(&.{ 0x4c, 0x8b, 0x82 }); // r8 = buffer
            try self.imm(u32, @offsetOf(View, "direct_buffer"));
        }
        try self.emit(&.{ 0x41, 0x80, 0xb8 });
        try self.imm(u32, @offsetOf(Buffer, "detached"));
        try self.imm(u8, 0);
        try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
        if (write) {
            try self.emit(&.{ 0x41, 0x80, 0xb8 });
            try self.imm(u32, @offsetOf(Buffer, "immutable"));
            try self.imm(u8, 0);
            try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
            try self.xmmMemory(0x10, 0, ins.c);
        }
        try self.emit(&.{ 0x4d, 0x8b, 0x88 }); // r9 = live backing bytes
        try self.imm(u32, @offsetOf(Buffer, "bytes") + sliceOffset([]u8, "ptr"));
        if (fixed) |g| {
            if (g.offset != 0) {
                try self.emit(&.{ 0x49, 0x81, 0xc1 });
                try self.imm(u32, g.offset);
            }
        } else {
            try self.emit(&.{ 0x4c, 0x03, 0x8a }); // add r9, [rdx+offset]
            try self.imm(u32, @offsetOf(View, "offset"));
        }
        if (input != null and input.?.field_source != bc.none and ins.indexed == .uint32 and ins.feedback == .signed_element) {
            // A zero high bit permits a 32-bit signed conversion. The cold
            // path retires this speculation before publishing the field.
            try self.emit(&.{ 0x41, 0x8b, 0x04, 0xb1, 0x85, 0xc0 }); // mov eax,[r9+rsi*4]; test eax,eax
            const wide = try self.branch(&.{ 0x0f, 0x88 });
            try self.cold.add(self, &.{wide}, .get, input.?.field_source, .{ .builtin = @import("jit_view.zig").widenWord });
            return self.emit(&.{ 0x66, 0x0f, 0xef, 0xc0, 0xf2, 0x0f, 0x2a, 0xc0 }); // pxor xmm0,xmm0; cvtsi2sd xmm0,eax
        }
        try self.arrayAccess(ins.indexed, 0, write, true, output, null, misses);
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
            try self.emit(&.{0x81});
            try self.memSlot(7, 2, @offsetOf(Object, "header") + @offsetOf(@import("value.zig").Header, "revision"));
            try self.imm(u32, link.revision);
            try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
            try self.ssaReadSlot(link.address);
            try self.store(ins.a);
            return;
        }
        const Cache = bc.PrototypeCache;
        // A null layout selects the receiver's own dictionary.
        // A non-null layout also proves absence on the receiver.
        try self.emit(&.{ 0x49, 0xb8 });
        try self.imm(u64, @intFromPtr(ins.cache().?.readPrototype()));
        if (ins.e == 0) {
            try self.load(ins.c);
            try self.emit(&.{ 0x49, 0x3b, 0x40, @offsetOf(Cache, "key") });
            try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
        }
        try self.emit(&.{ 0x48, 0x8b, 0x82 });
        try self.imm(u32, @offsetOf(Object, "props") + @offsetOf(memory_layout.Properties, "layout"));
        try self.emit(&.{ 0x49, 0x3b, 0x40, @offsetOf(Cache, "layout") });
        try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
        try self.emit(&.{ 0x48, 0x85, 0xc0 });
        const own = try self.branch(&.{ 0x0f, 0x84 });
        try self.emit(&.{ 0x66, 0x81, 0xba });
        try self.imm(u32, @offsetOf(Object, "proto") + 6);
        try self.imm(u16, @backingInt(@import("value.zig").Tag.object));
        try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
        try self.emit(&.{ 0x48, 0x8b, 0x92 });
        try self.imm(u32, @offsetOf(Object, "proto"));
        try self.untag(2);
        self.patch(own, self.position());
        try self.emit(&.{ 0x8b, 0x8a });
        try self.imm(u32, @offsetOf(Object, "header") + @offsetOf(@import("value.zig").Header, "revision"));
        try self.emit(&.{ 0x85, 0xc9 });
        try misses.append(a, try self.branch(&.{ 0x0f, 0x84 }));
        try self.emit(&.{ 0x41, 0x3b, 0x48, @offsetOf(Cache, "revision") });
        try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
        try self.emit(&.{ 0x49, 0x8b, 0x40, @offsetOf(Cache, "address"), 0x48, 0x8b, 0x00 });
        try self.store(ins.a);
        if (!self.hooks.inline_counters) return;
        if (self.hooks.prototype_hits_offset) |off| {
            try self.emit(&.{ 0x49, 0x83, 0x78, @offsetOf(Cache, "layout"), 0 });
            const skip = try self.branch(&.{ 0x0f, 0x84 });
            try self.count(off);
            self.patch(skip, self.position());
        }
    }

    pub fn literalElement(self: *Assembler, ins: bc.Inst, pc: Index, key: @import("jit.zig").IndexInput, index: u32) !void {
        const items = Object.items_offset + @offsetOf(std.ArrayList(V), "items");
        // A numeric storage tag proves the slot is present and hole-free.
        // A write, accessor or deletion first switches representation.
        try self.emit(&.{ 0x66, 0x81 });
        try self.frameSlot(7, ins.b, 6);
        try self.imm(u16, @backingInt(@import("value.zig").Tag.object));
        const tag = try self.branch(&.{ 0x0f, 0x85 });
        try self.emit(&.{ 0x48, 0x8b });
        try self.frameSlot(2, ins.b, 0);
        try self.untag(2);
        try self.emit(&.{0x80});
        try self.memSlot(7, 2, Object.elementsOffset());
        try self.imm(u8, @backingInt(@import("jit_indexed.zig").numericStorage(ins.feedback).?));
        const storage = try self.branch(&.{ 0x0f, 0x85 });
        try self.emit(&.{ 0x48, 0x81 });
        try self.memSlot(7, 2, items + sliceOffset([]V, "len"));
        try self.imm(u32, index);
        const bounds = try self.branch(&.{ 0x0f, 0x86 }); // jbe
        try self.emit(&.{ 0x48, 0x8b });
        try self.memSlot(7, 2, items + sliceOffset([]V, "ptr"));
        try self.move(key.dest, key.source);
        try self.emit(&.{ 0x48, 0x8b });
        try self.memSlot(0, 7, index * 8);
        try self.store(ins.a);
        try self.count(self.hooks.element_hits_offset.?);
        try self.count(self.hooks.literal_element_hits.?);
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
        // Start the conversion while checking the receiver. The guards
        // below preserve the original key in xmm0 and the index in rcx.
        if (input.fixed == null) {
            try self.xmmMemory(0x10, 0, input.source);
            try self.emit(&.{ 0xf2, 0x48, 0x0f, 0x2c, 0xc8 });
        }
        try self.keyReceiver(base, &misses);

        try self.emit(&.{0x83});
        try self.memSlot(7, 2, @offsetOf(Object, "shape"));
        try self.emit(&.{@import("shapes.zig").array});
        try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
        if (write and !numeric_store) try self.writeBarrier(&misses);
        // As in SSA element loads, truncation changes fractional
        // keys and CVTTSD2SI maps tagged keys and NaN to INT64_MIN.
        // An unsigned array bound rejects that sentinel before use.
        if (input.fixed != null and !input.number) try misses.append(a, try self.guard(input.source));
        var access = ins;
        if (input.direct_return) access.a = 0;
        if (input.fixed) |data| {
            const items = Object.items_offset + @offsetOf(std.ArrayList(V), "items");
            try self.emit(&.{ 0x48, 0x81, 0xba }); // cmp qword [rdx+len],extent
            try self.imm(u32, items + sliceOffset([]V, "len"));
            try self.imm(u32, data.extent);
            try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
            try self.emit(&.{ 0x48, 0x8b, 0xba }); // mov rdi,[rdx+ptr]
            try self.imm(u32, items + sliceOffset([]V, "ptr"));
            try self.constant(data.value);
            try self.emit(&.{ 0x48, 0x39 });
            try self.memSlot(0, 7, data.offset); // cmp [rdi+index*8],rax
            try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
            try self.store(0);
            try self.count(self.hooks.element_hits_offset.?);
            if (self.hooks.fixed_elements) |hits| try self.count(hits);
        } else try self.denseAccess(access, input, &misses);
        if (input.direct_return) try self.returnValue(.{ .op = .ret, .a = 0 });
        try self.cold.add(self, misses.items, ins.op, pc, .{
            .normalized = input.resume_offset,
            .combined = input.denseMiss(ins, self.hooks),
        });
    }

    // rdx is the receiver, rcx the index, rdi the data pointer. A hole
    // inside the initialized prefix needs no length changes. At the end
    // of the prefix, check spare capacity before publishing either length.
    fn insertElement(self: *Assembler, misses: *std.ArrayList(u32)) !void {
        const a = self.allocator;
        const items = Object.items_offset + @offsetOf(std.ArrayList(V), "items");
        const len = items + sliceOffset([]V, "len");
        try self.emit(&.{ 0x49, 0x89, 0xc8 }); // mov r8,rcx
        try self.arrayWritable(misses);
        try self.emit(&.{ 0x4c, 0x89, 0xc1 }); // mov rcx,r8
        try self.emit(&.{ 0x48, 0x3b });
        try self.memSlot(1, 2, len);
        const inside = try self.branch(&.{ 0x0f, 0x82 });
        try self.emit(&.{ 0x48, 0x3b });
        try self.memSlot(1, 2, Object.items_offset + @offsetOf(std.ArrayList(V), "capacity"));
        try misses.append(a, try self.branch(&.{ 0x0f, 0x83 }));
        try self.emit(&.{0x3b});
        try self.memSlot(1, 2, Object.lengthOffset());
        try misses.append(a, try self.branch(&.{ 0x0f, 0x87 }));
        const longer = try self.branch(&.{ 0x0f, 0x82 });
        try self.emit(&.{ 0x83, 0xf9, 0xff }); // 2^32 - 1 is a named property
        try misses.append(a, try self.branch(&.{ 0x0f, 0x84 }));
        try self.emit(&.{0xff});
        try self.memSlot(0, 2, Object.lengthOffset());
        self.resolveCall(longer);
        try self.emit(&.{ 0x48, 0xff });
        try self.memSlot(0, 2, len);
        self.resolveCall(inside);
        try self.count(@offsetOf(@import("vm.zig").Stats, "indexed_insertions"));
    }

    fn denseAccess(self: *Assembler, ins: bc.Inst, input: ?@import("jit.zig").IndexInput, misses: *std.ArrayList(u32)) !void {
        const write = ins.op == .set;
        const a = self.allocator;
        const key = if (input) |k| k.source else if (write) ins.b else ins.c;
        if (write) {
            // A signed 31-bit integer cannot widen an element profile.
            // With developer queries enabled send other writes through
            // the observing store, including -0 and explicit undefined.
            if (self.hooks.tier_controls) {
                try self.xmmMemory(0x10, 1, ins.c);
                try self.emit(&.{ 0xf2, 0x0f, 0x2c, 0xc1 }); // cvttsd2si eax,xmm1
                try self.emit(&.{ 0xd1, 0xe0, 0xd1, 0xf8 }); // sign extend the low 31 bits
                try self.emit(&.{ 0xf2, 0x0f, 0x2a, 0xc8 }); // cvtsi2sd xmm1,eax
                try self.emit(&.{ 0x66, 0x48, 0x0f, 0x7e, 0xc8 }); // movq rax,xmm1
                try self.emit(&.{ 0x48, 0x39 });
                try self.frameSlot(0, ins.c, 0);
                try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
            }
            try self.emit(&.{ 0x66, 0xf7 });
            try self.memSlot(0, 2, @offsetOf(Object, "array_flags"));
            try self.imm(u16, @import("jit_indexed.zig").Resize.blocked);
            try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
        }
        const items = Object.items_offset + @offsetOf(std.ArrayList(V), "items");
        const insert = input != null and @import("jit_indexed.zig").inlineInsert(ins, self.hooks);
        if (input == null) {
            try self.xmmMemory(0x10, 0, key);
            try self.emit(&.{ 0xf2, 0x48, 0x0f, 0x2c, 0xc8 });
        }
        if (input != null) {
            // Reject any index changed by truncation. The
            // unsigned bound rejects negatives and nonfinite inputs.
            try self.exactKeyFlags(0);
            try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
        }
        try self.emit(&.{ 0x48, 0x3b, 0x8a });
        try self.imm(u32, items + sliceOffset([]V, "len"));
        try misses.append(a, try self.branch(&.{ 0x0f, if (insert) 0x87 else 0x83 }));
        try self.emit(&.{ 0x48, 0x8b, 0xba });
        try self.imm(u32, items + sliceOffset([]V, "ptr"));
        const end = if (insert) try self.branch(&.{ 0x0f, 0x84 }) else undefined;
        try self.constant(V.empty);
        try self.emit(&.{ 0x48, 0x39, 0x04, 0xcf }); // cmp [rdi+rcx*8],rax
        if (insert) {
            const present = try self.branch(&.{ 0x0f, 0x85 });
            self.resolveCall(end);
            try self.insertElement(misses);
            self.resolveCall(present);
        } else try misses.append(a, try self.branch(&.{ 0x0f, 0x84 }));
        if (input) |k| if (!k.direct_return) try self.xmmMemory(0x11, 0, k.dest);
        if (write) {
            try self.load(ins.c);
            try self.emit(&.{ 0x48, 0x89, 0x04, 0xcf });
        } else {
            try self.emit(&.{ 0x48, 0x8b, 0x04, 0xcf });
            try self.store(ins.a);
        }
        try self.count(self.hooks.element_hits_offset.?);
    }

    // The heap invalidates these weak slots before sweeping. The full
    // key and shape or revision must match before using the slot.
    pub fn runtimeKey(self: *Assembler, ins: bc.Inst, pc: Index, key: @import("jit.zig").IndexInput, numeric_store: bool) !void {
        const write = ins.op == .set;
        const base = if (write) ins.a else ins.b;
        var misses: std.ArrayList(u32) = .empty;
        try self.keyReceiver(base, &misses);
        try self.load(key.source);
        const dict = ins.cache().?.dictionary_key and self.hooks.dictionary_hits != null;
        if (dict) try self.dictionarySlot(write, &misses) else try self.keySlot(&misses);
        if (write and !numeric_store) try self.writeBarrier(&misses);
        if (key.source != key.dest) try self.store(key.dest);
        if (dict) {
            try self.emit(&.{ 0x48, 0x8b, 0x57, @offsetOf(memory_layout.DictionarySlot, "address") });
            if (write) try self.load(ins.c);
            try self.emit(&.{ 0x48, if (write) @as(u8, 0x89) else 0x8b, 0x02 });
        } else {
            try self.keyAddress();
            if (write) try self.load(ins.c);
            try self.emit(&.{ 0x48, if (write) @as(u8, 0x89) else 0x8b, 0x04, 0x0a });
        }
        if (!write) try self.store(ins.a);
        try self.count(if (dict) self.hooks.dictionary_hits.? else self.hooks.runtime_key_hits.?);
        try self.cold.add(self, misses.items, ins.op, pc, .{ .normalized = key.resume_offset });
    }

    fn keyReceiver(self: *Assembler, base: Index, misses: *std.ArrayList(u32)) !void {
        if (self.hooks.counters != null) {
            try self.ssaReceiver(.{ .input = base }, true, misses);
        } else {
            try self.emit(&.{ 0x66, 0x81 });
            try self.frameSlot(7, base, 6);
            try self.imm(u16, @backingInt(@import("value.zig").Tag.object));
            try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
            try self.emit(&.{ 0x48, 0x8b });
            try self.frameSlot(2, base, 0);
            try self.untag(2);
        }
    }

    // ecx = (key >> key_shift) * scale, before masking. The shift
    // and scale of both tables are known at compile time.
    fn keyIndex(self: *Assembler, comptime scale: comptime_int) !void {
        const shift = memory_layout.key_shift - scale;
        comptime std.debug.assert(shift >= -1);
        if (shift == -1) {
            try self.emit(&.{ 0x8d, 0x0c, 0x00 }); // lea ecx,[rax+rax]
        } else {
            try self.emit(&.{ 0x89, 0xc1 });
            if (shift != 0) try self.emit(&.{ 0xc1, 0xe9, shift });
        }
        try self.emit(&.{ 0x81, 0xe1 });
    }

    // rdi = &dictionary_slots[(rax >> shift) & 255]. Each entry is 24
    // bytes. Zero means a missing revision or a read-only property.
    fn dictionarySlot(self: *Assembler, write: bool, misses: *std.ArrayList(u32)) !void {
        const Slot = memory_layout.DictionarySlot;
        try self.keyIndex(3);
        try self.imm(u32, (Slot.count - 1) * 8);
        try self.emit(&.{ 0x8d, 0x0c, 0x49, 0x49, 0x8d, 0xbc, 0x0f });
        try self.imm(u32, Slot.base());
        try self.emit(&.{ 0x48, 0x3b, 0x07 }); // cmp rax,[rdi]
        try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
        try self.emit(&.{0x8b});
        try self.memSlot(1, 2, @offsetOf(Object, "header") + @offsetOf(@import("value.zig").Header, "revision"));
        try self.emit(&.{ 0x85, 0xc9 }); // test ecx,ecx
        try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x84 }));
        try self.emit(&.{ 0x3b, 0x4f, if (write) @offsetOf(Slot, "write") else @offsetOf(Slot, "read") });
        try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
        if (write) try self.guardKeyWrite(misses);
    }

    fn guardKeyWrite(self: *Assembler, misses: *std.ArrayList(u32)) !void {
        // A dependency may have been installed after recording the slot.
        try self.emit(&.{0xf6});
        try self.memSlot(0, 2, @offsetOf(Object, "array_flags"));
        try self.emit(&.{1 << memory_layout.DictionarySlot.watch_bit});
        try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
    }

    // rdx holds the untagged object and rax the tagged key.
    fn keySlot(self: *Assembler, misses: *std.ArrayList(u32)) !void {
        const Slot = memory_layout.KeySlot;
        // Keep the matched way in rdi and the receiver's shape in ecx.
        try self.keyIndex(4);
        try self.imm(u32, (Slot.sets - 1) * @sizeOf(Slot));
        try self.emit(&.{ 0x49, 0x8d, 0xbc, 0x0f });
        try self.imm(u32, Slot.address());
        try self.emit(&.{0x8b});
        try self.memSlot(1, 2, @offsetOf(Object, "shape"));
        try self.emit(&.{ 0x48, 0x3b, 0x07 }); // cmp rax,[rdi]
        const second = try self.branch(&.{ 0x0f, 0x85 });
        try self.emit(&.{ 0x3b, 0x4f, @offsetOf(Slot, "shape") });
        const hit = try self.branch(&.{ 0x0f, 0x84 });
        self.patch(second, self.position());
        try self.emit(&.{ 0x48, 0x81, 0xc7 }); // add rdi,second way
        try self.imm(u32, Slot.second);
        try self.emit(&.{ 0x48, 0x3b, 0x07 });
        try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
        try self.emit(&.{ 0x3b, 0x4f, @offsetOf(Slot, "shape") });
        try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
        self.patch(hit, self.position());
    }

    fn keyAddress(self: *Assembler) !void {
        const Slot = memory_layout.KeySlot;
        try self.emit(&.{ 0x8b, 0x4f, @offsetOf(Slot, "offset") });
        try self.emit(&.{ 0x48, 0x8b });
        try self.memSlot(2, 2, Object.values_offset);
    }

    fn readKeySlot(self: *Assembler, misses: *std.ArrayList(u32)) !void {
        try self.keySlot(misses);
        try self.keyAddress();
        try self.emit(&.{ 0x48, 0x8b, 0x04, 0x0a });
    }

    pub fn keyedCall(self: *Assembler, plan: @import("jit_keyed.zig"), misses: *std.ArrayList(u32)) !void {
        // planGuards left the actual closure in rax. A different closure
        // can use the same code with another cell on every invocation.
        try self.sameRealm(0, misses);
        try self.keyReceiver(plan.object, misses);
        if (plan.loose_null) {
            try self.testFlag(2, "html_dda");
            try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
        }
        switch (plan.key) {
            .parameter => |reg| try self.load(reg),
            .capture => |index| {
                const captures = Object.capturesOffset() + sliceOffset([]V, "ptr");
                for ([_]u32{ captures, index * 8 }) |offset| {
                    try self.emit(&.{ 0x48, 0x8b });
                    try self.memSlot(0, 0, offset);
                }
                try self.untag(0);
                try self.emit(&.{ 0x48, 0x8b });
                try self.memSlot(0, 0, @offsetOf(@import("value.zig").Cell, "value"));
            },
        }
        try self.readKeySlot(misses);
        try self.count(self.hooks.runtime_key_hits.?);
        try self.count(self.hooks.keyed_calls.?);
    }

    pub fn property(self: *Assembler, ins: bc.Inst, pc: Index) !void {
        const write = ins.op == .set;
        const base = if (write) ins.a else ins.b;
        const key = if (write) ins.b else ins.c;
        var misses: std.ArrayList(u32) = .empty;
        const a = self.allocator;
        try self.emit(&.{ 0x66, 0x81 });
        try self.frameSlot(7, base, 6);
        try self.imm(u16, @backingInt(@import("value.zig").Tag.object));
        try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
        // Decode an object reference into rdx after the tag check.
        try self.emit(&.{ 0x48, 0x8b });
        try self.frameSlot(2, base, 0);
        try self.untag(2);
        try self.emit(&.{ 0x8b, 0x8a });
        try self.imm(u32, @offsetOf(Object, "shape")); // ecx = current shape
        if (write) try self.writeBarrier(&misses);
        try self.emit(&.{ 0x85, 0xc9 });
        const dictionary = try self.branch(&.{ 0x0f, 0x84 });
        if (write) try misses.append(a, dictionary);
        const index = if (ins.e == 0) blk: {
            try self.emit(&.{ 0x4c, 0x39 }); // cmp [rbx+slot],r13
            try self.frameSlot(5, key, 0);
            break :blk try self.branch(&.{ 0x0f, 0x82 });
        } else null;

        var inherited: std.ArrayList(u32) = .empty;
        try self.namedEntry(ins.cache().?, if (ins.e == 0) key else bc.none, null, if (write) &misses else &inherited);
        try self.emit(&.{ 0x83, 0xf9, @import("shapes.zig").array });
        const length = try self.branch(&.{ 0x0f, 0x84 });
        if (write) try misses.append(a, length);
        try self.inspectLayout(write, null, &misses);
        try self.emit(&.{ 0x41, 0x8b, 0x48, @offsetOf(bc.PropertyEntry, "offset"), 0x48, 0x8b, 0xba });
        try self.imm(u32, Object.values_offset);
        try self.emit(&.{ 0x48, 0x01, 0xcf }); // add rdi,rcx
        // Compact layouts contain writable data fields exclusively.
        var over_length: ?u32 = null;
        if (write) {
            try self.load(ins.c);
            try self.emit(&.{ 0x48, 0x89, 0x07 });
        } else {
            try self.emit(&.{ 0x48, 0x8b, 0x07 });
            try self.store(ins.a);
            over_length = try self.branch(&.{0xe9});
            self.patch(length, self.position());
            try self.emit(&.{ 0x8b, 0x82 });
            try self.imm(u32, Object.lengthOffset());
            try self.emit(&.{ 0xf2, 0x48, 0x0f, 0x2a, 0xc0 }); // cvtsi2sd xmm0,rax
            try self.xmmMemory(0x11, 0, ins.a);
            self.patch(over_length.?, self.position());
        }
        const named_count = self.position();
        try self.count(self.hooks.property_hits_offset.?);
        const named_done = try self.branch(&.{0xe9});

        const indexed_done = if (index) |at| blk: {
            self.patch(at, self.position());
            try self.emit(&.{ 0x83, 0xf9, @import("shapes.zig").array });
            try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
            try self.denseAccess(ins, null, &misses);
            break :blk try self.branch(&.{0xe9});
        } else null;
        if (!write) {
            for (inherited.items) |at| self.patch(at, self.position());
            self.patch(dictionary, self.position());
            try self.prototypeEntry(ins, &misses);
            self.patch(try self.branch(&.{0xe9}), named_count);
        }
        try self.cold.add(self, misses.items, ins.op, pc, .{});
        self.patch(named_done, self.position());
        if (indexed_done) |at| self.patch(at, self.position());
    }

    fn guardGlobal(self: *Assembler, cache: *bc.GlobalCache, write: bool, misses: *std.ArrayList(u32)) !void {
        const g = self.hooks.global.?;
        const a = self.allocator;
        try self.emit(&.{ 0x49, 0x8b, 0x8f }); // rcx = vm.realm
        try self.imm(u32, g.realm);
        try self.emit(&.{ 0x48, 0xba });
        try self.imm(u64, @intFromPtr(cache));
        try self.emit(&.{ 0x48, 0x3b, 0x4a, @offsetOf(bc.GlobalCache, "realm") });
        try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
        try self.emit(&.{ 0x48, 0x8b, 0x89 });
        try self.imm(u32, g.epoch);
        const epoch: u8 = if (write) @offsetOf(bc.GlobalCache, "write_epoch") else @offsetOf(bc.GlobalCache, "epoch");
        try self.emit(&.{ 0x48, 0x3b, 0x4a, epoch });
        try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
    }

    pub fn lexicalNumber(self: *Assembler, ins: bc.Inst, pc: Index, p: @import("jit_global.zig").Numeric) !void {
        const g = self.hooks.global.?;
        try self.emit(&.{ 0x49, 0x8b, 0x8f }); // rcx = vm.realm
        try self.imm(u32, g.realm);
        try self.emit(&.{ 0x48, 0xba }); // rdx = &guard.live_realm
        try self.imm(u64, @intFromPtr(&p.guard.live_realm));
        try self.emit(&.{ 0x48, 0x3b, 0x0a }); // cmp rcx, [rdx]
        const miss = try self.branch(&.{ 0x0f, 0x85 });
        try self.cold.add(self, &.{miss}, ins.op, pc, .{ .builtin = self.hooks.deopt });
        try self.constant(p.value);
        try self.store(ins.a);
        try self.count(self.hooks.lexical_numbers orelse g.hits);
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
                    try self.load(ins.c);
                    try self.emit(&.{ 0x4c, 0x39, 0xe8 }); // originally unresolvable
                    try misses.append(a, try self.branch(&.{ 0x0f, 0x84 }));
                }
            }
            try self.emit(&.{ 0x48, 0x8b, 0x52, @offsetOf(bc.GlobalCache, "address") });
            if (ins.op == .read_global or ins.op == .typeof_global) {
                try self.emit(&.{ 0x48, 0x8b, 0x02 });
                try self.store(ins.a);
            } else {
                try self.load(ins.b);
                if (ins.feedback == .unchanged_write) {
                    try self.emit(&.{ 0x48, 0x3b, 0x02 }); // cmp rax,[rdx]
                    const changed = try self.branch(&.{ 0x0f, 0x85 });
                    try self.cold.add(self, &.{changed}, ins.op, pc, .{ .builtin = self.hooks.deopt });
                    if (self.hooks.unchanged_writes) |hits| try self.count(hits);
                } else try self.emit(&.{ 0x48, 0x89, 0x02 });
            }
        }
        try self.count(g.hits);
        try self.cold.add(self, misses.items, ins.op, pc, .{});
    }

    /// A captured binding is always a tagged cell. Its value can change
    /// across calls, so reload it and check the TDZ sentinel at every use.
    pub fn cell(self: *Assembler, ins: bc.Inst, pc: Index) !void {
        const up = ins.op == .read_up or ins.op == .write_up;
        const read = ins.op == .read_up or ins.op == .read_local;
        const slot = if (read) ins.b else ins.a;
        const value = @offsetOf(@import("value.zig").Cell, "value");
        if (up) {
            try self.emit(&.{ 0x49, 0x8b }); // rcx = frame.captures
            try self.callFrame(1, self.hooks.captures_offset.?);
            try self.emit(&.{ 0x48, 0x8b, 0x89 });
            try self.imm(u32, slot * 8);
        } else {
            try self.emit(&.{ 0x48, 0x8b });
            try self.frameSlot(1, slot, 0);
        }
        try self.untag(1);
        const empty = if (ins.op != .init_local) blk: {
            try self.emit(&.{ 0x48, 0x8b, 0x81 });
            try self.imm(u32, value);
            try self.emit(&.{ 0x49, 0x8d, 0x55, 4, 0x48, 0x39, 0xd0 }); // cmp value,empty
            break :blk try self.branch(&.{ 0x0f, 0x84 });
        } else null;
        if (read) {
            try self.store(ins.a);
        } else {
            try self.rememberCell(1, 2);
            try self.load(ins.b);
            try self.emit(&.{ 0x48, 0x89, 0x81 });
            try self.imm(u32, value);
        }
        if (empty) |at| try self.cold.add(self, &.{at}, ins.op, pc, .{});
    }

    pub fn checkLocal(self: *Assembler, ins: bc.Inst, pc: Index, local: Index) !void {
        try self.constant(V.empty);
        try self.emit(&.{ 0x48, 0x39 });
        try self.frameSlot(0, local, 0);
        const empty = try self.branch(&.{ 0x0f, 0x84 });
        try self.move(ins.a, ins.b);
        try self.cold.add(self, &.{empty}, ins.op, pc, .{});
    }

    fn rex(self: *Assembler, dst: u8, src: u8) !void {
        const prefix: u8 = 0x40 | ((dst >> 3) << 2) | (src >> 3);
        if (prefix != 0x40) try self.emit(&.{prefix});
    }

    fn sse(self: *Assembler, prefix: u8, op: u8, dst: u8, src: u8) !void {
        try self.emit(&.{prefix});
        try self.rex(dst, src);
        try self.emit(&.{ 0x0f, op, 0xc0 | ((dst & 7) << 3) | (src & 7) });
    }

    fn xmmMemory(self: *Assembler, op: u8, xmm: u8, reg: Index) !void {
        try self.emit(&.{0xf2});
        try self.rex(xmm, 0);
        try self.emit(&.{ 0x0f, op });
        try self.frameSlot(xmm & 7, reg, 0);
    }

    fn xmmConstant(self: *Assembler, dst: u8, v: V) !void {
        if (v.bits == 0) return self.sse(0x66, 0xef, dst, dst);
        try self.constant(v);
        try self.emit(&.{ 0x66, if (dst < 8) 0x48 else 0x4c, 0x0f, 0x6e, 0xc0 | ((dst & 7) << 3) }); // movq xmmN,rax
    }

    pub fn moveFloat(self: *Assembler, dst: u8, src: u8) !void {
        if (dst != src) try self.sse(0x66, 0x28, dst, src); // movapd
    }

    /// Numeric paths share an SSA lowering. Everything that can execute
    /// arbitrary JavaScript stays in the original fallback sequence.
    /// The System V ABI returns ArrayRegion in RAX/RDX. Preserve both
    /// words across the following calls, keeping the stack 16-byte aligned.
    /// Once all checks finish no more calls occur inside this loop.
    fn arrayRegions(self: *Assembler, p: *const LoopPlan) !void {
        for (p.regions[0..p.num_regions]) |region| {
            try self.emit(&.{ 0x4c, 0x89, 0xe7, 0xbe });
            try self.imm(u32, region.reg);
            try self.emit(&.{ 0x48, 0xba });
            try self.imm(u64, @bitCast(region.flags));
            try self.emit(&.{ 0x48, 0xb9 });
            try self.imm(u64, @intFromPtr(region.feedback));
            try self.emit(&.{ 0x41, 0xb8 });
            try self.imm(u32, region.kinds);
            try self.immRax(@import("execution.zig").arrayRegionEntry(self.hooks.array_region.?, region));
            try self.emit(&.{ 0xff, 0xd0, 0x50, 0x52 }); // call rax ; push rax ; push rdx
        }
        // R9..R11 hold bases, R8 the smallest available element count.
        try self.emit(&.{ 0x41, 0xb8 });
        try self.imm(u32, 0xffffffff);
        var slot = p.num_regions;
        while (slot > 0) {
            slot -= 1;
            if (slot < 3) {
                try self.emit(&.{ 0x5a, 0x41, 0x59 + slot });
            } else {
                try self.emit(&.{ 0x5a, 0x58, 0x49, 0x89 }); // pop rdx,rax ; spill base
                try self.callFrame(0, self.hooks.region_bases.? + 8 * (slot - 3));
            }
            if (p.regions[slot].dynamic) {
                try self.emit(&.{ 0x49, 0x89 }); // mov [r12+offset],rdx
                try self.callFrame(2, self.hooks.region_lengths.? + @as(u32, slot) * 8);
                continue;
            }
            try self.emit(&.{ 0x49, 0x39, 0xd0, 0x4c, 0x0f, 0x47, 0xc2 });
            if (p.regions[slot].flags.bound) {
                const dst = p.nodes[p.length].slot;
                try self.emit(&.{ 0xf2, if (dst >= 8) 0x4c else 0x48, 0x0f, 0x2a, 0xc2 | ((dst & 7) << 3) });
            }
        }
    }

    /// The pair loop reuses the scalar allocation. R9..R11 hold the
    /// first three regions, RSI/RDI the counter and end, RDX the start.
    pub fn pairSeparate(self: *Assembler, dst: u8, ds: u8, src: u8, ss: u8, skip: *std.ArrayList(u32)) !void {
        const x = 1 + dst;
        const y = 1 + src;
        var same: ?u32 = null;
        if (ds == ss) {
            try self.emit(&.{ 0x4d, 0x39, 0xc0 | (x << 3) | y });
            same = try self.branch(&.{ 0x0f, 0x84 });
        }
        try self.emit(&.{ 0x49, 0x8d, 0x04, (ds << 6) | 0x38 | x, 0x49, 0x39, 0xc0 | y });
        const after = try self.branch(&.{ 0x0f, 0x83 });
        try self.emit(&.{ 0x49, 0x8d, 0x04, (ss << 6) | 0x38 | y, 0x49, 0x39, 0xc0 | x });
        try skip.append(self.allocator, try self.branch(&.{ 0x0f, 0x82 }));
        if (same) |at| self.patch(at, self.position());
        self.patch(after, self.position());
    }

    pub fn unrollStart(self: *Assembler, p: *const LoopPlan, skip: *[5]u32) !u32 {
        if (!p.counter()) {
            const comparison = p.nodes[p.comparison];
            try self.emit(&.{ 0x41, 0xb8 });
            try self.imm(u32, 0xffffffff);
            try self.arrayCounter(p.nodes[comparison.left].slot, false, false, skip[0..2]);
            try self.arrayCounter(p.nodes[comparison.right].slot, true, comparison.op == .le, skip[2..4]);
        }
        try self.emit(&.{ 0x48, 0x39, 0xfe }); // cmp rsi,rdi
        skip[4] = try self.branch(&.{ 0x0f, 0x83 });
        try self.emit(&.{ 0x48, 0x89, 0xf2, 0x40, 0xf6, 0xc6, 1 }); // save start, test sil,1
        return self.branch(&.{ 0x0f, 0x85 });
    }
    pub fn unrollStep(self: *Assembler, head: ?u32) !u32 {
        try self.emit(&.{ 0x48, 0xff, 0xc6, 0x48, 0x39, 0xfe });
        const site = try self.branch(&.{ 0x0f, if (head != null) 0x82 else 0x83 });
        if (head) |pc| self.patch(site, pc);
        return site;
    }
    pub fn unrollStats(self: *Assembler, stats: u32, fields: u8) !void {
        if (!self.hooks.inline_counters) return;
        try self.emit(&.{ 0x48, 0x89, 0xf0, 0x48, 0x29, 0xd0, 0x49, 0x01, 0x87 }); // rax = index - start
        try self.counterOffset(stats);
        if (fields != 0) {
            try self.emit(&.{ 0x48, 0x69, 0xc0 });
            try self.imm(u32, fields);
            try self.emit(&.{ 0x49, 0x01, 0x87 });
            try self.counterOffset(self.hooks.property_hits_offset.?);
        }
    }

    fn exactRegisters(self: *Assembler, save: u16, store_regs: bool) !void {
        if (store_regs) {
            try self.emit(&.{ 0x56, 0x57, 0x41, 0x51, 0x41, 0x52 }); // rsi,rdi,r9,r10
            try self.ssaStack(80, true);
        }
        var mask = save;
        while (mask != 0) : (mask &= mask - 1) {
            const slot = @ctz(mask);
            try self.stackSlot(if (store_regs) 0x11 else 0x10, slot, slot);
        }
        if (!store_regs) {
            try self.ssaStack(80, false);
            try self.emit(&.{ 0x41, 0x5a, 0x41, 0x59, 0x5f, 0x5e });
        }
    }

    pub fn exactSum(self: *Assembler, e: @import("jit_exact.zig").Plan, stats: u32) !void {
        try self.emit(&.{ 0x48, 0x8d, 0x46, 32, 0x48, 0x39, 0xf8 }); // start+32 > end
        const small = try self.branch(&.{ 0x0f, 0x87 });
        try self.exactRegisters(e.save, true);
        // rdi=end, rsi=start, rdx/rcx=the two bases, xmm0=initial
        try self.emit(&.{ 0x4c, 0x89, 0xca, 0x4c, 0x89, if (e.dot) 0xd1 else 0xc9 });
        try self.moveFloat(0, e.sum);
        try self.immRax(e.address());
        try self.emit(&.{ 0xff, 0xd0 });
        try self.exactRegisters(e.save, false);
        try self.emit(&.{ 0x66, if (e.sum < 8) 0x48 else 0x4c, 0x0f, 0x6e, 0xc2 | ((e.sum & 7) << 3) }); // movq sum,rdx
        try self.emit(&.{ 0x48, 0x89, 0xf2, 0x48, 0x89, 0xc6 }); // rdx=start, rsi=next
        try self.vectorProgress(e.counter, false, stats, 0);
        self.patch(small, self.position());
    }

    pub fn pairBegin(self: *Assembler, skip: *std.ArrayList(u32)) !void {
        try self.emit(&.{ 0x48, 0x8d, 0x46, 1, 0x48, 0x39, 0xf8 }); // index+1 < end
        try skip.append(self.allocator, try self.branch(&.{ 0x0f, 0x83 }));
        try self.emit(&.{ 0x48, 0x89, 0xf2 });
    }
    pub fn pairBroadcast(self: *Assembler, slot: u8) !void {
        try self.sse(0x66, 0x14, slot, slot); // unpcklpd
    }
    pub fn pairIndex(self: *Assembler, index: u8, one: u8) !void {
        try self.moveFloat(15, one);
        try self.sse(0xf2, 0x58, 15, index);
        try self.sse(0x66, 0x14, index, 15);
    }
    pub fn pairMath(self: *Assembler, op: Op, dst: u8, x: u8, y: u8) !void {
        try self.moveFloat(dst, x);
        try self.sse(0x66, switch (op) {
            .add => 0x58,
            .sub => 0x5c,
            .mul => 0x59,
            .div => 0x5e,
            .neg => 0x57,
            else => unreachable,
        }, dst, y);
    }
    pub fn pairReduction(self: *Assembler, op: Op, x: u8, y: u8) !void {
        const operation: u8 = if (op == .add) 0x58 else 0x5c;
        try self.sse(0xf2, operation, x, y);
        try self.rex(15, y);
        try self.emit(&.{ 0x0f, 0x12, 0xf8 | (y & 7) }); // movhlps xmm15,y
        try self.sse(0xf2, operation, x, 15);
    }
    fn pairMemory(self: *Assembler, prefix: u8, op: u8, reg: u8, sib: u8) !void {
        if (prefix != 0) try self.emit(&.{prefix});
        try self.emit(&.{ if (reg < 8) 0x41 else 0x45, 0x0f, op, 4 | ((reg & 7) << 3), sib });
    }
    // A hole or a non-number is unordered. Raw typed data can also
    // contain a NaN payload that must go through scalar canonicalization.
    fn orderedPair(self: *Assembler, src: u8, scalar_path: *std.ArrayList(u32)) !void {
        try self.moveFloat(15, src);
        try self.sse(0x66, 0xc2, 15, src);
        try self.emit(&.{ 3, 0x66, 0x41, 0x0f, 0x50, 0xc7, 0x85, 0xc0 }); // cmpunordpd; movmskpd; test
        try scalar_path.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
    }
    pub fn pairGet(self: *Assembler, base: u8, kind: bc.Indexed, dst: u8, scalar_path: *std.ArrayList(u32)) !void {
        const sib = try self.regionAddress(kind, base);
        switch (kind) {
            .dense, .float64 => try self.pairMemory(0x66, 0x10, dst, sib),
            .float32 => try self.pairMemory(0, 0x5a, dst, sib),
            .int32 => return self.pairMemory(0xf3, 0xe6, dst, sib),
            .uint32 => {
                // Bias signed conversion by 2^31 to cover all unsigned values.
                try self.pairMemory(0xf3, 0x7e, dst, sib);
                try self.xmmConstant(15, .{ .bits = 0x8000000080000000 });
                try self.sse(0x66, 0x57, dst, 15);
                try self.sse(0xf3, 0xe6, dst, dst);
                try self.xmmConstant(15, V.num(2147483648.0));
                try self.pairBroadcast(15);
                return self.sse(0x66, 0x58, dst, 15);
            },
            else => unreachable,
        }
        try self.orderedPair(dst, scalar_path);
    }
    pub fn checkBroadcast(self: *Assembler, slot: u8, path: *std.ArrayList(u32)) !void {
        try self.orderedPair(slot, path);
    }
    pub fn pairSet(self: *Assembler, base: u8, kind: bc.Indexed, src: u8, checked: bool, ordered: bool, scalar_path: *std.ArrayList(u32)) !void {
        const sib = try self.regionAddress(kind, base);
        if (kind == .int32 or kind == .uint32) {
            try self.sse(0x66, 0xe6, 15, src); // cvttpd2dq
            // INT_MIN is also the sentinel on invalid conversion. In
            // either case the scalar path handles JS ToInt32 exactly.
            try self.emit(&.{ 0x66, 0x4c, 0x0f, 0x7e, 0xf8 });
            for (0..2) |lane| {
                if (lane == 1) try self.emit(&.{ 0x48, 0xc1, 0xe8, 32 });
                try self.emit(&.{ 0x3d, 0, 0, 0, 0x80 });
                try scalar_path.append(self.allocator, try self.branch(&.{ 0x0f, 0x84 }));
            }
            return self.pairMemory(0x66, 0xd6, 15, sib);
        }
        if (kind == .dense and !checked) {
            try self.emit(&.{ 0x49, 0x8d, 0x4d, 4, 0x49, 0x39, 0x0c, sib });
            try scalar_path.append(self.allocator, try self.branch(&.{ 0x0f, 0x84 }));
            try self.emit(&.{ 0x49, 0x39, 0x4c, sib, 8 });
            try scalar_path.append(self.allocator, try self.branch(&.{ 0x0f, 0x84 }));
        }
        if (!ordered) try self.orderedPair(src, scalar_path);
        if (kind == .float32) {
            try self.sse(0x66, 0x5a, 15, src);
            return self.pairMemory(0x66, 0xd6, 15, sib);
        }
        try self.pairMemory(0x66, 0x11, src, sib);
    }
    pub fn pairEnd(self: *Assembler, head: u32, counter: u8, one: u8, uses_index: bool, stats: u32, calls: u8, scalar_path: *std.ArrayList(u32)) !void {
        if (uses_index) {
            try self.moveFloat(15, one);
            try self.sse(0x66, 0x58, 15, 15);
            try self.sse(0x66, 0x58, counter, 15);
        }
        try self.emit(&.{ 0x48, 0x83, 0xc6, 2, 0x48, 0x8d, 0x46, 1, 0x48, 0x39, 0xf8 });
        self.patch(try self.branch(&.{ 0x0f, 0x82 }), head);
        for (scalar_path.items) |site| self.patch(site, self.position());
        try self.vectorProgress(counter, uses_index, stats, calls);
    }

    const SumPlan = @import("jit_reduction.zig").Plan;

    pub fn wideCharacters(self: *Assembler) !u32 {
        try self.emit(&.{ 0x41, 0x80 });
        try self.callFrame(7, self.hooks.region_kinds.?);
        try self.imm(u8, @backingInt(bc.Indexed.ascii));
        return self.branch(&.{ 0x0f, 0x85 });
    }

    fn repeatPattern(self: *Assembler, slot: u8, bits: u64) !void {
        try self.xmmConstant(slot, .{ .bits = bits });
        try self.sse(0x66, 0x6c, slot, slot); // punpcklqdq
    }

    fn scaleWord(self: *Assembler, factor: u32) !void {
        if (factor == 1) return;
        try self.emit(&.{ 0x69, 0xc0 }); // imul eax,eax,imm32
        try self.imm(u32, factor);
    }

    fn applyWord(self: *Assembler, reg: u8, m: @import("jit_word_reduction.zig").Transform) !void {
        switch (m.op) {
            .add, .sub => {
                const code: u8 = if (m.op == .add) 0xc0 else 0xe8;
                const value: i32 = @bitCast(m.bits);
                if (std.math.cast(i8, value)) |small| {
                    try self.emit(&.{ 0x83, code | reg, @bitCast(small) });
                } else {
                    try self.emit(&.{ 0x81, code | reg });
                    try self.imm(u32, m.bits);
                }
            },
            .bor, .bxor, .band => {
                const code: u8 = if (m.op == .bor) 0xc8 else if (m.op == .band) 0xe0 else 0xf0;
                try self.emit(&.{ 0x81, code | reg });
                try self.imm(u32, m.bits);
            },
            .shl, .shr, .ushr => {
                const distance: u8 = @intCast(m.bits & 31);
                const code: u8 = if (m.op == .shl) 0xe0 else if (m.op == .shr) 0xf8 else 0xe8;
                try self.emit(&.{ 0xc1, code | reg, distance });
            },
            else => unreachable,
        }
    }

    // AVX2 has eight 32-bit lanes. Lane j accumulates every eighth
    // input group, and lane seven starts with the caller's seed.
    // The final dot product restores the original input order.
    fn foldBytes(self: *Assembler, m: u32) !u32 {
        const pairs = std.math.cast(i8, @as(i32, @bitCast(m))) != null;
        const width: u8 = if (pairs) 32 else 8;
        const step = if (pairs) m *% m *% m *% m else m;
        var weights: [8]u32 = undefined;
        var advance: u32 = 1;
        for (0..weights.len) |i| {
            weights[weights.len - 1 - i] = advance;
            advance *%= step;
        }

        // Signed comparison so an end smaller than the block width
        // skips the vector loop, including when the initial index is zero.
        try self.emit(&.{ 0x48, 0x8d, 0x4f, 0 -% width, 0x48, 0x39, 0xce });
        const short = try self.branch(&.{ 0x0f, 0x8f });
        try self.emit(&.{ 0xc5, 0x79, 0x6e, 0xe0 }); // vmovd xmm12,eax
        try self.emit(&.{ 0xc4, 0x42, 0x7d, 0x58, 0xe4 }); // vpbroadcastd ymm12,xmm12
        try self.emit(&.{ 0xc4, 0x41, 0x05, 0xef, 0xff }); // vpxor ymm15,ymm15,ymm15
        try self.emit(&.{ 0xc4, 0x43, 0x05, 0x02, 0xe4, 0x80 }); // vpblendd ymm12,ymm15,ymm12,128
        const pair = if (pairs) try self.branch(&.{ 0xc4, 0x62, 0x7d, 0x58, 0x15 }) else null;
        const quad = if (pairs) try self.branch(&.{ 0xc4, 0x62, 0x7d, 0x58, 0x1d }) else null;
        const factor = try self.branch(&.{ 0xc4, 0x62, 0x7d, 0x58, 0x2d }); // vpbroadcastd ymm13,[rip+advance]
        const head = self.position();
        try self.emit(&.{ 0xc4, 0x42, 0x1d, 0x40, 0xe5 }); // vpmulld ymm12,ymm12,ymm13
        if (pairs) {
            // (a*m+b)*m² + (c*m+d). The first add cannot saturate
            // for unsigned bytes and a signed byte coefficient, since
            // both sums lie in [-32640,32640]. m² fits a signed word.
            try self.emit(&.{ 0xc4, 0x41, 0x7e, 0x6f, 0x3c, 0x31 }); // vmovdqu ymm15,[r9+rsi]
            try self.emit(&.{ 0xc4, 0x42, 0x05, 0x04, 0xfa }); // vpmaddubsw ymm15,ymm15,ymm10
            try self.emit(&.{ 0xc4, 0x41, 0x05, 0xf5, 0xfb }); // vpmaddwd ymm15,ymm15,ymm11
        } else {
            try self.emit(&.{ 0xc4, 0x42, 0x7d, 0x31, 0x3c, 0x31 }); // vpmovzxbd ymm15,[r9+rsi]
        }
        try self.emit(&.{ 0xc4, 0x41, 0x1d, 0xfe, 0xe7 }); // vpaddd ymm12,ymm12,ymm15
        try self.emit(&.{ 0x48, 0x83, 0xc6, width, 0x48, 0x39, 0xce });
        self.patch(try self.branch(&.{ 0x0f, 0x8e }), head);
        const dot = try self.branch(&.{ 0xc4, 0x62, 0x1d, 0x40, 0x25 }); // vpmulld ymm12,ymm12,[rip+weights]
        try self.emit(&.{ 0xc4, 0x43, 0x7d, 0x39, 0xe7, 1 }); // vextracti128 xmm15,ymm12,1
        try self.emit(&.{ 0xc4, 0x41, 0x19, 0xfe, 0xe7 }); // vpaddd xmm12,xmm12,xmm15
        try self.emit(&.{ 0xc5, 0xf8, 0x77 }); // vzeroupper
        for (0..2) |_| try self.emit(&.{ 0x66, 0x45, 0x0f, 0x38, 0x02, 0xe4 }); // phaddd xmm12,xmm12
        try self.emit(&.{ 0x66, 0x44, 0x0f, 0x7e, 0xe0 }); // movd eax,xmm12
        try self.emit(&.{ 0x48, 0x39, 0xfe });
        const complete = try self.branch(&.{ 0x0f, 0x84 });
        const tail = try self.decisionJump();

        if (pairs) {
            self.patch(pair.?, self.position());
            try self.imm(u32, ((m & 255) | 0x100) * 0x10001);
            self.patch(quad.?, self.position());
            try self.imm(u32, (m *% m) | 0x10000);
        }
        self.patch(factor, self.position());
        try self.imm(u32, advance);
        self.patch(dot, self.position());
        for (weights) |weight| try self.imm(u32, weight);
        self.resolveCall(short);
        self.resolveCall(tail);
        return complete;
    }

    pub fn reduceWords(self: *Assembler, p: @import("jit_word_reduction.zig"), kind: bc.Indexed, stats: u32) !void {
        // RSI/RDI are validated induction bounds. Leave the scalar
        // counter and the sign of an initial zero alone on an empty loop.
        try self.emit(&.{ 0x48, 0x39, 0xfe });
        const empty = try self.branch(&.{ 0x0f, 0x83 });
        try self.emit(&.{ 0xf2, if (p.total >= 8) 0x49 else 0x48, 0x0f, 0x2c, 0xc0 | (p.total & 7) });
        if (p.unsigned) try self.emit(&.{ 0x89, 0xc0 }) else try self.emit(&.{ 0x48, 0x63, 0xc0 });
        try self.emit(&.{ 0xf2, 0x4c, 0x0f, 0x2a, 0xf8 }); // cvtsi2sd xmm15,rax
        try self.sse(0x66, 0x2e, p.total, 15);
        const fraction = try self.branch(&.{ 0x0f, 0x85 });
        const unordered = try self.branch(&.{ 0x0f, 0x8a });
        try self.emit(&.{ 0x48, 0x89, 0xf2 }); // rdx = first index
        var complete: ?u32 = null;
        if (comptime std.Target.x86.featureSetHas(@import("builtin").cpu.features, .avx2)) {
            if (p.live_slots <= 10) {
                if (p.byteMultiplier(kind)) |m| complete = try self.foldBytes(m);
            }
        }
        const head = self.position();
        var retry: ?u32 = null;
        // ECX receives a sign- or zero-extended element from R9.
        switch (kind) {
            .dense => if (p.exact_item) {
                // Only one region is live. Use R10 for a bit-exact round
                // trip through i32. Negative zero can take the scalar loop.
                try self.emit(&.{ 0xf2, 0x41, 0x0f, 0x2c, 0x0c, 0xf1 }); // cvttsd2si ecx,[r9+rsi*8]
                try self.sse(0x66, 0xef, 15, 15);
                try self.emit(&.{ 0xf2, 0x44, 0x0f, 0x2a, 0xf9 }); // cvtsi2sd xmm15,ecx
                try self.emit(&.{ 0x66, 0x4d, 0x0f, 0x7e, 0xfa }); // movq r10,xmm15
                try self.emit(&.{ 0x4d, 0x3b, 0x14, 0xf1 }); // cmp r10,[r9+rsi*8]
                retry = try self.branch(&.{ 0x0f, 0x85 });
            } else {
                // CVTTSD2SI returns INT64_MIN on failure (including holes
                // and tags). Subtracting one overflows only for that value.
                try self.emit(&.{ 0xf2, 0x49, 0x0f, 0x2c, 0x0c, 0xf1 }); // cvttsd2si rcx,[r9+rsi*8]
                try self.emit(&.{ 0x48, 0x83, 0xf9, 1 }); // cmp rcx,1
                retry = try self.branch(&.{ 0x0f, 0x80 });
            },
            .int8, .uint8, .ascii => try self.emit(&.{ 0x41, 0x0f, if (kind == .int8) 0xbe else 0xb6, 0x0c, 0x31 }),
            .int16, .uint16 => try self.emit(&.{ 0x41, 0x0f, if (kind == .int16) 0xbf else 0xb7, 0x0c, 0x71 }),
            .int32, .uint32 => try self.emit(&.{ 0x41, 0x8b, 0x0c, 0xb1 }),
            else => unreachable,
        }
        if (p.items > 1) try self.emit(&.{ 0x41, 0x89, 0xca }); // mov r10d,ecx
        var reload = false;
        for (p.steps[0..p.len], 0..) |s, i| {
            if (s.constant) |bits| {
                if (s.op == .mul) try self.scaleWord(bits) else if (s.immediate() != null) try self.applyWord(0, .{ .op = s.op, .bits = bits });
                continue;
            }
            if (reload) try self.emit(&.{ 0x44, 0x89, 0xd1 }); // mov ecx,r10d
            reload = s.immediate() != null;
            if (reload) try self.applyWord(1, s.filter.?);
            if (i + 1 == p.len and p.wide != null) {
                const w = p.wide.?;
                if (w.state_unsigned) try self.emit(&.{ 0x89, 0xc0 }) else try self.emit(&.{ 0x48, 0x63, 0xc0 });
                if (w.input_unsigned) try self.emit(&.{ 0x89, 0xc9 }) else try self.emit(&.{ 0x48, 0x63, 0xc9 });
                try self.emit(&.{0x48});
            }
            switch (s.op) {
                .add => try self.emit(&.{ 0x01, 0xc8 }),
                .sub => try self.emit(&.{ 0x29, 0xc8 }),
                .band => try self.emit(&.{ 0x21, 0xc8 }),
                .bor => try self.emit(&.{ 0x09, 0xc8 }),
                .bxor => try self.emit(&.{ 0x31, 0xc8 }),
                .mul => try self.emit(&.{ 0x0f, 0xaf, 0xc1 }),
                else => unreachable,
            }
        }
        try self.emit(&.{ 0x48, 0xff, 0xc6, 0x48, 0x39, 0xfe });
        self.patch(try self.branch(&.{ 0x0f, 0x82 }), head);
        if (complete) |at| self.resolveCall(at);
        if (!p.unsigned and p.wide == null) try self.emit(&.{ 0x48, 0x63, 0xc0 });
        try self.emit(&.{ 0xf2, if (p.total >= 8) 0x4c else 0x48, 0x0f, 0x2a, 0xc0 | ((p.total & 7) << 3) });
        try self.vectorProgress(p.counter, false, stats, 0);
        if (retry) |at| {
            const done = try self.decisionJump();
            self.resolveCall(at);
            // The read-only scan has left the source and both scalar
            // loop registers untouched. Retry from the original index.
            try self.emit(&.{ 0x48, 0x89, 0xd6 }); // mov rsi,rdx
            self.resolveCall(done);
        }
        self.resolveCall(empty);
        self.resolveCall(fraction);
        self.resolveCall(unordered);
    }

    pub fn sumIntegers(self: *Assembler, p: SumPlan, kind: bc.Indexed, stats: u32) !void {
        const shift = kind.scale();
        // Keep the loop backedge and bounds check outside two full word
        // vectors. Any remaining words take the existing ordered tail.
        const vectors: u8 = if (shift == 2) 2 else 1;
        const lanes = (vectors * 16) >> @intCast(shift);
        const total = p.sum;
        // Save the starting index. RSI/RDI are validated unsigned 32-bit
        // counters and RCX holds the last complete SIMD group's start.
        try self.emit(&.{ 0x48, 0x89, 0xf2, 0x48, 0x8d, 0x4f, 0 -% lanes });
        try self.emit(&.{ 0x48, 0x39, 0xce });
        const short = try self.branch(&.{ 0x0f, 0x8f });
        var long: ?u32 = null;
        if (shift == 2) {
            try self.emit(&.{ 0x48, 0x81, 0xff });
            try self.imm(u32, SumPlan.word_limit);
            long = try self.branch(&.{ 0x0f, 0x87 });
        }
        // Discard the sign bit and require magnitude below 2^52. This
        // also rejects infinities and NaNs before the integer conversion.
        try self.emit(&.{ 0x66, if (total < 8) 0x48 else 0x4c, 0x0f, 0x7e, 0xc0 | ((total & 7) << 3) });
        try self.emit(&.{ 0x48, 0xd1, 0xe0, 0x48, 0xc1, 0xe8, 53, 0x3d });
        try self.imm(u32, SumPlan.max_exponent);
        const magnitude = try self.branch(&.{ 0x0f, 0x83 });
        try self.emit(&.{ 0xf2, if (total < 8) 0x48 else 0x49, 0x0f, 0x2c, 0xc0 | (total & 7) });
        try self.emit(&.{ 0xf2, 0x4c, 0x0f, 0x2a, 0xf8 }); // cvtsi2sd xmm15,rax
        try self.sse(0x66, 0x2e, total, 15);
        const fraction = try self.branch(&.{ 0x0f, 0x85 });
        try self.sse(0x66, 0xef, 14, 14); // xmm14 = two widening sums
        // Widening a word vector yields two independent pairs. Keep
        // their carry chains separate until the horizontal reduction.
        if (shift == 2) try self.sse(0x66, 0xef, 11, 11);
        try self.sse(0x66, 0xef, 13, 13);
        if (kind == .int8) try self.repeatPattern(10, 0x8080808080808080);
        if (kind == .uint16) try self.repeatPattern(10, 0x8000800080008000);
        if (shift == 1) try self.repeatPattern(11, 0x0001000100010001);

        const head = self.position();
        for (0..vectors) |chunk| {
            // movdqu xmm15,[r9+rsi*stride+chunk*16]
            if (chunk == 0)
                try self.emit(&.{ 0xf3, 0x45, 0x0f, 0x6f, 0x3c, (shift << 6) | 0x31 })
            else
                try self.emit(&.{ 0xf3, 0x45, 0x0f, 0x6f, 0x7c, (shift << 6) | 0x31, 16 });
            if (kind == .int8 or kind == .uint16) try self.sse(0x66, 0xef, 15, 10);
            if (shift == 0) {
                try self.sse(0x66, 0xf6, 15, 13); // psadbw against zero
            } else {
                if (shift == 1) try self.sse(0x66, 0xf5, 15, 11); // pmaddwd with ones
                if (kind != .uint32) {
                    try self.moveFloat(13, 15);
                    try self.emit(&.{ 0x66, 0x41, 0x0f, 0x72, 0xe5, 31 }); // psrad xmm13,31
                }
                try self.moveFloat(12, 15);
                try self.sse(0x66, 0x62, 15, 13); // punpckldq
                try self.sse(0x66, 0x6a, 12, 13); // punpckhdq
                try self.sse(0x66, 0xd4, if (shift == 2) 11 else 14, 12);
            }
            try self.sse(0x66, 0xd4, 14, 15);
        }
        try self.emit(&.{ 0x48, 0x83, 0xc6, lanes, 0x48, 0x39, 0xce });
        self.patch(try self.branch(&.{ 0x0f, 0x8e }), head);

        if (shift == 2) try self.sse(0x66, 0xd4, 14, 11);
        try self.emit(&.{ 0x66, 0x45, 0x0f, 0x70, 0xfe, 0x4e }); // exchange low/high qwords
        try self.sse(0x66, 0xd4, 15, 14);
        try self.emit(&.{ 0x66, 0x4c, 0x0f, 0x7e, 0xf8 }); // movq rax,xmm15
        if (kind == .int8 or kind == .uint16) {
            // Undo the lane bias for precisely the processed prefix.
            try self.emit(&.{ 0x48, 0x89, 0xf1, 0x48, 0x29, 0xd1, 0x48, 0xc1, 0xe1, if (kind == .int8) 7 else 15 });
            try self.emit(&.{ 0x48, if (kind == .int8) 0x29 else 0x01, 0xc8 });
        }
        try self.emit(&.{ 0xf2, 0x4c, 0x0f, 0x2a, 0xf8 });
        try self.sse(0xf2, 0x58, total, 15);
        try self.vectorProgress(p.counter, false, stats, 0);
        self.resolveCall(short);
        self.resolveCall(fraction);
        self.resolveCall(magnitude);
        if (long) |at| self.resolveCall(at);
    }

    fn scanPrefix(self: *Assembler, p: @import("jit_scan.zig").Plan, stats: u32) !void {
        const lanes = p.lanes();
        const scale = p.kind.scale() << 6;
        // RDX holds the original index, RCX the last full group's start.
        // Both counters fit in u32, so an end below lanes compares negative.
        try self.emit(&.{ 0x48, 0x89, 0xf2, 0x48, 0x8d, 0x4f, 0 -% lanes });
        try self.emit(&.{ 0x48, 0x39, 0xce });
        const short = try self.branch(&.{ 0x0f, 0x8f });
        const head = self.position();
        try self.emit(&.{ 0xf3, 0x45, 0x0f, 0x6f, 0x3c, scale | 0x31 }); // movdqu xmm15,[r9+rsi*stride]
        try self.emit(&.{ 0xf3, 0x45, 0x0f, 0x6f, 0x34, scale | 0x32 }); // movdqu xmm14,[r10+rsi*stride]
        switch (p.kind) {
            .float32 => try self.emit(&.{ 0x45, 0x0f, 0xc2, 0xfe, 0 }), // cmpeqps
            .float64 => try self.emit(&.{ 0x66, 0x45, 0x0f, 0xc2, 0xfe, 0 }), // cmpeqpd
            else => try self.emit(&.{ 0x66, 0x45, 0x0f, 0x74, 0xfe }), // pcmpeqb
        }
        try self.emit(&.{ 0x66, 0x41, 0x0f, 0xd7, 0xc7, 0x3d }); // pmovmskb eax,xmm15
        try self.imm(u32, 0xffff);
        const unequal = try self.branch(&.{ 0x0f, 0x85 });
        try self.emit(&.{ 0x48, 0x83, 0xc6, lanes, 0x48, 0x39, 0xce });
        self.patch(try self.branch(&.{ 0x0f, 0x8e }), head);
        self.patch(unequal, self.position());
        try self.vectorProgress(p.counter, false, stats, 0);
        self.patch(short, self.position());
    }

    // Keep the original floating-point index (including negative zero)
    // when no group completed. Rebuild it only after advancing.
    fn vectorProgress(self: *Assembler, counter: u8, uses_index: bool, stats: u32, calls: u8) !void {
        try self.emit(&.{ 0x48, 0x89, 0xf0, 0x48, 0x29, 0xd0 }); // completed iterations
        const empty = try self.branch(&.{ 0x0f, 0x84 });
        if (self.hooks.inline_counters) {
            try self.emit(&.{ 0x49, 0x01, 0x87 });
            try self.counterOffset(stats);
            if (calls != 0) {
                if (calls > 1) try self.emit(&.{ 0x48, 0x6b, 0xc0, calls }); // imul rax,rax,calls
                try self.emit(&.{ 0x49, 0x01, 0x87 });
                try self.counterOffset(self.hooks.inline_hits.?);
            }
        }
        if (!uses_index) try self.emit(&.{ 0xf2, if (counter < 8) 0x48 else 0x4c, 0x0f, 0x2a, 0xc6 | ((counter & 7) << 3) });
        self.patch(empty, self.position());
    }

    fn arrayCounter(self: *Assembler, src: u8, limit: bool, inclusive: bool, guards: []u32) !void {
        const dst: u8 = if (limit) 7 else 6; // RDI = end, RSI = index
        try self.emit(&.{ 0xf2, if (src >= 8) 0x49 else 0x48, 0x0f, 0x2c, 0xc0 | (dst << 3) | (src & 7) });
        // Unsigned bound also rejects negative and invalid conversions.
        try self.emit(&.{ 0x4c, 0x39, 0xc0 | dst });
        guards[0] = try self.branch(&.{ 0x0f, if (inclusive) 0x83 else 0x87 });
        try self.emit(&.{ 0xf2, 0x4c, 0x0f, 0x2a, 0xf8 | dst }); // cvtsi2sd xmm15,dst
        try self.sse(0x66, 0x2e, 15, src);
        guards[1] = try self.branch(&.{ 0x0f, 0x85 });
        if (inclusive) try self.emit(&.{ 0x48, 0xff, 0xc7 });
    }

    fn regionAddress(self: *Assembler, kind: bc.Indexed, base: Index) !u8 {
        if (base >= 3) {
            try self.emit(&.{ 0x4d, 0x8b }); // r8 is free after the bounds check
            try self.callFrame(0, self.hooks.region_bases.? + 8 * (base - 3));
        }
        if (kind == .map_value) {
            try self.emit(&.{ 0x48, 0x8d, 0x04, 0x36 }); // lea rax,[rsi+rsi], key/value pairs
            return 0xc0 | (if (base < 3) @as(u8, @intCast(base + 1)) else 0);
        }
        return (kind.scale() << 6) | 0x30 | (if (base < 3) @as(u8, @intCast(base + 1)) else 0);
    }
    fn denseGuard(self: *Assembler, sib: u8, present: bool, bailouts: *std.ArrayList(u32)) !void {
        try self.emit(&.{ 0x49, 0x8b, 0x04, sib });
        if (present) {
            try self.emit(&.{ 0x49, 0x8d, 0x55, 4, 0x48, 0x39, 0xd0 }); // cmp rax,empty
        } else try self.emit(&.{ 0x4c, 0x39, 0xe8 }); // cmp rax,number boundary
        try bailouts.append(self.allocator, try self.branch(&.{ 0x0f, if (present) 0x84 else 0x83 }));
    }

    /// Resolve a checked element into rdx and its layout into ecx.
    pub fn memberReceiver(self: *Assembler, p: *const LoopPlan, node: loop.Node, bailouts: *std.ArrayList(u32)) Allocator.Error!void {
        if (node.member_parent != 255) {
            try self.memberAddress(p, p.nodes[node.member_parent], bailouts);
            try self.emit(&.{ 0x48, 0x8b, 0x14, 0x0a }); // mov rdx,[rdx+rcx]
        } else {
            const sib = try self.regionAddress(.dense, node.reg);
            try self.emit(&.{ 0x49, 0x8b, 0x14, sib });
        }
        try self.emit(&.{ 0x48, 0x89, 0xd1, 0x48, 0xc1, 0xe9, 48, 0x66, 0x81, 0xf9 });
        try self.imm(u16, @backingInt(@import("value.zig").Tag.object));
        try bailouts.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
        try self.untag(2);
        try self.emit(&.{0x8b});
        try self.memSlot(1, 2, @offsetOf(Object, "shape"));
    }

    // Keep rdx live while reading consecutive fields.
    pub fn directMember(self: *Assembler, entry: bc.PropertyEntry, slot: u8, misses: *std.ArrayList(u32)) !void {
        const direct = entry.embedded();
        if (direct == null) {
            try self.emit(&.{ 0x48, 0x8b });
            try self.memSlot(0, 2, Object.values_offset);
        }
        try self.emit(&.{ 0x48, 0x8b });
        try self.memSlot(0, if (direct != null) 2 else 0, direct orelse entry.offset);
        try self.emit(&.{ 0x4c, 0x39, 0xe8 });
        try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x83 }));
        try self.ssaBits(slot, false);
    }

    fn memberAddress(self: *Assembler, p: *const LoopPlan, node: loop.Node, bailouts: *std.ArrayList(u32)) Allocator.Error!void {
        try self.memberReceiver(p, node, bailouts);
        try self.emit(&.{ 0x83, 0xf9, @import("shapes.zig").array });
        if (node.member_index != 255) {
            try bailouts.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
            const items = Object.items_offset + @offsetOf(std.ArrayList(V), "items");
            try self.emit(&.{ 0x48, 0x83, 0xba }); // cmp qword [rdx + len],index
            try self.imm(u32, items + sliceOffset([]V, "len"));
            try self.emit(&.{node.member_index});
            try bailouts.append(self.allocator, try self.branch(&.{ 0x0f, 0x86 }));
            try self.emit(&.{ 0x48, 0x8b, 0x92 });
            try self.imm(u32, items + sliceOffset([]V, "ptr"));
            try self.emit(&.{0xb9});
            try self.imm(u32, @as(u32, node.member_index) * 8);
            return;
        }
        try bailouts.append(self.allocator, try self.branch(&.{ 0x0f, 0x86 })); // dictionary or array
        try self.namedEntry(node.member.?, 0, node.value, bailouts);
        try self.emit(&.{ 0x41, 0x8b, 0x48, @offsetOf(bc.PropertyEntry, "offset"), 0x48, 0x8b, 0x92 });
        try self.imm(u32, Object.values_offset);
    }

    pub fn elementMember(self: *Assembler, p: *const LoopPlan, node: loop.Node, bailouts: *std.ArrayList(u32)) !void {
        try self.memberAddress(p, node, bailouts);
        if (node.member_next != 255) {
            try self.emit(&.{ 0x48, 0x8d, 0x04, 0x0a, 0x49, 0x89 }); // save rdx+rcx
            try self.callFrame(0, self.hooks.field_slots.? + @as(u32, node.member_slot) * 8);
        }
        if (node.last == 0) return;
        const xmm = node.slot;
        try self.emit(&.{ 0x48, 0x8b, 0x04, 0x0a, 0x4c, 0x39, 0xe8 }); // cmp [rdx+rcx],number boundary
        if (node.truth_test) {
            const is_numeric = try self.branch(&.{ 0x0f, 0x82 });
            try self.emit(&.{ 0x4c, 0x29, 0xe8, 0x48, 0x83, 0xf8, 3 }); // sub rax,r13; cmp rax,3
            try bailouts.append(self.allocator, try self.branch(&.{ 0x0f, 0x87 }));
            try self.emit(&.{ 0x83, 0xf8, 1, 0x0f, 0x94, 0xc0, 0x0f, 0xb6, 0xc0 }); // true is tag + 1
            try self.emit(&.{0xf2});
            if (xmm >= 8) try self.emit(&.{0x44});
            try self.emit(&.{ 0x0f, 0x2a, 0xc0 | ((xmm & 7) << 3) });
            const done = try self.branch(&.{0xe9});
            self.patch(is_numeric, self.position());
            try self.emit(&.{ 0x66, if (xmm < 8) 0x48 else 0x4c, 0x0f, 0x6e, 0xc0 | ((xmm & 7) << 3) });
            self.patch(done, self.position());
        } else {
            try bailouts.append(self.allocator, try self.branch(&.{ 0x0f, 0x83 }));
            try self.emit(&.{ 0x66, if (xmm < 8) 0x48 else 0x4c, 0x0f, 0x6e, 0xc0 | ((xmm & 7) << 3) });
        }
    }

    fn arrayAccess(self: *Assembler, kind: bc.Indexed, base: Index, write: bool, checked: bool, xmm: u8, dynamic: ?u8, bailouts: *std.ArrayList(u32)) !void {
        var sib = try self.regionAddress(kind, base);
        if (dynamic) |src| {
            // Convert a Number to rcx. The unsigned bound also rejects
            // negatives and the CVTTSD2SI sentinel. Round-trip fractions.
            try self.emit(&.{ 0xf2, if (src >= 8) 0x49 else 0x48, 0x0f, 0x2c, 0xc8 | (src & 7) });
            try self.emit(&.{ 0x49, 0x3b });
            try self.callFrame(1, self.hooks.region_lengths.? + base * 8);
            try bailouts.append(self.allocator, try self.branch(&.{ 0x0f, 0x83 }));
            try self.emit(&.{ 0xf2, 0x4c, 0x0f, 0x2a, 0xf9 });
            try self.sse(0x66, 0x2e, 15, src);
            try bailouts.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
            sib = (sib & 0xc7) | 0x08;
        }
        const modrm: u8 = 4 | ((xmm & 7) << 3);
        const rex_byte: u8 = if (xmm < 8) 0x41 else 0x45;
        if (kind == .dense or kind == .map_value) {
            if (!checked) try self.denseGuard(sib, write, bailouts);
            if (write or checked) {
                try self.emit(&.{ 0xf2, rex_byte, 0x0f, if (write) 0x11 else 0x10, modrm, sib });
            } else {
                try self.emit(&.{ 0x66, if (xmm < 8) 0x48 else 0x4c, 0x0f, 0x6e, 0xc0 | ((xmm & 7) << 3) });
            }
        } else if (kind == .float64 or kind == .float32) {
            if (write) {
                if (kind == .float64) try self.emit(&.{ 0xf2, rex_byte, 0x0f, 0x11, modrm, sib }) else {
                    try self.sse(0xf2, 0x5a, 15, xmm);
                    try self.emit(&.{ 0xf3, 0x45, 0x0f, 0x11, 0x3c, sib });
                }
            } else {
                if (kind == .float64) try self.emit(&.{ 0xf2, rex_byte, 0x0f, 0x10, modrm, sib }) else try self.emit(&.{ 0xf3, rex_byte, 0x0f, 0x5a, modrm, sib });
                // Raw floating-point bytes may carry a payload overlapping
                // a value tag. Always canonicalize before exposing it to JS.
                try self.sse(0x66, 0x2e, xmm, xmm);
                const ordered = try self.branch(&.{ 0x0f, 0x8b });
                try self.xmmConstant(xmm, V.nan);
                self.patch(ordered, self.position());
            }
        } else if (write) {
            try self.truncate32(xmm);
            if (kind.scale() == 1) try self.emit(&.{0x66});
            try self.emit(&.{ 0x41, if (kind.scale() == 0) 0x88 else 0x89, 4, sib });
        } else {
            if (kind.scale() == 2) try self.emit(&.{ 0x41, 0x8b, 4, sib }) else {
                const op: u8 = switch (kind) {
                    .int8 => 0xbe,
                    .uint8, .ascii => 0xb6,
                    .int16 => 0xbf,
                    .uint16 => 0xb7,
                    else => unreachable,
                };
                try self.emit(&.{ 0x41, 0x0f, op, 4, sib });
            }
            try self.sse(0x66, 0xef, xmm, xmm);
            if (kind == .uint32) try self.emit(&.{ 0xf2, if (xmm >= 8) 0x4c else 0x48, 0x0f, 0x2a, 0xc0 | ((xmm & 7) << 3) }) else try self.sse(0xf2, 0x2a, xmm, 0);
        }
    }

    fn fieldValue(self: *Assembler, slot: u32, xmm: u8, write: bool) !void {
        try self.emit(&.{ 0x49, 0x8b }); // mov rax,[r12+offset]
        try self.callFrame(0, self.hooks.field_slots.? + slot * 8);
        try self.emit(&.{0xf2});
        try self.rex(xmm, 0);
        try self.emit(&.{ 0x0f, if (write) 0x11 else 0x10, (xmm & 7) << 3 });
    }
    fn fieldStats(self: *Assembler, n: u8) !void {
        if (n == 0 or !self.hooks.inline_counters) return;
        try self.emit(&.{ 0x49, 0x83, 0x87 });
        try self.counterOffset(self.hooks.property_hits_offset.?);
        try self.emit(&.{n});
    }
    fn spillSpace(self: *Assembler, p: *const LoopPlan, release: bool) !void {
        const bytes = spill.bytes(p);
        if (bytes == 0) return;
        try self.emit(&.{ 0x48, 0x81, if (release) 0xc4 else 0xec });
        try self.imm(u32, bytes);
    }
    // The register save area fits in a signed byte displacement.
    // Spill slots further up the stack retain their full offsets.
    fn stackAddress(self: *Assembler, reg: u8, offset: u32) !void {
        const rm = ((reg & 7) << 3) | 4;
        if (offset == 0) return self.emit(&.{ rm, 0x24 });
        if (offset <= 127) return self.emit(&.{ 0x40 | rm, 0x24, @intCast(offset) });
        try self.emit(&.{ 0x80 | rm, 0x24 });
        try self.imm(u32, offset);
    }

    fn stackSlot(self: *Assembler, op: u8, id: u8, xmm: u8) !void {
        try self.emit(&.{0xf2});
        try self.rex(xmm, 4);
        try self.emit(&.{ 0x0f, op });
        try self.stackAddress(xmm, @as(u32, id) * 8);
    }
    pub fn spillLoad(self: *Assembler, id: u8, node: loop.Node, dst: u8) !void {
        switch (node.op) {
            .read_local => try self.xmmMemory(0x10, dst, node.reg),
            .field => try self.fieldValue(node.reg, dst, false),
            .constant => try self.xmmConstant(dst, node.value),
            else => try self.stackSlot(0x10, id, dst),
        }
    }
    pub fn spillSave(self: *Assembler, id: u8, src: u8) !void {
        try self.stackSlot(0x11, id, src);
    }
    pub fn spillPublish(self: *Assembler, reg: Index, src: u8) !void {
        try self.xmmMemory(0x11, src, reg);
    }
    fn spillLoop(self: *Assembler, p: *const LoopPlan) !void {
        try self.spillSpace(p, true);
        if (p.deferred_indices.count() != 0) {
            // Zero completed iterations must preserve negative zero.
            // Apply just the completed prefix before either loop exit.
            const start = p.nodes[p.nodes[p.comparison].left].slot;
            try self.emit(&.{ 0xf2, 0x4c, 0x0f, 0x2a, 0xfe }); // cvtsi2sd xmm15,rsi
            try self.sse(0x66, 0x2e, 15, start);
            const skip = try self.branch(&.{ 0x0f, 0x84 });
            try self.sse(0xf2, 0x5c, 15, start);
            var slots = p.deferred_indices.iterator(.{});
            while (slots.next()) |s| try self.sse(0xf2, 0x58, @intCast(s), 15);
            self.resolveCall(skip);
        }
        if (self.hooks.inline_counters and p.num_regions != 0) {
            const counter = p.nodes[p.nodes[p.comparison].left];
            try self.emit(&.{ 0xf2, 0x48, 0x0f, 0x2c });
            try self.frameSlot(0, counter.reg, 0);
            try self.emit(&.{ 0x48, 0x29, 0xc6, 0x48, 0x6b, 0xf6, p.accesses }); // (rsi-start) * accesses
            try self.emit(&.{ 0x49, 0x01, 0xb7 });
            try self.counterOffset(self.hooks.element_hits_offset.?);
        }
        for (p.nodes[0..p.len]) |node| {
            if (node.next == 255 or node.slot == 255) continue;
            if (node.op == .field) try self.fieldValue(node.reg, node.slot, true) else try self.xmmMemory(0x11, node.slot, node.reg);
        }
        if (p.output != null) {
            try self.call(self.hooks.commit_output.?, p.head);
            try self.emit(&.{ 0x85, 0xc0 });
            try self.jump(&.{ 0x0f, 0x85 }, bc.none);
        }
    }

    // planGuards has already checked the actual callee's code. Reload
    // the closure, since different closures may share that code.
    pub fn bindingSlot(self: *Assembler, state: *loop.BindingState, code: *bc.Code, field: loop.Field, slot: u32, number: bool, misses: *std.ArrayList(u32)) !bool {
        const ins = code.insts[field.key];
        const g = self.hooks.global orelse return false;
        if (self.hooks.counters == null) return false;
        if (ins.op == .read_global and ins.b >= code.globals.len) return false;
        const a = self.allocator;
        if (state.source != field.reg) {
            state.* = .{ .source = field.reg };
            try self.emit(&.{ 0x4c, 0x8b });
            try self.frameSlot(0, field.reg, 0); // r8 = actual closure
            try self.emit(&.{ 0x4d, 0x29, 0xf0 }); // sub r8,r14
            try self.emit(&.{ 0x4d, 0x8b, 0x8f }); // r9 = vm.realm
            try self.imm(u32, g.realm);
            try self.emit(&.{ 0x4d, 0x39, 0x88 }); // cmp [r8+realm],r9
            try self.imm(u32, @offsetOf(Object, "realm"));
            try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
        }
        switch (ins.op) {
            .read_up => {
                if (!state.captures) {
                    try self.emit(&.{ 0x4d, 0x8b, 0x90 });
                    try self.imm(u32, Object.capturesOffset() + sliceOffset([]V, "ptr"));
                    state.captures = true;
                }
                try self.emit(&.{ 0x49, 0x8b, 0x82 });
                try self.imm(u32, ins.b * 8);
                try self.untag(0);
                try self.emit(&.{ 0x48, 0x05 });
                try self.imm(u32, @offsetOf(@import("value.zig").Cell, "value"));
            },
            .read_global => {
                if (!state.epoch) {
                    try self.emit(&.{ 0x4d, 0x8b, 0x99 }); // r11 = realm.global_epoch
                    try self.imm(u32, g.epoch);
                    state.epoch = true;
                }
                try self.emit(&.{ 0x48, 0xba });
                try self.imm(u64, @intFromPtr(&code.globals[ins.b]));
                try self.emit(&.{ 0x4c, 0x3b, 0x4a, @offsetOf(bc.GlobalCache, "realm") });
                try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
                try self.emit(&.{ 0x4c, 0x3b, 0x5a, @offsetOf(bc.GlobalCache, "epoch") });
                try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
                try self.emit(&.{ 0x48, 0x8b, 0x42, @offsetOf(bc.GlobalCache, "address") });
            },
            else => unreachable,
        }
        if (number) {
            try self.emit(&.{ 0x4c, 0x39, 0x28 }); // cmp [rax],r13
            try misses.append(a, try self.branch(&.{ 0x0f, 0x83 }));
        } else {
            try self.emit(&.{ 0x49, 0x8d, 0x55, 4, 0x48, 0x39, 0x10 }); // cmp [rax],empty
            try misses.append(a, try self.branch(&.{ 0x0f, 0x84 }));
        }
        try self.emit(&.{ 0x49, 0x89 });
        try self.callFrame(0, self.hooks.field_slots.? + slot * 8);
        if (self.hooks.binding_hits) |off| try self.count(off);
        return true;
    }

    fn callObject(self: *Assembler, field: loop.Field, misses: *std.ArrayList(u32)) !void {
        const a = self.allocator;
        if (field.parent != 255) {
            try self.emit(&.{ 0x49, 0x8b });
            try self.callFrame(0, self.hooks.field_slots.? + @as(u32, field.parent) * 8);
            try self.emit(&.{ 0x66, 0x81, 0x78, 6 });
            try self.imm(u16, @backingInt(@import("value.zig").Tag.object));
            try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
            try self.emit(&.{ 0x48, 0x8b, 0x10 });
        } else {
            try self.emit(&.{ 0x66, 0x81 });
            try self.frameSlot(7, field.reg, 6);
            try self.imm(u16, @backingInt(@import("value.zig").Tag.object));
            try misses.append(a, try self.branch(&.{ 0x0f, 0x85 }));
            try self.emit(&.{ 0x48, 0x8b });
            try self.frameSlot(2, field.reg, 0);
        }
        try self.untag(2);
    }

    pub fn inheritedField(self: *Assembler, field: loop.Field, path: @import("access_path.zig").Path, slot: u32, number: bool, misses: *std.ArrayList(u32)) !void {
        std.debug.assert(!field.write and path.address != 0);
        try self.callObject(field, misses);
        try self.sameRealm(2, misses);
        _ = try self.guardPath(path, misses);
        try self.emit(&.{ 0x48, 0xb8 });
        try self.imm(u64, path.address);
        try self.saveCallField(slot, number, misses);
    }

    pub fn fieldReceiver(self: *Assembler, field: loop.Field, write: bool, misses: *std.ArrayList(u32)) !void {
        try self.callObject(field, misses);
        if (write) try self.writeBarrier(misses);
        try self.emit(&.{0x8b});
        try self.memSlot(1, 2, @offsetOf(Object, "shape"));
    }

    pub fn fieldLayout(self: *Assembler, shape: u32) !u32 {
        try self.emit(&.{ 0x81, 0xf9 });
        try self.imm(u32, shape);
        return self.branch(&.{ 0x0f, 0x85 });
    }

    pub fn checkFieldLayout(self: *Assembler, misses: *std.ArrayList(u32)) !void {
        try self.emit(&.{ 0x83, 0xf9, @import("shapes.zig").array });
        try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x86 }));
    }

    pub fn fixedSlot(self: *Assembler, entry: bc.PropertyEntry, first: bool, slot: u32, number: bool, misses: *std.ArrayList(u32)) !void {
        const direct = entry.embedded();
        if (direct == null and first) {
            try self.emit(&.{ 0x48, 0x8b });
            try self.memSlot(7, 2, Object.values_offset); // rdi = backing slots
        }
        try self.emit(&.{ 0x48, 0x8d });
        try self.memSlot(0, if (direct != null) 2 else 7, direct orelse entry.offset);
        try self.saveCallField(slot, number, misses);
    }

    pub fn dynamicSlot(self: *Assembler, field: loop.Field, slot: u32, number: bool, misses: *std.ArrayList(u32)) !void {
        try self.namedEntry(field.feedback.?, 0, field.literal, misses);
        // Keep rdx and ecx live for the remaining probes on this receiver.
        try self.emit(&.{ 0x41, 0x8b, 0x78, @offsetOf(bc.PropertyEntry, "offset"), 0x48, 0x8b });
        try self.memSlot(0, 2, Object.values_offset);
        try self.emit(&.{ 0x48, 0x01, 0xf8 }); // add rax,rdi
        try self.saveCallField(slot, number, misses);
    }

    pub fn sharedFields(self: *Assembler, extra: u32) !void {
        if (!self.hooks.inline_counters) return;
        const offset = self.hooks.shared_field_guards orelse return;
        try self.emit(&.{ 0x49, 0x83, 0x87 }); // add [r15+stats+offset],extra
        try self.counterOffset(offset);
        try self.emit(&.{@intCast(extra)});
    }

    fn saveCallField(self: *Assembler, slot: u32, number: bool, misses: *std.ArrayList(u32)) !void {
        const a = self.allocator;
        if (number) {
            try self.emit(&.{ 0x4c, 0x39, 0x28 }); // cmp [rax],r13
            try misses.append(a, try self.branch(&.{ 0x0f, 0x83 }));
        }
        try self.emit(&.{ 0x49, 0x89 });
        try self.callFrame(0, self.hooks.field_slots.? + slot * 8);
    }

    pub fn resolveCall(self: *Assembler, done: u32) void {
        self.patch(done, self.position());
    }

    pub fn decisionJump(self: *Assembler) !u32 {
        return self.branch(&.{0xe9});
    }
    pub fn nestedHits(self: *Assembler, n: u8, tails: u8) !void {
        if (tails != 0) if (self.hooks.tail_calls) |offset| {
            for (0..tails) |_| try self.count(offset);
        };
        for (0..n) |_| try self.count(self.hooks.inline_hits.?);
    }

    pub fn decisionHit(self: *Assembler, fields: u8, tail: bool) !void {
        if (tail) if (self.hooks.tail_calls) |offset| try self.count(offset);
        try self.count(self.hooks.inline_hits.?);
        if (self.hooks.decision_hits) |offset| try self.count(offset);
        for (0..fields) |_| try self.count(self.hooks.property_hits_offset.?);
    }

    pub fn decisionStore(self: *Assembler, plan: *const decision.Plan, writes: decision.Writes, result: decision.Input) !void {
        // Snapshot all RHS values in r8..r11 before committing any
        // field. Two slot addresses may alias, as in an in-place swap.
        for (writes.values[0..writes.count], 0..) |id, i| {
            try self.decisionResult(plan.inputs[id]);
            try self.emit(&.{ 0x49, 0x89, 0xc0 | @as(u8, @intCast(i)) }); // mov r8+i,rax
        }
        try self.decisionResult(result);
        for (writes.slots[0..writes.count], 0..) |slot, i| {
            try self.emit(&.{ 0x49, 0x8b });
            try self.callFrame(2, self.hooks.field_slots.? + @as(u32, slot) * 8);
            try self.emit(&.{ 0x4c, 0x89, 0x02 | (@as(u8, @intCast(i)) << 3) }); // mov [rdx],r8+i
        }
        if (writes.count > 1) if (self.hooks.grouped_stores) |hits| try self.count(hits);
    }

    pub fn decisionResult(self: *Assembler, input: decision.Input) !void {
        switch (input.kind) {
            .literal => try self.constant(input.value),
            .argument => try self.load(input.reg),
            .computed => {
                try self.emit(&.{ 0x49, 0x8b });
                try self.callFrame(0, self.hooks.region_lengths.? + input.reg * 8);
            },
            .field => {
                try self.emit(&.{ 0x49, 0x8b });
                try self.callFrame(0, self.hooks.field_slots.? + input.reg * 8);
                try self.emit(&.{ 0x48, 0x8b, 0x00 });
            },
            .receiver => unreachable,
        }
    }

    fn decisionNumber(self: *Assembler, input: decision.Input, x: u8) !void {
        switch (input.kind) {
            .literal => try self.xmmConstant(x, input.value),
            .argument => try self.xmmMemory(0x10, x, input.reg),
            .computed => {
                try self.emit(&.{ 0xf2, 0x41, 0x0f, 0x10, 0x84 | (x << 3), 0x24 });
                try self.imm(u32, self.hooks.region_lengths.? + input.reg * 8);
            },
            .field => {
                try self.decisionResult(input);
                try self.emit(&.{ 0x66, 0x48, 0x0f, 0x6e, 0xc0 | (x << 3) });
            },
            .receiver => unreachable,
        }
    }

    pub fn decisionOperands(self: *Assembler, left: decision.Input, right: decision.Input) !void {
        try self.decisionNumber(left, 0);
        try self.decisionNumber(right, 1);
    }

    pub fn saveDecision(self: *Assembler, index: u32) !void {
        try self.emit(&.{ 0xf2, 0x41, 0x0f, 0x11 });
        try self.callFrame(0, self.hooks.region_lengths.? + 8 * index);
    }

    pub fn decisionBoolean(self: *Assembler, reg: Index, expected: bool, exits: *std.ArrayList(u32)) !void {
        try self.load(reg);
        try self.singletonFlags(V.boolean(expected), true);
        try exits.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
        try self.count(self.hooks.boolean_guards.?);
    }

    pub fn decisionTag(self: *Assembler, input: decision.Input, tag: @import("value.zig").Tag, exits: *std.ArrayList(u32)) !void {
        try self.decisionResult(input);
        try self.emit(&.{ 0x48, 0x89, 0xc1, 0x48, 0xc1, 0xe9, 48, 0x81, 0xf9 }); // cmp rax >> 48,tag
        try self.imm(u32, @backingInt(tag));
        try exits.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
    }

    pub fn decisionIdentity(self: *Assembler, left: decision.Input, right: decision.Input, tag: @import("value.zig").Tag, strict: bool, exits: *std.ArrayList(u32)) !u32 {
        try self.decisionTag(left, tag, exits);
        try self.emit(&.{ 0x48, 0x89, 0xc7 }); // mov rdi,rax
        if (strict) try self.decisionResult(right) else try self.decisionTag(right, tag, exits);
        try self.emit(&.{ 0x48, 0x39, 0xc7 }); // cmp rdi,rax
        return self.branch(&.{ 0x0f, 0x85 });
    }

    pub fn decisionTest(self: *Assembler, p: *const decision.Plan, predicate: decision.Predicate) !u32 {
        const x = p.inputs[predicate.left];
        if (predicate.numeric(p)) {
            try self.decisionNumber(x, 0);
            try self.decisionNumber(p.inputs[predicate.right], 1);
            const cc = try self.compareFlags(predicate.op, 0, 1);
            return self.branch(&.{ 0x0f, cc ^ 1 });
        }
        try self.decisionResult(x);
        if (predicate.nullish) {
            try self.singletonFlags(V.nil, false);
            return self.branch(&.{ 0x0f, 0x85 });
        }
        if (predicate.op == .type_is) return self.branch(&.{ 0x0f, (try self.typeFlags(predicate.expected, 0)) ^ 1 });
        if (predicate.op == .if_defined or predicate.op == .if_nullish) {
            if (predicate.op == .if_nullish) try self.emit(&.{ 0x48, 0x83, 0xe0, 0xfe });
            try self.emit(&.{ 0x49, 0x8d, 0x4d, 2, 0x48, 0x39, 0xc8 });
            return self.branch(&.{ 0x0f, if (predicate.op == .if_defined) 0x84 else 0x85 });
        }
        try self.emit(&.{ 0x48, 0x89, 0xc7 }); // mov rdi,rax
        if (predicate.op == .strict_eq) {
            try self.decisionResult(p.inputs[predicate.right]);
            try self.emit(&.{ 0x48, 0x89, 0xc6 });
        }
        try self.immRax(if (predicate.op == .strict_eq) @intFromPtr(&@import("jit.zig").contentsEqual) else @intFromPtr(&@import("jit.zig").truthy));
        try self.emit(&.{ 0xff, 0xd0, 0x85, 0xc0 });
        return self.branch(&.{ 0x0f, 0x84 });
    }

    pub fn builtinRealm(self: *Assembler, misses: *std.ArrayList(u32)) !void {
        try self.sameRealm(0, misses);
    }
    pub fn planGuards(self: *Assembler, call_ins: ?bc.Inst, inlining: bool, guards: []u32) !usize {
        var n: usize = 0;
        try self.emit(&.{ 0x41, 0x80 });
        try self.callFrame(7, if (inlining) self.hooks.inline_allowed.? else self.hooks.limited_offset.?);
        try self.emit(&.{0});
        guards[n] = try self.branch(&.{ 0x0f, if (inlining) 0x84 else 0x85 });
        n += 1;
        if (call_ins) |ins| {
            try self.emit(&.{ 0x66, 0x81 });
            try self.frameSlot(7, ins.b, 6);
            try self.imm(u16, @backingInt(@import("value.zig").Tag.object));
            guards[n] = try self.branch(&.{ 0x0f, 0x85 });
            n += 1;
            try self.load(ins.b);
            try self.untag(0);
            if (ins.builtinCall().revision != 0) {
                try self.emit(&.{ 0x81, 0xb8 });
                try self.imm(u32, @offsetOf(Object, "header") + @offsetOf(@import("value.zig").Header, "revision"));
                try self.imm(u32, ins.builtinCall().revision);
            } else {
                try self.emit(&.{ 0x48, 0xb9 });
                try self.imm(u64, @intFromPtr(ins.callTarget().?));
                try self.compareFunction();
            }
            guards[n] = try self.branch(&.{ 0x0f, 0x85 });
            n += 1;
            if (self.hooks.tier_controls and ins.builtinCall().revision == 0) {
                try self.emit(&.{ 0xf6, 0x81 }); // test byte ptr [rcx+tiering], 3
                try self.imm(u32, @offsetOf(bc.Code, "tiering"));
                try self.emit(&.{3});
                guards[n] = try self.branch(&.{ 0x0f, 0x85 });
                n += 1;
            }
        }
        return n;
    }

    pub fn predicateEdge(self: *Assembler, test_value: @import("jit_predicate.zig").Test, misses: *std.ArrayList(u32)) !u32 {
        try self.decisionNumber(test_value.left, 0);
        const cc: u8 = if (test_value.mask) blk: {
            // Conversion to a signed 64-bit integer gives all low 32 bits.
            // On overflow or NaN the sentinel bails out before any effects.
            const immediate = test_value.right.kind == .literal;
            if (!immediate) try self.decisionNumber(test_value.right, 1);
            try self.emit(&.{ 0xf2, 0x48, 0x0f, 0x2c, 0xc0, 0x48, 0x83, 0xf8, 1 });
            try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x80 }));
            if (immediate) {
                try self.emit(&.{0xa9}); // test eax,imm32
                try self.imm(u32, @import("text.zig").toUint32(test_value.right.value.asNum()));
            } else {
                try self.emit(&.{ 0xf2, 0x48, 0x0f, 0x2c, 0xc9, 0x48, 0x83, 0xf9, 1 });
                try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x80 }));
                try self.emit(&.{ 0x85, 0xc8 }); // test eax,ecx
            }
            break :blk if (test_value.op == .eq or test_value.op == .strict_eq) 0x84 else 0x85;
        } else blk: {
            try self.decisionNumber(test_value.right, 1);
            break :blk try self.compareFlags(test_value.op, 0, 1);
        };
        return self.branch(&.{ 0x0f, if (test_value.when) cc else cc ^ 1 });
    }

    pub fn predicateHit(self: *Assembler, fields: u8, tail: bool, consumed: bool) !void {
        try self.fieldStats(fields);
        try self.count(self.hooks.inline_hits.?);
        try self.count(self.hooks.predicate_hits.?);
        if (consumed) if (self.hooks.predicate_branches) |offset| try self.count(offset);
        if (tail) if (self.hooks.tail_calls) |offset| try self.count(offset);
    }

    pub fn numericPlan(self: *Assembler, p: *const LoopPlan, call_ins: ?bc.Inst, pc: Index, success: ?*std.ArrayList(u32), consumer: ?@import("jit_predicate.zig").Consumer) !void {
        var guards: [loop.max_nodes + loop.max_fields + 12]u32 = undefined;
        var bailouts: std.ArrayList(u32) = .empty;
        var n = try self.planGuards(call_ins, call_ins != null or p.num_calls != 0, &guards);
        for (p.distinct[0..p.num_distinct]) |pair| {
            try self.load(pair.left);
            try self.emit(&.{ 0x48, 0x3b });
            try self.frameSlot(0, pair.right, 0);
            try bailouts.append(self.allocator, try self.branch(&.{ 0x0f, 0x84 }));
        }
        for (p.calls[0..p.num_calls]) |c| {
            try self.emit(&.{ 0x4c, 0x89, 0xe7, 0xbe }); // mov rdi,r12; mov esi,load
            try self.imm(u32, c.load);
            try self.emit(&.{0xba});
            try self.imm(u32, c.site);
            try self.immRax(@intFromPtr(self.hooks.loop_target.?));
            try self.emit(&.{ 0xff, 0xd0, 0x85, 0xc0 });
            guards[n] = try self.branch(&.{ 0x0f, 0x85 });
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
            // Nested length reads still fall through to fieldGuard for
            // strings, plain properties and all other receiver kinds.
            var fast_length: ?u32 = null;
            if (field.binding and field.parent != 255 and self.hooks.global != null and self.hooks.counters != null and
                call_ins != null and field.reg == call_ins.?.b and std.mem.eql(u8, field.name, "length"))
            {
                // The callee's identity was guarded before any of the fields.
                try self.load(field.reg);
                try self.untag(0);
                try self.sameRealm(0, &bailouts);
                var length_misses: std.ArrayList(u32) = .empty;
                defer length_misses.deinit(self.allocator);
                try self.callObject(field, &length_misses);
                try self.ssaVariant(@import("shapes.zig").array, &length_misses);
                try self.emit(&.{0x8b});
                try self.memSlot(0, 2, Object.lengthOffset());
                try self.emit(&.{ 0xf2, 0x48, 0x0f, 0x2a, 0xc0 });
                try self.emit(&.{ 0x49, 0x8d, 0x87 });
                try self.imm(u32, @offsetOf(@import("vm.zig").Engine, "inline_lengths") + @as(u32, @intCast(slot)) * 8);
                try self.emit(&.{ 0xf2, 0x0f, 0x11, 0x00 });
                try self.saveCallField(@intCast(slot), false, &bailouts);
                fast_length = try self.decisionJump();
                for (length_misses.items) |miss| self.resolveCall(miss);
            }
            try self.emit(&.{ 0x4c, 0x89, 0xe7, 0xbe }); // rdi=frame ; esi=receiver
            try self.imm(u32, field.reg);
            try self.emit(&.{0xba});
            try self.imm(u32, field.key);
            try self.emit(&.{0xb9});
            try self.imm(u32, field.flags(p, slot));
            try self.immRax(@intFromPtr(self.hooks.field_guard.?));
            try self.emit(&.{ 0xff, 0xd0, 0x85, 0xc0 });
            guards[n] = try self.branch(&.{ 0x0f, 0x85 });
            n += 1;
            if (fast_length) |at| self.resolveCall(at);
        }
        if (call_ins != null and success != null and self.hooks.predicate_hits != null) {
            if (@import("jit_predicate.zig").analyze(p)) |plan| {
                return plan.lower(self, p, call_ins.?, guards[0..n], &bailouts, success.?, consumer);
            }
        }
        if (p.descriptor) |descriptor| {
            try self.emit(&.{ 0x4c, 0x89, 0xe7, 0x48, 0xbe }); // rdi=frame, rsi=descriptor
            try self.imm(u64, @intFromPtr(descriptor));
            try self.immRax(@intFromPtr(self.hooks.prepare_output.?));
            try self.emit(&.{ 0xff, 0xd0, 0x85, 0xc0 });
            guards[n] = try self.branch(&.{ 0x0f, 0x85 });
            n += 1;
        }
        if (p.num_regions != 0) {
            try self.arrayRegions(p);
            if (p.length != 255) {
                // A zero region also signals a rejected .length lookup.
                try self.emit(&.{ 0x4d, 0x85, 0xc0 });
                guards[n] = try self.branch(&.{ 0x0f, 0x84 });
                n += 1;
            }
        }
        for (p.nodes[0..p.len]) |node| {
            switch (node.op) {
                .argument, .read_local => {
                    if (call_ins == null or node.must_be_number) {
                        guards[n] = try self.guard(node.reg);
                        n += 1;
                    }
                    if (node.slot != 255) try self.xmmMemory(0x10, node.slot, node.reg);
                },
                .field => if (node.slot != 255) try self.fieldValue(node.reg, node.slot, false),
                .constant => if (node.slot != 255) try self.xmmConstant(node.slot, node.value),
                else => {},
            }
        }
        if (p.counter()) {
            if (p.num_regions == 0) {
                try self.emit(&.{ 0x41, 0xb8 });
                try self.imm(u32, 0xffffffff);
            }
            const test_node = p.nodes[p.comparison];
            if (p.counter_mod) {
                // Remainder preserves the sign of -0, even on iteration zero.
                try self.emit(&.{ 0x80, 0xbb });
                try self.imm(u32, p.nodes[test_node.left].reg * 8 + 7);
                try self.emit(&.{0});
                guards[n] = try self.branch(&.{ 0x0f, 0x88 });
                n += 1;
            }
            try self.arrayCounter(p.nodes[test_node.left].slot, false, false, guards[n..]);
            try self.arrayCounter(p.nodes[test_node.right].slot, true, test_node.op == .le, guards[n + 2 ..]);
            n += 4;
            if (p.countdown != bc.none) {
                // The do-while body must execute once even at zero.
                try self.emit(&.{ 0x48, 0x85, 0xff }); // test rdi,rdi
                guards[n] = try self.branch(&.{ 0x0f, 0x84 });
                n += 1;
                if (self.hooks.countdown_entries) |off| try self.count(off);
            }
        }
        if (call_ins == null) try self.count(self.hooks.entries_offset.?);
        if (p.spilled) {
            try self.spillSpace(p, false);
            if (self.hooks.spill_entries) |offset| try self.count(offset);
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
            try self.emit(&.{ 0x48, 0x39, 0xfe }); // cmp rsi,rdi
            const empty = try self.branch(&.{ 0x0f, 0x83 });
            const sib = try self.regionAddress(.dense, slot);
            try self.denseGuard(sib, true, &bailouts);
            self.resolveCall(empty);
        }
        const head = self.position();
        var exit: u32 = undefined;
        var paired: usize = p.len;
        for (p.nodes[0..p.len], 0..) |value, i| {
            if (value.left == 255 or value.projected or i == paired) continue;
            const op = try spill.Op.prepare(p, self, i);
            const node = op.node;
            const x = op.left.slot;
            const y = op.right.slot;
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
                    while (kinds != 0) : (kinds &= kinds - 1) {
                        const k: u8 = @intCast(@ctz(kinds));
                        const last = std.math.isPowerOfTwo(kinds);
                        var next: u32 = undefined;
                        if (!last) {
                            try self.emit(&.{ 0x41, 0x80 });
                            try self.callFrame(7, self.hooks.region_kinds.? + node.reg);
                            try self.emit(&.{k});
                            next = try self.branch(&.{ 0x0f, 0x85 });
                        }
                        try self.arrayAccess(@fromBackingInt(k), node.reg, false, false, node.slot, if (region.dynamic) x else null, &bailouts);
                        if (!last) {
                            done[size] = try self.branch(&.{0xe9});
                            size += 1;
                            self.patch(next, self.position());
                        }
                    }
                    for (done[0..size]) |at| self.patch(at, self.position());
                } else try self.arrayAccess(region.kind, node.reg, node.op == .set, node.checked or (node.op == .set and node.reg == covered), if (node.op == .set) y else node.slot, if (region.dynamic) x else null, &bailouts);
                try op.save(p, self, i);
                continue;
            }
            if (i == p.comparison) {
                if (p.counter()) {
                    try self.emit(&.{ 0x48, 0x39, 0xfe });
                    exit = try self.branch(&.{ 0x0f, 0x83 });
                    for (p.regions[0..p.num_regions], 0..) |r, slot| {
                        if (r.precheck == .none) continue;
                        const sib = try self.regionAddress(.dense, @intCast(slot));
                        try self.denseGuard(sib, r.precheck == .present, &bailouts);
                    }
                    continue;
                }
                const reverse = node.op == .lt or node.op == .le;
                try self.sse(0x66, 0x2e, if (reverse) y else x, if (reverse) x else y);
                // Unordered inputs exit for both forms of comparison.
                exit = try self.branch(&.{ 0x0f, if (node.op == .lt or node.op == .gt) 0x86 else 0x82 });
                continue;
            }
            if (i == p.exit_test) {
                const cc = try self.compareFlags(node.op, x, y);
                try bailouts.append(self.allocator, try self.branch(&.{ 0x0f, if (p.exit_on_true) cc else cc ^ 1 }));
                continue;
            }
            if (node.last == 0) continue;
            if (node.op == .if_true) {
                const pred = p.nodes[node.reg];
                const cc = try self.compareFlags(pred.op, try spill.load(p, self, pred.left, 13), try spill.load(p, self, pred.right, 14));
                try self.moveFloat(node.slot, x);
                const chosen = try self.branch(&.{ 0x0f, cc });
                try self.moveFloat(node.slot, y);
                self.patch(chosen, self.position());
                try op.save(p, self, i);
                continue;
            }
            if (node.op == .mod or node.op == .pow) {
                if (p.divisor(i)) |d| try self.counterRemainder(node.slot, d) else try self.mathOp(p, i, @import("arithmetic.zig").numericTarget(node.op), node.slot, x, y);
                try op.save(p, self, i);
                continue;
            }
            if (node.op == .call) {
                try self.intrinsic(p, i, @fromBackingInt(@intCast(node.reg)), node.slot, x, y);
                continue;
            }
            try op.scalar(p, self);
            try op.save(p, self, i);
        }
        if (call_ins) |ins| {
            if (p.constructor) |program| {
                // Scratch values are caller-owned until the allocation
                // succeeds. Keep the stack aligned for the ABI call.
                try self.emit(&.{ 0x48, 0x83, 0xec, 8 * loop.max_fields, 0x48, 0x89, 0xe2 }); // rdx = rsp
                var offset: u8 = 0;
                for (p.fields[0..p.num_fields]) |field| if (field.write) {
                    const reg = p.nodes[field.current].slot;
                    try self.emit(&.{0xf2});
                    try self.rex(reg, 2);
                    try self.emit(&.{ 0x0f, 0x11, 0x42 | ((reg & 7) << 3), offset });
                    offset += 8;
                };
                try self.emit(&.{ 0x4c, 0x89, 0xe7, 0x48, 0xbe });
                try self.imm(u64, @intFromPtr(program));
                try self.immRax(@intFromPtr(self.hooks.construct.?));
                try self.emit(&.{ 0xff, 0xd0, 0x48, 0x83, 0xc4, 8 * loop.max_fields });
                try self.emit(&.{ 0x83, 0xf8, @backingInt(bc.Status.failed) });
                try self.jump(&.{ 0x0f, 0x84 }, bc.none);
                try self.emit(&.{ 0x85, 0xc0 });
                try bailouts.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
            } else {
                for (p.fields[0..p.num_fields], 0..) |field, slot| if (field.write) {
                    try self.fieldValue(@intCast(slot), p.nodes[field.current].slot, true);
                };
                try self.xmmMemory(0x11, p.nodes[p.result].slot, ins.a);
            }
            if (self.hooks.inline_counters and p.accesses != 0) {
                try self.emit(&.{ 0x49, 0x83, 0x87 });
                try self.counterOffset(self.hooks.element_hits_offset.?);
                try self.emit(&.{p.accesses});
            }
            try self.fieldStats(p.field_accesses);
            try self.count(self.hooks.inline_hits.?);
            if (ins.tail and ins.callTarget() != null) if (self.hooks.tail_calls) |offset| try self.count(offset);
            const done = try self.branch(&.{0xe9});
            for (guards[0..n]) |at| self.patch(at, self.position());
            for (bailouts.items) |at| self.patch(at, self.position());
            if (success) |list| try list.append(self.allocator, done) else {
                try self.slow(ins.op, pc);
                self.resolveCall(done);
            }
        } else {
            if (self.hooks.inline_counters and p.num_calls != 0) {
                try self.emit(&.{ 0x49, 0x83, 0x87 });
                try self.counterOffset(self.hooks.inline_hits.?);
                try self.emit(&.{p.num_calls});
            }
            if (p.member_writes != 0) for (p.nodes[0..p.len]) |node| {
                if (node.member_next != 255) try self.fieldValue(node.member_slot, p.nodes[node.member_next].slot, true);
            };
            try self.fieldStats(p.field_accesses);
            try spill.carry(p, self);
            if (p.counter()) try self.emit(&.{ 0x48, 0xff, 0xc6 });
            self.patch(try self.branch(&.{0xe9}), head);
            self.patch(exit, self.position());
            try self.fieldStats(p.condition_fields);
            if (self.hooks.inline_counters and p.condition_calls != 0) {
                try self.emit(&.{ 0x49, 0x83, 0x87 });
                try self.counterOffset(self.hooks.inline_hits.?);
                try self.emit(&.{p.condition_calls});
            }
            if (p.iterator_index != 0) {
                for (bailouts.items) |at| self.patch(at, self.position());
                try self.spillLoop(p);
                try self.call(self.hooks.iterator_commit.?, p.head);
                try self.emit(&.{ 0x83, 0xf8, @backingInt(bc.Status.taken) });
                try self.jump(&.{ 0x0f, 0x84 }, p.iterator_exit);
            } else {
                try self.spillLoop(p);
                try self.jump(&.{0xe9}, p.tail + 1);
                if (bailouts.items.len != 0) {
                    for (bailouts.items) |at| self.patch(at, self.position());
                    try self.spillLoop(p);
                }
            }
            for (guards[0..n]) |at| self.patch(at, self.position());
        }
    }

    // The primitive truth helper cannot call JavaScript. Preserve
    // either the live SSA registers or a checked field base across it.
    fn truthValue(self: *Assembler, number: bool, live: u16, sibling: bool) !void {
        var done: [3]u32 = undefined;
        if (!number) {
            try self.emit(&.{ 0x48, 0x89, 0xc1, 0x4c, 0x29, 0xe9 }); // rcx = value - false
            const numeric_value = try self.branch(&.{ 0x0f, 0x82 });
            try self.emit(&.{ 0x48, 0x83, 0xf9, 4 });
            const reference = try self.branch(&.{ 0x0f, 0x87 });
            try self.emit(&.{ 0x48, 0x83, 0xf9, 1, 0x0f, 0x94, 0xc0 });
            done[0] = try self.branch(&.{0xe9});
            self.patch(reference, self.position());
            const Tag = @import("value.zig").Tag;
            const delta = @backingInt(Tag.object) - @backingInt(Tag.primitive);
            try self.emit(&.{ 0x48, 0xc1, 0xe9, 48, 0x83, 0xf9, delta });
            const other = try self.branch(&.{ 0x0f, 0x85 });
            try self.untag(0);
            try self.testFlag(0, "html_dda");
            try self.emit(&.{ 0x0f, 0x94, 0xc0 });
            done[1] = try self.branch(&.{0xe9});
            self.patch(other, self.position());
            // Strings, symbols and BigInts need no JS coercion. Only
            // this path spills the SSA values live across the helper.
            if (live != 0) try self.ssaTemps(live, true);
            if (self.ssa_pins) try self.ssaPreserveReceivers(true);
            if (sibling) try self.emit(&.{ 0x52, 0x57 }); // push rdx, rdi
            try self.emit(&.{ 0x48, 0x89, 0xc7 });
            try self.immRax(@intFromPtr(&@import("jit.zig").truthy));
            try self.emit(&.{ 0xff, 0xd0 });
            if (sibling) try self.emit(&.{ 0x5f, 0x5a }); // pop rdi, rdx
            if (self.ssa_pins) try self.ssaPreserveReceivers(false);
            if (live != 0) try self.ssaTemps(live, false);
            done[2] = try self.branch(&.{0xe9});
            self.patch(numeric_value, self.position());
        }
        // UCOMISD sets ZF on unordered, as well as on either sign of zero.
        try self.emit(&.{ 0x66, 0x48, 0x0f, 0x6e, 0xc0, 0x66, 0x0f, 0xef, 0xc9, 0x66, 0x0f, 0x2e, 0xc1, 0x0f, 0x95, 0xc0 });
        if (!number) for (done) |at| self.patch(at, self.position());
    }

    // The preceding direct read left the tagged value and slot base
    // in registers. Only the primitive truth helper can clobber the base.
    pub fn siblingTest(self: *Assembler, ins: bc.Inst) !void {
        try self.truthValue(false, 0, true);
        try self.emit(&.{ 0x84, 0xc0 });
        try self.jump(&.{ 0x0f, if (ins.op == .if_true) 0x85 else 0x84 }, ins.b);
    }

    pub fn truthTest(self: *Assembler, ins: bc.Inst, number: bool) !void {
        const src = if (ins.op == .not) ins.b else ins.a;
        try self.load(src);
        try self.truthValue(number, 0, false);
        if (ins.op == .not) {
            try self.emit(&.{ 0x34, 1, 0x0f, 0xb6, 0xc0, 0x4c, 0x09, 0xe8 });
            try self.store(ins.a);
        } else {
            try self.emit(&.{ 0x84, 0xc0 });
            try self.jump(&.{ 0x0f, if (ins.op == .if_true) 0x85 else 0x84 }, ins.b);
        }
    }

    pub fn booleanBranch(self: *Assembler, ins: bc.Inst) !void {
        try self.emit(&.{0xf6});
        try self.frameSlot(0, ins.a, 0);
        try self.emit(&.{1});
        try self.jump(&.{ 0x0f, if (ins.op == .if_true) 0x85 else 0x84 }, ins.b);
    }

    /// All boxed references and singletons are quiet NaNs. A numeric
    /// left operand can therefore compare directly against arbitrary bits
    /// on the right, accounting for NaN and the two signs of zero.
    fn strictBits(self: *Assembler, live: u16) !void {
        const Tag = @import("value.zig").Tag;
        try self.emit(&.{ 0x4c, 0x39, 0xef }); // cmp rdi,r13
        const number = try self.branch(&.{ 0x0f, 0x82 });
        try self.emit(&.{ 0x48, 0x89, 0xf9, 0x48, 0xc1, 0xe9, 48 });
        try self.emit(&.{ 0x81, 0xf9 });
        try self.imm(u32, @backingInt(Tag.string));
        const string = try self.branch(&.{ 0x0f, 0x84 });
        try self.emit(&.{ 0x81, 0xf9 });
        try self.imm(u32, @backingInt(Tag.bigint));
        const integer = try self.branch(&.{ 0x0f, 0x84 });
        try self.emit(&.{ 0x48, 0x39, 0xf7, 0x0f, 0x94, 0xc0 }); // cmp rdi,rsi ; sete al
        const identity = try self.branch(&.{0xe9});

        self.patch(number, self.position());
        try self.emit(&.{ 0x66, 0x48, 0x0f, 0x6e, 0xc7, 0x66, 0x48, 0x0f, 0x6e, 0xce });
        try self.emit(&.{ 0x66, 0x0f, 0x2e, 0xc1, 0x0f, 0x94, 0xc0, 0x0f, 0x9b, 0xc1, 0x20, 0xc8 });
        const numeric_done = try self.branch(&.{0xe9});

        self.patch(string, self.position());
        self.patch(integer, self.position());
        if (live != 0) try self.ssaTemps(live, true);
        try self.immRax(@intFromPtr(&@import("jit.zig").contentsEqual));
        try self.emit(&.{ 0xff, 0xd0 });
        if (live != 0) try self.ssaTemps(live, false);
        self.patch(identity, self.position());
        self.patch(numeric_done, self.position());
    }

    const ShortString = @import("jit_equality.zig").ShortString;

    fn stringWord(self: *Assembler, width: u8, offset: u8, bits: u64) !void {
        switch (width) {
            1 => try self.emit(&.{ 0x80, 0x78, offset, @truncate(bits) }),
            2 => {
                try self.emit(&.{ 0x66, 0x81, 0x78, offset });
                try self.imm(u16, @truncate(bits));
            },
            4 => {
                try self.emit(&.{ 0x81, 0x78, offset });
                try self.imm(u32, @truncate(bits));
            },
            8 => {
                try self.emit(&.{ 0x48, 0xb9 });
                try self.imm(u64, bits);
                try self.emit(&.{ 0x48, 0x39, 0x48, offset }); // cmp [rax+offset],rcx
            },
            else => unreachable,
        }
    }

    /// All exits preserve the flags of the last comparison. Never untag
    /// a non-string or load contents before testing the exact byte length.
    fn shortStringFlags(self: *Assembler, text: ShortString) !void {
        const val = @import("value.zig");
        const data = @offsetOf(val.String, "data");
        try self.emit(&.{ 0x48, 0x89, 0xc1, 0x48, 0xc1, 0xe9, 48, 0x81, 0xf9 });
        try self.imm(u32, @backingInt(val.Tag.string));
        const wrong_tag = try self.branch(&.{ 0x0f, 0x85 });
        try self.untag(0);
        try self.emit(&.{ 0x48, 0x83, 0x78, @intCast(data + sliceOffset([]const u8, "len")), text.len });
        if (text.len != 0) {
            const wrong_len = try self.branch(&.{ 0x0f, 0x85 });
            try self.emit(&.{ 0x48, 0x8b, 0x40, @intCast(data + sliceOffset([]const u8, "ptr")) });
            try self.stringWord(text.width, 0, text.first);
            if (text.len != text.width) {
                const different = try self.branch(&.{ 0x0f, 0x85 });
                try self.stringWord(text.width, text.len - text.width, text.last);
                self.patch(different, self.position());
            }
            self.patch(wrong_len, self.position());
        }
        self.patch(wrong_tag, self.position());
    }

    pub fn appendName(self: *Assembler, key: recovery.Source, text: ShortString, misses: *std.ArrayList(u32)) !void {
        try self.ssaLoad(key);
        try self.shortStringFlags(text);
        try misses.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
    }

    pub fn shortStringEqual(self: *Assembler, ins: bc.Inst, other: Index, text: ShortString, consumer: ?bc.Inst) !void {
        try self.load(other);
        try self.shortStringFlags(text);
        try self.equalityFlags(ins, consumer);
    }

    pub fn strictEqual(self: *Assembler, ins: bc.Inst, consumer: ?bc.Inst) !void {
        try self.emit(&.{ 0x48, 0x8b });
        try self.frameSlot(7, ins.b, 0);
        try self.emit(&.{ 0x48, 0x8b });
        try self.frameSlot(6, ins.c, 0);
        try self.strictBits(0);
        if (consumer) |use| {
            const equal = (use.op == .if_true) == (ins.op == .strict_eq);
            try self.emit(&.{ 0x84, 0xc0 }); // test al,al
            return self.jump(&.{ 0x0f, if (equal) 0x85 else 0x84 }, use.b);
        }
        if (ins.op == .strict_ne) try self.emit(&.{ 0x34, 1 });
        try self.emit(&.{ 0x0f, 0xb6, 0xc0, 0x4c, 0x09, 0xe8 }); // movzx eax,al ; or rax,r13
        try self.store(ins.a);
    }

    // Compare a NaN-boxed value in rax. The object-related cases need
    // [[IsHTMLDDA]] and callable proxy handling, both allocation-free.
    fn typeFlags(self: *Assembler, expected: bc.RuntimeType, live: u16) !u8 {
        switch (expected) {
            .number => {
                try self.emit(&.{ 0x4c, 0x39, 0xe8 }); // cmp rax,r13
                return 0x82;
            },
            .boolean => {
                try self.emit(&.{ 0x4c, 0x29, 0xe8, 0x48, 0x83, 0xf8, 1 });
                return 0x86;
            },
            inline .symbol, .string, .bigint => |kind| {
                try self.emit(&.{ 0x48, 0xc1, 0xe8, 48, 0x3d }); // shr rax,48 ; cmp eax,tag
                try self.imm(u32, @backingInt(@field(@import("value.zig").Tag, @tagName(kind))));
            },
            .never => try self.emit(&.{ 0x48, 0x39, 0xc0 }), // Always equal, invert below.
            else => {
                if (live != 0) try self.ssaTemps(live, true);
                try self.emit(&.{ 0x48, 0x89, 0xc7 });
                try self.immRax(@intFromPtr(&@import("jit.zig").runtimeType));
                try self.emit(&.{ 0xff, 0xd0 });
                if (live != 0) try self.ssaTemps(live, false);
                try self.emit(&.{ 0x83, 0xf8, @backingInt(expected) });
            },
        }
        return if (expected == .never) 0x85 else 0x84;
    }

    pub fn typeOperation(self: *Assembler, ins: bc.Inst) !void {
        try self.load(ins.b);
        if (ins.op == .typeof) {
            try self.emit(&.{ 0x48, 0x89, 0xc7 });
            try self.immRax(@intFromPtr(&@import("jit.zig").typeValue));
            try self.emit(&.{ 0xff, 0xd0 });
        } else {
            const cc = try self.typeFlags(@fromBackingInt(@intCast(ins.c)), 0);
            try self.emit(&.{ 0x4c, 0x89, 0xe8, 0x0f, (cc + 0x10) ^ @as(u8, @intCast(ins.d)), 0xc0 });
        }
        try self.store(ins.a);
    }

    pub fn internedEqual(self: *Assembler, ins: bc.Inst, pc: Index, consumer: ?bc.Inst) !void {
        const equality = @import("jit_equality.zig");
        var misses: [6]u32 = undefined;
        inline for (0..2) |i| {
            const reg = if (i == 0) ins.b else ins.c;
            try self.emit(&.{ 0x66, 0x81 });
            try self.frameSlot(7, reg, 6);
            try self.imm(u16, @backingInt(@import("value.zig").Tag.string));
            misses[i * 2] = try self.branch(&.{ 0x0f, 0x85 });
            try self.emit(&.{ 0x48, 0x8b });
            try self.frameSlot(i, reg, 0);
            try self.untag(i);
            try self.emit(&.{0x80});
            try self.memSlot(7, i, equality.interned_offset);
            try self.emit(&.{1});
            misses[i * 2 + 1] = try self.branch(&.{ 0x0f, 0x85 });
        }
        try self.emit(&.{ 0x48, 0x8b });
        try self.memSlot(2, 0, equality.ownerOffset()); // mov rdx,[rax+owner]
        try self.emit(&.{ 0x48, 0x85, 0xd2 });
        misses[4] = try self.branch(&.{ 0x0f, 0x84 });
        try self.emit(&.{ 0x48, 0x3b });
        try self.memSlot(2, 1, equality.ownerOffset());
        misses[5] = try self.branch(&.{ 0x0f, 0x85 });
        if (self.hooks.interned_comparisons) |hits| try self.count(hits);
        try self.emit(&.{ 0x48, 0x39, 0xc8 }); // cmp rax,rcx
        try self.equalityFlags(ins, consumer);
        try self.cold.add(self, &misses, ins.op, pc, .{ .builtin = equality.stringMiss });
    }

    pub fn identityEqual(self: *Assembler, ins: bc.Inst, pc: Index, tag: @import("value.zig").Tag, consumer: ?bc.Inst) !void {
        // Strict equality needs only one identity-bearing operand. Abstract
        // equality must exclude ToPrimitive on either side before comparing.
        var misses: [2]u32 = undefined;
        const args = [_]Index{ ins.b, ins.c };
        const n: usize = if (@import("jit_equality.zig").strict(ins.op)) 1 else 2;
        for (args[0..n], 0..) |r, i| {
            try self.emit(&.{ 0x66, 0x81 });
            try self.frameSlot(7, r, 6);
            try self.imm(u16, @backingInt(tag));
            misses[i] = try self.branch(&.{ 0x0f, 0x85 });
        }
        try self.load(ins.b);
        try self.emit(&.{ 0x48, 0x3b });
        try self.frameSlot(0, ins.c, 0);
        try self.equalityFlags(ins, consumer);
        try self.cold.add(self, misses[0..n], ins.op, pc, .{ .builtin = self.hooks.deopt });
    }

    pub fn capturedNull(self: *Assembler, ins: bc.Inst, pc: Index, slot: Index, consumer: ?bc.Inst) !void {
        try self.constant(V.nil);
        try self.emit(&.{ 0x48, 0x3b });
        try self.frameSlot(0, slot, 0);
        const miss = try self.branch(&.{ 0x0f, 0x85 });
        if (self.hooks.captured_nulls) |hits| try self.count(hits);
        try self.singletonEqual(ins, if (slot == ins.c) ins.b else ins.c, V.nil, false, consumer);
        try self.cold.add(self, &.{miss}, ins.op, pc, .{ .builtin = self.hooks.deopt });
    }

    pub fn singletonEqual(self: *Assembler, ins: bc.Inst, other: Index, literal: V, strict: bool, consumer: ?bc.Inst) !void {
        try self.load(other);
        try self.singletonFlags(literal, strict);
        try self.equalityFlags(ins, consumer);
    }

    fn singletonFlags(self: *Assembler, literal: V, strict: bool) !void {
        var object: ?u32 = null;
        if (!strict) {
            // Only an object with [[IsHTMLDDA]] can equal a nullish
            // primitive without also being null or undefined.
            try self.emit(&.{ 0x48, 0x89, 0xc1, 0x48, 0xc1, 0xe9, 48, 0x81, 0xf9 });
            try self.imm(u32, @backingInt(@import("value.zig").Tag.object));
            const primitive = try self.branch(&.{ 0x0f, 0x85 });
            try self.untag(0);
            try self.emit(&.{ 0x0f, 0xb6, 0x80 });
            try self.imm(u32, @offsetOf(Object, "flags"));
            const mask = Object.flagMask("html_dda");
            try self.emit(&.{ 0x24, mask, 0x3c, mask });
            object = try self.branch(&.{0xe9});
            self.patch(primitive, self.position());
            try self.emit(&.{ 0x48, 0x83, 0xe0, 0xfe });
        }
        try self.emit(&.{ 0x4c, 0x29, 0xe8, 0x48, 0x83, 0xf8, if (strict) @intCast(literal.bits - V.no.bits) else 2 });
        if (object) |at| self.patch(at, self.position());
    }

    fn equalityFlags(self: *Assembler, ins: bc.Inst, consumer: ?bc.Inst) !void {
        if (consumer) |use| {
            const equal = (use.op == .if_true) == (ins.op == .eq or ins.op == .strict_eq);
            return self.jump(&.{ 0x0f, if (equal) 0x84 else 0x85 }, use.b);
        }
        try self.emit(&.{ 0x4c, 0x89, 0xe8, 0x0f, if (ins.op == .eq or ins.op == .strict_eq) 0x94 else 0x95, 0xc0 });
        try self.store(ins.a);
    }

    pub fn condition(self: *Assembler, ins: bc.Inst, pc: Index) !void {
        try self.load(ins.a);
        switch (ins.op) {
            .if_defined, .if_nullish, .if_not_nullish => {
                if (ins.op != .if_defined) try self.emit(&.{ 0x48, 0x83, 0xe0, 0xfe }); // and rax,-2
                try self.emit(&.{ 0x49, 0x8d, 0x4d, 2, 0x48, 0x39, 0xc8 }); // cmp rax, false+2
                try self.jump(&.{ 0x0f, if (ins.op == .if_nullish) 0x84 else 0x85 }, ins.b);
            },
            else => {
                // Common case: the preceding comparison produced a boolean.
                try self.emit(&.{ 0x4c, 0x29, 0xe8, 0x48, 0x83, 0xf8, 1 }); // sub rax,r13; cmp rax,1
                const boolean = try self.branch(&.{ 0x0f, 0x86 }); // jbe
                try self.call(self.hooks.stubs[@backingInt(ins.op)], pc);
                try self.emit(&.{ 0x85, 0xc0 });
                try self.jump(&.{ 0x0f, 0x85 }, ins.b);
                const skip = try self.branch(&.{0xe9});
                self.patch(boolean, self.position());
                try self.emit(&.{ 0x85, 0xc0 });
                try self.jump(&.{ 0x0f, if (ins.op == .if_true) 0x85 else 0x84 }, ins.b);
                self.patch(skip, self.position());
            },
        }
    }

    pub fn begin(as: *Assembler) !void {
        // rbx = registers, r12 = frame, r13 = false. An odd push count aligns the
        // stack for calls. A nonzero rsi selects a resume label.
        try as.emit(&.{ 0xf3, 0x0f, 0x1e, 0xfa, 0x53, 0x41, 0x54, 0x41, 0x55, 0x49, 0x89, 0xfc, 0x48, 0x8b });
        try as.memSlot(3, 7, as.hooks.regs);
        // Pin the VM and tag mask in callee-saved registers.
        if (as.hooks.counters) |offsets| {
            try as.emit(&.{ 0x41, 0x56, 0x41, 0x57, 0x4c, 0x8b }); // push r14,r15; mov r15,[rdi+vm]
            try as.memSlot(7, 7, offsets.vm);
            comptime std.debug.assert(@as(u64, @backingInt(@import("value.zig").Tag.object)) << 48 == ~V.pointer_mask);
            try as.emit(&.{ 0x49, 0xbe }); // movabs r14,tag_mask
            try as.imm(u64, ~V.pointer_mask);
        }
        try as.emit(&.{ 0x49, 0xbd });
        try as.imm(u64, V.no.bits);
        try as.emit(&.{ 0x48, 0x85, 0xf6, 0x74, 3 }); // test rsi,rsi; jz first
        try as.emit(&.{ 0x3e, 0xff, 0xe6 }); // notrack jmp rsi
    }
    // Calls to each late stub form a list in their displacement words.
    fn bindChain(as: *Assembler, head: u32) void {
        var at = head;
        while (at != 0) {
            const previous = std.mem.readInt(u32, as.bytes.items[at..][0..4], .little);
            as.patch(at, as.position());
            at = previous;
        }
    }

    pub fn finish(as: *Assembler, offsets: []const u32) !void {
        const epilogue = as.position();
        if (as.hooks.counters != null) try as.emit(&.{ 0x41, 0x5f, 0x41, 0x5e });
        try as.emit(&.{ 0x41, 0x5d, 0x41, 0x5c, 0x5b, 0xc3 });
        for (as.unordered_paths.items) |path| try as.checkUnordered(path);
        try as.cold.emit(as);
        try as.barriers.emit(as);
        for (as.proofs, 0..) |head, i| {
            if (head == 0) continue;
            as.bindChain(head);
            try as.checkPrototype(i == 1);
        }
        if (as.records[0] != 0 or as.records[1] != 0) try as.allocateRecord();
        inline for (@typeInfo(Fresh).@"enum".field_names, 0..) |name, i| if (as.fresh[i] != 0) try as.allocateFresh(@field(Fresh, name));
        for (as.word_overflow, 0..) |head, src| {
            if (head == 0) continue;
            as.bindChain(head);
            try as.wordOverflow(@intCast(src));
        }
        for (as.patches.items) |fixup| as.patch(fixup.at, if (fixup.target == bc.none) epilogue else offsets[fixup.target]);
    }
    pub fn jumpBack(self: *Assembler, target: u32) !void {
        self.patch(try self.branch(&.{0xe9}), target);
    }
    fn switchJump(self: *Assembler, comptime from_index: bool) !void {
        // Every entry is a five-byte near jump. Point one past the
        // final one on a miss to continue evaluating case expressions.
        try self.emit(&.{ 0x48, 0x8d, 0x04, if (from_index) 0x89 else 0x80 }); // lea rax,[rcx*5] or [rax*5]
        try self.emit(&.{ 0x48, 0x8d, 0x0d, 5, 0, 0, 0 }); // lea rcx,[rip+5]
        try self.emit(&.{ 0x48, 0x01, 0xc8, 0xff, 0xe0 }); // add rax,rcx then jmp rax
    }

    // Every tag is a quiet NaN. The range and round-trip tests
    // reject non-numbers, fractional inputs and out-of-range keys.
    pub fn switchIndex(self: *Assembler, src: recovery.Source, upper: u32) ![2]u32 {
        try self.ssaFloat(src, 0);
        const misses = try self.indexRange(upper);
        try self.switchJump(true);
        return misses;
    }

    pub fn switchTable(self: *Assembler, src: recovery.Source, t: *const @import("jit_switch.zig"), live: u16) !void {
        try self.ssaLoad(src);
        try self.emit(&.{ 0x48, 0x89, 0xc6 }); // mov rsi,rax
        if (live != 0) try self.ssaTemps(live, true);
        if (self.ssa_pins) try self.ssaPreserveReceivers(true);
        try self.emit(&.{ 0x48, 0xbf });
        try self.imm(u64, @intFromPtr(t));
        try self.immRax(@intFromPtr(&@import("jit_switch.zig").choose));
        try self.emit(&.{ 0xff, 0xd0 });
        if (self.ssa_pins) try self.ssaPreserveReceivers(false);
        if (live != 0) try self.ssaTemps(live, false);
        try self.switchJump(false);
    }

    pub fn jumpTo(as: *Assembler, target: Index) !void {
        try as.jump(&.{0xe9}, target);
    }
    pub fn backedge(as: *Assembler, tier: bc.Tier, ins: bc.Inst, pc: Index) !void {
        // Direct operations allocate nothing. A runtime call arms
        // the next safepoint, and fuel-limited frames always poll.
        if (tier == .optimized and as.hooks.poll_offset != null) {
            try as.emit(&.{ 0x41, 0x80, 0xbc, 0x24 });
            try as.imm(u32, as.hooks.poll_offset.?);
            try as.emit(&.{0});
            try as.jump(&.{ 0x0f, 0x84 }, ins.a);
        }
        try as.slow(ins.op, pc);
        try as.jump(&.{0xe9}, ins.a);
    }
    pub fn projectedReturn(self: *Assembler, source: Index) !void {
        if (self.hooks.literal_returns) |hits| try self.count(hits);
        try self.returnValue(.{ .op = .ret, .a = source });
    }

    pub fn returnValue(as: *Assembler, ins: bc.Inst) !void {
        try as.move(0, ins.a);
        try as.emit(&.{ 0x31, 0xc0 }); // xor eax,eax
        try as.jump(&.{0xe9}, bc.none);
    }

    // Internal recursive convention: xmm0..xmm5 contain numeric arguments,
    // xmm0 returns the result. r9d bounds recursion and r10 counts calls.
    // Carry propagates a depth failure through every ordinary native RET.
    pub fn recursiveStart(self: *Assembler, p: *const @import("jit_function.zig").Plan, guards: *std.ArrayList(u32), memo: ?*@import("jit_function.zig").Memo) !void {
        const a = self.allocator;
        if (p.tail_guard) |tail_info| {
            try self.callLoop(tail_info, &@import("jit_function.zig").TailGuard.check);
        } else {
            try self.emit(&.{ 0x4c, 0x89, 0xe7, 0xbe });
            try self.imm(u32, p.binding);
            try self.immRax(@intFromPtr(self.hooks.recursive_guard.?));
            try self.emit(&.{ 0xff, 0xd0, 0x85, 0xc0 });
        }
        try guards.append(a, try self.branch(&.{ 0x0f, 0x84 }));
        try self.emit(&.{ 0x41, 0x89, 0xc1, 0x45, 0x31, 0xd2 }); // r9d=eax ; r10d=0
        const offset = self.hooks.args_offset.?;
        try self.emit(&.{ 0x49, 0x83 });
        try self.callFrame(7, offset + sliceOffset([]const V, "len"));
        try self.emit(&.{p.params});
        try guards.append(a, try self.branch(&.{ 0x0f, 0x82 }));
        try self.emit(&.{ 0x49, 0x8b });
        try self.callFrame(6, offset + sliceOffset([]const V, "ptr"));
        for (0..p.params) |i| {
            const arg: u8 = @intCast(i);
            try self.emit(&.{ 0x4c, 0x39, 0x6e, arg * 8 }); // cmp [rsi+arg],r13
            try guards.append(a, try self.branch(&.{ 0x0f, 0x83 }));
            try self.emit(&.{ 0xf2, 0x0f, 0x10, 0x46 | (arg << 3), arg * 8 });
        }
        if (memo) |table| {
            try self.emit(&.{ 0x49, 0xbb }); // movabs r11, table
            try self.imm(u64, @intFromPtr(&table.entries));
        }
        const root = try self.branch(&.{0xe8});
        try guards.append(a, try self.branch(&.{ 0x0f, 0x82 }));
        try self.xmmMemory(0x11, 0, 0);
        if (self.hooks.inline_counters) {
            try self.emit(&.{ 0x4d, 0x01, 0x97 }); // add [r15+stats+counter],r10
            try self.counterOffset(self.hooks.recursive_hits.?);
            if (p.tail_guard != null) if (self.hooks.tail_calls) |counter| {
                try self.emit(&.{ 0x4d, 0x01, 0x97 }); // add [r15+stats+counter],r10
                try self.counterOffset(counter);
            };
        }
        try self.emit(&.{ 0x31, 0xc0 });
        try self.jumpTo(bc.none);
        self.patch(root, self.position());
    }
    pub fn recursiveEnter(self: *Assembler) !void {
        try self.emit(&.{ 0x41, 0x83, 0xe9, 1, 0x73, 1, 0xc3 }); // sub r9d,1 ; jnc ok ; ret
    }
    pub fn recursiveProbe(self: *Assembler) !void {
        // r11 = table, r9d = remaining calls. Return the subtree height
        // in r8d. A miss saves the slot, key and partial height on stack.
        try self.emit(&.{ 0xf2, 0x0f, 0x2c, 0xc0, 0x83, 0xe0, 63 }); // trunc(xmm0) & 63
        try self.emit(&.{ 0x8d, 0x04, 0x40, 0x49, 0x8d, 0x14, 0xc3 }); // rdx = r11 + 24*index
        try self.emit(&.{ 0x66, 0x48, 0x0f, 0x7e, 0xc1, 0x48, 0x3b, 0x0a }); // cmp bits, [rdx]
        const miss = try self.branch(&.{ 0x0f, 0x85 });
        try self.emit(&.{ 0x44, 0x8b, 0x42, 16, 0x45, 0x39, 0xc1 }); // cmp r9d,r8d
        const depth = try self.branch(&.{ 0x0f, 0x82 });
        try self.emit(&.{ 0xf2, 0x0f, 0x10, 0x42, 8 }); // movsd xmm0,[rdx+8]
        if (self.hooks.memo_hits) |hits| try self.count(hits);
        try self.emit(&.{ 0x41, 0x83, 0xc1, 1, 0xc3 });
        self.patch(miss, self.position());
        self.patch(depth, self.position());
        try self.emit(&.{ 0x6a, 0, 0x51, 0x52 }); // push 0, rcx, rdx
    }

    pub fn recursiveConstant(self: *Assembler, dst: u8, val: V) !void {
        try self.xmmConstant(dst, val);
    }
    pub fn recursiveOp(self: *Assembler, op: Op, dst: u8, x: u8, y: u8) !void {
        if (op.bitwise()) return self.integerOp(op, dst, x, y, null);
        if (op == .neg or op == .inc or op == .dec) try self.xmmConstant(15, if (op == .neg) V.num(-0.0) else V.int(1));
        try self.moveFloat(dst, x);
        const opcode: u8 = switch (op) {
            .neg => 0x57,
            .add, .inc => 0x58,
            .sub, .dec => 0x5c,
            .mul => 0x59,
            .div => 0x5e,
            else => unreachable,
        };
        try self.sse(if (op == .neg) 0x66 else 0xf2, opcode, dst, y);
    }
    pub fn recursiveBranch(self: *Assembler, op: Op, x: u8, y: u8, on_true: bool) !u32 {
        const cc = try self.compareFlags(op, x, y);
        return self.branch(&.{ 0x0f, if (on_true) cc else cc ^ 1 });
    }
    fn compareFlags(self: *Assembler, op: Op, x: u8, y: u8) !u8 {
        const reverse = op == .lt or op == .le;
        try self.sse(0x66, 0x2e, if (reverse) y else x, if (reverse) x else y);
        return self.comparisonCondition(op);
    }

    // UCOMISD sets ZF for both equal and unordered inputs. Only
    // ordered equality sets ZF with both CF and PF clear.
    fn orderedEquality(self: *Assembler) !u8 {
        if (comptime std.Target.x86.featureSetHas(@import("builtin").cpu.features, .sahf)) {
            try self.emit(&.{ 0x9f, 0x80, 0xfc, 0x42 }); // lahf, cmp ah, ZF | 2
            return 0x84;
        }
        // SETE preserves carry. ZF - CF is positive only for ordered
        // equality, zero for greater and unordered, and -1 for less.
        try self.emit(&.{ 0x0f, 0x94, 0xc0, 0x1c, 0x00 }); // sete al, sbb al, 0
        return 0x8f;
    }

    fn comparisonCondition(self: *Assembler, op: Op) !u8 {
        const cc: u8 = switch (op) {
            .not => 0x85, // truth test against zero, unordered is false
            .lt, .gt => 0x87,
            .le, .ge => 0x83,
            .eq, .strict_eq => try self.orderedEquality(),
            .ne, .strict_ne => (try self.orderedEquality()) ^ 1,
            else => unreachable,
        };
        return cc;
    }
    pub fn recursivePatch(self: *Assembler, at: u32, target: u32) void {
        self.patch(at, target);
    }
    pub fn recursiveJump(self: *Assembler) !u32 {
        return self.branch(&.{0xe9});
    }

    fn recursiveSpills(self: *Assembler, mask: u16, write: bool) !void {
        var pending = mask;
        var offset: u8 = 0;
        while (pending != 0) : (pending &= pending - 1) {
            const slot: u8 = @ctz(pending);
            try self.emit(&.{0xf2});
            try self.rex(slot, 0);
            try self.emit(&.{ 0x0f, if (write) 0x11 else 0x10, 0x44 | ((slot & 7) << 3), 0x24, offset });
            offset += 8;
        }
    }
    pub fn recursiveSave(self: *Assembler, mask: u16) !void {
        if (mask != 0) {
            try self.emit(&.{ 0x48, 0x83, 0xec, @as(u8, @popCount(mask)) * 8 });
            try self.recursiveSpills(mask, true);
        }
    }
    // Tail edges share the recursion count and never push a return address.
    pub fn recursiveTail(self: *Assembler) !void {
        if (self.hooks.inline_counters) try self.emit(&.{ 0x49, 0xff, 0xc2 }); // inc r10
    }
    pub fn recursiveCall(self: *Assembler, head: u32, mask: u16, memo: bool) !void {
        try self.emit(&.{ 0x49, 0xff, 0xc2 }); // inc r10
        self.patch(try self.branch(&.{0xe8}), head);
        if (mask != 0) {
            try self.recursiveSpills(mask, false);
            try self.emit(&.{ 0x48, 0x8d, 0x64, 0x24, @as(u8, @popCount(mask)) * 8 }); // lea preserves CF
        }
        if (memo) {
            // Discard the entry on a depth failure without changing carry.
            try self.emit(&.{ 0x73, 6, 0x48, 0x8d, 0x64, 0x24, 24, 0xc3 });
            try self.emit(&.{ 0x41, 0xff, 0xc0, 0x44, 0x3b, 0x44, 0x24, 16 }); // child + 1
            try self.emit(&.{ 0x44, 0x0f, 0x42, 0x44, 0x24, 16 }); // cmovb r8d, [rsp+16]
            try self.emit(&.{ 0x44, 0x89, 0x44, 0x24, 16 }); // update maximum
        } else try self.emit(&.{ 0x73, 1, 0xc3 }); // jnc ok ; ret
    }
    pub fn recursiveReturn(self: *Assembler, src: u8, memo: bool) !void {
        try self.moveFloat(0, src);
        if (memo) {
            try self.emit(&.{ 0x5a, 0x59, 0x41, 0x58 }); // pop rdx, rcx, r8
            try self.emit(&.{ 0x48, 0x89, 0x0a }); // [rdx] = key
            try self.emit(&.{ 0xf2, 0x0f, 0x11, 0x42, 8 }); // [rdx+8] = xmm0
            try self.emit(&.{ 0x44, 0x89, 0x42, 16 }); // [rdx+16] = depth
        }
        try self.emit(&.{ 0x41, 0x83, 0xc1, 1, 0xc3 }); // add r9d,1 (clears CF) ; ret
    }

    fn intrinsic(self: *Assembler, p: *const LoopPlan, i: usize, op: Math, dst: u8, x: u8, y: u8) !void {
        if (op.direct()) return self.directMath(op, dst, x, y, null, 15);
        return self.mathOp(p, i, op.address(), dst, x, y);
    }

    // SSA and numeric plans use different scratch registers but the
    // same conversion, NaN and signed-zero rules.
    fn directMath(self: *Assembler, op: Math, dst: u8, x: u8, y: u8, rhs: ?u32, scratch: u8) !void {
        switch (op) {
            .abs => {
                try self.xmmConstant(scratch, .{ .bits = 0x7fffffffffffffff });
                try self.moveFloat(dst, x);
                try self.sse(0x66, 0x54, dst, scratch);
            },
            .sqrt => try self.sse(0xf2, 0x51, dst, x),
            .floor, .ceil, .trunc => {
                // R14 holds the tag bits. ANDN also clears non-object tags.
                const cpu = @import("builtin").cpu;
                if (comptime std.Target.x86.featureSetHas(cpu.features, .sse4_1)) {
                    try self.emit(&.{0x66});
                    try self.rex(dst, x);
                    const mode: u8 = if (op == .floor) 9 else if (op == .ceil) 10 else 11;
                    try self.emit(&.{ 0x0f, 0x3a, 0x0b, 0xc0 | ((dst & 7) << 3) | (x & 7), mode }); // roundsd
                } else unreachable;
            },
            .fround => {
                try self.sse(0xf2, 0x5a, dst, x);
                try self.sse(0xf3, 0x5a, dst, dst);
            },
            .clz32, .imul => {
                try self.truncate32(x);
                if (op == .clz32) {
                    try self.emit(&.{ 0x0f, 0xbd, 0xc0, 0x75, 5, 0xb8 }); // bsr eax,eax ; jnz forward
                    try self.imm(u32, 63); // a zero input has 32 leading zero bits
                    try self.emit(&.{ 0x83, 0xf0, 31 });
                } else if (rhs) |value| {
                    try self.emit(&.{ 0x69, 0xc0 }); // imul eax,eax,imm32
                    try self.imm(u32, value);
                } else {
                    try self.emit(&.{ 0x41, 0x89, 0xc0 });
                    try self.truncate32(y);
                    try self.emit(&.{ 0x41, 0x0f, 0xaf, 0xc0 }); // imul eax,r8d
                }
                try self.sse(0x66, 0xef, dst, dst);
                try self.sse(0xf2, 0x2a, dst, 0);
            },
            .min, .max => {
                // MINSD/MAXSD choose the second argument on unordered
                // inputs and ties. Handle NaN and +/- zero explicitly.
                try self.moveFloat(dst, x);
                try self.sse(0x66, 0x2e, x, y);
                const nan = try self.branch(&.{ 0x0f, 0x8a });
                const equal = try self.branch(&.{ 0x0f, 0x84 });
                try self.sse(0xf2, if (op == .min) 0x5d else 0x5f, dst, y);
                const done = try self.branch(&.{0xe9});
                self.patch(equal, self.position());
                try self.sse(0x66, if (op == .min) 0x56 else 0x54, dst, y);
                const tied = try self.branch(&.{0xe9});
                self.patch(nan, self.position());
                try self.xmmConstant(dst, V.nan);
                self.patch(done, self.position());
                self.patch(tied, self.position());
            },
            else => unreachable,
        }
    }

    fn mathCall(self: *Assembler, target: usize) !void {
        if (@import("math_ops.zig").Powers.target(target)) |cached| {
            try self.emit(&.{ 0x4c, 0x89, 0xe7 }); // mov rdi,r12
            try self.immRax(cached);
        } else try self.immRax(target);
        try self.emit(&.{ 0xff, 0xd0 });
    }
    fn mathOp(self: *Assembler, p: *const LoopPlan, i: usize, target: usize, dst: u8, x: u8, y: u8) !void {
        const mask = p.liveAcross(i);
        const n: u8 = @popCount(mask);
        // Preserve the integer induction variable and possible view bases.
        const gp_count: u8 = if (p.counter()) 5 else 0;
        if (gp_count != 0) try self.emit(&.{ 0x56, 0x57, 0x41, 0x51, 0x41, 0x52, 0x41, 0x53 });
        const bytes = (n + ((n + gp_count) & 1)) * 8;
        if (bytes != 0) {
            try self.emit(&.{ 0x48, 0x81, 0xec });
            try self.imm(u32, bytes);
            try self.recursiveSpills(mask, true);
        }
        try self.moveFloat(15, x);
        try self.moveFloat(1, y);
        try self.moveFloat(0, 15);
        try self.mathCall(target);
        try self.moveFloat(dst, 0);
        if (bytes != 0) {
            try self.recursiveSpills(mask, false);
            try self.emit(&.{ 0x48, 0x81, 0xc4 });
            try self.imm(u32, bytes);
        }
        if (gp_count != 0) try self.emit(&.{ 0x41, 0x5b, 0x41, 0x5a, 0x41, 0x59, 0x5f, 0x5e });
    }
    /// For 0 <= i < 2^32 and 1 < d < 2^32 the high half of
    /// i * ceil(2^64 / d) gives floor(i/d) exactly.
    fn counterRemainder(self: *Assembler, dst: u8, d: u32) !void {
        try self.sse(0x66, 0xef, dst, dst);
        if (d == 1) return;
        if (std.math.isPowerOfTwo(d)) {
            try self.emit(&.{ 0x89, 0xf0, 0x25 });
            try self.imm(u32, d - 1);
        } else {
            try self.emit(&.{ 0x48, 0xb8 });
            try self.imm(u64, @as(u64, std.math.maxInt(u64)) / d + 1);
            try self.emit(&.{ 0x48, 0xf7, 0xe6, 0x69, 0xd2 }); // mul rsi ; imul edx,edx,d
            try self.imm(u32, d);
            try self.emit(&.{ 0x89, 0xf0, 0x29, 0xd0 }); // mov eax,esi ; sub eax,edx
        }
        try self.emit(&.{ 0xf2, if (dst >= 8) 0x4c else 0x48, 0x0f, 0x2a, 0xc0 | ((dst & 7) << 3) });
    }

    const Word = @import("jit_integer.zig").Operand;
    fn gp(slot: u8) u8 {
        return ([_]u8{ 8, 9, 10, 11, 6, 7 })[slot];
    }
    fn binaryGP(self: *Assembler, opcode: u8, dst: u8, src: u8) !void {
        try self.rex(src, dst);
        try self.emit(&.{ opcode, 0xc0 | ((src & 7) << 3) | (dst & 7) });
    }
    /// Arithmetic shared by numeric loops and unboxed callback bodies.
    pub fn nonUnit(self: *Assembler, slot: u8) !u32 {
        try self.ssaBits(slot, true);
        try self.emit(&.{ 0x48, 0xb9 }); // movabs rcx, bits(+1)
        try self.imm(u64, V.int(1).bits);
        try self.emit(&.{ 0x48, 0x39, 0xc8 }); // cmp rax, rcx
        return self.branch(&.{ 0x0f, 0x85 });
    }

    pub fn scalar(self: *Assembler, node: loop.Node, lhs: loop.Node, rhs: loop.Node) !void {
        if (node.op.bitwise()) {
            const immediate = if (rhs.op == .constant) @import("text.zig").toUint32(rhs.value.asNum()) else null;
            return self.integerOp(node.op, node.slot, lhs.slot, rhs.slot, immediate);
        }
        try self.moveFloat(node.slot, lhs.slot);
        const opcode: u8 = switch (node.op) {
            .add => 0x58,
            .sub => 0x5c,
            .mul => 0x59,
            .div => 0x5e,
            .neg => 0x57,
            else => unreachable,
        };
        try self.sse(if (node.op == .neg) 0x66 else 0xf2, opcode, node.slot, rhs.slot);
    }

    pub fn scalarStart(self: *Assembler) !void {
        try self.leafStart();
    }
    pub fn scalarInput(self: *Assembler, slot: u8, value: ?V) !void {
        if (value) |v| return self.xmmConstant(slot, v);
        try self.scalarSlot(0x10, slot, slot);
    }
    pub fn scalarResult(self: *Assembler, dst: u8, src: u8) !void {
        try self.scalarSlot(0x11, src, dst);
    }
    fn scalarSlot(self: *Assembler, op: u8, reg: u8, index: u8) !void {
        try self.emit(&.{0xf2});
        try self.rex(reg, 0);
        try self.emit(&.{ 0x0f, op, 0x47 | ((reg & 7) << 3), index * 8 }); // [rdi+disp8]
    }
    pub fn scalarReturn(self: *Assembler) !void {
        try self.emit(&.{0xc3});
    }

    /// BigInt leaf ABI: rdi is the unboxed slot array. rsi is the
    /// remaining iteration count. MOV preserves CF between limbs.
    fn callLoop(self: *Assembler, p: anytype, hook: anytype) !void {
        try self.emit(&.{ 0x4c, 0x89, 0xe7, 0x48, 0xbe });
        try self.imm(u64, if (@TypeOf(p) == u64) p else @intFromPtr(p));
        try self.immRax(@intFromPtr(hook));
        try self.emit(&.{ 0xff, 0xd0, 0x85, 0xc0 });
    }
    pub fn branchBuiltin(self: *Assembler, p: u64, hook: anytype, end: Index) !void {
        try self.callLoop(p, hook);
        try self.emit(&.{ 0x83, 0xf8, @backingInt(bc.Status.taken) });
        try self.jump(&.{ 0x0f, 0x84 }, end);
        try self.emit(&.{ 0x85, 0xc0 });
        try self.jump(&.{ 0x0f, 0x85 }, bc.none);
    }
    pub fn programCall(self: *Assembler, p: anytype, hook: anytype) !void {
        try self.callLoop(p, hook);
        try self.jump(&.{ 0x0f, 0x85 }, bc.none);
    }
    pub fn guardLoop(self: *Assembler, p: anytype, hook: anytype) !u32 {
        try self.callLoop(p, hook);
        return self.branch(&.{ 0x0f, 0x85 });
    }
    pub fn loopStub(self: *Assembler, p: anytype, hook: anytype, end: Index) !u32 {
        try self.callLoop(p, hook);
        try self.jump(&.{ 0x0f, 0x84 }, end);
        try self.emit(&.{ 0x83, 0xf8, @backingInt(bc.Status.failed) });
        try self.jump(&.{ 0x0f, 0x84 }, bc.none);
        return self.branch(&.{0xe9});
    }
    // The state-loop leaf uses rdi for the private state and esi for the
    // number of committed iterations. Entry checks use caller-saved
    // scratch registers so every rejection can return immediately.
    const state_ir = @import("jit_state.zig");

    // Local-only state loops receive the JS register base in rsi. No
    // frame or array writes occur until the entry checks have passed.
    pub fn stateReject(self: *Assembler) !void {
        try self.emit(&.{ 0xb8, 0xff, 0xff, 0xff, 0xff, 0xc3 }); // return ~0
    }
    pub fn stateConstant(self: *Assembler, slot: u8, n: i32) !void {
        try self.emit(&.{ 0x48, 0xc7 });
        try self.memSlot(0, 7, state_ir.offset(slot));
        try self.imm(i32, n);
    }
    pub fn stateInitialized(self: *Assembler, reg: Index, reject: u32) !void {
        try self.emit(&.{ 0x48, 0xb8 });
        try self.imm(u64, V.empty.bits);
        try self.emit(&.{ 0x48, 0x39 });
        try self.memSlot(0, 6, reg * 8);
        self.patch(try self.branch(&.{ 0x0f, 0x84 }), reject);
    }
    pub fn stateInput(self: *Assembler, slot: u8, reg: Index, reject: u32) !void {
        // Compare all 64 original bits after a signed i32 round trip.
        // This rejects tags, NaN, fractions, overflow and negative zero.
        try self.emit(&.{ 0xf3, 0x0f, 0x7e });
        try self.memSlot(0, 6, reg * 8);
        try self.emit(&.{ 0xf2, 0x0f, 0x2c, 0xc0 }); // cvttsd2si eax,xmm0
        try self.emit(&.{ 0x66, 0x0f, 0xef, 0xc9, 0xf2, 0x0f, 0x2a, 0xc8 }); // pxor xmm1,xmm1 and cvtsi2sd xmm1,eax
        try self.emit(&.{ 0x66, 0x48, 0x0f, 0x7e, 0xca }); // movq rdx,xmm1
        try self.emit(&.{ 0x48, 0x39 });
        try self.memSlot(2, 6, reg * 8);
        self.patch(try self.branch(&.{ 0x0f, 0x85 }), reject);
        try self.emit(&.{ 0x48, 0x98 }); // cdqe
        try self.stateSave(slot);
    }
    pub fn stateView(self: *Assembler, slot: u8, reg: Index, kind: bc.Indexed, reject: u32) !void {
        const View = memory_layout.View;
        const Buffer = memory_layout.Buffer;
        try self.emit(&.{ 0x66, 0x81 });
        try self.memSlot(7, 6, reg * 8 + 6);
        try self.imm(u16, @backingInt(@import("value.zig").Tag.object));
        self.patch(try self.branch(&.{ 0x0f, 0x85 }), reject);
        try self.emit(&.{ 0x48, 0x8b });
        try self.memSlot(0, 6, reg * 8);
        // A separately called leaf cannot borrow the caller's tag mask.
        try self.emit(&.{ 0x48, 0xc1, 0xe0, 16, 0x48, 0xc1, 0xe8, 16 });
        try self.emit(&.{ 0x0f, 0xb6 });
        try self.memSlot(2, 0, @offsetOf(Object, "flags"));
        try self.emit(&.{ 0xc0, 0xea, Object.kind_shift, 0x80, 0xfa, @backingInt(kind) });
        self.patch(try self.branch(&.{ 0x0f, 0x85 }), reject);
        try self.emit(&.{ 0x48, 0x8b });
        try self.memSlot(0, 0, Object.payloadOffset(.view));
        try self.emit(&.{ 0x48, 0x8b });
        try self.memSlot(2, 0, @offsetOf(View, "direct_buffer"));
        inline for (.{ "detached", "immutable" }) |field| {
            try self.emit(&.{0x80});
            try self.memSlot(7, 2, @offsetOf(Buffer, field));
            try self.emit(&.{0});
            self.patch(try self.branch(&.{ 0x0f, 0x85 }), reject);
        }
        try self.emit(&.{ 0x48, 0x8b });
        try self.memSlot(2, 2, @offsetOf(Buffer, "bytes") + sliceOffset([]u8, "ptr"));
        try self.emit(&.{ 0x48, 0x03 });
        try self.memSlot(2, 0, @offsetOf(View, "offset"));
        try self.emit(&.{ 0x48, 0x89 });
        try self.memSlot(2, 7, state_ir.offset(slot));
        try self.emit(&.{ 0x48, 0x8b });
        try self.memSlot(2, 0, @offsetOf(View, "direct_len"));
        try self.emit(&.{ 0x48, 0x89 });
        try self.memSlot(2, 7, state_ir.lengthOffset(slot));
    }
    pub fn stateReady(self: *Assembler) !void {
        try self.emit(&.{ 0x41, 0x54, 0x41, 0x55, 0x41, 0x56, 0x41, 0x57 }); // push r12 through r15
        try self.emit(&.{ 0x31, 0xf6 }); // esi now counts completed iterations
    }

    // r8 through r15 share the same encodings. The high four must be
    // restored on every return, including partial commits and budget exits.
    pub const state_registers = 8;
    fn stateRestore(self: *Assembler) !void {
        try self.emit(&.{ 0x41, 0x5f, 0x41, 0x5e, 0x41, 0x5d, 0x41, 0x5c }); // pop r15 through r12
    }
    fn stateRead(self: *Assembler, reg: u8, slot: u8) !void {
        if (slot == state_ir.accumulator) {
            std.debug.assert(reg == 0);
            return;
        }
        if (slot >= state_ir.register_base) {
            const high = slot - state_ir.register_base;
            return self.emit(&.{ 0x4c, 0x89, 0xc0 | high << 3 | reg });
        }
        try self.emit(&.{ 0x48, 0x8b });
        try self.memSlot(reg, 7, state_ir.offset(slot));
    }
    fn stateSave(self: *Assembler, slot: u8) !void {
        if (slot == state_ir.accumulator) return;
        if (slot >= state_ir.register_base)
            return self.emit(&.{ 0x49, 0x89, 0xc0 | (slot - state_ir.register_base) });
        try self.emit(&.{ 0x48, 0x89 });
        try self.memSlot(0, 7, state_ir.offset(slot));
    }
    pub fn stateMove(self: *Assembler, dst: u8, src: u8) !void {
        if (src == state_ir.accumulator) return self.stateSave(dst);
        if (dst == state_ir.accumulator) return self.stateRead(0, src);
        const base = state_ir.register_base;
        if (src >= base) {
            if (dst >= base) {
                if (dst != src) try self.emit(&.{ 0x4d, 0x89, 0xc0 | (src - base) << 3 | (dst - base) });
                return;
            }
            try self.emit(&.{ 0x4c, 0x89 });
            return self.memSlot(src - base, 7, state_ir.offset(dst));
        }
        if (dst >= base) {
            try self.emit(&.{ 0x4c, 0x8b });
            return self.memSlot(dst - base, 7, state_ir.offset(src));
        }
        try self.stateRead(0, src);
        try self.stateSave(dst);
    }
    fn stateOperand(self: *Assembler, opcode: u8, wide: bool, slot: u8, immediate: ?i32) !void {
        if (immediate) |n| {
            if (wide) try self.emit(&.{0x48});
            // Group 1 puts the same three operation bits in ModR/M for a
            // signed byte or in the accumulator opcode for a full word.
            if (opcode == 0x3b and n == 0) {
                try self.emit(&.{ 0x85, 0xc0 }); // test rax,rax
            } else if (std.math.cast(i8, n)) |byte| {
                try self.emit(&.{ 0x83, 0xc0 | (opcode & 0x38), @bitCast(byte) });
            } else {
                try self.emit(&.{opcode + 2});
                try self.imm(u32, @bitCast(n));
            }
            return;
        }
        if (slot >= state_ir.register_base)
            return self.emit(&.{ if (wide) @as(u8, 0x49) else 0x41, opcode, 0xc0 | (slot - state_ir.register_base) });
        if (wide) try self.emit(&.{0x48});
        try self.emit(&.{opcode});
        try self.memSlot(0, 7, state_ir.offset(slot));
    }
    fn stateCondition(op: Op) u8 {
        return switch (op) {
            .lt => 0x8c,
            .le => 0x8e,
            .gt => 0x8f,
            .ge => 0x8d,
            .eq, .strict_eq => 0x84,
            .ne, .strict_ne => 0x85,
            else => unreachable,
        };
    }
    pub fn stateCompare(self: *Assembler, op: Op, x: u8, y: u8, immediate: ?i32, on_true: bool) !u32 {
        try self.stateRead(0, x);
        try self.stateOperand(0x3b, true, y, immediate);
        const cc = stateCondition(op);
        return self.branch(&.{ 0x0f, if (on_true) cc else cc ^ 1 });
    }
    pub fn stateBinary(self: *Assembler, op: Op, dest: u8, x: u8, y: u8, immediate: ?i32) !void {
        try self.stateRead(0, x);
        switch (op) {
            .shl, .shr, .ushr => {
                const mode: u8 = switch (op) {
                    .shl => 0xe0,
                    .shr => 0xf8,
                    else => 0xe8,
                };
                if (immediate) |n| {
                    const amount: u5 = @truncate(@as(u32, @bitCast(n)));
                    if (amount != 0) try self.emit(&.{ 0xc1, mode, amount }) else if (op == .ushr)
                        try self.emit(&.{ 0x89, 0xc0 }); // mov eax,eax
                } else {
                    try self.stateRead(1, y);
                    try self.emit(&.{ 0xd3, mode });
                }
                if (op != .ushr) try self.emit(&.{ 0x48, 0x98 }); // cdqe
            },
            .band, .bor, .bxor => {
                // For a wide input, OR or XOR with zero needs just the
                // sign extension of the low word.
                if (op == .band or immediate != 0) try self.stateOperand(switch (op) {
                    .band => 0x23,
                    .bor => 0x0b,
                    else => 0x33,
                }, false, y, immediate);
                if (op != .band or (immediate orelse -1) < 0) try self.emit(&.{ 0x48, 0x98 });
            },
            .add, .sub => {
                try self.stateOperand(if (op == .add) 0x03 else 0x2b, true, y, immediate);
            },
            else => {
                try self.stateOperand(0x3b, true, y, immediate);
                const cond = stateCondition(op) + 0x10;
                try self.emit(&.{ 0x0f, cond, 0xc0, 0x0f, 0xb6, 0xc0 }); // setcc al; movzx eax,al
            },
        }
        try self.stateSave(dest);
    }
    pub fn stateFits(self: *Assembler, id: u8) !u32 {
        try self.stateRead(0, id);
        try self.emit(&.{ 0x48, 0x63, 0xc8, 0x48, 0x39, 0xc8 }); // movsxd rcx,eax; cmp rax,rcx
        return self.branch(&.{ 0x0f, 0x85 });
    }
    pub fn stateBound(self: *Assembler, view: u8, index: u8) !u32 {
        try self.stateRead(0, index);
        try self.emit(&.{ 0x48, 0x3b });
        try self.memSlot(0, 7, state_ir.lengthOffset(view));
        return self.branch(&.{ 0x0f, 0x83 }); // unsigned comparison rejects negative indices
    }
    pub fn stateLoad(self: *Assembler, view: u8, dest: u8, kind: bc.Indexed) !void {
        try self.stateRead(2, view);
        try self.emit(switch (kind) {
            .int8 => &.{ 0x48, 0x0f, 0xbe, 0x04, 0x02 },
            .uint8 => &.{ 0x0f, 0xb6, 0x04, 0x02 },
            .int16 => &.{ 0x48, 0x0f, 0xbf, 0x04, 0x42 },
            .uint16 => &.{ 0x0f, 0xb7, 0x04, 0x42 },
            .int32 => &.{ 0x48, 0x63, 0x04, 0x82 },
            .uint32 => &.{ 0x8b, 0x04, 0x82 },
            else => unreachable,
        });
        try self.stateSave(dest);
    }
    pub fn stateStore(self: *Assembler, view: u8, index: u8, value: u8, kind: bc.Indexed) !void {
        try self.stateRead(0, index);
        try self.stateRead(2, view);
        try self.stateRead(1, value);
        try self.emit(switch (kind) {
            .int8, .uint8 => &.{ 0x88, 0x0c, 0x02 },
            .int16, .uint16 => &.{ 0x66, 0x89, 0x0c, 0x42 },
            .int32, .uint32 => &.{ 0x89, 0x0c, 0x82 },
            else => unreachable,
        });
    }
    pub fn stateBranch(self: *Assembler, id: u8, on_true: bool) !u32 {
        if (id >= state_ir.register_base) {
            try self.emit(&.{ 0x49, 0x83, 0xf8 | (id - state_ir.register_base) });
        } else {
            try self.emit(&.{ 0x48, 0x83 });
            try self.memSlot(7, 7, state_ir.offset(id));
        }
        try self.emit(&.{0});
        return self.branch(&.{ 0x0f, if (on_true) @as(u8, 0x85) else 0x84 });
    }
    pub fn stateDone(self: *Assembler) !void {
        try self.stateRestore();
        try self.emit(&.{ 0x8d, 0x46, 1, 0xc3 }); // lea eax,[rsi+1], then ret
    }
    pub fn stateTrip(self: *Assembler) !void {
        try self.emit(&.{ 0xff, 0xc6 }); // inc esi
    }
    pub fn stateContinue(self: *Assembler, done: u32, head: u32, outputs: anytype) !void {
        try self.emit(&.{ 0x81, 0xfe });
        try self.imm(u32, state_ir.budget);
        self.patch(try self.branch(&.{ 0x0f, 0x82 }), head);
        try outputs.publish(self);
        try self.stateExit();
        self.patch(done, self.position());
        try outputs.publish(self);
        try self.stateRestore();
        try self.emit(&.{ 0x89, 0xf0, 0xc3 }); // mov eax,esi; ret
    }
    pub fn stateExit(self: *Assembler) !void {
        try self.stateRestore();
        try self.emit(&.{ 0x89, 0xf0, 0xf7, 0xd0, 0xc3 }); // mov eax,esi; not eax; ret
    }

    const Rows = @import("jit_rows.zig");
    const RowState = Rows.State;
    // rdi holds the state. Keep column indices in rax, rcx, rdx, rsi
    // and the four sums in xmm0..3. xmm4 is scratch for reversed ops.
    const rowIndex = [_]u8{ 0, 1, 2, 6 };
    // r8..r12 and r14. Use the low three bits in the SIB byte.
    const rowBase = [Rows.max_arrays]u8{ 0, 1, 2, 3, 4, 6 };
    pub fn rowsStart(self: *Assembler, n: u8, comptime lanes: usize) !void {
        std.debug.assert(lanes <= 4);
        try self.emit(&.{ 0x41, 0x54, 0x41, 0x56 }); // push r12, r14
        for (0..n) |i| {
            try self.emit(&.{ 0x4c, 0x8b });
            try self.memSlot(rowBase[i], 7, @offsetOf(RowState, "ptrs") + @as(u32, @intCast(i * 8)));
        }
        try self.emit(&.{ 0x31, 0xc0, 0x48, 0x8b });
        try self.memSlot(1, 7, @offsetOf(RowState, "stride"));
        try self.emit(&.{ 0x48, 0x8d, 0x14, 0x09, 0x48, 0x8d, 0x34, 0x0a });
        for (0..lanes) |i| {
            try self.emit(&.{ 0xf2, 0x0f, 0x10 });
            try self.memSlot(@intCast(i), 7, @offsetOf(RowState, "sums") + @as(u32, @intCast(i * 8)));
        }
    }
    fn rowOp(self: *Assembler, reg: u8, idx: u8, src: u8, op: u8) !void {
        if (src < rowBase.len) {
            try self.emit(&.{ 0xf2, 0x41, 0x0f, op, 0x04 | (reg << 3), 0xc0 | (idx << 3) | rowBase[src] });
        } else {
            try self.emit(&.{ 0xf2, 0x0f, op });
            try self.memSlot(reg, 7, @offsetOf(RowState, "factors") + @as(u32, @intCast(src - rowBase.len)) * 8);
        }
    }
    pub fn rowStage(self: *Assembler, lane: u8, op: Op, rhs: u8, reverse: bool) !void {
        const opcode: u8 = switch (op) {
            .add => 0x58,
            .sub => 0x5c,
            .mul => 0x59,
            .div => 0x5e,
            else => unreachable,
        };
        if (reverse and (op == .sub or op == .div)) {
            try self.rowOp(4, rowIndex[lane], rhs, 0x10);
            try self.sse(0xf2, opcode, 4, lane);
            try self.moveFloat(lane, 4);
        } else try self.rowOp(lane, rowIndex[lane], rhs, opcode);
    }
    pub fn rowWrite(self: *Assembler, lane: u8, dest: u8) !void {
        const idx = rowIndex[lane];
        try self.rowOp(lane, idx, dest, 0x11);
        try self.emit(&.{ 0x48, 0xff, 0xc0 | idx });
    }
    pub fn rowsRepeat(self: *Assembler, head: u32) !void {
        try self.emit(&.{ 0x48, 0x3b });
        try self.memSlot(0, 7, @offsetOf(RowState, "width"));
        self.patch(try self.branch(&.{ 0x0f, 0x82 }), head);
    }
    pub fn rowsReturn(self: *Assembler, comptime lanes: usize) !void {
        try self.emit(&.{ 0xf2, 0x0f, 0x11 });
        try self.memSlot(lanes - 1, 7, @offsetOf(RowState, "sums") + 8 * (lanes - 1));
        try self.emit(&.{ 0x41, 0x5e, 0x41, 0x5c, 0xc3 });
    }

    pub fn leafStart(self: *Assembler) !void {
        try self.emit(&.{ 0xf3, 0x0f, 0x1e, 0xfa });
    }
    pub fn seriesOp(self: *Assembler, op: Op, dst: u8, x: u8, y: u8) !void {
        // rdi points at the private integer state.
        try self.emit(&.{ 0x48, 0x8b, 0x87 });
        try self.imm(u32, @as(u32, x) * 8);
        if (op == .neg) {
            try self.emit(&.{ 0x48, 0xf7, 0xd8 });
        } else {
            switch (op) {
                .add => try self.emit(&.{ 0x48, 0x03, 0x87 }),
                .sub => try self.emit(&.{ 0x48, 0x2b, 0x87 }),
                .mul => try self.emit(&.{ 0x48, 0x0f, 0xaf, 0x87 }),
                else => unreachable,
            }
            try self.imm(u32, @as(u32, y) * 8);
        }
        try self.emit(&.{ 0x48, 0x89, 0x87 });
        try self.imm(u32, @as(u32, dst) * 8);
    }

    fn bigintWord(self: *Assembler, op: u8, slot: u8, limb: u32) !void {
        try self.emit(&.{ 0x48, op, 0x87 });
        try self.imm(u32, @as(u32, slot) * 32 + 8 * limb);
    }
    pub fn bigintOp(self: *Assembler, op: Op, dst: u8, x: u8, y: u8, increment: bool) !?u32 {
        for (0..4) |i| {
            const k: u32 = @intCast(i);
            if (op == .neg) try self.emit(&.{ 0xb8, 0, 0, 0, 0 }) else try self.bigintWord(0x8b, x, k);
            if (increment) {
                const opcode: u8 = if (op == .add) (if (i == 0) @as(u8, 0xc0) else 0xd0) else (if (i == 0) @as(u8, 0xe8) else 0xd8);
                try self.emit(&.{ 0x48, 0x83, opcode, @intFromBool(i == 0) });
            } else if (op == .bnot) try self.emit(&.{ 0x48, 0xf7, 0xd0 }) else {
                const opcode: u8 = switch (op) {
                    .add => if (i == 0) 0x03 else 0x13,
                    .sub, .neg => if (i == 0) 0x2b else 0x1b,
                    .band => 0x23,
                    .bor => 0x0b,
                    .bxor => 0x33,
                    else => unreachable,
                };
                try self.bigintWord(opcode, if (op == .neg) x else y, k);
            }
            try self.bigintWord(0x89, dst, k);
        }
        return if (op == .add or op == .sub or op == .neg) try self.branch(&.{ 0x0f, 0x80 }) else null;
    }
    pub fn bigintCopy(self: *Assembler, dst: u8, src: u8) !void {
        for (0..4) |i| {
            try self.bigintWord(0x8b, src, @intCast(i));
            try self.bigintWord(0x89, dst, @intCast(i));
        }
    }
    pub fn bigintBackedge(self: *Assembler, head: u32) !void {
        try self.emit(&.{ 0x48, 0xff, 0xce });
        self.patch(try self.branch(&.{ 0x0f, 0x85 }), head);
    }
    pub fn bigintReturn(self: *Assembler) !void {
        try self.emit(&.{ 0x48, 0x89, 0xf0, 0xc3 });
    }

    pub fn integerStart(self: *Assembler, guards: *std.ArrayList(u32)) !void {
        try self.emit(&.{ 0x41, 0x80 });
        try self.callFrame(7, self.hooks.limited_offset.?);
        try self.emit(&.{0});
        try guards.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
    }
    pub fn integerInput(self: *Assembler, slot: u8, reg: Index, unsigned: bool, guards: *std.ArrayList(u32)) !void {
        // Ordered equality after a round trip excludes all non-numbers,
        // fractional inputs and out-of-range signed/unsigned integers.
        try self.xmmMemory(0x10, 0, reg);
        try self.emit(&.{ 0xf2, 0x48, 0x0f, 0x2c, 0xc0, 0x66, 0x0f, 0xef, 0xc9 });
        if (unsigned) try self.emit(&.{ 0x89, 0xc0, 0xf2, 0x48, 0x0f, 0x2a, 0xc8 }) else try self.emit(&.{ 0xf2, 0x0f, 0x2a, 0xc8 });
        try self.sse(0x66, 0x2e, 0, 1);
        try guards.append(self.allocator, try self.branch(&.{ 0x0f, 0x85 }));
        try guards.append(self.allocator, try self.branch(&.{ 0x0f, 0x8a }));
        try self.binaryGP(0x89, gp(slot), 0);
    }
    pub fn integerMove(self: *Assembler, slot: u8, src: Word) !void {
        const dst = gp(slot);
        switch (src) {
            .slot => |from| if (from != slot) try self.binaryGP(0x89, dst, gp(from)),
            .imm => |value| {
                try self.rex(0, dst);
                try self.emit(&.{0xb8 | (dst & 7)});
                try self.imm(u32, value);
            },
        }
    }
    pub fn integerCheck(self: *Assembler, inclusive: bool, target: Index, guards: *std.ArrayList(u32)) !void {
        if (inclusive) {
            try self.emit(&.{ 0x83, 0xff, 0xff }); // cmp edi,-1
            try guards.append(self.allocator, try self.branch(&.{ 0x0f, 0x84 }));
        }
        try self.count(self.hooks.entries_offset.?);
        try self.count(self.hooks.integer_entries.?);
        try self.emit(&.{ 0x39, 0xfe }); // cmp esi,edi
        try self.jump(&.{ 0x0f, if (inclusive) 0x87 else 0x83 }, target);
    }
    pub fn integerInstruction(self: *Assembler, op: Op, slot: u8, x: Word, y: Word) !void {
        const dst = gp(slot);
        try self.integerMove(slot, x);
        if (op == .neg or op == .bnot) {
            try self.rex(0, dst);
            try self.emit(&.{ 0xf7, (if (op == .neg) @as(u8, 0xd8) else 0xd0) | (dst & 7) });
            return;
        }
        if (op == .shr or op == .shl or op == .ushr) {
            const byte: u8 = switch (op) {
                .shr => 0xf8,
                .shl => 0xe0,
                else => 0xe8,
            };
            if (y == .slot) {
                try self.binaryGP(0x89, 1, gp(y.slot));
                try self.rex(0, dst);
                try self.emit(&.{ 0xd3, byte | (dst & 7) });
            } else if (y.imm & 31 != 0) {
                try self.rex(0, dst);
                try self.emit(&.{ 0xc1, byte | (dst & 7), @intCast(y.imm & 31) });
            }
            return;
        }
        if (op == .mul) {
            if (y == .slot) {
                const src = gp(y.slot);
                try self.rex(dst, src);
                try self.emit(&.{ 0x0f, 0xaf, 0xc0 | ((dst & 7) << 3) | (src & 7) });
            } else {
                try self.rex(dst, dst);
                try self.emit(&.{ 0x69, 0xc0 | ((dst & 7) << 3) | (dst & 7) });
                try self.imm(u32, y.imm);
            }
            return;
        }
        const opcode: u8 = switch (op) {
            .add => 0x01,
            .sub => 0x29,
            .band => 0x21,
            .bor => 0x09,
            .bxor => 0x31,
            else => unreachable,
        };
        if (y == .slot) try self.binaryGP(opcode, dst, gp(y.slot)) else if (y.imm != 0 or op == .band) {
            try self.rex(0, dst);
            try self.emit(&.{ 0x81, 0xc0 | (opcode & 0x38) | (dst & 7) });
            try self.imm(u32, y.imm);
        }
    }
    pub fn integerBackedge(self: *Assembler, inclusive: bool, head: u32) !void {
        try self.emit(&.{ 0xff, 0xc6, 0x39, 0xfe }); // inc esi ; cmp esi,edi
        self.patch(try self.branch(&.{ 0x0f, if (inclusive) 0x86 else 0x82 }), head);
    }
    pub fn integerSpill(self: *Assembler, slot: u8, reg: Index, unsigned: bool) !void {
        const src = gp(slot);
        try self.sse(0x66, 0xef, 0, 0);
        if (unsigned) try self.emit(&.{ 0xf2, if (src < 8) 0x48 else 0x49, 0x0f, 0x2a, 0xc0 | (src & 7) }) else try self.sse(0xf2, 0x2a, 0, src);
        try self.xmmMemory(0x11, 0, reg);
    }
};

test "loading helper addresses preserves bit 31 and the upper half of rax" {
    const hooks = Hooks{ .regs = 0, .stubs = undefined, .deopt = undefined };
    var as = Assembler{ .allocator = std.testing.allocator, .hooks = &hooks };
    defer as.bytes.deinit(as.allocator);
    try as.immRax(0xffff_ffff);
    try as.immRax(0x1_0000_0000);
    try std.testing.expectEqualSlices(u8, &.{
        0xb8, 0xff, 0xff, 0xff, 0xff, // mov eax,0xffffffff
        0x48, 0xb8, 0, 0, 0, 0, 1, 0, 0, 0, // movabs rax,0x100000000
    }, as.bytes.items);
}

test "SSA spill addresses at zero and the signed byte boundary" {
    const hooks = Hooks{ .regs = 0, .stubs = undefined, .deopt = undefined };
    var as = Assembler{ .allocator = std.testing.allocator, .hooks = &hooks };
    defer as.bytes.deinit(as.allocator);
    try as.stackSlot(0x10, 0, 4);
    try as.stackSlot(0x10, 15, 15);
    try as.stackSlot(0x11, 16, 8);
    try std.testing.expectEqualSlices(u8, &.{
        0xf2, 0x0f, 0x10, 0x24, 0x24, // movsd xmm4,[rsp]
        0xf2, 0x44, 0x0f, 0x10, 0x7c, 0x24, 0x78, // movsd xmm15,[rsp+120]
        0xf2, 0x44, 0x0f, 0x11, 0x84, 0x24, 0x80, 0, 0, 0, // movsd [rsp+128],xmm8
    }, as.bytes.items);
}
