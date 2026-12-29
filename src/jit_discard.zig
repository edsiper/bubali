//! Delay private record construction until a branch needs the result.
//! An inlined factory can initialize an instance before testing its
//! inputs, set a boolean flag on both arms and return the instance.
//! When the caller rejects false results, guard the omitted writes on
//! that arm and jump to the caller's existing edge copies. The accepted
//! arm still allocates a real object with the original recovery states.
const std = @import("std");
const ir = @import("jit_inline.zig");
const V = @import("bytecode.zig").Value;
const Step = ir.Step;
const Edge = ir.Edge;
const Graph = ir.Graph;
const Join = ir.Join;
const Id = ir.Id;
const undef: Id = 0;

pub const Discard = struct {
    jump: Edge = .{ .next = null, .slots = &.{}, .cursor = std.math.maxInt(Id) },
    links: [2]u32,
};

fn incoming(steps: []const Step, edge: *const Edge) ?usize {
    for (steps, 0..) |s, i| if (s.op == .edge and s.op.edge == edge) return i;
    return null;
}

fn destination(steps: []const Step, e: *const Edge) ?usize {
    for (steps, 0..) |s, i| {
        if (s.op == .back or s.op == .header) break;
        if (s.op != .join) continue;
        var edge: ?*Edge = s.op.join.edges;
        while (edge) |n| : (edge = n.next) if (n == e) return i;
    }
    return null;
}

fn emptyJoin(j: *const Join) bool {
    for (j.results) |phi| if (phi != undef) return false;
    return true;
}

// A jump from outside the interval could bypass the relocated construction.
fn closed(steps: []const Step, start: usize, end: usize) bool {
    for (steps[start..end]) |s| {
        if (s.alternate != null or s.insertion != null or s.op == .alternate or s.op == .header or s.op == .back) return false;
        if (s.op != .join) continue;
        var edge: ?*Edge = s.op.join.edges;
        while (edge) |e| : (edge = e.next) {
            if (e.redirected != null or incoming(steps[0..start], e) != null) return false;
        }
    }
    return true;
}

fn pure(steps: []const Step, start: usize, gate: usize, id: Id) bool {
    if (!closed(steps, start, gate)) return false;
    var inputs: [ir.max_values]Id = @splat(0);
    for (steps[start..gate], start..) |*s, i| {
        s.keepInputs(&inputs, 1);
        if (inputs[id] != 0) return false;
        if (s.x == id or s.y == id or s.z == id) return false;
        switch (s.op) {
            .target, .object, .number, .string, .field, .property, .captured, .global, .lexical, .arithmetic, .select, .number_truth, .number_select, .verified_call, .elided, .compare, .identity, .reference, .builtin, .math, .test_value, .exit => {},
            .construct => |a| if (a.prototype_guard == null) return false,
            .join => |j| if (!emptyJoin(j)) return false,
            .edge => |e| if (destination(steps[i + 1 .. gate], e) == null) return false,
            else => return false,
        }
    }
    return true;
}

// The shortcut may skip a whole dispatch arm. Check all later uses,
// including live frame recipes, implicit helper inputs and loop phis.
fn available(g: *Graph, from: usize, after: usize, dst: *Edge) bool {
    var skipped = std.StaticBitSet(ir.max_values).empty;
    const steps = g.steps.items;
    for (steps[from..after]) |s| {
        if (s.result != 0) skipped.set(s.result);
        if (s.op == .join) for (s.op.join.results) |r| if (r != 0) {
            skipped.set(r);
        };
    }
    // Every input of the chosen successor must still exist.
    const join = steps[after].op.join;
    for (dst.slots, join.results) |source, phi| if (phi != 0 and (skipped.isSet(source) or (source == dst.predicate and source != 0))) return false;
    for (g.aliases.items) |alias| if (skipped.isSet(alias.source) or skipped.isSet(alias.id)) return false;
    if (skipped.isSet(g.result)) return false;
    var used: [ir.max_values]Id = @splat(0);
    for (steps[after + 1 ..]) |*s| {
        used[s.x] = 1;
        used[s.y] = 1;
        used[s.z] = 1;
        s.keepInputs(&used, 1);
        Graph.keepRecipe(&used, s.before, 1);
        switch (s.op) {
            .join => |j| {
                var edge: ?*Edge = j.edges;
                while (edge) |e| : (edge = e.next) for (j.results, e.slots) |r, input| if (r != 0) {
                    used[input] = 1;
                };
            },
            .back, .header => |loop| for (loop.phi) |p| {
                used[p.input] = 1;
                used[p.next] = 1;
            },
            else => {},
        }
    }
    for (used, 0..) |v, id| if (v != 0 and skipped.isSet(id)) return false;
    return true;
}

// A monomorphic addition proves permission to create this data field
// for the full chain. Keep revision numbers only, never cache pointers.
fn guard(g: *Graph, pos: usize) ?[2]u32 {
    const s = g.steps.items[pos];
    if (s.op != .transition or s.alternate != null or s.insertion != null or s.z != undef) return null;
    const t = s.op.transition;
    if (t.own != null or !t.key.isString() or t.cache.count != 1 or t.cache.key != t.key.bits) return null;
    const path = t.cache.entries[0];
    if (path.next == null or path.layout == null or path.depth != 2 or path.links[0] == 0 or path.links[1] == 0) return null;
    return path.links[0..2].*;
}

