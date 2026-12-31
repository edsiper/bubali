//! Lower an SSA graph to native code. Leaf helpers preserve every live
//! SSA value and cannot run JS. Guards for the same bytecode state share
//! a landing pad and one register spill and reconstruction stub.
const std = @import("std");
const bc = @import("bytecode.zig");
const ir = @import("jit_inline.zig");
const recovery = @import("jit_resume.zig");
const Allocator = std.mem.Allocator;

pub const registers = ir.registers;

/// The owner stays in the barrier argument register. A store from an
/// SSA register needs its tagged value in the other argument register
/// only on the cold edge. No JavaScript or collection can run between
/// the store and enrollment, in either order.
pub const Barriers = struct {
    edges: std.ArrayList(struct {
        branch: u32,
        resume_at: u32,
        source: ?u8,
    }) = .empty,

    pub fn add(b: *Barriers, as: anytype, branch: u32, source: ?u8) !void {
        try b.edges.append(as.allocator, .{
            .branch = branch,
            .resume_at = as.position(),
            .source = source,
        });
    }

    pub fn emit(b: *const Barriers, as: anytype) !void {
        if (b.edges.items.len == 0) return;
        const leaf = as.position();
        try as.ssaRememberLeaf();
        for (b.edges.items) |edge| {
            as.resolveCall(edge.branch);
            if (edge.source) |slot| try as.ssaLoad(.{ .spill = slot });
            try as.ssaCallLocal(leaf);
            try as.jumpBack(edge.resume_at);
        }
    }

    /// A failed append switches to the collector's overflow scan. Return
    /// the original receiver so the leaf need only save the value and the
    /// SSA registers, independent of its caller's spill layout.
    pub fn enroll(owner: *@import("heap.zig").Object) callconv(.c) *@import("heap.zig").Object {
        owner.remember();
        return owner;
    }
};

/// A forwarded value is still tagged. A prepared receiver is already
/// untagged and has passed every check common to the alternatives.
pub const Input = enum { source, forwarded, prepared };

pub fn registerMask(slots: u16) u16 {
    return (@as(u16, 1) << @intCast(@min(registers, slots))) - 1;
}

// Registers holding spills remain valid until an instruction consumes its
// last input. The destination can reuse one of these registers immediately.
pub fn assignedRegister(source: recovery.Source, first: u8) ?u8 {
    if (source != .spill or source.spill >= registers) return null;
    return first + @as(u8, @intCast(source.spill));
}

pub fn stackBytes(slots: u16) u32 {
    return std.mem.alignForward(u32, @as(u32, slots -| registers) * 8, 16);
}

const Recipes = struct {
    temp: Allocator,
    owned: Allocator,
    sources: []const recovery.Source,
    states: std.AutoHashMapUnmanaged(*const recovery.State, *const recovery.State) = .empty,

    fn preserve(r: *Recipes, s: *const recovery.State) error{OutOfMemory}!*const recovery.State {
        if (r.states.get(s)) |known| return known;
        const copy = try r.owned.create(recovery.State);
        copy.* = .{
            .code = s.code,
            .pc = s.pc,
            .slots = try r.owned.dupe(recovery.Binding, s.slots),
            .invocation = try r.owned.dupe(ir.Id, s.invocation),
            .first_tail = s.first_tail,
            .via_call = s.via_call,
            .cold = ir.Graph.untrained(s.code, s.pc),
            .alternatives = recovery.State.observed(s.code.insts[s.pc]),
            .parent = if (s.parent) |p| try r.preserve(p) else null,
        };
        try r.states.put(r.temp, s, copy);
        return copy;
    }

    fn point(r: *Recipes, pc: bc.Index, target: *bc.Code, s: *const recovery.State) !*const recovery.Point {
        // A terminal call may need a recipe before the cold exits
        // are emitted. All points share a single image-owned source map.
        if (r.states.count() == 0) r.sources = try r.owned.dupe(recovery.Source, r.sources);
        const p = try r.owned.create(recovery.Point);
        p.* = .{ .root_pc = pc, .target = target, .leaf = try r.preserve(s), .sources = r.sources };
        return p;
    }
};

// A word conversion for an out-of-range number rejoins the fast path
// at its branch or boolean materialization, with matching flags. Tags
// miss the conversion and use the original pre-operation snapshot.
pub const MaskEdge = struct {
    at: u32,
    resume_at: u32,
    step: usize,
    forward: bool,
};

const Exit = struct {
    state: *const recovery.State,
    end: usize,
    receiver: ?*ir.Edge,
};

fn edgeCopies(as: anytype, g: *const ir.Graph, join: *const ir.Join, edge: *const ir.Edge) !void {
    for (edge.slots, join.results) |src, id| {
        if (id == 0) continue;
        const source: recovery.Source = if (src != 0 and src == edge.predicate)
            .{ .literal = bc.Value.boolean(edge.condition == .yes) }
        else
            g.sources.items[src];
        const dst = g.sources.items[id].spill;
        if (source == .spill and source.spill == dst) continue;
        try as.ssaMove(source, dst);
    }
}

// A branch to the immediately following join can fall through. If
// inputs change slots, all incoming paths must already have copied
// them on their predecessor. Never enter a sibling's copy block.
fn fallsThrough(edge: *ir.Edge, rest: []const ir.Step) bool {
    if (edge.condition != .always or edge.redirected != null or edge.primitive != null) return false;
    for (rest) |next| {
        if (next.op == .elided) continue;
        if (next.op != .join) return false;
        const join = next.op.join;
        const copies = for (join.results) |id| {
            if (id != 0) break true;
        } else false;

        var found = false;
        var incoming: ?*ir.Edge = join.edges;
        while (incoming) |e| : (incoming = e.next) {
            if (e == edge) found = true;
            if (copies and e.copy_at == 0) return false;
        }
        return found;
    }
    return false;
}

// Copy unconditional inputs directly at the jump. Conditional edges
// still need their own copy block, since the other outcome can keep
// the old slots live. This also preserves receiver side exits.
// An implicit fallthrough always comes first.
fn joinBlock(as: anytype, g: *const ir.Graph, join: *const ir.Join) !void {
    var done: std.ArrayList(u32) = .empty;
    var current: ?*ir.Edge = join.edges;
    const copy = for (join.results) |id| {
        if (id != 0) break true;
    } else false;
    var copied = false;
    while (current) |edge| : (current = edge.next) {
        if (copy and edge.copy_at != 0) {
            std.debug.assert(edge.redirected == null and edge.primitive == null);
            if (edge.branch) |at| try done.append(g.a, at);
            continue;
        }
        if (copied) try done.append(g.a, try as.decisionJump());
        var incoming: ?*ir.Edge = edge;
        while (incoming) |jump| : (incoming = jump.redirected) {
            if (jump.branch) |at| as.resolveCall(at);
            if (jump.primitive) |*slow| slow.target = as.position();
        }
        if (!copy) continue;
        try edgeCopies(as, g, join, edge);
        copied = true;
    }
    for (done.items) |at| as.resolveCall(at);
}

