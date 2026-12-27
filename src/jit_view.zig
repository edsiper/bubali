//! Specialize an indexed operation on a fixed global typed array. The
//! receiver guard is a non-repeating heap revision. It is checked against
//! the live receiver before any embedded buffer identity can be used.
const std = @import("std");
const bc = @import("bytecode.zig");
const mem = @import("heap.zig");
const VM = @import("vm.zig").Engine;
const V = bc.Value;

pub const Guard = struct {
    revision: u32,
    length: u32,
    offset: u32,
    buffer: usize,
};

pub fn global(vm: *VM, code: *const bc.Code, pc: bc.Index, target: bc.Index) ?V {
    // Recognize only a short, straight sequence of argument loads. The
    // generated code still guards the receiver, including at OSR entries.
    var i = pc;
    while (i > 0 and pc - i < 8) {
        i -= 1;
        const ins = code.insts[i];
        switch (ins.op) {
            .read_global => {
                if (ins.a != target or ins.b >= code.globals.len) return null;
                const slot = code.globals[ins.b];
                if (slot.realm != @intFromPtr(vm.realm) or slot.epoch != vm.realm.global_epoch or slot.address == 0) return null;
                const v: *const V = @ptrFromInt(slot.address);
                return v.*;
            },
            .get => if (ins.e == 0 or ins.a == target) return null,
            .constant, .read_local, .read_up, .index_key => if (ins.a == target) return null,
            else => return null,
        }
    }
    return null;
}

/// Observe whether the conversion of a Uint32 element can use a signed
/// machine word. Widen monotonically when the sign bit has been seen.
pub fn observeWord(site: *bc.Inst, result: V) void {
    if (site.indexed != .uint32 or (site.feedback != .cold and site.feedback != .signed_element)) return;
    site.feedback = if (result.isNumber() and result.asNum() >= 0 and result.asNum() <= std.math.maxInt(i32))
        .signed_element
    else
        .unsigned_element;
}

/// The fused key was a number and is already available in the frame.
/// Resume at the load with a wider prediction. No field was written.
pub fn widenWord(ptr: *anyopaque, pc: bc.Index) callconv(.c) bc.Status {
    const f: *Frame = @ptrCast(@alignCast(ptr));
    const site = &f.code.insts[pc];
    if (site.feedback == .signed_element) site.feedback = .unsigned_element;
    f.pc = pc;
    f.code.tiering.invalidated = true;
    return .deopt;
}

/// A cached field can consume the typed load's FP register. No branch,
/// getter or key conversion can run between these two instructions.
pub fn feedsField(code: *const bc.Code, pc: bc.Index, joins: []const bool) bool {
    const read = code.insts[pc];
    if (read.op != .get or read.feedback == .generic or read.d != bc.none or
        pc + 1 >= code.insts.len or joins[pc + 1]) return false;
    const write = code.insts[pc + 1];
    if (write.op != .set or write.e == 0 or write.c != read.a or write.d != bc.none) return false;
    const cache = write.cache() orelse return false;
    return cache.entries[0].shape != 0 and cache.entries[0].key == code.constants[write.e - 1].bits;
}

pub fn observe(vm: *VM, code: *const bc.Code, pc: bc.Index, a: std.mem.Allocator, dependencies: *std.ArrayList(u32)) !?Guard {
    const ins = code.insts[pc];
    if (ins.feedback == .generic or ins.d != bc.none) return null;
    const base = if (ins.op == .get) ins.b else ins.a;
    const value = global(vm, code, pc, base) orelse return null;
    if (!value.isObject()) return null;
    const obj = mem.Object.from(value);
    if (obj.direct_kind != ins.indexed or obj.direct_kind == .dense) return null;
    const view = obj.data.view;
    return attach(vm, obj, view, view.direct_len, a, dependencies);
}

pub fn dataView(vm: *VM, code: *const bc.Code, pc: bc.Index, a: std.mem.Allocator, dependencies: *std.ArrayList(u32)) !?Guard {
    const value = global(vm, code, pc, code.insts[pc].c) orelse return null;
    if (!value.isObject()) return null;
    const obj = mem.Object.from(value);
    if (obj.data != .view or obj.data.view.kind != .data) return null;
    const view = obj.data.view;
    if (view.fixed == null or view.backing().shared or view.backing().resizable) return null;
    return attach(vm, obj, view, view.byteLength() orelse return null, a, dependencies);
}

fn attach(vm: *VM, obj: *mem.Object, view: *const mem.View, length: usize, a: std.mem.Allocator, dependencies: *std.ArrayList(u32)) !?Guard {
    const buf = view.backing();
    if (buf.detached or buf.immutable or buf.wasm_memory.isObject() or length == 0 or
        length > std.math.maxInt(i32) or view.offset > std.math.maxInt(i32)) return null;
    const revision = vm.heap.revision(obj) orelse return null;
    if (buf.watch_id == 0) buf.watch_id = vm.heap.revision(mem.Object.from(view.buffer)) orelse return null;
    if (std.mem.findScalar(u32, dependencies.items, buf.watch_id) == null) try dependencies.append(a, buf.watch_id);
    return .{
        .revision = revision,
        .length = @intCast(length),
        .offset = @intCast(view.offset),
        .buffer = @intFromPtr(buf),
    };
}

