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
        const entry = site.readPrototype().*;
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
        const path = if (alternatives.len > 0) alternatives[0] else if (cache.readPrototype().key == key.bits)
            Path.inherited(ins) orelse return null
        else
            return null;
        if (path.address == 0 or path.next != null) return null;
        return path;
    }

    pub fn matches(p: *const Path, first: *Object, finish: bool) bool {
        if (first.props.layout != p.layout or (p.layout == null and first.header.revision != p.own)) return false;
        if (p.depth == 0) return !finish or first.proto.is(V.nil);
        if (!first.proto.isObject()) return false;
        var obj = Object.from(first.proto);
        std.debug.assert(p.links[0] != 0);
        if (obj.header.revision != p.links[0]) return false;
        // A live revision also proves that the next link has not
        // changed. Still verify every subsequent holder and its slot.
        for (p.links[1..p.depth]) |revision| {
            std.debug.assert(obj.proto.isObject() and revision != 0);
            obj = Object.from(obj.proto);
            if (obj.header.revision != revision) return false;
        }
        std.debug.assert(!finish or obj.proto.is(V.nil));
        return true;
    }
};
pub const Cache = struct {
    // V.empty identifies computed transitions. Each target layout owns
    // the exact name, so a runtime string never escapes into this cache.
    key: u64,
    count: u8 = 0,
    cursor: u8 = 0,
    // Most sites observe one path. Keep it in the cache allocation,
    // growing to the full ring only when a second path arrives.
    first: [1]Path = undefined,
    entries: []Path,

    pub fn destroy(cache: *Cache, a: std.mem.Allocator) void {
        if (cache.entries.ptr != &cache.first) a.free(cache.entries);
        a.destroy(cache);
    }

    /// Native transitions can outlive feedback changes. Keep a private
    /// copy of the active entries in the image's arena.
    pub fn snapshot(cache: *const Cache, a: std.mem.Allocator) !Cache {
        var copy = cache.*;
        copy.entries = try a.dupe(Path, cache.entries[0..cache.count]);
        return copy;
    }

    fn save(a: std.mem.Allocator, site: *bc.PropertyCache, key: V, path: Path) void {
        if (site.paths == null) {
            const cache = a.create(Cache) catch return;
            cache.* = .{ .key = key.bits, .entries = &cache.first };
            site.paths = cache;
        }
        const cache = site.paths.?;
        if (cache.key != key.bits) {
            cache.key = key.bits;
            cache.count = 0;
            cache.cursor = 0;
        } else if (cache.entries.len == 1 and cache.count == 1) {
            const entries = a.alloc(Path, bc.PropertyCache.ways) catch return;
            entries[0] = cache.first[0];
            cache.entries = entries;
        }
        cache.entries[cache.cursor] = path;
        cache.cursor = (cache.cursor + 1) % bc.PropertyCache.ways;
        cache.count = @min(cache.count + 1, bc.PropertyCache.ways);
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
        save(vm.a, site, key, p);
    }

    fn computedReceiver(vm: *VM, obj: *Object) bool {
        return !obj.array_flags.intrinsic_prototype and obj.array_flags.profile != .dictionary and
            !obj.valueOf().is(vm.realm.global) and !obj.valueOf().is(vm.realm.bindings());
    }

    pub fn transition(cache: *const Cache, vm: *VM, obj: *Object, key: V, input: V) !bool {
        if (obj.data != .ordinary or !obj.flags.extensible or obj.realm != vm.realm) return false;
        const computed = cache.key == V.empty.bits;
        if (computed) {
            if (!key.isString() or !computedReceiver(vm, obj)) return false;
        } else if (cache.key != key.bits) return false;
        for (cache.entries[0..cache.count]) |*p| {
            if (computed) {
                if (p.layout != obj.props.layout) continue;
                const name = p.next.?.names[p.layout.?.names.len];
                if (!@import("text.zig").eq(name, key.bytes())) continue;
            }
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
        if (first.data != .ordinary or !first.flags.extensible or first.realm != vm.realm or first.valueOf().is(vm.realm.global)) return false;
        const layout = first.props.layout orelse return false;
        if (!key.isString()) return false;
        // A varying literal site can use the same ring as a computed
        // site. Wide objects still follow the normal dictionary policy.
        const computed = key.ptr(@import("value.zig").String).header.kind != .literal or
            (site.paths != null and site.paths.?.key != key.bits);
        if (computed and (layout.names.len >= @import("shapes.zig").computed_limit or !computedReceiver(vm, first))) return false;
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
        save(vm.a, site, if (computed) V.empty else key, p);
        return true;
    }
};

test "prototype paths grow on demand and compiled copies survive rotation" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const a = failing.allocator();
    var image = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer image.deinit();
    var site: bc.PropertyCache = .{};
    defer if (site.paths) |paths| paths.destroy(a);
    const key = V.int(42);
    const first = Path{ .layout = null, .own = 1 };
    Cache.save(a, &site, key, first);
    const paths = site.paths.?;
    try std.testing.expect(paths.entries.ptr == &paths.first);
    const single = try paths.snapshot(image.allocator());

    failing.fail_index = failing.alloc_index;
    Cache.save(a, &site, key, .{ .layout = null, .own = 2 });
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(1, paths.count);
    try std.testing.expectEqual(1, paths.lastAbsent().?.own);
    failing.fail_index = std.math.maxInt(usize);

    for (2..bc.PropertyCache.ways + 1) |n| Cache.save(a, &site, key, .{ .layout = null, .own = @intCast(n) });
    try std.testing.expectEqual(bc.PropertyCache.ways, paths.count);
    const full = try paths.snapshot(image.allocator());
    Cache.save(a, &site, key, .{ .layout = null, .own = 11 });
    try std.testing.expectEqual(11, paths.lastAbsent().?.own);
    Cache.save(a, &site, V.zero, .{ .layout = null, .own = 12 });
    try std.testing.expectEqual(1, paths.count);
    try std.testing.expectEqual(12, paths.lastAbsent().?.own);
    paths.destroy(a);
    site.paths = null;
    try std.testing.expectEqual(1, single.lastAbsent().?.own);
    for (full.entries, 1..) |path, n| try std.testing.expectEqual(n, path.own);
}