/// One direct-mapped table per region. The loop preheader discards all
/// entries on every external entry. No key or value survives a side exit.
/// Receiver keys use an object tag with no address as a sentinel.
/// For shape and revision keys, each vacant slot contains a key that
/// selects a different bucket. Even a pair of zeros must miss.
pub const MethodCache = struct {
    pub const count = 16;
    // Project a few address bits near the size of a receiver. The full
    // tagged key is still mandatory, even after a bucket was trained.
    pub const shift = 7;
    pub const revision_shift = 32;
    pub const values = 8 * count;
    pub const ordinals = 2 * values;
    pub const bytes = 3 * values;
    pub const vacant = bc.Value{ .bits = @as(u64, @backingInt(@import("value.zig").Tag.object)) << 48 };

    // An entry becomes usable only on the next trip. A successful
    // first lookup must immediately pass one of the original call guards.
    // Keep a small ordinal, never a machine address, in the stack table.
    const limit = 1 + @typeInfo(@FieldType(bc.TargetSet, "targets")).array.len;
    targets: [limit]usize = undefined,
    hits: [limit]u32 = undefined,
    arms: u8 = 0,
    current: u8 = 0,
    receiver: ir.Id = 0,
    repeated: ?u32 = null,
    verified_sibling: ?usize = null,
    direct: bool = false,
    order: [limit]u8 = undefined,

    fn staging(cache: *const MethodCache) u16 {
        return @as(u16, cache.arms) * 3;
    }

    fn storageBytes(cache: *const MethodCache) u32 {
        if (!cache.direct) return bytes;
        // Three slots for each target, followed by two scratch slots.
        return std.mem.alignForward(u32, (@as(u32, cache.staging()) + 2) * 8, 16);
    }

    // A scan can often select a bucket using just the shape. That
    // load is independent of the prototype dereference. A hit still
    // compares the full pair, including the live prototype revision.
    pub const Projection = enum { receiver, shape, revision, validated };

    fn projection(p: *const ir.Property, by_path: bool) Projection {
        if (!by_path) return .receiver;
        var seen = std.StaticBitSet(count).empty;
        for (p.alternatives) |path| {
            const i = path.layout.?.id & (count - 1);
            if (seen.isSet(i)) return .revision;
            seen.set(i);
        }
        return .shape;
    }

    fn dispatch(steps: []const ir.Step, lookup_index: usize) MethodCache {
        var result = MethodCache{ .receiver = steps[lookup_index].x };
        const value = steps[lookup_index].result;
        var i = lookup_index + 1;
        while (i < steps.len and result.arms < limit) {
            if (steps[i].op != .target or steps[i].x != value) break;
            result.targets[result.arms] = i;
            result.arms += 1;
            const next = steps[i].alternate orelse return result;
            // An arm can contain its own polymorphic calls. Only follow
            // this guard's alternate edge, skipping nested dispatches.
            while (i < steps.len) : (i += 1) {
                if (steps[i].op == .alternate and steps[i].op.alternate == next) break;
            }
            i += 1;
        }
        // Another scheduling pass could have separated the read and
        // call. Retain just the property cache in that case.
        return .{};
    }

    // The first successful call validated the entire descriptor path.
    // If its body calls another method using exactly that path, the
    // same loop key can prove both. No edge may enter from outside.
    fn sibling(cache: *const MethodCache, g: *const ir.Graph, steps: []const ir.Step, index: usize) ?usize {
        if (g.tier_controls or steps[index].before == null) return null;
        const path = steps[index - 1].op.property.path;
        var i = index + 1;
        while (i + 1 < steps.len) : (i += 1) {
            const s = &steps[i];
            if (s.alternate != null) return null;
            switch (s.op) {
                .field, .store, .elided, .number, .compare, .copy, .select, .identity, .test_value, .arithmetic, .edge => {},
                .join => |join| {
                    var incoming: ?*const ir.Edge = join.edges;
                    while (incoming) |e| : (incoming = e.next) {
                        // A zero end is the implicit fallthrough.
                        if (e.redirected != null or (e.jump_end != 0 and e.jump_end <= index + 1)) return null;
                    }
                },
                .property => |p| {
                    if (!p.validated or s.x != cache.receiver or s.result == 0 or !p.repeatedMethod(g.method.?.loop)) return null;
                    if (path.layout != p.path.layout or path.depth != p.path.depth or
                        !std.mem.eql(u32, path.links[0..path.depth], p.path.links[0..p.path.depth])) return null;
                    const call = &steps[i + 1];
                    if (call.op != .target or call.x != s.result or call.alternate != null) return null;
                    return i + 1;
                },
                else => return null,
            }
        }
        return null;
    }

    // A first visit that misses either of these adjacent checks exits
    // the region. A later hit on the outer key therefore also proves
    // the inner target. Reload the actual closure into its ordinary SSA
    // slot so captures and every recovery recipe see the right value.
    fn selected(cache: *MethodCache, as: anytype, g: *const ir.Graph, steps: []const ir.Step, index: usize) !void {
        if (cache.repeated) |hit| {
            const done = try as.decisionJump();
            as.resolveCall(hit);
            var read = steps[index - 1];
            var p = read.op.property.*;
            p.validated = true;
            read.op = .{ .property = &p };
            var misses: std.ArrayList(u32) = .empty;
            try as.ssaStep(read, g.sources.items, &misses, .source);
            std.debug.assert(misses.items.len == 0);
            if (as.hooks.inline_counters) {
                try as.ssaCount(as.hooks.inline_hits.?);
                try as.ssaCount(as.hooks.property_hits_offset.?);
                try as.ssaCount(@offsetOf(@import("vm.zig").Stats, "ssa_method_hits"));
            }
            as.resolveCall(done);
            cache.repeated = null;
            return;
        }
        const arm = cache.current;
        if (arm >= cache.arms or cache.targets[arm] != index) return;
        if (cache.direct) {
            // Stage the key at the lookup, then publish it only after
            // we know which target passed. Preserve the exact closure
            // that supplied the capture cells and recovery operands.
            const first = stackIndex(g.slots);
            const dst = first + 3 * @as(u16, arm);
            try as.ssaMove(g.sources.items[steps[index].x], dst + 2);
            try as.ssaMove(.{ .spill = first + cache.staging() }, dst);
            try as.ssaMove(.{ .spill = first + cache.staging() + 1 }, dst + 1);
        } else if (cache.arms > 1) {
            try as.ssaSetMethodOrdinal(arm);
        }
        cache.current += 1;
        if (index + 2 < steps.len) {
            const read = steps[index + 1];
            const call = steps[index + 2];
            if (read.op == .property and read.x == cache.receiver and read.result != 0 and
                call.op == .target and call.alternate == null and call.x == read.result and
                read.op.property.repeatedMethod(g.method.?.loop))
            {
                cache.repeated = cache.hits[arm];
                return;
            }
        }
        as.resolveCall(cache.hits[arm]);
    }

    // If a scan saw the same number of paths and targets, keep one
    // complete key and live closure per target. The mapping need not
    // be one-to-one. A collision retrains that arm after full checks.
    fn rank(cache: *MethodCache, steps: []const ir.Step, paths: usize) void {
        cache.direct = cache.arms >= 2 and cache.arms == paths;
        // Heat determines probe order only. Prefer the later arm on
        // ties, preserving the existing two-target scan order.
        for (0..cache.arms) |arm| {
            var k = arm;
            const heat = steps[cache.targets[arm]].op.target.heat;
            while (k > 0 and steps[cache.targets[cache.order[k - 1]]].op.target.heat <= heat) : (k -= 1) {
                cache.order[k] = cache.order[k - 1];
            }
            cache.order[k] = @intCast(arm);
        }
    }

    fn plan(g: *const ir.Graph, steps: []const ir.Step) MethodCache {
        const m = g.method orelse return .{};
        for (steps, 0..) |s, i| if (s.op == .property and s.op.property == m.property) {
            var cache = dispatch(steps, i);
            cache.rank(steps, if (m.by_path) m.property.alternatives.len else 0);
            return cache;
        };
        return .{};
    }

    fn stackIndex(n: u16) u16 {
        return @intCast(registers + stackBytes(n) / 8);
    }

    fn clear(cache: *const MethodCache, as: anytype, n: u16, by_path: bool) !void {
        if (!cache.direct) return as.ssaClearMethods(stackBytes(n), by_path);
        const first = stackIndex(n);
        // No actual prototype has the object tag and a null address.
        try as.ssaLoad(.{ .literal = vacant });
        for (0..cache.arms) |i| try as.ssaSave(first + 3 * @as(u16, @intCast(i)), false);
    }

    // singleLinkSet and stable exclude structural changes and stores
    // affecting this key. No JS or GC can run between hits. Comparing
    // the tagged prototype is enough after a successful path check.
    fn lookupDirect(cache: *MethodCache, as: anytype, g: *const ir.Graph, step: ir.Step, failures: *std.ArrayList(u32)) !void {
        const p = step.op.property;
        try as.ssaBase(null, p.check_object, p.check_realm, failures);
        try as.ssaLoadMethodLink();
        const first = stackIndex(g.slots);
        const base = stackBytes(g.slots);
        for (cache.order[0..cache.arms]) |id| {
            const arm: u32 = id;
            const miss = try as.ssaTestArm(base + arm * 24);
            const value: u16 = @intCast(first + arm * 3 + 2);
            try as.ssaMove(.{ .spill = value }, g.sources.items[step.result].spill);
            try as.ssaCount(@offsetOf(@import("vm.zig").Stats, "ssa_method_hits"));
            try as.ssaCount(as.hooks.property_hits_offset.?);
            cache.hits[arm] = try as.decisionJump();
            for (miss) |at| as.resolveCall(at);
        }
        try as.ssaStageArm(base + @as(u32, cache.staging()) * 8);
        return emitKnown(as, step, g.sources.items, failures, false);
    }

    fn lookup(cache: *MethodCache, as: anytype, g: *const ir.Graph, step: ir.Step, failures: *std.ArrayList(u32), forward: bool, storage: *recovery.Storage) !void {
        std.debug.assert(step.op.property.singleLinkSet() and !step.prepared);
        const sources = g.sources.items;
        if (!forward) try as.ssaLoad(sources[step.x]);
        if (cache.direct) return cache.lookupDirect(as, g, step, failures);
        const by_path = g.method.?.by_path;
        if (by_path) {
            const p = step.op.property;
            try as.ssaBase(null, p.check_object, p.check_realm, failures);
            try as.ssaPrototypeKey(failures);
        }
        const miss = try as.ssaProbeMethod(stackBytes(g.slots), projection(step.op.property, by_path));
        try as.ssaSave(sources[step.result].spill, false);
        try as.ssaCount(@offsetOf(@import("vm.zig").Stats, "ssa_method_hits"));
        if (cache.arms != 0) try as.ssaCount(as.hooks.property_hits_offset.?);
        // Dispatch here while the hit is still on the fallthrough path.
        // The fill stores the original arm number. Only the order of
        // these comparisons depends on heat.
        if (cache.arms > 1) {
            try as.ssaMethodOrdinal();
            for (cache.order[0 .. cache.arms - 1]) |arm|
                cache.hits[arm] = try as.ssaMethodIs(arm);
        }
        const done = try as.decisionJump();
        as.resolveCall(miss);
        // An unsuccessful fill leaves the region. The full check on a
        // collision is identical to a first lookup of that receiver.
        try as.ssaMethodKey();
        // The combined key is still live. A collision-free table can
        // validate it directly. Otherwise reload the original receiver
        // for the full sequence of alternatives.
        if (by_path) {
            if (!try emitPath(as, step, sources, failures, .key, storage)) try emitKnown(as, step, sources, failures, false);
        } else try emitStep(as, step, sources, failures, true, storage);
        try as.ssaMethodValue();
        if (cache.arms == 0) as.resolveCall(done) else cache.hits[cache.order[cache.arms - 1]] = done;
    }
};

/// Each entry is weak, just like a chain of inline cache comparisons.
/// The index only selects a candidate. Compare both 32-bit components
/// before following its address, including for unassigned buckets.
pub const PathTable = struct {
    pub const Entry = extern struct { key: u64, address: usize };
    pub const Entries = [8]Entry;
    entries: *const Entries,
    revision: bool,

    pub fn plan(a: Allocator, p: *const ir.Property) !?PathTable {
        if (p.alternatives.len < 3 or !p.singleLinkSet()) return null;
        // Use the low three bits of a revision or shape only when
        // they distinguish all trained paths. Otherwise keep the chain.
        projection: for ([_]bool{ true, false }) |revision| {
            var slots: Entries = undefined;
            var used = std.StaticBitSet(8).empty;
            for (p.alternatives) |path| {
                const shape = path.layout.?.id;
                const rev = path.links[0];
                const bucket = (if (revision) rev else shape >> 1) & 7;
                if (used.isSet(bucket)) continue :projection;
                const entry = Entry{ .key = @as(u64, rev) << 32 | shape, .address = path.address };
                // Fill holes with a real key. Its projection selects its
                // own bucket, so no other bucket can pass the comparison.
                if (used.count() == 0) @memset(&slots, entry);
                used.set(bucket);
                slots[bucket] = entry;
            }
            const entries = try a.create(Entries);
            entries.* = slots;
            return .{ .entries = entries, .revision = revision };
        }
        return null;
    }
};

fn emitPath(as: anytype, s: ir.Step, values: []const recovery.Source, misses: *std.ArrayList(u32), input: enum { source, loaded, key }, storage: *recovery.Storage) !bool {
    const p = s.op.property;
    if (try PathTable.plan(storage.arena.allocator(), p)) |table| {
        if (input != .key) {
            if (!s.prepared) try as.ssaBase(if (input == .loaded) null else values[s.x], p.check_object, p.check_realm, misses);
            try as.ssaPrototypeKey(misses);
        }
        try as.ssaLookupPath(table, misses);
        try as.ssaSave(values[s.result].spill, false);
        storage.stats.path_tables += 1;
        storage.stats.guards_removed += p.alternatives.len - 1;
        return true;
    }
    return false;
}

