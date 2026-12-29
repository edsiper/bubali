//! Installation order is observable through Reflect.ownKeys. The optional
//! shell arranges the properties it actually installed once at startup.
//! Subsequent insertions and deletions use ordinary property storage.
const std = @import("std");
const rt = @import("vm.zig");
const mem = @import("heap.zig");
const V = @import("value.zig").Value;
const Object = mem.Object;
const eq = @import("text.zig").eq;

fn resolve(vm: *rt.Engine, path: mem.Name) ?*Object {
    var obj = Object.from(vm.globalObject());
    if (eq(path, "$")) return obj;
    if (path[0] == '%') {
        if (eq(path, "%typed_array_constructor")) return Object.from(Object.from(vm.proto(.typed_array)).props.get("constructor").?.value);
        const p = std.meta.stringToEnum(rt.Proto, path[1..]) orelse unreachable;
        return Object.from(vm.proto(p));
    }
    var fields = std.mem.tokenizeScalar(u8, path, '.');
    while (fields.next()) |name| {
        const d = obj.props.get(name) orelse return null;
        if (!d.value.isObject()) return null;
        obj = Object.from(d.value);
    }
    return obj;
}

// The table contains only standard public keys. An embedder can install
// additional names, which retain their relative order at the end.
pub fn install(vm: *rt.Engine) rt.Error!void {
    var lines = std.mem.tokenizeScalar(u8, @embedFile("d8_order.txt"), '\n');
    const Slot = struct { index: usize, key: mem.Name = undefined, desc: mem.Descriptor };
    var buf: std.ArrayList(Slot) = .empty;
    var used: std.ArrayList(bool) = .empty;
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        const obj = resolve(vm, fields.next().?) orelse continue;
        const len = obj.props.count();
        try buf.resize(vm.temp(), len);
        try used.resize(vm.temp(), len);
        @memset(used.items, false);
        var next: usize = 0;
        var changed = false;
        while (fields.next()) |field| {
            const key = if (field[0] == '@') vm.sym(std.meta.stringToEnum(rt.Symbol, field[1..]) orelse unreachable).bytes() else field;
            const pos = obj.props.getIndex(key) orelse continue;
            if (used.items[pos]) continue;
            if (pos != next) changed = true;
            buf.items[next] = .{ .index = pos, .desc = obj.props.at(pos) };
            used.items[pos] = true;
            next += 1;
        }
        if (!changed) continue;
        for (used.items, 0..) |seen, i| if (!seen) {
            buf.items[next] = .{ .index = i, .desc = obj.props.at(i) };
            next += 1;
        };
        // Convert before reading keys to avoid retaining keys from a shared
        // layout or compact descriptor store that conversion may release.
        const previous = obj.header.revision;
        const dict = try obj.dictionaryStorage(vm.a);
        for (buf.items) |*slot| slot.key = dict.keys()[slot.index];
        for (buf.items, dict.keys(), dict.values()) |slot, *key, *desc| {
            key.* = slot.key;
            desc.* = slot.desc;
        }
        try dict.reIndex(vm.heap.payloadAllocator());
        if (previous != 0) rebaseIntrinsics(vm, obj, previous);
    }
}

// A new revision invalidates all previously issued slot guards. Rebase
// only realm caches that still named this exact unmodified holder. An
// edit made by an embedder before installing the shell stays invalid.
fn rebaseIntrinsics(vm: *rt.Engine, obj: *Object, previous: u32) void {
    const realm = vm.realm;
    if (previous == realm.regexp_revision) {
        realm.regexp_exec_index = obj.props.getIndex("exec").?;
        realm.regexp_replace_index = obj.props.getIndex(vm.sym(.replace).bytes()).?;
        realm.regexp_revision = vm.heap.revision(obj) orelse 0;
    }
    for ([_]*u32{ &realm.typed_ctor_revision, &realm.typed_shared_revision, &realm.collator_revision }) |revision| {
        if (revision.* == previous) revision.* = vm.heap.revision(obj) orelse 0;
    }
    for (&realm.typed_revisions) |*revision| {
        if (revision.* == previous) revision.* = vm.heap.revision(obj) orelse 0;
    }
}
