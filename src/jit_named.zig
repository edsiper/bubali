//! The cold arm of an SSA read with a saturated property cache or a
//! trained negative lookup. Compact receivers cache only a layout ID
//! and a slot index. A virtual frame is never visible to arbitrary JS.
const std = @import("std");
const bc = @import("bytecode.zig");
const mem = @import("heap.zig");
const rt = @import("vm.zig");
const paths = @import("access_path.zig");
const shapes = @import("shapes.zig");
const V = bc.Value;
const Source = @import("jit_resume.zig").Source;

/// Refill a weak key slot on an own data read. Arbitrary conversion,
/// prototype lookup and accessors must resume at index_key instead.
pub const Keyed = struct {
    base: Source,
    key: Source,

    pub fn read(f: *rt.Frame, p: *const Keyed, spills: [*]const V) callconv(.c) u64 {
        const base = p.base.read(f, spills);
        const key = p.key.read(f, spills);
        const vm = f.vm;
        if (!base.isObject() or !key.isString() or base.is(vm.realm.global) or base.is(vm.realm.bindings())) return V.empty.bits;
        const obj = mem.Object.from(base);
        if (obj.realm != vm.realm or obj.data != .ordinary or obj.shape <= shapes.array or obj.props.layout == null) return V.empty.bits;
        const slot = @import("property_cache.zig").ownSlot(&vm.heap, obj, key) orelse return V.empty.bits;
        return slot.bits;
    }
};

pub const Lookup = struct {
    key: mem.Name,
    base: Source,
    table: bc.ShapeTable = undefined,
    storage: *@import("jit_resume.zig").Storage,

    pub fn useful(site: *const bc.PropertyCache, key: V) bool {
        const bytes = key.bytes();
        if (bytes.len != 0 and (std.ascii.isDigit(bytes[0]) or bytes[0] >= 0xfe)) return false;
        if (site.entries[bc.PropertyCache.ways - 1].shape != 0) return true;
        for (paths.Cache.reads(site, key)) |path| if (path.address == 0) return true;
        return false;
    }

    fn read(p: *Lookup, vm: *rt.Engine, base: V) ?V {
        var current = base;
        for (0..paths.limit + 1) |_| {
            if (!current.isObject()) return null;
            const obj = mem.Object.from(current);
            if (obj.realm != vm.realm or current.is(vm.realm.global) or current.is(vm.realm.bindings())) return null;
            if (obj.data == .view and current.is(base)) {
                // A named typed-array method can live on the shared
                // prototype. Reject own shadows and canonical numeric
                // indices before looking at any inherited descriptor.
                if (obj.props.count() != 0 or @import("typed_arrays.zig").numericIndex(base, p.key) != null) return null;
                current = obj.proto;
                continue;
            }
            if (obj.data != .ordinary) return null;

            // Only compact data slots are stable across objects. Always
            // fetch the live storage after the shape check. A collision
            // replaces the hint without retaining any heap addresses.
            const props = &obj.props;
            if (obj.shape > shapes.array and props.layout != null) {
                if (p.table.get(obj.shape)) |i| return props.storage.slots[i];
                if (props.getIndex(p.key)) |i| {
                    p.table.put(obj.shape, i, if (vm.heap.budget == null) p.storage.arena.allocator() else null);
                    return props.storage.slots[i];
                }
            } else if (props.get(p.key)) |d| {
                if (d.accessor or d.value.is(V.empty) or d.metadata.bound_prefixes != 0 or !d.symbol.is(V.undef)) return null;
                return d.value;
            }
            current = obj.proto;
            if (current.is(V.nil)) return V.undef;
        }
        return null;
    }

    pub fn run(f: *rt.Frame, p: *Lookup, spills: [*]const V) callconv(.c) u64 {
        return (p.read(f.vm, p.base.read(f, spills)) orelse V.empty).bits;
    }
};