/// Keep a small polymorphic site local to the operation. Every alternate
/// guard precedes that arm's store. Only the final failure reconstructs the
/// frame, preserving effects of all previous operations in this region.
fn emitStep(as: anytype, s: ir.Step, values: []const recovery.Source, misses: *std.ArrayList(u32), loaded: bool, storage: *recovery.Storage) !void {
    if (s.op == .property and s.result != 0 and try emitPath(as, s, values, misses, if (loaded) .loaded else .source, storage)) return;
    if (s.op == .keyed and s.op.keyed.refill) {
        const Cached = @import("jit_named.zig").Keyed;
        var miss: std.ArrayList(u32) = .empty;
        try emitKnown(as, s, values, &miss, loaded);
        const done = try as.decisionJump();
        for (miss.items) |at| as.resolveCall(at);
        const plan = try storage.arena.allocator().create(Cached);
        plan.* = .{ .base = values[s.x], .key = values[s.y] };
        try as.ssaLeaf(s.live_regs, @intFromPtr(plan), @intFromPtr(&Cached.read), misses);
        try as.ssaSave(values[s.result].spill, false);
        as.resolveCall(done);
        return;
    }
    if (s.op != .wide) return emitKnown(as, s, values, misses, loaded);

    const Lookup = @import("jit_named.zig").Lookup;
    const read = s.op.wide;
    const plan = try storage.arena.allocator().create(Lookup);
    plan.* = .{ .key = read.key, .base = values[s.x], .storage = storage };
    plan.table.init();
    var done: ?u32 = null;
    if (read.primitive != null or read.object != .absent) {
        var miss: std.ArrayList(u32) = .empty;
        // Lookup.run refills an image-local table. Its only persistent
        // facts are layout IDs and offsets for this name.
        if (!as.hooks.tier_controls and read.primitive == null and read.object == .field and
            read.object.field.inherited == null and read.object.field.entry.shape > @import("shapes.zig").array)
        {
            const field = read.object.field;
            plan.table.learn(field.entry);
            for (field.alternatives) |entry| plan.table.learn(entry);
            try as.ssaShapeRead(values[s.x], &plan.table, &miss);
            try as.ssaSave(values[s.result].spill, false);
        } else {
            var fast = s;
            fast.op = if (read.primitive) |p| .{ .primitive = p } else switch (read.object) {
                .field => |p| .{ .field = p },
                .property => |p| .{ .property = p },
                .absent => unreachable,
            };
            try emitKnown(as, fast, values, &miss, loaded);
        }
        done = try as.decisionJump();
        for (miss.items) |at| as.resolveCall(at);
    }
    try as.ssaLeaf(s.live_regs, @intFromPtr(plan), @intFromPtr(&Lookup.run), misses);
    try as.ssaSave(values[s.result].spill, false);
    if (done) |at| as.resolveCall(at);
}

fn emitKnown(as: anytype, s: ir.Step, values: []const recovery.Source, misses: *std.ArrayList(u32), loaded: bool) !void {
    if (s.op == .primitive and s.op.primitive.object != .absent) {
        var miss: std.ArrayList(u32) = .empty;
        var own = s;
        own.op = switch (s.op.primitive.object) {
            .field => |p| .{ .field = p },
            .property => |p| .{ .property = p },
            .absent => unreachable,
        };
        try emitRead(as, own, values, &miss, loaded);
        const done = try as.decisionJump();
        for (miss.items) |at| as.resolveCall(at);
        try as.ssaStep(s, values, misses, .source);
        as.resolveCall(done);
        return;
    }
    return emitRead(as, s, values, misses, loaded);
}

fn emitRead(as: anytype, s: ir.Step, values: []const recovery.Source, misses: *std.ArrayList(u32), loaded: bool) !void {
    if (s.op == .field) if (s.op.field.inherited) |property| {
        var own_miss: std.ArrayList(u32) = .empty;
        try emitArms(as, s, values, &own_miss, loaded);
        const done = try as.decisionJump();
        for (own_miss.items) |at| as.resolveCall(at);
        var other = s;
        other.op = .{ .property = property };
        try emitArms(as, other, values, misses, false);
        as.resolveCall(done);
        return;
    };
    return emitArms(as, s, values, misses, loaded);
}

fn emitArms(as: anytype, s: ir.Step, values: []const recovery.Source, misses: *std.ArrayList(u32), loaded: bool) !void {
    const n = switch (s.op) {
        .field, .store => |p| p.alternatives.len,
        .property => |p| if (p.validated) 0 else p.alternatives.len,
        else => 0,
    };
    if (n == 0) return as.ssaStep(s, values, misses, if (s.prepared) .prepared else if (loaded) .forwarded else .source);

    // Check the object once, even when several recorded shapes have
    // different offsets or the same shape has several prototype paths.
    const src = if (loaded) null else values[s.x];
    switch (s.op) {
        .field, .store => |p| try as.ssaBase(src, p.check_object, false, misses),
        .property => |p| try as.ssaBase(src, p.check_object, p.check_realm, misses),
        else => unreachable,
    }
    const single_link = s.op == .property and s.op.property.singleLinkSet();
    if (single_link) try as.ssaPrototypeKey(misses);
    var hits: [bc.PropertyCache.ways + 1]u32 = undefined;
    var next: std.ArrayList(u32) = .empty;
    for (0..n) |i| {
        for (next.items) |at| as.resolveCall(at);
        next.clearRetainingCapacity();
        const last = i + 1 == n;
        var arm = s;
        var field: ir.Field = undefined;
        var path: ir.Property = undefined;
        switch (s.op) {
            .field, .store => |p| {
                field = p.*;
                field.entry = p.alternatives[i];
                // Only a shape mismatch selects a different offset.
                // Once matched, a layout inspection or barrier miss
                // exits at this access, even on a non-final arm.
                if (p.check_shape or !last) try as.ssaVariant(field.entry.shape, if (last) misses else &next);
                field.check_shape = false;
                arm.op = if (s.op == .field) .{ .field = &field } else .{ .store = &field };
            },
            .property => |p| {
                path = p.*;
                path.path = p.alternatives[i];
                if (p.shape_dispatch) {
                    // Every possible shape is represented. The remaining
                    // arm needs neither a shape nor a prototype check.
                    if (!last) try as.ssaVariant(path.path.layout.?.id, &next);
                    path.validated = true;
                } else if (single_link) {
                    // A complete 64-bit pair, with no hash collisions.
                    // Matching only one component never authorizes a load.
                    const key = @as(u64, path.path.links[0]) << 32 | path.path.layout.?.id;
                    try as.ssaPrototypeVariant(key, if (last) misses else &next);
                    path.validated = true;
                }
                arm.op = .{ .property = &path };
            },
            else => unreachable,
        }
        try as.ssaStep(arm, values, if (last or s.op != .property) misses else &next, .prepared);
        if (!last) hits[i] = try as.decisionJump();
    }
    for (hits[0 .. n - 1]) |at| as.resolveCall(at);
}

// The spill for an exit still happens. Both backends also preserve the
// tagged result across a spill and its optional counter increment.
fn forwards(previous: ir.Step, next: ir.Step) bool {
    // A barriered named store leaves its tagged value in the
    // result register, including after the remembered-set helper.
    if (previous.op == .store) {
        const field = previous.op.store;
        return field.barrier != .none and field.inherited == null and field.alternatives.len == 0 and previous.y == next.x and next.op == .test_value;
    }
    if (previous.result == 0 or previous.result != next.x) return false;
    switch (previous.op) {
        .field => |p| {
            const array = @import("shapes.zig").array;
            if (p.entry.shape == array) return false;
            for (p.alternatives) |entry| if (entry.shape == array) return false;
        },
        // The hole exit precedes the save. A successful dense
        // read leaves its tagged element in the result register.
        .property, .element => {},
        else => return false,
    }
    return switch (next.op) {
        .object, .same_receiver, .field, .store, .target, .number, .string, .reference, .builtin, .dense_guard, .element, .put_element, .view => true,
        .property => |p| !p.validated,
        .test_value, .identity, .receiver_test => true,
        .word_test => next.mask_exponent != 0,
        else => false,
    };
}

// Fusion leaves non-emitting placeholders where input checks and a
// temporary used to be. Skip only those steps. Even an unconditional
// edge can be the boundary between two distinct register assignments.
fn forwardedTo(steps: []const ir.Step, index: usize) ?usize {
    const producer = steps[index];
    switch (producer.op) {
        .field, .property, .element, .store => {},
        else => return null,
    }
    var j = index + 1;
    while (j < steps.len and steps[j].op == .elided) j += 1;
    if (j == steps.len or !forwards(producer, steps[j])) return null;
    return j;
}

// Keys published by a loop header can also prove another guarded
// receiver's complete layout and immediate prototype. Only the same
// live prototype operand qualifies. Different method names may share
// the check because their slot reads ran separately in the preheader.
fn sharesHeader(proof: ir.Step, step: ir.Step) bool {
    if (step.op != .property or step.result != 0 or step.y == 0 or proof.y != step.y or step.prepared) return false;
    const a = proof.op.property;
    const b = step.op.property;
    return !a.validated and !b.validated and a.check_shape and b.check_shape and a.check_realm and b.check_realm and
        b.check_object and a.alternatives.len == 0 and b.alternatives.len == 0 and
        a.path.layout != null and a.path.layout == b.path.layout;
}

/// On a table lookup followed by an early nullish return, a hit in
/// the header's receiver cache can prove presence, non-nullness,
/// shape, realm and prototype in one comparison. Only accept a
/// single predecessor for the non-null arm. Field writes there may
/// change values, but the header proof excludes layout changes.
fn elementProof(steps: []const ir.Step, i: usize, header: ir.Step) ?usize {
    const read = steps[i];
    if (read.op != .element or read.backing == null or read.result == 0 or read.before == null or
        read.alternate != null or i + 5 >= steps.len) return null;
    const predicate = steps[i + 1];
    if (predicate.op != .test_value or predicate.op.test_value != .nullish or
        predicate.x != read.result or predicate.invert) return null;
    const edge = predicate.branch orelse return null;
    if (edge.condition != .no or edge.redirected != null or edge.next != null or
        steps[i + 2].op != .edge or steps[i + 2].op.edge != edge or
        steps[i + 3].op != .edge or steps[i + 3].op.edge.condition != .always or
        steps[i + 4].op != .join or steps[i + 4].op.join.edges != edge) return null;
    for (steps[i + 5 ..], i + 5..) |s, j| {
        if (s.alternate != null or s.branch != null) return null;
        switch (s.op) {
            .field, .store, .number, .arithmetic, .elided => {},
            .property => return if (s.x == read.result and sharesHeader(header, s)) j else null,
            else => return null,
        }
    }
    return null;
}