fn invalidate(vm: *VM, code: *bc.Code, id: u32) void {
    if (code.optimized) |image| {
        if (!code.tiering.invalidated and std.mem.findScalar(u32, image.watched_buffers, id) != null) {
            code.tiering.invalidated = true;
            vm.stats.view_invalidations += 1;
        }
    }
    for (code.children) |child| invalidate(vm, child, id);
}

/// Only watched buffers take this path. Weak IDs avoid retaining a view,
/// its backing storage, or a compiled program. An image on the stack still
/// checks detachment on every access until its last active frame returns.
pub fn detached(vm: *VM, buf: *mem.Buffer) void {
    if (buf.watch_id == 0) return;
    for (vm.programs.items) |code| invalidate(vm, code, buf.watch_id);
    buf.watch_id = 0;
}

const Frame = @import("vm.zig").Frame;

// Fixed view metadata can be reused for an entire family of numeric
// receivers. Do not depend on a particular buffer. Reading detachment
// here also protects code that was on the stack while the buffer moved.
fn fixedView(vm: *VM, value: V) ?*const mem.View {
    if (!value.isObject()) return null;
    const obj = mem.Object.from(value);
    if (obj.data != .view or obj.realm != vm.realm or obj.props.count() != 0) return null;
    const view = obj.data.view;
    if (view.kind == .data or view.fixed == null) return null;
    const index = @backingInt(view.kind);
    const rev = vm.realm.typed_revisions[index];
    const shared = vm.realm.typed_shared_revision;
    if (rev == 0 or !obj.proto.is(vm.realm.typed_protos[index]) or
        mem.Object.from(obj.proto).header.revision != rev or shared == 0 or
        mem.Object.from(vm.proto(.typed_array)).header.revision != shared) return null;
    const buf = view.backing();
    if (buf.detached or buf.resizable or buf.shared) return null;
    return view;
}

pub fn observeAccessor(f: *Frame, value: V, key: V) void {
    if (!f.inline_allowed or !key.isString() or fixedView(f.vm, value) == null) return;
    const method: bc.Feedback = if (std.mem.eql(u8, key.bytes(), "length"))
        .view_length
    else if (std.mem.eql(u8, key.bytes(), "byteLength"))
        .view_bytes
    else if (std.mem.eql(u8, key.bytes(), "byteOffset"))
        .view_offset
    else if (std.mem.eql(u8, key.bytes(), "buffer"))
        .view_buffer
    else blk: {
        // The shared prototype also owns methods. They require a live
        // descriptor lookup and a separate callee guard at the call.
        const shared = mem.Object.from(f.vm.proto(.typed_array));
        const d = shared.props.get(key.bytes()) orelse return;
        if (d.accessor or !d.value.isObject()) return;
        const fun = mem.Object.from(d.value);
        if (fun.data != .native or fun.data.native.family != .typed_array) return;
        break :blk .view_method;
    };
    f.code.insts[f.pc].feedback = method;
    if (f.optimized) f.code.tiering.invalidated = true;
}

fn metadata(view: *const mem.View, field: bc.Feedback) V {
    return switch (field) {
        .view_length => V.int(view.fixed.? / view.kind.size()),
        .view_bytes => V.int(view.fixed.?),
        .view_offset => V.int(view.offset),
        .view_buffer => view.buffer,
        else => unreachable,
    };
}

/// The first read checks the complete getter protocol, including live
/// prototypes and backing storage. A dominating read of the same SSA
/// receiver protects the other fields until a possible layout change.
pub const Read = struct {
    base: @import("jit_resume.zig").Source,
    field: bc.Feedback,
    checked: bool,

    pub fn run(f: *Frame, plan: *const Read, spills: [*]const V) callconv(.c) u64 {
        const value = plan.base.read(f, spills);
        const view = if (plan.checked) mem.Object.from(value).data.view else fixedView(f.vm, value) orelse return V.empty.bits;
        f.vm.stats.view_accessors += 1;
        return metadata(view, plan.field).bits;
    }
};

pub fn accessor(feedback: bc.Feedback) ?@import("jit.zig").Stub {
    return switch (feedback) {
        inline .view_length, .view_bytes, .view_offset, .view_buffer => |field| struct {
            fn read(ptr: *anyopaque, pc: bc.Index) callconv(.c) bc.Status {
                const f: *Frame = @ptrCast(@alignCast(ptr));
                const ins = f.code.insts[pc];
                if (f.inline_allowed) {
                    if (fixedView(f.vm, f.registers[ins.b])) |view| {
                        f.registers[ins.a] = metadata(view, field);
                        f.vm.stats.view_accessors += 1;
                        return .done;
                    }
                }
                // Leave the operands intact and perform the full getter
                // once. Future images use the generic lookup at this site.
                return @import("execution.zig").deoptStub(ptr, pc);
            }
        }.read,
        else => null,
    };
}
