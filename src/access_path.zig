//! Supplemental polymorphic cache for inherited reads and transitions.
//! A path captures revisions, never strong references to JS objects. To
//! reuse a slot address we have to walk the same live chain to its holder.
//! Every descriptor relocation or kind change clears the holder revision.
const std = @import("std");
const bc = @import("bytecode.zig");
const heap = @import("heap.zig");
const VM = @import("vm.zig").Engine;
const Object = heap.Object;
const V = bc.Value;
const Layout = @import("shapes.zig").Layout;
// Mixin-based class hierarchies often place a method eight or more
// prototypes above its receiver. Bound the size of each generated walk.
pub const limit = 12;
pub const Path = struct {
    layout: ?*Layout,
    own: u32 = 0,
    links: [limit]u32 = @splat(0),
    depth: u8 = 0,
    // The final revision protects storage kind as well as slot address.
    descriptor: bool = false,
    // A read with no slot is a miss proved all the way to a null
    // prototype. Never treat a transition as a negative lookup.
    address: usize = 0,
    next: ?*Layout = null,

    // A monomorphic inherited site can use the same guards as a
    // single-link path. An own dictionary continues to use its live
    // cache, since a different dictionary has a different revision.
    pub fn inherited(ins: bc.Inst) ?Path {
        if (ins.e == 0) return null;
        const site = ins.cache().?;
        const entry = site.prototype;
        if (entry.revision == 0 or entry.layout == 0 or site.paths != null) return null;
        var path = Path{ .layout = @ptrFromInt(entry.layout), .depth = 1, .address = entry.address, .descriptor = entry.descriptor };
        path.links[0] = entry.revision;
        return path;
    }

    /// Select a live data slot for a fixed key. Generated guards still
    /// validate the receiver, realm and every link before using its address.
    pub fn data(ins: bc.Inst, key: V) ?Path {
        const cache = ins.cache() orelse return null;
        const alternatives = Cache.reads(cache, key);
        const path = if (alternatives.len > 0) alternatives[0] else if (cache.prototype.key == key.bits)
            Path.inherited(ins) orelse return null
        else
            return null;
        if (path.address == 0 or path.next != null) return null;
        return path;
    }

    pub fn matches(p: *const Path, first: *Object, finish: bool) bool {
        if (first.props.layout != p.layout or (p.layout == null and first.header.revision != p.own)) return false;
        var obj = first;
        for (p.links[0..p.depth]) |revision| {
            if (!obj.proto.isObject()) return false;
            obj = Object.from(obj.proto);
            if (obj.header.revision != revision) return false;
        }
        return !finish or obj.proto.is(V.nil);
    }
};
pub const Cache = struct {
    key: u64,
    count: u8 = 0,
    cursor: u8 = 0,
    entries: [bc.PropertyCache.ways]Path = undefined,

    fn save(vm: *VM, site: *bc.PropertyCache, key: V, path: Path) void {
        if (site.paths == null) {
            site.paths = vm.a.create(Cache) catch return;
            site.paths.?.* = .{ .key = key.bits };
        }
        const cache = site.paths.?;
        if (cache.key != key.bits) cache.* = .{ .key = key.bits };
        cache.entries[cache.cursor] = path;
        cache.cursor = (cache.cursor + 1) % bc.PropertyCache.ways;
        cache.count = @min(cache.count + 1, cache.entries.len);
    }

    /// A rotating computed site can hold paths for different receiver
    /// layouts. A retry can speculate on the latest negative observation,
    /// but must guard the complete path at the actual access.
    pub fn lastAbsent(cache: *const Cache) ?Path {
        if (cache.count == 0) return null;
        const last = (cache.cursor + bc.PropertyCache.ways - 1) % bc.PropertyCache.ways;
        const path = cache.entries[last];
        return if (path.address == 0 and path.next == null) path else null;
    }

    /// Include only literal, non-transition reads in native code.
    /// The links are copied into the image and checked in order.
    pub fn reads(site: *const bc.PropertyCache, key: V) []const Path {
        const cache = site.paths orelse return &.{};
        if (cache.key != key.bits or cache.count == 0 or cache.entries[0].next != null) return &.{};
        return cache.entries[0..cache.count];
    }

    pub fn read(cache: *const Cache, vm: *VM, obj: *Object, key: V) ?V {
        if (cache.key != key.bits or obj.realm != vm.realm) return null;
        for (cache.entries[0..cache.count]) |*p| {
            if (p.next != null or !p.matches(obj, p.address == 0)) continue;
            vm.stats.path_hits += 1;
            if (p.address == 0) {
                vm.stats.missing_hits += 1;
                return V.undef;
            }
            const slot: *const V = @ptrFromInt(p.address);
            return slot.*;
        }
        return null;
    }

    /// Lookup has checked every object before the holder. A null slot
    /// also requires absence on the final object and a null prototype.
    pub fn remember(vm: *VM, site: *bc.PropertyCache, first: *Object, key: V, depth: usize, slot: ?*V) void {
        if (first.realm != vm.realm or first.valueOf().is(vm.realm.global)) return;
        var p = Path{ .layout = first.props.layout, .depth = @intCast(depth), .address = @intFromPtr(slot) };
        if (p.layout == null) p.own = vm.heap.revision(first) orelse return;
        var obj = first;
        for (p.links[0..depth]) |*revision| {
            obj = Object.from(obj.proto);
            if (obj.realm != vm.realm or obj.valueOf().is(vm.realm.global)) return;
            revision.* = vm.heap.revision(obj) orelse return;
        }
        std.debug.assert(slot != null or obj.proto.is(V.nil));
        p.descriptor = slot != null and obj.data == .ordinary and obj.props.layout == null;
        save(vm, site, key, p);
    }

    pub fn transition(cache: *const Cache, vm: *VM, obj: *Object, key: V, input: V) !bool {
        if (cache.key != key.bits or obj.data != .ordinary or !obj.extensible or obj.realm != vm.realm) return false;
        for (cache.entries[0..cache.count]) |*p| {
            if (!p.matches(obj, true)) continue;
            try obj.transition(vm.a, p.next.?, input);
            vm.stats.transition_hits += 1;
            return true;
        }
        return false;
    }

    /// The receiver has no matching compact field. Resolve every
    /// prototype without getters or any exotic object behavior. The
    /// generated transition creates an ordinary configurable property.
    pub fn install(vm: *VM, site: *bc.PropertyCache, first: *Object, key: V, input: V) !bool {
        if (first.data != .ordinary or !first.extensible or first.realm != vm.realm or first.valueOf().is(vm.realm.global)) return false;
        const layout = first.props.layout orelse return false;
        if (!key.isString() or key.ptr(@import("value.zig").String).header.kind != .literal) return false;
        const name = key.bytes();
        if (name.len != 0 and (std.ascii.isDigit(name[0]) or name[0] >= 0xfe)) return false;
        var p = Path{ .layout = layout };
        var proto = first.proto;
        while (proto.isObject()) {
            if (p.depth == limit) return false;
            const obj = Object.from(proto);
            if (obj.data != .ordinary or obj.realm != vm.realm or proto.is(vm.realm.global)) return false;
            if (obj.props.get(name)) |desc| if (desc.accessor or !desc.writable) return false;
            p.links[p.depth] = vm.heap.revision(obj) orelse return false;
            p.depth += 1;
            proto = obj.proto;
        }
        if (!proto.is(V.nil)) return false;
        const next = layout.next(name) orelse return false;
        p.next = next;
        try first.transition(vm.a, next, input);
        save(vm, site, key, p);
        return true;
    }
};