/// The element exit still owns every input until the final save.
/// A hole, primitive, foreign realm or stale layout therefore resumes
/// at the original indexed read, before any stores on the non-null arm.
fn emitCheckedElement(as: anytype, g: *const ir.Graph, read: ir.Step, proof: ir.Step, base: u32, failures: *std.ArrayList(u32), forward: bool) !u32 {
    var load = read;
    load.result = 0;
    load.present = true;
    try as.ssaStep(load, g.sources.items, failures, if (forward) .forwarded else .source);
    const hit = try as.ssaProbeMethod(base, .validated);
    const nullish = try as.ifLoadedNullish();
    // Keep the tagged value in the private slot across the full check.
    // Every failed check exits this region without another cache probe.
    try as.ssaMethodKey();
    try as.ssaStep(proof, g.sources.items, failures, .forwarded);
    try as.ssaReloadKey();
    as.resolveCall(hit);
    try as.ssaSave(g.sources.items[read.result].spill, false);
    return nullish;
}

// The immediately preceding inherited method read checks the
// exact array-root layout and the current realm. Do not project
// these facts through polymorphic paths or another entry.
fn arrayPushGuard(steps: []const ir.Step, i: usize) bool {
    if (i < 2 or steps[i].op.resize != .push) return false;
    const guard = steps[i - 1];
    const read = steps[i - 2];
    if (steps[i].prev != i - 1 or guard.prev != i - 2 or guard.branch != null or read.branch != null) return false;
    if (guard.op != .builtin or guard.alternate != null or read.op != .property or read.alternate != null or
        read.result == 0 or read.result != guard.x or read.x != steps[i].x or read.y != 0) return false;
    const p = read.op.property;
    const layout = p.path.layout orelse return false;
    return p.check_shape and p.check_object and p.check_realm and !p.validated and
        p.alternatives.len == 0 and layout == &layout.table.array_root;
}

/// A check-only inherited load leaves the untagged receiver available
/// on both backends. With a separate base register an adjacent ordinary
/// field load or store can do the same. Never skip a pending realm check
/// or trust the contents of a register after a fully elided guard.
fn sharesReceiver(previous: ir.Step, next: ir.Step, comptime separate: bool) bool {
    if (next.x == 0 or next.x != previous.x) return false;
    switch (previous.op) {
        .property => |p| if (p.validated or (!separate and previous.result != 0)) return false,
        .field, .store => |p| if (!separate or p.inherited != null) return false,
        else => return false,
    }
    return switch (next.op) {
        .field, .store => |p| p.inherited == null and p.alternatives.len == 0,
        .property => |p| !p.validated and !p.check_realm and p.alternatives.len == 0,
        else => false,
    };
}

/// Use the pinned object itself for embedded fields. For a wider
/// layout the first dominating access loads the external slot vector.
/// Neither form leaves the usual scratch receiver for its successor.
fn emitPinned(as: anytype, g: *const ir.Graph, step: *ir.Step, slots: [2]?*const ir.Field, loaded: bool) !bool {
    const p = switch (step.op) {
        .field, .store => |field| field,
        else => return false,
    };
    if (p.inherited != null or p.alternatives.len != 0) return false;
    const reg = g.pinned(step.x);
    const first = if (reg) |r| slots[r] else blk: {
        const entry = g.entry_slots orelse return false;
        if (as.hooks.tier_controls or step.x != entry.id) return false;
        // The checked load itself can populate the invariant pin.
        if (p == entry.first) step.capture_slots = true;
        break :blk entry.first;
    };
    if (p.check_object) return false;
    const direct = p.entry.embedded();
    const cached_base = if (direct == null) first != null else first == null;
    if (!as.hooks.tier_controls and p.directSlot() and cached_base) {
        const input = if (step.op == .store) g.sources.items[step.y] else null;
        if (first == p and !loaded) try as.ssaLoad(g.sources.items[step.x]);
        try as.ssaSlot(reg, first == p, direct orelse p.entry.offset, input, step.field_register);
        if (step.op == .field and step.field_register == null) try as.ssaSave(g.sources.items[step.result].spill, false);
        return true;
    }
    if (first == null and !step.prepared) {
        try as.ssaUseReceiver(reg.?);
        step.prepared = true;
    }
    return false;
}

// An SSA region cannot execute user code before it exits. If the
// VM has always used a single realm, one guard at entry covers all
// receiver and callee realm tests, including loop iterations.
fn shareRealmGuard(as: anytype, g: *const ir.Graph, steps: []const ir.Step) bool {
    const vm = as.hooks.engine orelse return false;
    if (vm.switched_realm or vm.realm != vm.realms or vm.realms.next != null or as.hooks.global == null or as.hooks.tier_controls) return false;
    if (g.loops != 0) return true;
    var checks: usize = 0;
    for (steps) |s| {
        switch (s.op) {
            .target => checks += 1,
            .property => |p| checks += @intFromBool(p.check_realm),
            else => continue,
        }
        if (checks >= 4) return true;
    }
    return false;
}

// Hoist a prefix of capture reads only on a wrapper that cannot run
// user code without leaving the region. Ordinary callers execute all
// of their original guards. A target check may follow a field check,
// but each captured function comes solely from a verified closure.
const Comparison = struct {
    first: usize,
    end: usize,
    slot: u8,
    skip: ?u32 = null,

    fn plan(caller: *const bc.Code, g: *const ir.Graph, steps: []const ir.Step, storage: *recovery.Storage) !?Comparison {
        const call = caller.insts[g.pc];
        const regs = caller.regs;
        if (g.method != null or regs >= std.math.maxInt(bc.Index) - 8) return null;
        var checks: [16]recovery.ComparisonCheck = undefined;
        var values: [8]ir.Id = undefined;
        var count: usize = 0;
        var captures: u8 = 0;
        var first: usize = 0;
        var start_slot: u8 = 0;
        var best: ?Comparison = null;
        var needed: usize = 0;
        for (steps, 0..) |s, i| {
            if (count == checks.len or s.branch != null or s.insertion != null or s.alternate != null) break;
            switch (s.op) {
                .field, .dense_guard, .elided => {
                    first = i + 1;
                    start_slot = captures;
                    continue;
                },
                .target, .captured => {},
                else => break,
            }
            const src = g.sources.items[s.x];
            const input: bc.Index = switch (src) {
                .input => |r| if (r == call.b or (r > call.d + 1 and r < call.d + call.e)) r else break,
                .spill => if (std.mem.findScalar(ir.Id, values[0..captures], s.x)) |n| regs + @as(u32, @intCast(n)) else break,
                else => break,
            };
            if (s.op == .target) {
                checks[count] = .{ .input = input, .target = s.op.target };
            } else {
                // Read a cell only after checking the enclosing function.
                if (captures == values.len or s.result == 0 or g.sources.items[s.result] != .spill) break;
                for (checks[0..count]) |c| {
                    if (c.input == input and c.target != null) break;
                } else break;
                checks[count] = .{ .input = input, .cell = s.op.captured };
                values[captures] = s.result;
                captures += 1;
            }
            count += 1;
            const width = i + 1 - first;
            if (s.op == .target and width >= 3 and (best == null or width > best.?.end - best.?.first)) {
                best = .{ .first = first, .end = i + 1, .slot = start_slot };
                needed = count;
            }
        }
        if (best != null) storage.comparison_checks = try storage.arena.allocator().dupe(recovery.ComparisonCheck, checks[0..needed]);
        return best;
    }

    fn lower(self: *Comparison, as: anytype, g: *const ir.Graph, steps: []const ir.Step, i: usize) !void {
        if (i == self.end) as.resolveCall(self.skip.?);
        if (i != self.first) return;
        const ordinary = try as.ssaOrdinaryComparator();
        var n = self.slot;
        for (steps[self.first..self.end]) |s| {
            if (s.op == .target) {
                if (as.hooks.inline_counters) try as.ssaCount(as.hooks.inline_hits.?);
            } else {
                try as.ssaComparatorValue(n, g.sources.items[s.result].spill);
                n += 1;
            }
        }
        self.skip = try as.decisionJump();
        as.resolveCall(ordinary);
    }
};

