//! Feedback about inline constructor results. A family belongs to
//! the layout arena and holds no JS pointers. Its kind predicts the first
//! field of a constructor result, never an unchecked fact about a store.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const shapes = @import("shapes.zig");
const Family = shapes.Family;
const Object = @import("heap.zig").Object;
const V = bc.Value;

/// A monomorphic numeric history lets the backend branch on the value
/// tag instead of testing the receiver's remembered-set flag. The runtime
/// handles every miss, including a new reference on a promoted receiver.
pub fn numericStore(vm: ?*rt.Engine, entry: bc.PropertyEntry) bool {
    const table = (vm orelse return false).heap.shapes_table orelse return false;
    return table.numericStore(entry.shape, entry.offset);
}

fn classify(v: V) Family.Kind {
    if (!v.isNumber()) return .other;
    return if (v.isSmallInteger()) .integer else .number;
}

fn join(old: Family.Kind, input: V) Family.Kind {
    return switch (old) {
        .mixed => .mixed,
        .other => if (input.isNumber()) .mixed else .other,
        .number => if (input.isNumber()) .number else .mixed,
        .integer => if (input.isNumber()) classify(input) else .mixed,
    };
}

fn retire(vm: *rt.Engine, code: *bc.Code, id: u32) void {
    if (code.optimized) |image| {
        if (!code.tiering.invalidated and std.mem.findScalar(u32, image.field_shapes, id) != null) {
            code.tiering.invalidated = true;
            vm.stats.field_invalidations += 1;
        }
    }
    for (code.children) |child| retire(vm, child, id);
}

fn adopt(obj: *Object, layout: *shapes.Layout) void {
    obj.shape = layout.id;
    obj.props.layout = layout;
}

// Only an actual receiver, after the constructor has run successfully.
// Explicit factory returns, accessors, arrays and derived objects never
// enter the family. A change can widen a family at most twice.
pub fn constructed(vm: *rt.Engine, code: *bc.Code, receiver: V) void {
    if (!receiver.isObject()) return;
    const obj = Object.from(receiver);
    if (obj.data != .ordinary or obj.props.count() == 0 or Family.profiled(obj.shape) or obj.array_flags.sparse_indices) return;
    if (obj.array_flags.sealed) {
        const fields = obj.props.descriptions() orelse return;
        const base = obj.props.sharedKeys().?;
        const initial = code.sealed_layout orelse blk: {
            const first = base.table.sealed(base) orelse return;
            code.sealed_layout = first;
            break :blk first;
        };
        if (initial.names.ptr != base.names.ptr) return;
        var selected = initial.current();
        for (fields, 0..) |d, i| selected = selected.observe(i, d.value);
        obj.adoptLayout(selected);
        return;
    }
    if (!shapes.inlineSlots(obj.shape)) return;
    const layout = obj.props.layout orelse return;
    // A normal multi-field instance already has its own prototype and
    // benefits from sharing offsets with sibling classes. Split the
    // layout only when construction uses the ordinary object prototype.
    if (layout.names.len > 1 and !obj.proto.is(vm.proto(.object))) return;
    const value = obj.props.storage.slots[0];
    const family = code.field_family orelse blk: {
        const fresh = layout.table.newFamily(layout, classify(value)) orelse return;
        code.field_family = fresh;
        break :blk fresh;
    };
    if (family.base.names.ptr != layout.names.ptr) return;
    const id = family.current.id;
    const kind = Family.kind(id);
    const widened = join(kind, value);
    if (widened != kind) {
        family.current = &family.variants[@backingInt(widened)];
        vm.stats.field_widenings += 1;
        if (family.compiled) {
            family.compiled = false;
            for (vm.programs.items) |program| retire(vm, program, id);
        }
    }
    adopt(obj, family.current);
}

/// Optimize for the current layouts. Old objects take the slow lookup
/// once, and the first migration of a stale compiled site retrains it.
pub fn prepare(vm: *rt.Engine, cache: *bc.PropertyCache, entries: []bc.PropertyEntry, a: std.mem.Allocator, dependencies: *std.AutoArrayHashMapUnmanaged(u32, void)) !void {
    cache.pending_migration = false;
    for (entries) |*entry| {
        if (!Family.profiled(entry.shape)) continue;
        const family = vm.heap.shapes_table.?.family(entry.shape);
        if (entry.shape != family.current.id) {
            cache.pending_migration = true;
            entry.shape = family.current.id;
        }
        family.compiled = true;
        try dependencies.put(a, entry.shape, {});
    }
}

pub fn migrate(f: *rt.Frame, cache: *bc.PropertyCache, obj: *Object) void {
    const layout = obj.props.layout.?;
    const current = layout.table.family(obj.shape).current;
    if (layout == current) return;
    // Storage is unchanged and property references remain valid.
    adopt(obj, current);
    f.vm.stats.field_migrations += 1;
    if (f.optimized and cache.pending_migration) {
        cache.pending_migration = false;
        f.code.tiering.invalidated = true;
        f.deopt_requested = true;
    }
}
