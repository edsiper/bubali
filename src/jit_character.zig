//! Inline character reads whose operands come from arguments or own data
//! fields. All guards precede the result store. A failed guard can therefore
//! resume at the original call, including a path with additional JS effects.
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const std = @import("std");
const Reg = bc.Index;
const Source = union(enum) {
    absent,
    variable,
    receiver,
    argument: Reg,
    literal: bc.Value,
    field: *const bc.PropertyCache,
    method,
    result,
    predicate: bool,

    fn sameOperand(x: Source, y: Source) bool {
        return switch (x) {
            .argument => y == .argument and x.argument == y.argument,
            .field => y == .field and x.field == y.field,
            else => false,
        };
    }
};

pub const Wrapper = struct {
    site: bc.Inst,
    read: bc.Inst,
    cache: bc.PrimitiveCache,
    fixed: ?i32 = null,
    text: ?*const bc.PropertyCache = null,
    position: ?*const bc.PropertyCache = null,
    prefix: ?u32 = null,

    /// Prove the branch outcome for a contiguous prefix of nonnegative
    /// character codes. Intersect the range at each subsequent comparison.
    /// Out-of-bounds results (NaN or undefined) always need the full body.
    fn compare(p: *Wrapper, op: bc.Op, a: Source, b: Source) ?bool {
        if (p.read.builtinCall().intrinsic.returnsCharacter()) return null;
        const flipped = b == .result;
        const x = if (flipped) b else a;
        const y = if (flipped) a else b;
        if (x != .result or y != .literal or !y.literal.isNumber()) return null;
        const n = y.literal.asNum();
        if (!(n >= 0 and n <= 0x110000 and @trunc(n) == n)) return null;
        // Express each comparison as code < end, or its negation.
        const inclusive = (op == .le or op == .gt) != flipped;
        const end = @as(u32, @intFromFloat(n)) + @as(u32, @intFromBool(inclusive));
        const invert = (op == .gt or op == .ge) != flipped;
        p.prefix = @min(p.prefix orelse 0x10ffff, if (end == 0) @as(u32, 0x10ffff) else end - 1);
        return (end != 0) != invert;
    }

    pub fn analyze(site: bc.Inst) ?Wrapper {
        if (site.op != .call or site.e == bc.none or site.extra_targets != 0 or site.evalScope() != null) return null;
        const code = site.callTarget() orelse return null;
        if (!code.activated or code.regs > 64 or code.insts.len > 96 or code.tiering.request != .normal or
            code.generator or code.async_fn or code.eval_mode) return null;
        switch (code.kind) {
            .function, .method, .arrow => {},
            else => return null,
        }

        var regs: [64]Source = @splat(.absent);
        if (code.kind != .arrow and site.c != bc.none) regs[1] = .receiver;
        var receiver: Source = .absent;
        var fields: u8 = 0;
        var found = false;
        var p = Wrapper{ .site = site, .cache = .{}, .read = .{ .op = .call } };
        var pc: usize = 0;
        while (pc < code.insts.len) {
            const ins = code.insts[pc];
            pc += 1;
            if (ins.handler != bc.none) return null;
            switch (ins.op) {
                .declare_local => regs[ins.a] = if (ins.b == 1) .variable else .absent,
                .argument => regs[ins.a] = if (ins.b < site.e) .{ .argument = site.d + ins.b } else .absent,
                .move => regs[ins.a] = regs[ins.b],
                .constant => regs[ins.a] = .{ .literal = code.constants[ins.b] },
                .init_local, .read_local, .write_local => {
                    const local = if (ins.op == .read_local) ins.b else ins.a;
                    if (local < 3 and !(local == 1 and ins.op == .read_local and regs[1] == .receiver)) return null;
                    if (ins.op == .write_local and regs[local] == .absent) return null;
                    if (code.isBoxed(local) or regs[ins.b] == .absent) return null;
                    regs[ins.a] = regs[ins.b];
                },
                .get => {
                    if (found or ins.d != bc.none or ins.e == 0) return null;
                    const cache = ins.cache() orelse return null;
                    if (regs[ins.b] == .receiver) {
                        const entry = cache.entries[0];
                        if (entry.shape <= @import("shapes.zig").array or entry.key != code.constants[ins.e - 1].bits) return null;
                        if (fields == 2) return null;
                        fields += 1;
                        regs[ins.a] = .{ .field = cache };
                        continue;
                    }
                    if (receiver != .absent or (regs[ins.b] != .argument and regs[ins.b] != .field)) return null;
                    p.cache = cache.readPrimitive().*;
                    if (p.cache.kind != .string or p.cache.address == 0 or p.cache.revision == 0 or p.cache.parent_revision != 0) return null;
                    receiver = regs[ins.b];
                    regs[ins.a] = .method;
                },
                .call => {
                    const method = ins.builtinCall();
                    if (found or method.revision == 0 or !method.intrinsic.readsCharacter() or ins.feedback == .generic or
                        ins.e > 1 or regs[ins.b] != .method or ins.c == bc.none or !receiver.sameOperand(regs[ins.c])) return null;
                    p.read = ins;
                    p.read.a = site.a;
                    if (receiver == .field) {
                        p.text = receiver.field;
                        p.read.c = site.c;
                    } else {
                        // No read of `this` may disappear without a shape check.
                        if (fields != 0) return null;
                        p.read.c = receiver.argument;
                    }
                    if (ins.e != 0) switch (regs[ins.d]) {
                        .argument => |reg| p.read.d = reg,
                        .field => |entry| p.position = entry,
                        .literal => |value| {
                            if (!value.isNumber()) return null;
                            const n = @import("operations.zig").integer(value.asNum());
                            if (n < std.math.minInt(i32) or n > std.math.maxInt(i32)) return null;
                            p.fixed = @intFromFloat(n);
                        },
                        else => return null,
                    };
                    if (p.text != null) {
                        if (p.position == p.text or fields != 1 + @as(u8, @intFromBool(p.position != null))) return null;
                        if (p.layouts().len == 0) return null;
                    }
                    found = true;
                    regs[ins.a] = .result;
                },
                .lt, .le, .gt, .ge => {
                    if (!found) return null;
                    // Comparisons often overwrite one of their inputs.
                    const taken = p.compare(ins.op, regs[ins.b], regs[ins.c]) orelse return null;
                    regs[ins.a] = .{ .predicate = taken };
                },
                .if_true, .if_false => {
                    if (regs[ins.a] != .predicate or ins.b < pc) return null;
                    if (regs[ins.a].predicate == (ins.op == .if_true)) pc = ins.b;
                },
                .ret => return if (found and regs[ins.a] == .result) p else null,
                else => return null,
            }
        }
        return null;
    }

    const Layouts = struct {
        items: [bc.PropertyCache.ways]struct {
            text: bc.PropertyEntry,
            position: ?bc.PropertyEntry,
        } = undefined,
        len: u8 = 0,
    };

    /// The field caches can be populated in different orders. Match
    /// offsets by shape, never by the order of their observations.
    pub fn layouts(p: *const Wrapper) Layouts {
        var result = Layouts{};
        const text = p.text orelse return result;
        for (text.entries) |entry| {
            if (entry.shape <= @import("shapes.zig").array or entry.key != text.entries[0].key) continue;
            var pos: ?bc.PropertyEntry = null;
            if (p.position) |position| {
                for (position.entries) |other| {
                    if (other.shape == entry.shape and other.key == position.entries[0].key) {
                        pos = other;
                        break;
                    }
                }
                if (pos == null) continue;
            }
            result.items[result.len] = .{ .text = entry, .position = pos };
            result.len += 1;
        }
        return result;
    }

    pub fn integerIndex(p: *const Wrapper) bool {
        // A condition prediction at an outer call carries no information
        // about whether this wrapper has seen a fractional index.
        const state = p.site.feedback;
        return p.fixed == null and p.read.e != 0 and (state == .cold or state.callFlag());
    }
};

fn restart(f: *rt.Frame, pc: Reg) bc.Status {
    f.pc = pc;
    f.code.tiering.invalidated = true;
    return .deopt;
}

/// A bounds miss belongs to the *shared inner read*. Two optimized callers
/// can still contain the old assumption. Widen only once, even if both exit.
pub fn bounds(ptr: *anyopaque, pc: Reg) callconv(.c) bc.Status {
    const f: *rt.Frame = @ptrCast(@alignCast(ptr));
    if (f.code.insts[pc].callTarget()) |target| {
        for (target.insts) |*ins| {
            if (ins.op != .call or !ins.builtinCall().intrinsic.readsCharacter()) continue;
            if (ins.feedback == .cold) {
                ins.feedback = .number;
                if (target.optimized != null) target.tiering.invalidated = true;
            }
            break;
        }
    }
    return restart(f, pc);
}

/// A caller which passes fractional numbers needs the full truncating
/// conversion. Other callers of the same wrapper keep their index guards.
pub fn fractional(ptr: *anyopaque, pc: Reg) callconv(.c) bc.Status {
    const f: *rt.Frame = @ptrCast(@alignCast(ptr));
    f.code.insts[pc].feedback = .number;
    return restart(f, pc);
}