pub fn lower(as: anytype, g: *const ir.Graph, dest: bc.Index, storage: *recovery.Storage, success: *std.ArrayList(u32), loaded: bool, wrapper: ?*const bc.Code) !void {
    const comparator = storage.comparator_call != bc.none and storage.comparator_call == g.pc;
    std.debug.assert(!as.ssa_pins);
    as.ssa_pins = g.receivers[0] != 0 or g.entry_slots != null;
    defer as.ssa_pins = false;
    var entry: std.ArrayList(u32) = .empty;
    var misses: std.ArrayList(u32) = .empty;
    var exits: std.ArrayList(Exit) = .empty;
    var masks: std.ArrayList(MaskEdge) = .empty;
    const steps = g.steps.items[@intFromBool(loaded)..];
    const checked = if (as.hooks.tier_controls) null else ir.Graph.checkedHeader(steps);
    var method = MethodCache.plan(g, steps);
    const base = stackBytes(g.slots) + if (g.method == null) @as(u32, 0) else method.storageBytes();
    const backing_base = base + if (checked == null) @as(u32, 0) else MethodCache.values;
    // Keep the saved registers outside tagged spills and both
    // method tables. Restore them before every exit from this region.
    const reserved = backing_base + if (g.pins_backing) @as(u32, 16) else 0;
    // A skipped construction leaves the extra spill empty. A bailout
    // bypasses the epilogue that makes this pair available again.
    const reuse = @import("jit_array_reuse.zig").candidate(g, steps);
    const pair_slot: u16 = @intCast(registers + reserved / 8);
    const bytes = reserved + @as(u32, if (reuse != null) 16 else 0);
    var reusable: ?*@import("jit_construct.zig").Inline.PrivateArray = null;
    try as.ssaStack(bytes, true);
    if (g.pins_backing) try as.ssaPreserveBacking(backing_base, true);
    std.debug.assert(!as.single_realm);
    as.single_realm = shareRealmGuard(as, g, steps);
    defer as.single_realm = false;
    const realm_miss = if (as.single_realm) try as.guardSingleRealm() else null;
    // An adjacent property read already left the evaluated callee in
    // the result register. Stack reservation preserves it. Check it
    // before the depth guards reuse that register. Slow and resumed
    // entries use the ordinary reload trampoline from jit_slow.
    if (loaded) {
        std.debug.assert(g.steps.items[0].op == .target);
        try as.guardInlineTarget(g.root, &entry);
    }
    var checks: [4]u32 = undefined;
    const n = try as.planGuards(null, true, &checks);
    try entry.appendSlice(as.allocator, checks[0..n]);
    try as.guardInlineDepth(g.depth, &entry);
    try as.ssaDepth(g.depth, &entry);
    if (loaded and as.hooks.inline_counters) try as.ssaCount(as.hooks.inline_hits.?);
    if (reuse != null) try as.ssaMove(.{ .literal = bc.Value.empty }, pair_slot);
    var recipes = Recipes{ .temp = g.a, .owned = storage.arena.allocator(), .sources = g.sources.items };
    var element_guard: ?usize = null;
    var nullish_arm: ?u32 = null;
    var checked_hit: ?u32 = null;
    var header_body = false;
    var nesting: usize = 0;
    const slot_bases = if (as.hooks.tier_controls) [2]?*const ir.Field{ null, null } else g.slot_bases;
    var direct_slot: ?usize = null;
    var forwarded: ?usize = null;
    var switch_end: usize = 0;
    // Bitwise arithmetic leaves the low word in EAX or W0, even after
    // copying its numeric result to an SSA register or spill. Only the
    // next operation can reuse it. Reset at every other instruction.
    var comparison = if (wrapper) |c| try Comparison.plan(c, g, steps, storage) else null;
    var word: ir.Id = 0;
    for (steps, 0..) |s, step_index| {
        if (comparison) |*group| try group.lower(as, g, steps, step_index);
        const previous_word = word;
        word = 0;
        if (step_index < switch_end) continue;
        if (s.branch != null and (s.op == .identity or s.op == .strict or s.op == .compare)) {
            const length = try @import("jit_switch.zig").lower(as, g, steps[step_index..], storage.arena.allocator());
            if (length != 0) {
                switch_end = step_index + length;
                continue;
            }
        }
        switch (s.op) {
            .elided => {
                word = previous_word;
                continue;
            },
            .verified_constructor => |forwarded_constructor| {
                if (as.hooks.inline_counters) {
                    const Stats = @import("vm.zig").Stats;
                    try as.ssaCount(@offsetOf(Stats, "constructor_hits"));
                    try as.ssaCount(@offsetOf(Stats, "ssa_constructors"));
                    try as.ssaCount(@offsetOf(Stats, "ssa_virtual_constructors"));
                    if (forwarded_constructor) try as.ssaCount(@offsetOf(Stats, "forwarded_constructors"));
                }
                continue;
            },
            .verified_call => {
                if (as.hooks.inline_counters) try as.ssaCount(as.hooks.inline_hits.?);
                continue;
            },
            .projected_return => {
                if (as.hooks.literal_returns) |hits| try as.ssaCount(hits);
                continue;
            },
            .math_forward, .math_invocation => {
                if (as.hooks.inline_counters) {
                    const Stats = @import("vm.zig").Stats;
                    try as.ssaCount(if (s.op == .math_forward) @offsetOf(Stats, "math_forwards") else @offsetOf(Stats, "math_invocations"));
                }
                continue;
            },
            .tail_invoke => {
                const point = try recipes.point(g.pc, g.root, s.before.?);
                try as.ssaPoint(try recovery.Transfer.init(recipes.owned, point));
                if (g.pins_backing) try as.ssaPreserveBacking(backing_base, false);
                try as.ssaTailInvoke(g.slots, bytes);
                try success.append(as.allocator, try as.decisionJump());
                continue;
            },
            .tail_transfer, .forwarded_call => {
                if (as.hooks.inline_counters) {
                    const Stats = @import("vm.zig").Stats;
                    try as.ssaCount(if (s.op == .tail_transfer) @offsetOf(Stats, "tail_calls") else @offsetOf(Stats, "forwarded_calls"));
                }
                continue;
            },
            .header, .back => |loop| {
                // Only helpers between their own header and backedge
                // can repeat without reaching a safepoint. A loop in
                // an earlier inlined callee has already finished.
                if (s.op == .header) nesting += 1 else nesting -= 1;
                for (loop.phi) |c| {
                    const src = if (s.op == .header) c.input else c.next;
                    if (src == c.result) continue;
                    const dst = g.sources.items[c.result].spill;
                    if (g.pinned(c.result)) |reg| if (slot_bases[reg] == null) {
                        try as.ssaLoad(g.sources.items[src]);
                        try as.ssaSave(dst, false);
                        try as.ssaPinReceiver(reg);
                        continue;
                    };
                    try as.ssaMove(g.sources.items[src], dst);
                }
                if (s.op == .header) {
                    if (g.method) |m| if (m.loop == loop) try method.clear(as, g.slots, m.by_path);
                    if (checked == step_index) try as.ssaClearMethods(base, false);
                    loop.label = as.position();
                } else {
                    if (checked) |h| if (steps[h].op.header == loop) {
                        header_body = false;
                    };
                    if (loop.advance_backing) try as.ssaNextItem();
                    try as.jumpBack(loop.label);
                }
                continue;
            },
            .alternate => |next| {
                for (next.misses.items) |at| as.resolveCall(at);
                continue;
            },
            .edge => |edge| {
                if (edge.branch != null or edge.primitive != null) {
                    if (edge.word_input == previous_word) word = previous_word;
                    continue;
                }
                if (edge.copy_at != 0) try edgeCopies(as, g, g.steps.items[edge.copy_at - 1].op.join, edge);
                if (fallsThrough(edge, steps[step_index + 1 ..])) {
                    continue;
                }
                edge.branch = if (edge.condition == .always) try as.decisionJump() else try as.ssaBranch(g.sources.items[s.x], edge.condition == .yes);
                continue;
            },
            .join => |join| {
                // Carry a non-destructive AND test across a taken
                // branch only with one incoming edge and no copies.
                const edge = join.edges;
                if (edge.word_input != 0 and edge.redirected == null and edge.next == null and edge.primitive == null and edge.copy_at == 0) {
                    for (join.results) |id| {
                        if (id != 0) break;
                    } else word = edge.word_input;
                }
                try joinBlock(as, g, join);
                continue;
            },
            else => {},
        }
        if (s.op == .store_global) try storage.writers.append(storage.arena.allocator(), s.op.store_global);
        const start = misses.items.len;
        const failures = if (s.alternate) |next| &next.misses else if (s.before == null) &entry else &misses;
        const next_target = step_index > 0 and steps[step_index - 1].op == .alternate;
        if (s.op == .target and method.verified_sibling == step_index) {
            method.verified_sibling = null;
            if (as.hooks.inline_counters) try as.ssaCount(@offsetOf(@import("vm.zig").Stats, "ssa_method_hits"));
        } else if (s.op == .target and (s.alternate != null or next_target)) {
            // Only code identity distinguishes these arms. Reject a
            // primitive or foreign realm at the original bytecode call.
            // An alternate label follows a failed code comparison with
            // the same untagged callee still in the result register.
            if (!next_target) {
                if (forwarded == step_index) {
                    as.cold.forwarded += 1;
                } else try as.ssaLoad(g.sources.items[s.x]);
                try as.ssaCallee(&misses);
            }
            try as.ssaTargetCode(s.op.target, failures);
        } else if (s.op == .reduction) {
            const v = g.sources.items;
            try s.op.reduction.emit(as, storage, .{ v[s.x], v[s.y], v[s.z] }, s.live_regs, failures);
            try as.ssaSave(v[s.result].spill, false);
        } else if (s.op == .dense_sum) {
            const ArraySum = @import("jit_dense_sum.zig");
            const v = g.sources.items;
            const plan = try storage.arena.allocator().create(ArraySum);
            plan.* = s.op.dense_sum.bind(.{ v[s.x], v[s.y], v[s.z] });
            try as.ssaLeaf(s.live_regs, @intFromPtr(plan), @intFromPtr(&ArraySum.read), failures);
            try as.ssaSave(v[s.result].spill, false);
        } else if (s.op == .memo) {
            const Inline = @import("jit_function.zig").Memo.Inline;
            const plan = try storage.arena.allocator().create(Inline);
            plan.* = .{ .code = s.op.memo.code, .depth = s.op.memo.depth, .callee = g.sources.items[s.x], .argument = g.sources.items[s.y] };
            try as.ssaLeaf(s.live_regs, @intFromPtr(plan), @intFromPtr(&Inline.read), failures);
            try as.ssaSave(g.sources.items[s.result].spill, false);
            if (as.hooks.memo_hits) |hits| try as.ssaCount(hits);
        } else if (s.op == .join_read) {
            const Inline = @import("jit_join_read.zig").Inline;
            const plan = try storage.arena.allocator().create(Inline);
            plan.* = .{ .program = s.op.join_read, .code = s.before.?.code, .left = g.sources.items[s.x], .right = g.sources.items[s.y] };
            try as.ssaLeaf(s.live_regs, @intFromPtr(plan), @intFromPtr(&Inline.read), failures);
            try as.ssaSave(g.sources.items[s.result].spill, false);
        } else if (s.op == .concat) {
            const Inline = @import("jit_string_add.zig").Inline;
            const plan = try storage.arena.allocator().create(Inline);
            plan.* = .{ .kind = s.op.concat, .left = g.sources.items[s.x], .right = g.sources.items[s.y] };
            try as.ssaLeaf(s.live_regs, @intFromPtr(plan), @intFromPtr(&Inline.commit), failures);
            try as.ssaSave(g.sources.items[s.result].spill, false);
        } else if (s.op == .descriptor_store) {
            const Write = @import("property_cache.zig").InlineWrite;
            const plan = try storage.arena.allocator().create(Write);
            const t = s.op.descriptor_store;
            plan.* = .{ .key = t.key, .hint = t.hint, .base = g.sources.items[s.x], .input = g.sources.items[s.y] };
            try as.ssaLeaf(s.live_regs, @intFromPtr(plan), @intFromPtr(&Write.commit), failures);
        } else if (s.op == .copy_record) {
            const Copy = @import("jit_literal.zig").Copy;
            const plan = try storage.arena.allocator().create(Copy);
            plan.* = .{ .target = g.sources.items[s.x], .source = g.sources.items[s.y], .assign = s.op.copy_record == .assign };
            try as.ssaLeaf(s.live_regs, @intFromPtr(plan), @intFromPtr(&Copy.commit), failures);
        } else if (s.op == .enumeration) {
            if (s.directEnumeration()) {
                try as.ssaEnumNext(g.sources.items[s.x], g.sources.items[s.y], failures);
            } else {
                const Enum = @import("iterator.zig").Enumeration;
                const plan = try storage.arena.allocator().create(Enum);
                plan.* = .{ .input = g.sources.items[s.x] };
                const entry_point = if (s.op.enumeration == .start) &Enum.start else &Enum.step;
                try as.ssaLeaf(s.live_regs, @intFromPtr(plan), @intFromPtr(entry_point), failures);
            }
            try as.ssaSave(g.sources.items[s.result].spill, false);
        } else if (s.op == .new_literal) {
            const Literal = @import("jit_literal.zig").Plan;
            const state = s.before.?;
            const a = storage.arena.allocator();
            const plan = try a.create(Literal);
            const inputs = try recovery.Inputs.init(a, s.op.new_literal, g.sources.items);
            plan.* = .{ .code = state.code, .pc = state.pc, .inputs = inputs };
            try as.ssaLeaf(s.live_regs, @intFromPtr(plan), @intFromPtr(&Literal.commit), failures);
            try as.ssaSave(g.sources.items[s.result].spill, false);
        } else if (s.op == .construct and s.op.construct.reusePrototype()) {
            // Both receivers are virtual and this use needs no additional
            // inherited slot check. There is no allocation or call to make.
            try as.ssaMove(g.sources.items[s.y], g.sources.items[s.result].spill);
            if (as.hooks.inline_counters) {
                const Stats = @import("vm.zig").Stats;
                try as.ssaCount(@offsetOf(Stats, "constructor_hits"));
                if (s.op.construct.program.instance.forwarded != null)
                    try as.ssaCount(@offsetOf(Stats, "forwarded_constructors"));
            }
        } else if (s.op == .construct) {
            const Inline = @import("jit_construct.zig").Inline;
            const plan = try storage.arena.allocator().create(Inline);
            const v = g.sources.items;
            const alloc = s.op.construct;
            plan.* = .{
                .program = alloc.program,
                .fields = try recovery.Inputs.init(storage.arena.allocator(), alloc.fields, v),
                .callee = v[s.x],
                .prior_result = if (s.y == 0) null else v[s.y],
                .prior_is_prototype = alloc.prior_is_prototype,
                .expected_revision = alloc.prototype_guard orelse 0,
            };
            if (alloc.literal) |lit| {
                const a = storage.arena.allocator();
                const child = try a.create(Inline.Literal);
                const inputs = try recovery.Inputs.init(a, lit.inputs, v);
                child.* = .{ .plan = .{ .code = lit.code, .pc = lit.pc, .inputs = inputs }, .fields = lit.fields };
                plan.literal = child;
            }
            plan.parents = try storage.arena.allocator().alloc(Inline.Parent, alloc.parents.items.len);
            for (plan.parents, alloc.parents.items) |*parent, outer| {
                parent.* = .{ .program = outer.program, .callee = v[outer.callee] };
                if (outer.fields.len != 0) {
                    const a = storage.arena.allocator();
                    const extra = try a.create(Inline.Parent.Extra);
                    const fields = try a.alloc(recovery.Source, outer.fields.len);
                    for (fields, outer.fields) |*out, id| out.* = v[id];
                    extra.* = .{ .fields = fields, .child_index = outer.child_index };
                    parent.extra = extra;
                }
            }
            if (reuse == step_index) {
                const pair = try storage.arena.allocator().create(Inline.PrivateArray);
                pair.* = .{ .site = plan };
                reusable = pair;
                try as.ssaLeaf(s.live_regs, @intFromPtr(pair), @intFromPtr(&Inline.PrivateArray.acquire), failures);
                try as.ssaSave(pair_slot, false);
                try as.ssaSave(v[s.result].spill, false);
            } else if (alloc.discard) |discard| {
                const check = try storage.arena.allocator().create(Inline.CheckDiscard);
                check.* = .{ .site = plan, .links = discard.links };
                if (@hasDecl(@TypeOf(as.*), "ssaVirtual")) try as.ssaVirtual(s.live_regs, plan, check, @intFromPtr(&Inline.CheckDiscard.validate), failures) else try as.ssaLeaf(s.live_regs, @intFromPtr(check), @intFromPtr(&Inline.CheckDiscard.validate), failures);
            } else {
                const entry_point = if (g.construction_receiver == s.result)
                    @intFromPtr(&Inline.begin)
                else if (alloc.prechecked())
                    @intFromPtr(&Inline.check)
                else if (alloc.prototype_guard != null)
                    @intFromPtr(&Inline.validate)
                else
                    plan.entry();
                if (@hasDecl(@TypeOf(as.*), "ssaVirtual") and alloc.prototype_guard != null and g.construction_receiver != s.result)
                    try as.ssaVirtual(s.live_regs, plan, null, entry_point, failures)
                else if (@hasDecl(@TypeOf(as.*), "ssaRecord") and alloc.prototype_guard == null and g.construction_receiver != s.result)
                    try as.ssaRecord(s.live_regs, plan, entry_point, failures)
                else
                    try as.ssaLeaf(s.live_regs, @intFromPtr(plan), entry_point, failures);
                try as.ssaSave(v[s.result].spill, false);
            }
        } else if (s.op == .metadata) {
            const Read = @import("jit_view.zig").Read;
            const plan = try storage.arena.allocator().create(Read);
            plan.* = .{ .base = g.sources.items[s.x], .field = s.op.metadata, .checked = s.checked };
            try as.ssaLeaf(s.live_regs, @intFromPtr(plan), @intFromPtr(&Read.run), failures);
            try as.ssaSave(g.sources.items[s.result].spill, false);
        } else if (s.op == .array_method) {
            const Inline = @import("array_move.zig").Inline;
            const a = storage.arena.allocator();
            const plan = try a.create(Inline);
            const operation = s.op.array_method;
            plan.* = .{
                .kind = operation.kind,
                .receiver = g.sources.items[s.x],
                .arguments = try recovery.Inputs.init(a, operation.arguments, g.sources.items),
                .count = @intCast(operation.arguments.len),
            };
            try as.ssaLeaf(s.live_regs, @intFromPtr(plan), @intFromPtr(&Inline.commit), failures);
            try as.ssaSave(g.sources.items[s.result].spill, false);
        } else if (s.op == .membership) {
            const Membership = @import("jit_builtin.zig").Membership;
            const plan = try storage.arena.allocator().create(Membership);
            const v = g.sources.items;
            plan.* = .{ .receiver = v[s.x], .key = v[s.y] };
            try as.ssaLeaf(s.live_regs, @intFromPtr(plan), @intFromPtr(&Membership.run), failures);
            try as.ssaSave(v[s.result].spill, false);
        } else if (s.op == .replace_literal) {
            const Plan = @import("regexp.zig").LiteralReplace.Projected;
            const v = g.sources.items;
            const proj = try storage.arena.allocator().create(Plan);
            proj.* = .{ .site = s.op.replace_literal, .code = s.before.?.code, .callee = v[s.y], .subject = v[s.x] };
            try as.ssaLeaf(s.live_regs, @intFromPtr(proj), @intFromPtr(&Plan.run), failures);
            try as.ssaSave(v[s.result].spill, false);
        } else if (s.op == .builtin_op) {
            const Inline = @import("jit_builtin.zig").Inline;
            const plan = try storage.arena.allocator().create(Inline);
            const v = g.sources.items;
            plan.* = .{ .kind = s.op.builtin_op, .repeating = nesting != 0, .receiver = v[s.x], .first = v[s.y], .second = v[s.z] };
            var done: ?u32 = null;
            if ((plan.kind == .charCodeAt or plan.kind == .codePointAt) and as.hooks.characters != null) {
                var slow: [3]u32 = undefined;

                try as.ssaCharacter(plan.receiver, plan.first, plan.kind == .codePointAt, &slow);
                try as.ssaSave(v[s.result].spill, true);
                done = try as.decisionJump();
                for (slow) |at| as.resolveCall(at);
            } else if (plan.kind == .is_array) {
                const uncertain = try as.ssaIsArray(plan.first);
                if (s.result != 0) try as.ssaSave(v[s.result].spill, false);
                done = try as.decisionJump();
                as.resolveCall(uncertain);
            }
            try as.ssaLeaf(s.live_regs, @intFromPtr(plan), plan.entry(), failures);
            if (s.result != 0) try as.ssaSave(v[s.result].spill, false);
            if (done) |at| as.resolveCall(at);
        } else if (s.op == .transition) {
            const Plan = @import("jit_transition.zig").Plan;
            const t = s.op.transition;
            const v = g.sources.items;
            var stored: ?u32 = null;
            if (t.own) |field| {
                var next: std.ArrayList(u32) = .empty;
                var arm = s;
                arm.op = .{ .store = field };
                try emitArms(as, arm, v, &next, false);
                if (as.hooks.inline_counters) try as.ssaCount(as.hooks.property_hits_offset.?);
                stored = try as.decisionJump();
                for (next.items) |at| as.resolveCall(at);
            }
            if (@import("jit_transition.zig").Fixed.prepare(steps, step_index)) |fixed| {
                try as.ssaAppend(v[s.x], v[s.y], fixed, failures);
                try as.ssaCount(@offsetOf(@import("vm.zig").Stats, "transition_hits"));
            } else {
                var field_branches: @import("jit_transition.zig").Branches = .{};
                if (!t.key.is(bc.Value.empty)) try field_branches.emit(as, t.cache, t.check, v[s.x], v[s.y], null);
                const plan = try storage.arena.allocator().create(Plan);
                plan.* = .{
                    .cache = try t.cache.snapshot(storage.arena.allocator()),
                    .key = if (t.key.is(bc.Value.empty)) v[s.z] else .{ .literal = t.key },
                    .base = v[s.x],
                    .input = v[s.y],
                };
                try as.ssaLeaf(s.live_regs, @intFromPtr(plan), plan.entry(t.check), failures);
                field_branches.finish(as);
            }
            if (as.hooks.inline_counters) try as.ssaCount(@offsetOf(@import("vm.zig").Stats, "ssa_transitions"));
            if (stored) |at| as.resolveCall(at);
        } else if (s.op == .resize and s.op.resize == .pop_pushed) {
            try as.ssaPopPushed(g.sources.items[s.x]);
        } else if (s.op == .resize) {
            const Resize = @import("jit_indexed.zig").Resize;
            const plan = try storage.arena.allocator().create(Resize);
            const v = g.sources.items;
            plan.* = .{ .base = v[s.x], .input = v[s.y] };
            // Every miss precedes publication. The ordinary resize helper
            // handles growth and write barriers, then rejoins at the same
            // result slot. Native syntax also observes element kinds there.
            var pushed: ?u32 = null;
            // Outside loops, require a dominating trained lookup.
            // Inside a loop, emit any missing receiver guards locally.
            const validated = arrayPushGuard(g.steps.items, step_index + @intFromBool(loaded));
            if (s.op.resize == .push and as.hooks.global != null and !as.hooks.tier_controls and (nesting != 0 or validated)) {
                var slow: std.ArrayList(u32) = .empty;
                try as.pushSpare(plan.base, plan.input, validated, &slow, 1);
                try as.ssaCount(@offsetOf(@import("vm.zig").Stats, "ssa_spare_pushes"));
                pushed = try as.decisionJump();
                for (slow.items) |at| as.resolveCall(at);
            }
            const resize = if (s.op.resize == .push) &Resize.push else &Resize.pop;
            try as.ssaLeaf(s.live_regs, @intFromPtr(plan), @intFromPtr(resize), failures);
            if (pushed) |at| as.resolveCall(at);
            try as.ssaSave(v[s.result].spill, false);
        } else {
            if (checked) |h| if (step_index == h + 1) {
                try as.ssaLoad(g.sources.items[s.x]);
                checked_hit = try as.ssaProbeMethod(base, .validated);
            };
            const forward = forwarded == step_index;
            forwarded = forwardedTo(steps, step_index);
            var step = s;
            if (s.backing != null) step.backing = @intCast(backing_base);
            if (step_index > 0 and direct_slot != step_index - 1 and sharesReceiver(steps[step_index - 1], s, @TypeOf(as.*).ssa_preserves_receiver))
                step.prepared = true;
            // Preserve the tagged result register for forwarding and pinning.
            // A barrier can load its source in the cold block.
            if (s.op == .field and s.result != 0 and g.pinned(s.result) == null and forwarded == null) {
                step.field_register = assignedRegister(g.sources.items[s.result], 0);
            }
            if (s.op == .store and forwarded == null)
                step.field_register = assignedRegister(g.sources.items[s.y], 0);
            const early = if (header_body and s.op == .element)
                elementProof(steps, step_index, steps[checked.? + 3])
            else
                null;
            if (early) |guard| {
                element_guard = guard;
                nullish_arm = try emitCheckedElement(as, g, step, steps[guard], base, failures, forward);
            } else if (nullish_arm) |at| {
                std.debug.assert(s.op == .test_value);
                s.branch.?.branch = try as.decisionJump();
                as.resolveCall(at);
                try as.ssaSave(g.sources.items[s.x].spill, false);
                if (as.hooks.inline_counters) try as.ssaCount(as.hooks.element_hits_offset.?);
                nullish_arm = null;
            } else if (element_guard == step_index) {
                element_guard = null;
                direct_slot = step_index;
            } else if (header_body and sharesHeader(steps[checked.? + 3], step)) {
                if (!forward) try as.ssaLoad(g.sources.items[s.x]);
                const hit = try as.ssaProbeMethod(base, .validated);
                try emitStep(as, step, g.sources.items, failures, true, storage);
                as.resolveCall(hit);
                // On a hit the regular untagged base was never installed.
                direct_slot = step_index;
            } else if (s.op == .word_test and s.mask_exponent != 0) {
                std.debug.assert(s.before != null and s.alternate == null);
                if (forward) as.cold.forwarded += 1 else try as.ssaLoad(g.sources.items[s.x]);
                // A fused branch leaves the input available on its
                // fallthrough. A spill reload in the rare conversion
                // path can restore the same value without changing flags.
                const keep = step_index + 2 < steps.len and g.sources.items[s.x] == .spill and
                    steps[step_index + 1].op == .edge and s.branch == steps[step_index + 1].op.edge and
                    steps[step_index + 2].op == .identity and steps[step_index + 2].x == s.x;
                if (keep) forwarded = step_index + 2;
                const equal = if (s.z != 0) g.sources.items[s.z].literal else null;
                try masks.append(g.a, try as.ssaMask(s, step_index, keep or equal != null, equal));
                if (s.branch == null) try as.ssaSave(g.sources.items[s.result].spill, false);
            } else if (try emitPinned(as, g, &step, slot_bases, forward)) {
                direct_slot = step_index;
                as.cold.forwarded += 1;
            } else {
                if (previous_word != 0 and s.x == previous_word and s.op == .arithmetic) {
                    // Loading a dynamic right operand can reuse the
                    // scratch register holding the converted left one.
                    step.word_input = s.op.arithmetic == .bnot or g.sources.items[s.y] == .literal;
                }
                if (forward or (step.prepared and !s.prepared)) as.cold.forwarded += 1;
                if (s.op == .property and g.method != null and g.method.?.property == s.op.property) {
                    try method.lookup(as, g, step, failures, forward, storage);
                } else try emitStep(as, step, g.sources.items, failures, forward, storage);
                if (s.op == .word_test and s.op.word_test == .band and s.branch != null) {
                    word = s.x;
                    s.branch.?.word_input = s.x;
                }
                if (s.op == .arithmetic and s.op.arithmetic.bitwise()) word = s.result;
            }
            if (checked) |h| if (step_index == h + 3) {
                // On a collision the full guard runs. Publish the key
                // only after excluding primitives, including null.
                try as.ssaLoad(g.sources.items[s.x]);
                try as.ssaMethodKey();
                as.resolveCall(checked_hit.?);
                // Both the probe and a successful fill leave the same
                // tagged receiver in the result register. The untagged
                // scratch base is valid only on the fill path.
                if (step_index + 1 < steps.len) {
                    const next = steps[step_index + 1];
                    if (s.x == next.x and (next.op == .field or next.op == .store))
                        forwarded = step_index + 1;
                }
                header_body = true;
                direct_slot = step_index;
            };
            if (s.op == .field or s.op == .element) if (g.pinned(s.result)) |reg| if (slot_bases[reg] == null) try as.ssaPinReceiver(reg);
        }
        if (s.insertion) |edge| {
            const inserted = try as.decisionJump();
            for (edge.misses.items) |at| as.resolveCall(at);
            const Insertion = @import("jit_indexed.zig").Insertion;
            const plan = try storage.arena.allocator().create(Insertion);
            const v = g.sources.items;
            plan.* = .{ .base = v[s.x], .key = v[s.y], .input = v[s.z] };
            try as.ssaLeaf(s.live_regs, @intFromPtr(plan), @intFromPtr(&Insertion.fill), failures);
            as.resolveCall(inserted);
        }
        if (s.op == .target) {
            // Probe the second live method before the first call's body.
            // A miss resumes the first call, including its original
            // closure and arguments. Both reads still supply the real
            // closure to captures and to later exits.
            if (method.repeated != null) if (method.sibling(g, steps, step_index)) |later| {
                try as.ssaReadSlot(steps[later - 1].op.property.path.address);
                try as.guardInlineTarget(steps[later].op.target, failures);
                method.verified_sibling = later;
            };
            try method.selected(as, g, steps, step_index);
        }
        if (as.hooks.inline_counters) switch (s.op) {
            .target, .builtin => try as.ssaCount(as.hooks.inline_hits.?),
            .field, .store, .wide => try as.ssaCount(as.hooks.property_hits_offset.?),
            .primitive => if (s.op.primitive.object == .absent) {
                if (as.hooks.primitive_hits_offset) |offset| try as.ssaCount(offset);
            },
            .property => if (s.result != 0) try as.ssaCount(as.hooks.property_hits_offset.?),
            .keyed, .put_keyed => |key| try as.ssaCount(if (s.enumeratedRead())
                as.hooks.property_hits_offset.?
            else if (key.dictionary)
                @as(u32, @offsetOf(@import("vm.zig").Stats, "dictionary_hits"))
            else
                @offsetOf(@import("vm.zig").Stats, "runtime_key_hits")),
            .element, .put_element => try as.ssaCount(as.hooks.element_hits_offset.?),
            .view => try as.ssaCount(@offsetOf(@import("vm.zig").Stats, "typed_hits")),
            .construct => |alloc| if (!alloc.prechecked()) {
                try as.ssaCount(@offsetOf(@import("vm.zig").Stats, "ssa_constructors"));
                if (alloc.prototype_guard != null or alloc.discard != null) try as.ssaCount(@offsetOf(@import("vm.zig").Stats, "ssa_virtual_constructors"));
                if (alloc.discard != null) try as.ssaCount(@offsetOf(@import("vm.zig").Stats, "ssa_discarded"));
                if (alloc.literal != null) try as.ssaCount(@offsetOf(@import("vm.zig").Stats, "ssa_literals"));
            },
            .enumeration => |op| if (op == .start) try as.ssaCount(@offsetOf(@import("vm.zig").Stats, "ssa_enumerations")),
            .new_literal => try as.ssaCount(@offsetOf(@import("vm.zig").Stats, "ssa_literals")),
            .array_method => try as.ssaCount(@offsetOf(@import("vm.zig").Stats, "ssa_array_calls")),
            .resize => {
                const Stats = @import("vm.zig").Stats;
                try as.ssaCount(@offsetOf(Stats, "ssa_array_calls"));
                // A previously standalone array wrapper may now be inside
                // a larger region. Count it only for the exact recognized
                // wrapper call, after the guarded operation succeeded.
                const state = s.before.?;
                if (state.parent) |parent| {
                    const call = parent.code.insts[parent.pc];
                    if (call.callTarget() == state.code) {
                        if (@import("jit_array_wrapper.zig").analyze(call)) |plan| {
                            if (plan.pc == state.pc) try as.ssaCount(@offsetOf(Stats, "array_wrappers"));
                        }
                    }
                }
            },
            else => {},
        };
        if (s.op == .construct) {
            if (s.op.construct.discard) |discard| discard.jump.branch = try as.decisionJump();
        }
        const receiver = if (s.op == .receiver_test) s.branch else null;
        if (misses.items.len > start or receiver != null) {
            if (exits.getLastOrNull()) |last| {
                if (receiver == null and last.state == s.before.?) {
                    exits.items[exits.items.len - 1].end = misses.items.len;
                    continue;
                }
            }
            try exits.append(g.a, .{ .state = s.before.?, .end = misses.items.len, .receiver = receiver });
        }
    }
    if (comparison) |*group| try group.lower(as, g, steps, steps.len);
    std.debug.assert(nesting == 0 and element_guard == null and nullish_arm == null);
    std.debug.assert(method.current == method.arms and method.repeated == null);
    if (reusable) |pair| {
        try as.ssaLoad(.{ .spill = pair_slot });
        try as.ssaReturnPrivate(&pair.spare);
    }
    try as.ssaLoad(g.sources.items[g.result]);
    try as.store(dest);
    try as.ssaCount(@offsetOf(@import("vm.zig").Stats, "ssa_hits"));
    if (g.pins_backing) try as.ssaPreserveBacking(backing_base, false);
    try as.ssaStack(bytes, false);
    if (g.next_pc == bc.none)
        try success.append(as.allocator, try as.decisionJump())
    else
        try as.jumpTo(g.next_pc);

    for (masks.items) |edge| {
        const s = steps[edge.step];
        as.resolveCall(edge.at);
        try as.ssaWideMask(g.sources.items[s.x], s.mask_exponent, &misses);
        if (edge.forward) try as.ssaLoad(g.sources.items[s.x]);
        try as.jumpBack(edge.resume_at);
        try exits.append(g.a, .{ .state = s.before.?, .end = misses.items.len, .receiver = null });
    }
    if (g.next_pc != bc.none and misses.items.len != 0) {
        // Only the final allocation can fail after the chain's checks.
        // Propagate OOM or restart at the outer call. All input registers
        // are still intact and there are no inlined frames to reconstruct.
        std.debug.assert(!g.pins_backing and masks.items.len == 0);
        for (misses.items) |at| as.resolveCall(at);
        try as.ssaStack(bytes, false);
        try as.guardedBuiltin(&recovery.restart, g.pc);
    } else if (exits.items.len != 0) {
        var pads: std.ArrayList(u32) = .empty;
        var start: usize = 0;
        for (exits.items, 0..) |exit, i| {
            // Ordinary objects fall through to the prepared read. Only
            // primitives need this second check. Null and undefined take
            // the original edge, all other primitives resume at the read.
            if (exit.receiver) |edge| {
                const slow = edge.primitive.?;
                as.resolveCall(slow.at);
                try as.ssaCheckPrimitive(slow.target.?);
            }
            for (misses.items[start..exit.end]) |at| as.resolveCall(at);
            start = exit.end;
            try as.ssaPoint(try recipes.point(g.pc, g.root, exit.state));
            if (i + 1 < exits.items.len) try pads.append(g.a, try as.decisionJump());
        }
        for (pads.items) |at| as.resolveCall(at);
        if (g.pins_backing) try as.ssaPreserveBacking(backing_base, false);
        if (comparator) try as.ssaCancelComparator();
        try as.ssaBailout(g.slots, bytes);
        try as.jumpTo(bc.none);
    }
    // The first realm switch permanently invalidates this assumption.
    // Recompile with local checks on a later entry. Other misses keep
    // the image and jump straight to the normal entry failure path.
    if (realm_miss) |miss| {
        as.resolveCall(miss);
        try as.invalidateCaller();
    }
    for (entry.items) |at| as.resolveCall(at);
    if (g.pins_backing) try as.ssaPreserveBacking(backing_base, false);
    try as.ssaStack(bytes, false);
    if (comparator) try as.ssaCancelComparator();
    storage.stats.merge(g.statistics());
}

