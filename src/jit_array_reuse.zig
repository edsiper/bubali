//! Reuse an array and its one-field wrapper at a private construction
//! site. A typical example is an inlined local work list. Both objects
//! are real, so a guard failure can expose them through the usual
//! recovery recipes. Only a successful return can offer them for reuse.
const std = @import("std");
const ir = @import("jit_inline.zig");
const Id = ir.Id;
const Set = std.StaticBitSet(ir.max_values);

fn include(set: *Set, from: Id, to: Id) bool {
    if (to == 0 or !set.isSet(from) or set.isSet(to)) return false;
    set.set(to);
    return true;
}

const Field = struct { key: []const u8, values: *Set };

// Follow scheduled copies as well as phis. A merged result may be
// private on only one arm. Check all its uses even in that case.
// On the first pass collect the IDs of the array in the only own field.
fn aliases(g: *const ir.Graph, set: *Set, field: ?Field) bool {
    for (0..5) |_| {
        var changed = false;
        for (g.aliases.items) |a| {
            if (include(set, a.source, a.id)) changed = true;
            if (include(set, a.id, a.source)) changed = true;
        }
        for (g.steps.items) |s| switch (s.op) {
            .join => |join| {
                var incoming: ?*const ir.Edge = join.edges;
                while (incoming) |edge| : (incoming = edge.next) {
                    for (edge.slots, join.results) |input, phi| {
                        if (include(set, input, phi)) changed = true;
                    }
                }
            },
            .header => |loop| for (loop.phi) |phi| {
                if (include(set, phi.input, phi.result) or include(set, phi.next, phi.result)) changed = true;
            },
            .copy => if (include(set, s.x, s.result)) {
                changed = true;
            },
            .field => |f| {
                if (!set.isSet(s.x)) continue;
                if (field) |own| {
                    if (!std.mem.eql(u8, f.key, own.key) or f.inherited != null or s.result == 0) return false;
                    own.values.set(s.result);
                } else if (!std.mem.eql(u8, f.key, "length")) return false;
            },
            else => {},
        };
        if (!changed) return true;
    }
    return false;
}

fn staysPrivate(g: *const ir.Graph, root: Id, key: []const u8) bool {
    var wrapper = Set.empty;
    var array = Set.empty;
    wrapper.set(root);
    if (!aliases(g, &wrapper, .{ .key = key, .values = &array }) or array.count() == 0) return false;
    if (!aliases(g, &array, null)) return false;
    var either = wrapper;
    either.setUnion(array);
    if (either.isSet(g.result) or either.isSet(g.construction_receiver)) return false;

    // The only permitted mutation is a push or pop on the child.
    // Reject publication as data, including hidden helper arguments.
    var inputs: [ir.max_values]Id = @splat(0);
    for (g.steps.items) |*s| {
        if (s.op == .tail_invoke or either.isSet(s.y) or either.isSet(s.z)) return false;
        s.keepInputs(&inputs, 1);
        if (!either.isSet(s.x)) continue;
        switch (s.op) {
            .field, .copy, .object => {},
            .property => |p| {
                if (wrapper.isSet(s.x) and std.mem.eql(u8, p.key, key)) return false;
                if (p.path.depth == 0) return false;
                for (p.alternatives) |alt| if (alt.depth == 0) return false;
            },
            .resize => if (wrapper.isSet(s.x)) return false,
            else => return false,
        }
    }
    var ids = either.iterator(.{});
    while (ids.next()) |id| if (inputs[id] != 0) return false;
    return true;
}

/// Reserve at most one slot in the native frame. Avoid changing the
/// element history visible to developer intrinsics.
pub fn candidate(g: *const ir.Graph, steps: []const ir.Step) ?usize {
    if (g.loops == 0 or g.tier_controls or g.next_pc != @import("bytecode.zig").none) return null;
    for (steps, 0..) |s, i| {
        if (s.op != .construct or s.result == 0 or s.y != 0) continue;
        const a = s.op.construct;
        if (a.program != .array or a.program.array.count != 0 or a.parents.items.len != 1) continue;
        const parent = a.parents.items[0];
        if (parent.fields.len != 0 or parent.program.count != 1 or parent.program.sparse) continue;
        if (staysPrivate(g, s.result, parent.program.names[0])) return i;
    }
    return null;
}

