//! Native stores compare the realm's current version to a cached write
//! version. When a property ceases to be writable, retire optimized writers
//! so a subsequent compilation can use the changed descriptor. Readers and
//! stores to an unrelated binding stay hot. Active frames still check the
//! version on every access, including after reentrant JavaScript.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const Object = @import("heap.zig").Object;

fn matches(realm: *rt.Realm, key: ?[]const u8, cache: bc.GlobalCache, name: []const u8) bool {
    if (cache.realm != @intFromPtr(realm) or cache.write_epoch == 0) return false;
    if (key) |wanted| if (!std.mem.eql(u8, wanted, name)) return false;
    return !realm.lexical.contains(name);
}

fn writes(code: *bc.Code, image: *const bc.Image, realm: *rt.Realm, key: ?[]const u8) bool {
    for (image.global_writes) |slot| {
        if (matches(realm, key, code.globals[slot], code.keys[slot])) return true;
    }
    if (image.inline_data) |storage| for (storage.writers.items) |writer| {
        if (matches(realm, key, writer.cache.*, writer.name)) return true;
    };
    return false;
}

fn invalidate(vm: *rt.Engine, realm: *rt.Realm, code: *bc.Code, key: ?[]const u8) void {
    if (code.optimized) |image| {
        if (!code.tiering.invalidated and writes(code, image, realm, key)) {
            code.tiering.invalidated = true;
            vm.stats.global_invalidations += 1;
        }
    }
    for (code.children) |child| invalidate(vm, realm, child, key);
}

/// A null key covers every own data property during Object.freeze.
pub fn changed(vm: *rt.Engine, obj: *Object, key: ?[]const u8) void {
    const realm = obj.realm orelse return;
    if (!realm.bindings().is(obj.valueOf())) return;
    vm.global_changes += 1;
    for (vm.programs.items) |code| invalidate(vm, realm, code, key);
}

/// Direct constructors and native conversions can depend on the
/// callee observed at a monomorphic global site.
/// Keep the dependency weak. The instruction owns its target, the compiled
/// image owns these nodes, and the realm indexes them only while active.
/// Existing frames always guard the actual callee at the call boundary.
pub const Binding = struct {
    // Numeric loads compare this word to the active realm. Never embed
    // the address of a lexical hash table slot, which can move on growth.
    live_realm: usize = 0,
    owner: *bc.Code,
    name: []const u8,
    lexical: bool,
    link: ?*?*Binding,
    next: ?*Binding,
    owned: ?*Binding,

    fn unlink(self: *Binding) void {
        self.live_realm = 0;
        const link = self.link orelse return;
        link.* = self.next;
        if (self.next) |n| n.link = link;
        self.next = null;
        self.link = null;
    }

    pub fn destroy(first: *Binding, alloc: std.mem.Allocator) void {
        var node: ?*Binding = first;
        while (node) |b| {
            node = b.owned;
            b.unlink();
            alloc.destroy(b);
        }
    }
};

pub fn watched(realm: *const rt.Realm, name: []const u8, lexical: bool) bool {
    var node = realm.binding_watches;
    while (node) |w| : (node = w.next) {
        if (w.lexical == lexical and std.mem.eql(u8, name, w.name)) return true;
    }
    return false;
}

pub fn replaced(realm: *rt.Realm, name: []const u8, lexical: bool) void {
    var node = realm.binding_watches;
    while (node) |w| {
        node = w.next;
        if (w.lexical != lexical or !std.mem.eql(u8, name, w.name)) continue;
        w.owner.tiering.invalidated = true;
        w.unlink();
    }
}

pub fn direct(ins: bc.Inst) bool {
    if (ins.op != .construct or ins.e == bc.none or ins.extra_targets != 0) return false;
    const target = ins.callTarget() orelse return false;
    return target.kind == .function and !target.generator and !target.async_fn and !target.eval_mode;
}