test "SSA adjacent fields share only a preserved untagged receiver" {
    const field = ir.Field{ .key = "a", .entry = .{}, .shapes = .{} };
    var path = ir.Property{ .key = "read", .path = .{ .layout = null }, .shapes = .{}, .validated = false, .check_object = true };
    var check = ir.Step{ .op = .{ .property = &path }, .x = 1 };
    const read = ir.Step{ .op = .{ .field = &field }, .x = 1, .result = 2 };
    var write = ir.Step{ .op = .{ .store = &field }, .x = 1, .y = 2 };
    try std.testing.expect(sharesReceiver(check, read, false));
    try std.testing.expect(sharesReceiver(check, read, true));
    check.result = 3;
    try std.testing.expect(!sharesReceiver(check, read, false));
    try std.testing.expect(sharesReceiver(check, read, true));
    try std.testing.expect(!sharesReceiver(read, check, true));
    path.check_realm = false;
    try std.testing.expect(sharesReceiver(read, check, true));
    path.validated = true;
    try std.testing.expect(!sharesReceiver(check, read, true));
    try std.testing.expect(!sharesReceiver(read, check, true));
    try std.testing.expect(sharesReceiver(read, write, true));
    try std.testing.expect(!sharesReceiver(read, write, false));
    write.x = 2;
    try std.testing.expect(!sharesReceiver(read, write, true));
    try std.testing.expect(forwards(read, write));
}

