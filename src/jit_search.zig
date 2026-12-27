//! Integer-position string searches. No coercion or property access can
//! run between the type checks and the search. On a miss the original call
//! runs with all its operands intact, including for an extracted method.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const Object = @import("heap.zig").Object;
const String = @import("value.zig").String;
const V = bc.Value;
const Kind = bc.Intrinsic;

pub fn method(vm: *rt.Engine, target: V) ?Kind {
    if (!target.isObject()) return null;
    const o = Object.from(target);
    if (o.realm != vm.realm or o.data != .native or o.data.native.family != .string) return null;
    inline for ([_]Kind{ .includes, .indexOf, .lastIndexOf, .startsWith, .endsWith }) |kind| {
        if (@import("text.zig").eq(o.data.native.name, @tagName(kind))) return kind;
    }
    return null;
}

const Operands = struct {
    receiver: *const String,
    needle: []const u8,
    position: ?i32,

    fn run(args: Operands, comptime kind: Kind) V {
        const s = args.receiver;
        const index = if (args.position) |pos|
            @min(s.length, @as(usize, @intCast(@max(pos, 0))))
        else if (kind == .endsWith or kind == .lastIndexOf)
            s.length
        else
            0;
        return @import("strings.zig").findAt(@tagName(kind), s.data, args.needle, index, s);
    }
};

pub fn read(comptime kind: Kind, recv: V, needle: V, pos: V) ?V {
    const args = primitiveOperands(recv, needle, pos) orelse return null;
    return args.run(kind);
}

inline fn operands(f: *rt.Frame, ins: *const bc.Inst) ?Operands {
    const regs = f.registers;
    const via = ins.builtinCall().via_call;
    const skip = @as(bc.Index, @intFromBool(via));
    const recv = if (via) regs[ins.d] else regs[ins.c];
    const needle = if (ins.e > skip) regs[ins.d + skip] else V.undef;
    const pos = if (ins.e > skip + 1) regs[ins.d + skip + 1] else V.undef;
    return primitiveOperands(recv, needle, pos);
}

inline fn primitiveOperands(recv: V, needle: V, pos: V) ?Operands {
    if (!recv.isString() or !(needle.isString() or needle.is(V.undef))) return null;
    var position: ?i32 = null;
    if (!pos.is(V.undef)) {
        if (!pos.isNumber()) return null;
        const n = pos.asNum();
        if (!(n >= std.math.minInt(i32) and n <= std.math.maxInt(i32))) return null;
        position = @intFromFloat(n);
    }
    return .{
        .receiver = recv.ptr(String),
        .needle = if (needle.isString()) needle.bytes() else "undefined",
        .position = position,
    };
}

pub fn observe(f: *rt.Frame, ins: *bc.Inst) void {
    if (ins.feedback == .cold and operands(f, ins) == null) ins.feedback = .generic;
}

pub fn stub(comptime kind: Kind) @import("jit.zig").Stub {
    return struct {
        fn run(ptr: *anyopaque, pc: bc.Index) callconv(.c) bc.Status {
            const f: *rt.Frame = @ptrCast(@alignCast(ptr));
            const ins = &f.code.insts[pc];
            const regs = f.registers;
            const callee = regs[ins.b];
            const site = ins.builtinCall();
            if (!f.inline_allowed or site.intrinsic != kind or site.revision == 0 or ins.feedback == .generic or !callee.isObject() or
                Object.from(callee).header.revision != site.revision or Object.from(callee).realm != f.vm.realm)
                return @import("execution.zig").callFallback(ptr, pc);
            if (site.via_call and (f.vm.options.max_call_depth -| f.vm.call_depth < 2 or method(f.vm, regs[ins.c]) != kind))
                return @import("execution.zig").callFallback(ptr, pc);
            const args = operands(f, ins) orelse {
                ins.feedback = .generic;
                f.pc = pc;
                f.code.tiering.invalidated = true;
                return .deopt;
            };
            regs[ins.a] = args.run(kind);
            f.vm.stats.inline_hits += 1;
            return .done;
        }
    }.run;
}