/// Walk only ordinary argument loads, without crossing control flow.
fn source(code: *bc.Code, pc: usize, target: bc.Index) ?[]const u8 {
    var i = pc;
    while (i != 0 and pc - i < 12) {
        i -= 1;
        const ins = code.insts[i];
        switch (ins.op) {
            .read_global => if (ins.a == target) return code.keys[ins.b],
            .constant, .move, .read_local, .read_up, .argument => if (ins.a == target) return null,
            else => return null,
        }
    }
    return null;
}

/// Plan a constant numeric read. The image owns the guard even during
/// error unwinding. It cannot match a realm before publication.
pub const Numeric = struct {
    guard: *Binding,
    value: bc.Value,
};

pub fn numeric(a: std.mem.Allocator, vm: *rt.Engine, code: *const bc.Code, ins: bc.Inst, list: *?*Binding) !?Numeric {
    if (ins.op != .read_global or ins.feedback == .generic or
        code.globals[ins.b].realm != @intFromPtr(vm.realm)) return null;
    const key = code.keys[ins.b];
    const value = if (vm.copied) |job| job.binding(ins.b) orelse return null else blk: {
        const cell = vm.realm.lexical.get(key) orelse return null;
        if (!cell.value.isNumber() or cell.repl or cell.changed) return null;
        break :blk cell.value;
    };
    // Reuse the same live word for every read of a binding. A function
    // with many independent globals can keep its ordinary inline caches.
    var remaining: u8 = 32;
    var prior = list.*;
    while (prior) |w| : (prior = w.owned) {
        if (std.mem.eql(u8, w.name, key)) return .{ .guard = w, .value = value };
        remaining -= 1;
    }
    if (remaining == 0) return null;
    const watch = try a.create(Binding);
    watch.* = .{ .name = key, .lexical = true, .owner = undefined, .link = null, .next = null, .owned = list.* };
    list.* = watch;
    return .{ .guard = watch, .value = value };
}

fn publish(w: *Binding, realm: *rt.Realm, code: *bc.Code) void {
    const head = &realm.binding_watches;
    w.owner = code;
    w.live_realm = @intFromPtr(realm);
    w.link = head;
    w.next = head.*;
    if (w.next) |next| next.link = &w.next;
    head.* = w;
}

pub fn attach(vm: *rt.Engine, code: *bc.Code, image: *bc.Image) void {
    const realm = vm.realm;
    var flush = false;
    var planned = image.binding_guard;
    while (planned) |w| : (planned = w.owned) {
        if (!realm.lexical.get(w.name).?.immutable and !watched(realm, w.name, true)) flush = true;
        publish(w, realm, code);
    }
    if (image.global_call_sites) for (code.insts, 0..) |ins, pc| {
        const conversion = ins.op == .call and ins.builtinCall().intrinsic.globalConversion();
        if (!conversion and !direct(ins)) continue;
        const key = source(code, pc, ins.b) orelse continue;
        const local = realm.lexical.get(key);
        const value = if (local) |b| b.value else (Object.from(realm.bindings()).props.valuePtr(key, false) orelse continue).*;
        if (!value.isObject()) continue;
        const obj = Object.from(value);
        if (obj.realm != realm) continue;
        if (conversion) {
            if (obj.header.revision == 0 or obj.header.revision != ins.builtinCall().revision) continue;
        } else if (obj.functionCode() != ins.callTarget()) continue;
        const lexical = local != null;
        var prior = image.binding_guard;
        while (prior) |w| : (prior = w.owned) {
            if (std.mem.eql(u8, key, w.name)) break;
        }
        if (prior != null) continue;
        const w = vm.a.create(Binding) catch break;
        if (!watched(realm, key, lexical)) flush = true;
        w.* = .{ .owner = code, .name = key, .lexical = lexical, .link = null, .next = null, .owned = image.binding_guard };
        publish(w, realm, code);
        image.binding_guard = w;
    };
    // Existing direct writers must miss once to learn that a watched
    // binding needs the ordinary assignment path.
    if (flush) realm.advanceGlobals();
}