test "SSA predicate forwarding crosses eliminated steps but stops at control flow and array lengths" {
    var field = ir.Field{ .key = "flags", .entry = .{}, .shapes = .{} };
    var edge = ir.Edge{ .next = null, .slots = &.{}, .cursor = 0 };
    var steps = [_]ir.Step{
        .{ .op = .{ .field = &field }, .x = 1, .result = 2 },
        .{ .op = .elided },
        .{ .op = .elided },
        .{ .op = .{ .word_test = .band }, .x = 2, .mask_exponent = 1025 },
    };
    try std.testing.expectEqual(3, forwardedTo(&steps, 0).?);
    steps[3].mask_exponent = 0;
    try std.testing.expect(forwardedTo(&steps, 0) == null);
    steps[3].op = .{ .test_value = .nullish };
    try std.testing.expectEqual(3, forwardedTo(&steps, 0).?);
    steps[2].op = .{ .edge = &edge };
    try std.testing.expect(forwardedTo(&steps, 0) == null);
    steps[2].op = .elided;
    steps[3].op = .identity;
    try std.testing.expectEqual(3, forwardedTo(&steps, 0).?);
    steps[3].x = 1;
    try std.testing.expect(forwardedTo(&steps, 0) == null);
    steps[3].x = 2;
    field.entry.shape = @import("shapes.zig").array;
    try std.testing.expect(forwardedTo(&steps, 0) == null);

    steps[0].op = .{ .element = .{ .check_object = true, .minimum = 0 } };
    try std.testing.expectEqual(3, forwardedTo(&steps, 0).?);
    steps[3].op = .{ .field = &field };
    try std.testing.expectEqual(3, forwardedTo(&steps, 0).?);
    steps[0].result = 0;
    try std.testing.expect(forwardedTo(&steps, 0) == null);

    field.entry.shape = 0;
    steps[0].op = .{ .store = &field };
    steps[0].y = 2;
    steps[3].op = .{ .test_value = .nullish };
    try std.testing.expect(forwardedTo(&steps, 0) == null);
    field.barrier = .maybe;
    try std.testing.expectEqual(3, forwardedTo(&steps, 0).?);
    steps[3].x = 1;
    try std.testing.expect(forwardedTo(&steps, 0) == null);
}

