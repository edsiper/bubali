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

pub const Lookup = struct {
    const Entry = struct { shape: u32 = 0, index: u32 = 0 };
    key: mem.Name,
    base: @import("jit_resume.zig").Source,
    entries: [8]Entry = @splat(.{}),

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
                const entry = &p.entries[obj.shape % p.entries.len];
                if (entry.shape == obj.shape) return props.storage.slots[entry.index];
                if (props.getIndex(p.key)) |i| {
                    entry.* = .{ .shape = obj.shape, .index = @intCast(i) };
                    return props.storage.slots[i];
                }
            } else if (props.get(p.key)) |d| {
                if (d.accessor or d.metadata.bound_prefixes != 0 or !d.symbol.is(V.undef)) return null;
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
