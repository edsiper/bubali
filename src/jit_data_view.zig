//! Specialize a DataView read or write to one element type and direction.
//! Guards run before any conversion that could call user code. The slow
//! instruction receives the original evaluated receiver and arguments.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const mem = @import("heap.zig");
const buffers = @import("buffers.zig");
const views = @import("jit_view.zig");
const V = bc.Value;
const Element = mem.Element;
const Hook = *const fn (*anyopaque, *const Program) callconv(.c) bc.Status;

pub fn matches(ins: bc.Inst) bool {
    if (ins.op != .call) return false;
    return switch (ins.builtinCall().intrinsic) {
        .data_get, .data_set => true,
        else => false,
    };
}

pub const Program = struct {
    pc: bc.Index,
    result: bc.Index,
    method: bc.Index,
    receiver: bc.Index,
    offset: bc.Index,
    endian: bc.Index,
    revision: u32,
    global: ?views.Guard,

    pub fn emit(p: *Program, as: anytype, pc: bc.Index, ins: bc.Inst, global: ?views.Guard) !void {
        const info = ins.builtinCall();
        const write = info.intrinsic == .data_set;
        const required: u32 = if (write) 2 else 1;
        std.debug.assert(ins.c != bc.none and ins.d != bc.none and ins.e >= required);
        p.* = .{ .pc = pc, .result = ins.a, .method = ins.b, .receiver = ins.c, .offset = ins.d, .endian = if (ins.e > required) ins.d + required else bc.none, .revision = info.revision, .global = global };
        const stub = if (write) specialized(true, info.element) else specialized(false, info.element);
        try as.programCall(p, stub);
    }
};

fn specialized(comptime write: bool, kind: Element) Hook {
    return switch (kind) {
        .data, .uint8_clamped => unreachable,
        inline else => |element| struct {
            fn run(ptr: *anyopaque, p: *const Program) callconv(.c) bc.Status {
                const f: *rt.Frame = @ptrCast(@alignCast(ptr));
                if (!f.inline_allowed) return @import("execution.zig").callFallback(ptr, p.pc);
                const result = access(f, p, write, element) catch |err| {
                    f.pc = p.pc;
                    f.failure = err;
                    return .failed;
                };
                if (result) |v| {
                    f.registers[p.result] = v;
                    if (f.vm.options.inline_counters) {
                        f.vm.stats.data_view_hits += 1;
                        f.vm.stats.inline_hits += 1;
                    }
                    return .done;
                }
                f.pc = p.pc;
                f.code.insts[p.pc].feedback = .generic;
                f.code.tiering.invalidated = true;
                return .deopt;
            }
        }.run,
    };
}

inline fn access(f: *rt.Frame, p: *const Program, comptime write: bool, comptime kind: Element) rt.Error!?V {
    const regs = f.registers;
    const method = regs[p.method];
    const receiver = regs[p.receiver];
    if (!method.isObject() or !receiver.isObject()) return null;
    const callee = mem.Object.from(method);
    if (callee.header.revision != p.revision or callee.realm != f.vm.realm) return null;
    const pos = @import("execution.zig").initialIndex(regs[p.offset]) orelse return null;
    const offset: usize = @intCast(pos);
    const obj = mem.Object.from(receiver);
    const width = comptime kind.size();
    var base: usize = undefined;
    var length: usize = undefined;
    var buffer: *mem.Buffer = undefined;
    if (p.global) |g| {
        // Receiver identity guards every weak constant, including the
        // buffer pointer. The backing bytes are loaded from the live buffer.
        if (obj.header.revision != g.revision) return null;
        buffer = @ptrFromInt(g.buffer);
        if (buffer.detached) return null;
        base = g.offset;
        length = g.length;
    } else {
        if (obj.data != .view or obj.data.view.kind != .data) return null;
        const view = obj.data.view;
        buffer = view.backing();
        if (buffer.shared) return null;
        base = view.offset;
        length = view.byteLength() orelse return null;
    }
    if (offset > length or width > length - offset) return null;
    const data = buffer.bytes[base + offset ..][0..width];
    const little = p.endian != bc.none and @import("operations.zig").truthy(regs[p.endian]);
    const order: std.builtin.Endian = if (little) .little else .big;
    if (write) {
        if (buffer.immutable) return null;
        const v = regs[p.offset + 1];
        if (comptime kind.big()) {
            if (v.tag() != .bigint) return null;
        } else if (!v.isNumber()) return null;
        const bits = try buffers.encode(f.vm, kind, v);
        buffers.store(data, width, order, bits);
        return V.undef;
    }
    if (comptime kind.big()) f.needs_poll = true;
    return try buffers.decode(f.vm, kind, buffers.load(data, width, order));
}
