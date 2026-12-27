//! Decode recursive type groups, verify declared subtyping, and intern
//! structurally identical definitions within this module.
const std = @import("std");
const w = @import("types.zig");
const Reader = @import("reader.zig");
const E = w.DecodeError;
const Type = w.Type;
const Sig = w.Signature;
const A = std.mem.Allocator;

fn list(a: A, r: *Reader, what: w.Name) E![]const Type {
    const start = r.pos;
    const n = try r.uint();
    if (n > 1000) return r.badAt(start, "{s} count of {d} exceeds internal limit of 1000", .{ what, n });
    if (n > r.bytes.len - r.pos) return r.bad("invalid vector length");
    const types = try a.alloc(Type, n);
    for (types) |*t| t.* = try r.value();
    return types;
}
fn field(r: *Reader) E!w.Field {
    const bits: u8 = switch (try r.peek()) {
        0x77 => 16,
        0x78 => 8,
        else => 0,
    };
    if (bits != 0) r.pos += 1;
    const ty: Type = if (bits == 0) try r.value() else .i32;
    return .{ .ty = ty, .packed_bits = bits, .mutable = try r.mut() };
}
fn read(a: A, r: *Reader, i: u32) E!Sig {
    var sig = Sig{};
    var tag = try r.byte();
    if (tag == 0x4f or tag == 0x50) {
        sig.final = tag == 0x4f;
        const count = try r.count();
        if (count > 1) return r.bad("multiple supertypes");
        if (count != 0) sig.super = try r.index(i);
        tag = try r.byte();
    }
    switch (tag) {
        0x60 => {
            sig.params = try list(a, r, "param");
            sig.results = try list(a, r, "return");
        },
        0x5e, 0x5f => {
            sig.kind = if (tag == 0x5e) .array else .structure;
            const fields = try a.alloc(w.Field, if (tag == 0x5e) 1 else try r.boundedCount(10000));
            for (fields) |*f| f.* = try field(r);
            sig.fields = fields;
        },
        else => return r.bad("invalid composite type"),
    }
    return sig;
}
fn check(m: *const w.Module, sub: Sig, parent: Sig) bool {
    if (parent.final or sub.kind != parent.kind or sub.fields.len < parent.fields.len or sub.params.len != parent.params.len or sub.results.len != parent.results.len) return false;
    for (parent.params, sub.params) |p, q| if (!m.accepts(q, p)) return false;
    for (parent.results, sub.results) |p, q| if (!m.accepts(p, q)) return false;
    for (parent.fields, sub.fields[0..parent.fields.len]) |p, q| {
        if (p.mutable != q.mutable or p.packed_bits != q.packed_bits or !m.accepts(p.ty, q.ty)) return false;
        if (p.mutable and !m.accepts(q.ty, p.ty)) return false;
    }
    return true;
}
const Key = struct {
    first: u32,
    m: *w.Module,
    key: std.ArrayList(u8) = .empty,
    deps: std.ArrayList(*const w.Group) = .empty,

    fn word(k: *Key, n: usize) E!void {
        const w32: u32 = @intCast(n);
        try k.key.appendSlice(k.m.a(), std.mem.asBytes(&w32));
    }
    fn ty(k: *Key, t: Type) E!void {
        if (t.typeIndex()) |index| {
            const flags = @backingInt(t) & (Type.indexed | Type.non_null);
            if (index >= k.first) return k.word(flags | (index - k.first));
            const target = k.m.types[index];
            try k.deps.append(k.m.a(), target.group.?);
            return k.word(flags | (1 << 29) | target.position);
        }
        try k.word(@backingInt(t));
    }
    fn add(k: *Key, s: Sig) E!void {
        try k.word(@as(u32, @backingInt(s.kind)) << 1 | @intFromBool(s.final));
        try k.ty(if (s.super) |x| Type.index(x) else .unknown);
        try k.word(s.params.len);
        for (s.params) |t| try k.ty(t);
        try k.word(s.results.len);
        for (s.results) |t| try k.ty(t);
        try k.word(s.fields.len);
        for (s.fields) |f| {
            try k.word(f.packed_bits | @intFromBool(f.mutable));
            try k.ty(f.ty);
        }
    }
};
pub fn decode(m: *w.Module, r: *Reader) E!void {
    const n = try r.count();
    const a = m.a();
    var all: std.ArrayList(Sig) = try .initCapacity(a, n);
    var table: std.AutoHashMapUnmanaged(u64, *const w.Group) = .empty;
    for (0..n) |_| {
        const first: u32 = @intCast(all.items.len);
        if (r.version == .v2 and try r.peek() != 0x60) return r.bad("expected function type");
        const rec = try r.peek() == 0x4e;
        if (rec) r.pos += 1;
        const size = if (rec) try r.count() else 1;
        if (size == 0) continue;
        r.type_count = first + size;
        if (r.type_count > 1_000_000) return r.bad("too many types");
        const members = try all.addManyAsSlice(a, size);
        m.types = all.items;
        var key = Key{ .m = m, .first = first };
        for (members, 0..) |*s, i| {
            s.* = try read(a, r, first + @as(u32, @intCast(i)));
            s.position = @intCast(i);
            if (s.super) |idx| {
                s.depth = all.items[idx].depth + 1;
                if (s.depth > 63) return r.bad("subtyping depth is greater than allowed");
            }
            try key.add(s.*);
        }
        var hash = std.hash.Wyhash.init(0);
        hash.update(key.key.items);
        for (key.deps.items) |dep| hash.update(std.mem.asBytes(&dep.fingerprint));
        const id = hash.final();
        const slot = try table.getOrPut(a, id);
        const head = if (slot.found_existing) slot.value_ptr.* else null;
        var chain = head;
        const group = while (chain) |prev| : (chain = prev.next) {
            if (std.mem.eql(u8, prev.key, key.key.items) and std.mem.eql(*const w.Group, prev.deps, key.deps.items)) break prev;
        } else blk: {
            const node = try a.create(w.Group);
            node.* = .{ .first = first, .key = key.key.items, .deps = key.deps.items, .fingerprint = id, .next = head };
            slot.value_ptr.* = node;
            break :blk node;
        };
        for (members) |*s| s.group = group;
        for (members) |s| if (s.super) |idx| {
            if (!check(m, s, all.items[idx])) return r.bad("invalid declared subtype");
        };
    }
}