// The two writes merge here. The caller tests either a forwarded
// boolean or the same field on the returned object, possibly after a
// second join with other implementations of the factory method.
fn nextRead(steps: []const Step, store: usize, id: Id) ?usize {
    const merge = steps[store + 1].op.join;
    const other = merge.edges.next orelse return null;
    if (merge.edges.condition != .always or other.next != null or steps[store - 2].op.edge != other or
        merge.edges.redirected != null or incoming(steps[0 .. store + 1], merge.edges) != null) return null;
    var cursor = store + 2;
    // An earlier pass can replace the subsequent read with a
    // boolean phi supplied by the two mutually exclusive writes.
    if (steps[cursor].op == .edge and steps[cursor].op.edge.condition != .always) {
        for (merge.edges.slots, merge.results) |input, r| {
            if (r != 0 and r == steps[cursor].x and input == steps[store].y) return cursor;
        }
        return null;
    }
    if (!emptyJoin(merge)) return null;
    var receiver_id = id;
    var edge: ?*Edge = null;
    if (steps[cursor].op == .edge) {
        edge = steps[cursor].op.edge;
        if (edge.?.condition != .always) return null;
        cursor = cursor + 1 + (destination(steps[cursor + 1 ..], edge.?) orelse return null);
    }
    if (steps[cursor].op == .join) {
        const j = steps[cursor].op.join;
        const taken = edge orelse j.edges;
        if (taken.condition != .always or taken.redirected != null or
            (edge == null and incoming(steps[0..cursor], taken) != null)) return null;
        for (taken.slots, j.results) |input, r| {
            if (r != 0 and input == id) {
                receiver_id = r;
                break;
            }
        } else return null;
        cursor += 1;
    }
    if (cursor + 2 >= steps.len) return null;
    const read = steps[cursor];
    const flag = steps[cursor + 1];
    if (read.op != .field or read.x != receiver_id or read.alternate != null or !std.mem.eql(u8, read.op.field.key, steps[store].op.transition.key.bytes())) return null;
    if (flag.op != .test_value or flag.op.test_value != .truthy or flag.invert or flag.x != read.result or steps[cursor + 2].x != flag.result) return null;
    return cursor + 2;
}

// Match the fallthrough false write at the end of a diamond, then
// walk back from the branch to the constructor and initial additions.
fn attempt(g: *Graph, store: usize) !bool {
    const steps = g.steps.items;
    if (store < 4 or store + 3 >= steps.len or steps[store - 1].op != .join or steps[store + 1].op != .join or steps[store - 2].op != .edge) return false;
    const write = steps[store];
    const source = g.sources.items[write.y];
    if (source != .literal or !source.literal.is(V.no)) return false;
    const revisions = guard(g, store) orelse return false;
    const arm = steps[store - 1].op.join;
    if (!emptyJoin(arm) or arm.edges.next != null or arm.edges.condition == .always or steps[store - 2].op.edge.condition != .always) return false;
    const gate = incoming(steps[0 .. store - 2], arm.edges) orelse return false;
    if (gate == 0) return false;
    const id = write.x;
    if (id == undef or id == g.result or id == g.construction_receiver or steps[gate].x == id) return false;
    var i = gate;
    while (i != 0) {
        i -= 1;
        if (steps[i].result == id) break;
    }
    const alloc = steps[i];
    if (alloc.result != id or alloc.op != .construct or alloc.before == null or alloc.alternate != null or alloc.insertion != null or alloc.y != undef) return false;
    const plan = alloc.op.construct;
    if (plan.parents.items.len > 1 or plan.program != .instance or plan.literal != null or plan.prototype_guard != null or plan.discard != null) return false;
    const test_at = nextRead(steps, store, id) orelse return false;
    if (steps[test_at].op != .edge) return false;
    const dst = steps[test_at].op.edge;
    if (dst.condition != .no or dst.redirected != null) return false;
    const after = test_at + 1 + (destination(steps[test_at + 1 ..], dst) orelse return false);
    var begin = i + 1;
    while (begin < gate and steps[begin].op == .transition) : (begin += 1) {
        if (steps[begin].x != id or steps[begin].y == id or !std.meta.eql(revisions, guard(g, begin) orelse return false)) return false;
    }
    if (!pure(steps, begin, gate, id) or !closed(steps, gate, store)) return false;
    if (!available(g, i, after, dst)) return false;

    // The proof uses the evaluated callee and parent constructor
    // descriptors. It creates no result and never reads field values.
    const shortcut = try g.a.create(Discard);
    shortcut.* = .{ .links = revisions };
    dst.redirected = &shortcut.jump;
    const proof = try g.a.create(ir.Allocation);
    proof.* = plan.*;
    proof.fields = &.{};
    proof.discard = shortcut;

    // Before the branch only pure computations remain. Resume any
    // failed check at the original new with its evaluated inputs.
    for (steps[begin..gate]) |*s| if (s.before != null) {
        s.before = alloc.before;
    };
    std.mem.rotate(Step, steps[i .. gate + 1], begin - i);
    steps[store] = .{ .op = .{ .construct = proof }, .x = alloc.x, .before = alloc.before };
    return true;
}

pub fn run(g: *Graph) !void {
    if (g.tier_controls or g.loops == 0) return;
    for (g.steps.items, 0..) |s, store| {
        if (s.op == .transition and try attempt(g, store)) break;
    }
}