// An argument closure gets a private slot only if the following call
// consumes it entirely in a non-reentrant inlined region.
pub const Callback = struct {
    const bc = @import("bytecode.zig");
    const V = bc.Value;
    const rt = @import("vm.zig");
    const Object = @import("heap.zig").Object;
    pc: bc.Index,
    make: @import("jit.zig").Stub,
    spare: V = V.undef,
    epoch: u64 = 0,

    // This is a tag only. Never dereference a register address
    // retained from a previous call. If its caller is still using the
    // binding after the callback returns, recursive frames necessarily
    // occupy different register ranges.
    owner: usize = 0,

    // Exclude closures or evaluation that could retain the same
    // binding, and control flow that could execute the site twice.
    pub fn capture(code: *const bc.Code, end: bc.Index) ?bc.Index {
        if (code.children.len != 1 or code.insts.len > 128 or code.regs > 64 or code.has_tail_calls or
            code.tables().mapped_args != null or code.kind != .function) return null;
        const child = code.children[0];
        if (child.kind != .function or child.async_fn or child.generator or child.children.len != 0 or child.captures.len != 1 or
            !child.captures[0].local or child.captures[0].index != 3) return null;
        var pc: bc.Index = bc.none;
        for (code.insts[end..], end..) |op, i| {
            if (op.handler != bc.none or op.evalScope() != null) return null;
            switch (op.op) {
                .closure => {
                    if (pc != bc.none or i + 2 >= code.insts.len or code.insts[i + 1].op != .call) return null;
                    pc = @intCast(i);
                },
                .read_up, .read_local, .write_local, .write_up, .constant, .move, .object, .ret, .to_numeric, .inc, .dec => {},
                .call => if (pc == bc.none or i != pc + 1) return null,
                else => return null,
            }
        }
        return if (pc != bc.none) pc else null;
    }

    pub fn enter(f: *rt.Frame, slot: *Callback) callconv(.c) bc.Status {
        return @import("jit_parameters.zig").initialize(f, slot);
    }

    pub fn borrow(slot: *Callback, f: *rt.Frame, value: V) ?V {
        const vm = f.vm;
        const old = slot.spare;
        if (slot.owner != @intFromPtr(f.registers) or slot.epoch != vm.heap.collections or !old.isObject() or
            !f.inline_allowed or f.deopt_requested or vm.heap.budget != null or vm.needsSafepoint() or !vm.canSkipBuiltin() or
            vm.options.parent_interrupt != null) return null;
        const obj = Object.from(old);
        const child = f.code.children[0];
        if (obj.realm != vm.realm or obj.header.old or obj.functionCode() != child) return null;
        const current = obj.data.function.context.captures[0];
        if (current.tag() != .cell or current.ptr(@import("value.zig").Cell).header.old) return null;
        current.ptr(@import("value.zig").Cell).value = value;
        slot.owner = 0;
        return current;
    }

    pub fn acquire(f: *rt.Frame, slot: *Callback) callconv(.c) bc.Status {
        const vm = f.vm;
        const old = slot.spare;
        slot.spare = V.undef;
        slot.owner = @intFromPtr(f.registers);
        const current = slot.epoch == vm.heap.collections;
        slot.epoch = vm.heap.collections;
        if (!current or !old.isObject() or !f.inline_allowed or f.deopt_requested or
            vm.heap.budget != null or vm.needsSafepoint() or !vm.canSkipBuiltin() or vm.options.parent_interrupt != null)
            return slot.make(f, slot.pc);
        const obj = Object.from(old);
        const make = f.code.insts[slot.pc];
        const child = f.code.children[make.b];
        if (obj.realm != vm.realm or obj.header.old or obj.functionCode() != child) return slot.make(f, slot.pc);
        std.debug.assert(child.kind == .function and !child.async_fn and !child.generator);
        const captures = obj.data.function.context.captures;
        for (child.captures, 0..) |cap, i| {
            captures[i] = if (cap.local) f.registers[cap.index] else Object.from(f.callee).data.function.context.captures[cap.index];
            std.debug.assert(captures[i].tag() == .cell);
        }
        if (vm.options.inline_counters) vm.stats.ssa_reused_closures += 1;
        f.pc = slot.pc;
        f.needs_poll = true;
        f.registers[make.a] = old;
        return .done;
    }

    pub fn allowed(g: *const ir.Graph, reg: bc.Index) bool {
        if (g.reflect_arguments or g.next_pc != bc.none or g.callback == null or g.callback.?.reg != reg) return false;
        var owned = Set.empty;
        for (g.sources.items, 0..) |source, i| if (source == .input and source.input == reg) {
            owned.set(i);
        };
        if (owned.count() == 0 or !aliases(g, &owned, null)) return false;
        if (owned.isSet(g.result) or owned.isSet(g.construction_receiver)) return false;
        var inputs: [ir.max_values]Id = @splat(0);
        var used = false;
        for (g.steps.items) |*s| {
            if (s.op == .tail_invoke or owned.isSet(s.y) or owned.isSet(s.z)) return false;
            s.keepInputs(&inputs, 1);
            if (!owned.isSet(s.x)) continue;
            switch (s.op) {
                .target => used = true,
                .captured, .copy, .object => {},
                else => return false,
            }
        }
        var ids = owned.iterator(.{});
        while (ids.next()) |id| if (inputs[id] != 0) return false;
        return used;
    }
};
