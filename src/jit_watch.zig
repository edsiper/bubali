//! Weak dependencies shared by optimized images in one realm.
//! Each dependency remembers only monotonic object revision numbers.
//! A mutation unlinks every watch on that revision before it can be reused.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const Object = @import("heap.zig").Object;

pub const limit = 6;

pub const Watch = struct {
    owner: *bc.Code,
    realm: *rt.Realm,
    ids: [limit]u32,
    len: usize,
    // This link points to the field that currently names this node.
    // On removal it becomes null, including for an active retired frame.
    link: ?*?*Watch,
    next: ?*Watch,

    fn unlink(self: *Watch) void {
        const link = self.link orelse return;
        link.* = self.next;
        if (self.next) |next| next.link = link;
        self.link = null;
        self.next = null;
    }

    pub fn destroy(self: *Watch, a: std.mem.Allocator) void {
        self.unlink();
        a.destroy(self);
    }
};

/// A realm outlives all of its compiled programs. The image owns the
/// watch, and the realm's intrusive list owns no storage or JS values.
pub fn invalidate(realm: *rt.Realm, id: u32) void {
    std.debug.assert(id != 0);
    var node = realm.revision_watches;
    while (node) |w| {
        node = w.next;
        if (std.mem.findScalar(u32, w.ids[0..w.len], id) == null) continue;
        w.owner.tiering.invalidated = true;
        w.unlink();
    }
}

/// Publish the watch only after every allocation and revision check.
pub fn install(vm: *rt.Engine, code: *bc.Code, objects: []const *Object) ?*Watch {
    if (objects.len == 0 or objects.len > limit) return null;
    var ids: [limit]u32 = @splat(0);
    for (objects, 0..) |obj, i| {
        if (obj.realm != vm.realm) return null;
        ids[i] = vm.heap.revision(obj) orelse return null;
    }
    const w = vm.a.create(Watch) catch return null;
    const head = &vm.realm.revision_watches;
    w.* = .{ .owner = code, .realm = vm.realm, .ids = ids, .len = objects.len, .link = head, .next = head.* };
    if (w.next) |next| next.link = &w.next;
    head.* = w;
    for (objects) |obj| obj.array_flags.watched = true;
    return w;
}