test "SSA sibling method reuse requires a complete proof of the same layout and live prototype" {
    const Layout = @import("shapes.zig").Layout;
    var a: Layout = undefined;
    var b: Layout = undefined;
    const first = ir.Property{ .key = "read", .path = .{ .layout = &a }, .shapes = .{}, .validated = false, .check_object = true };
    var other = first;
    other.key = "extra";
    const proof = ir.Step{ .op = .{ .property = &first }, .x = 1, .y = 2, .prepared = true };
    var use = ir.Step{ .op = .{ .property = &other }, .x = 3, .y = 2 };
    try std.testing.expect(sharesHeader(proof, use));
    other.path.layout = &b;
    try std.testing.expect(!sharesHeader(proof, use));
    other.path.layout = &a;
    use.y = 4;
    try std.testing.expect(!sharesHeader(proof, use));
    use.y = 2;
    other.check_realm = false;
    try std.testing.expect(!sharesHeader(proof, use));
    other.check_realm = true;
    use.result = 5;
    try std.testing.expect(!sharesHeader(proof, use));
}

test "SSA method probes and cached ordinals use heat without moving target labels" {
    var codes: [4]bc.Code = undefined;
    var steps: [4]ir.Step = undefined;
    for (&steps, &codes, [_]u32{ 2, 44, 5, 44 }) |*step, *code, heat| {
        code.heat = heat;
        step.* = .{ .op = .{ .target = code } };
    }
    var m = MethodCache{ .arms = 1 };
    for (0..4) |i| m.targets[i] = i;
    m.rank(&steps, 1);
    try std.testing.expect(!m.direct);
    try std.testing.expectEqual(0, m.order[0]);
    m.arms = 2;
    m.rank(&steps, 3);
    try std.testing.expect(!m.direct);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0 }, m.order[0..2]);
    try std.testing.expectEqual(MethodCache.bytes, m.storageBytes());
    m.rank(&steps, 2);
    try std.testing.expect(m.direct);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0 }, m.order[0..2]);
    try std.testing.expectEqual(64, m.storageBytes());
    m.arms = 3;
    m.rank(&steps, 3);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 0 }, m.order[0..3]);
    try std.testing.expectEqual(96, m.storageBytes());
    m.arms = 4;
    m.rank(&steps, 4);
    try std.testing.expectEqualSlices(u8, &.{ 3, 1, 2, 0 }, m.order[0..4]);
    try std.testing.expectEqual(112, m.storageBytes());
    m.rank(&steps, 0);
    try std.testing.expect(!m.direct);
    try std.testing.expectEqualSlices(u8, &.{ 3, 1, 2, 0 }, m.order[0..4]);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 2, 3 }, m.targets[0..4]);
}

test "SSA sibling call proofs stop at outside edges, different descriptors and loop effects" {
    var layout: @import("shapes.zig").Layout = undefined;
    layout.external = false;
    var loop: ir.Loop = undefined;
    loop.effects = .{};
    var first = ir.Property{ .key = "begin", .path = .{ .layout = &layout, .depth = 1, .address = 8 }, .shapes = .{}, .validated = false, .check_object = false };
    first.path.links[0] = 55;
    var second = first;
    second.key = "finish";
    second.path.address = 16;
    second.validated = true;
    var g: ir.Graph = undefined;
    g.tier_controls = false;
    g.method = .{ .loop = &loop, .property = &first, .by_path = true };
    var fn_code: bc.Code = undefined;
    var before: recovery.State = undefined;
    var e = ir.Edge{ .next = null, .slots = &.{}, .cursor = 0, .jump_end = 3 };
    var join = ir.Join{ .edges = &e, .first = 0, .results = &.{} };
    var steps = [_]ir.Step{
        .{ .op = .{ .property = &first }, .x = 1, .result = 2 },
        .{ .op = .{ .target = &fn_code }, .x = 2, .before = &before },
        .{ .op = .{ .edge = &e } },
        .{ .op = .{ .join = &join } },
        .{ .op = .{ .property = &second }, .x = 1, .result = 3 },
        .{ .op = .{ .target = &fn_code }, .x = 3 },
    };
    const cache = MethodCache{ .receiver = 1 };
    try std.testing.expectEqual(5, cache.sibling(&g, &steps, 1).?);
    e.jump_end = 1;
    try std.testing.expect(cache.sibling(&g, &steps, 1) == null);
    e.jump_end = 3;
    second.path.links[0] = 57;
    try std.testing.expect(cache.sibling(&g, &steps, 1) == null);
    second.path.links[0] = 55;
    steps[4].x = 2;
    try std.testing.expect(cache.sibling(&g, &steps, 1) == null);
    steps[4].x = 1;
    second.validated = false;
    try std.testing.expect(cache.sibling(&g, &steps, 1) == null);
    second.validated = true;
    loop.effects.keys = std.math.maxInt(u64);
    try std.testing.expect(cache.sibling(&g, &steps, 1) == null);
    loop.effects = .{};
    try std.testing.expectEqual(5, cache.sibling(&g, &steps, 1).?);
    g.tier_controls = true;
    try std.testing.expect(cache.sibling(&g, &steps, 1) == null);
}
