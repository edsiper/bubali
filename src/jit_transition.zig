//! Add a field to a guarded ordinary object in an SSA region. The
//! cache contains only layouts and revision numbers, never JS pointers.
//! A failed check leaves the receiver unchanged for baseline [[Set]].
const std = @import("std");
const bc = @import("bytecode.zig");
const paths = @import("access_path.zig");
const rt = @import("vm.zig");
const Object = @import("heap.zig").Object;
const Source = @import("jit_resume.zig").Source;
const V = bc.Value;

pub const Check = enum {
    /// Check the receiver and its entire prototype chain.
    full,
    /// The receiver is proven. Match its layout and prototype chain.
    path,
    /// The previous addition proved the tail for each possible first link.
    first,
    /// Every chain admitted by the previous addition is valid here.
    layout,
};

/// A fixed addition uses a spare slot without allocating or calling
/// JavaScript. A full check verifies the receiver once before trying
/// the arms. A constructor or earlier addition may already have proved
/// the receiver, its prototype chain, or the exact layout.
pub const Fixed = struct {
    const Step = @import("jit_inline.zig").Step;
    const Layout = @import("shapes.zig").Layout;

    path: *const paths.Path,
    target: *const Layout,
    guard: enum { full, path, layout, installed },

    // A non-generic slot can still use the preallocated field when the
    // receiver has no new generic feedback and the write does not widen
    // the chosen layout. Recheck both assumptions on the taken path.
    versioned: bool = false,
    parent_mask: u32 = 0,
    input_guard: enum { none, number, small } = .none,

    pub fn forArm(path: *const paths.Path, check: Check, input: Source) ?Fixed {
        const prev = path.layout.?;
        const dest = path.next.?;
        const guard: @FieldType(Fixed, "guard") = switch (check) {
            .full => .full,
            .path, .first => .path,
            .layout => .layout,
        };
        if (dest.fixedAppend(prev)) |layout| return .{ .path = path, .target = layout, .guard = guard };
        if (prev.names.len >= prev.capacity() or prev.external or dest.external or dest.table.inspect_fields) return null;
        const layout = dest.current();
        if (layout.names.len != prev.names.len + 1 or layout.names.len >= 32) return null;
        if (prev.doubles & ~(layout.doubles | layout.generic) != 0 or prev.generic & ~layout.generic != 0) return null;
        const bit = @as(u32, 1) << @intCast(prev.names.len);
        const mask = ~layout.generic & (bit - 1);
        var result = Fixed{ .path = path, .target = layout, .guard = guard, .versioned = true, .parent_mask = mask };
        if (layout.generic & bit == 0) {
            const wide = layout.doubles & bit != 0;
            if (input == .literal) {
                if (!input.literal.isNumber() or (!wide and !input.literal.isSmallInteger())) return null;
            } else result.input_guard = if (wide) .number else .small;
        }

        return result;
    }

    fn destination(s: *const Step) ?*const Layout {
        const t = s.op.transition;
        if (t.check == .full or t.cache.count != 1) return null;
        const path = &t.cache.entries[0];
        return path.next.?.fixedAppend(path.layout.?);
    }

    pub fn prepare(steps: []const Step, index: usize) ?Fixed {
        const s = &steps[index];
        const target = destination(s) orelse return null;
        const t = s.op.transition;
        const path = &t.cache.entries[0];
        var result = Fixed{ .path = path, .target = target, .guard = if (t.check == .path) .path else .layout };
        if (t.check == .layout and index != 0) {
            // Only an adjacent fixed addition on the same SSA value
            // establishes the exact layout, barrier and revision state.
            // A mixed arm could have bypassed the addition entirely.
            const prev = &steps[index - 1];
            if (prev.op == .transition and prev.x == s.x and prev.op.transition.own == null and
                destination(prev) == path.layout) result.guard = .installed;
        }
        return result;
    }
};

// Compare the flags and the storage tag together. A fresh ordinary
// receiver is extensible, unwatched and already dirty. Old clean objects
// need the helper to enter the remembered set before a pointer store.
pub const flags_offset = @offsetOf(Object, "array_flags");
pub fn ordinaryFlags() u32 {
    comptime std.debug.assert(@offsetOf(Object, "flags") == flags_offset + 2 and
        @offsetOf(Object, "data") == flags_offset + 3);
    const model = Object{ .proto = V.nil, .data = .{ .ordinary = undefined } };
    return std.mem.readInt(u32, std.mem.asBytes(&model)[flags_offset..][0..4], .little);
}

/// Emit the same bounded set of field additions for a frame or an inline
/// call. Only the slow path needs a snapshot or a call to the runtime.
pub const Branches = struct {
    done: [bc.PropertyCache.ways]u32 = undefined,
    count: usize = 0,

    pub fn emit(self: *Branches, as: anytype, cache: *const paths.Cache, check: Check, base: Source, input: Source, key: ?Source) !void {
        if (check == .full and (as.hooks.counters == null or as.hooks.global == null or as.hooks.tier_controls)) return;
        std.debug.assert((key != null) == (cache.key == V.empty.bits));
        std.debug.assert(cache.count <= self.done.len);
        var blocked: std.ArrayList(u32) = .empty;
        defer blocked.deinit(as.allocator);
        var misses: std.ArrayList(u32) = .empty;
        defer misses.deinit(as.allocator);
        for (cache.entries[0..cache.count]) |*path| {
            var guard = path.*;
            if (check == .first) guard.depth = @min(1, guard.depth);
            const fixed = Fixed.forArm(&guard, check, input) orelse continue;
            // A computed name belongs to this layout. Compare the bytes
            // before committing the slot, even if two layouts share a parent.
            const name = if (key != null) @import("jit_equality.zig").ShortString.fromBytes(
                guard.next.?.names[guard.layout.?.names.len],
            ) orelse continue else null;

            if (check == .full and self.count == 0) try as.appendGuards(base, &blocked);
            misses.clearRetainingCapacity();
            if (name) |text| try as.appendName(key.?, text, &misses);
            try as.ssaAppend(base, input, fixed, &misses);
            try as.ssaCount(@offsetOf(rt.Stats, "transition_hits"));
            self.done[self.count] = try as.decisionJump();
            self.count += 1;
            for (misses.items) |at| as.resolveCall(at);
        }
        for (blocked.items) |at| as.resolveCall(at);
    }

    pub fn finish(self: *const Branches, as: anytype) void {
        for (self.done[0..self.count]) |at| as.resolveCall(at);
    }
};

pub const Plan = struct {
    cache: paths.Cache,
    key: Source,
    base: Source,
    input: Source,

    pub fn accepts(cache: *const paths.Cache, key: V) bool {
        if (cache.key != key.bits or cache.count == 0) return false;
        for (cache.entries[0..cache.count]) |*p| {
            if (p.next == null or p.layout == null) return false;
        }
        return true;
    }

    // A successful transition checked the whole chain through null.
    // The receiver's layout changes, but its prototype does not.
    pub fn afterAddition(current: *const paths.Cache, prior: *const paths.Cache) Check {
        std.debug.assert(current.key != V.empty.bits);
        if (sameChain(current, prior)) return .layout;
        if (current.count > 1 and sameTails(current, prior)) return .first;
        return .path;
    }

    fn sameChain(current: *const paths.Cache, prior: *const paths.Cache) bool {
        // Every chain admitted by the earlier addition must also
        // allow this key. A named transition always adds the same
        // property, so the layout check can select a different entry.
        for (prior.entries[0..prior.count]) |*b| {
            for (current.entries[0..current.count]) |*a| {
                if (a.depth == b.depth and std.mem.eql(u32, a.links[0..a.depth], b.links[0..b.depth])) break;
            } else return false;
        }
        return true;
    }

    // Compare only the first link if equal first revisions
    // imply identical tails across both sites. A null prototype
    // identifies the complete empty chain.
    fn sameTails(current: *const paths.Cache, prior: *const paths.Cache) bool {
        for (prior.entries[0..prior.count]) |*old| {
            for (current.entries[0..current.count]) |*new| {
                if (old.depth == 0 or new.depth == 0 or old.links[0] != new.links[0]) continue;
                if (old.depth != new.depth or !std.mem.eql(u32, old.links[1..old.depth], new.links[1..new.depth])) return false;
            }
        }
        return true;
    }

    pub fn entry(plan: *const Plan, check: Check) usize {
        if (plan.base != .spill or check == .full) return @intFromPtr(&run);
        if (plan.cache.count != 1) return switch (check) {
            .full => unreachable,
            .layout => polymorphic(.layout),
            .path => polymorphic(.path),
            .first => polymorphic(.first),
        };
        return switch (check) {
            .full, .first => unreachable,
            .path => @intFromPtr(&appendChecked),
            .layout => @intFromPtr(&appendNext),
        };
    }

    fn polymorphic(comptime check: Check) usize {
        return @intFromPtr(&struct {
            fn runMany(f: *rt.Frame, plan: *const Plan, spills: [*]const V) callconv(.c) u64 {
                const vm = f.vm;
                if (vm.needsSafepoint()) return V.empty.bits;
                const obj = Object.from(spills[plan.base.spill]);
                for (plan.cache.entries[0..plan.cache.count]) |*path| {
                    if (obj.props.layout != path.layout) continue;
                    if (check == .path and !path.matches(obj, true)) continue;
                    if (check == .first) {
                        if (path.depth == 0) {
                            if (!obj.proto.is(V.nil)) continue;
                        } else if (!obj.proto.isObject() or Object.from(obj.proto).header.revision != path.links[0]) continue;
                    }
                    return plan.commit(f, spills, obj, path);
                }
                return V.empty.bits;
            }
        }.runMany);
    }

    fn appendChecked(f: *rt.Frame, plan: *const Plan, spills: [*]const V) callconv(.c) u64 {
        return plan.append(f, spills, true);
    }

    fn appendNext(f: *rt.Frame, plan: *const Plan, spills: [*]const V) callconv(.c) u64 {
        return plan.append(f, spills, false);
    }

    // A fresh instance or a preceding transition already established
    // an ordinary, extensible receiver in this realm. Numeric widening
    // may have selected a different layout. Check the live pointer even
    // when a predecessor proved the entire prototype path.
    inline fn append(plan: *const Plan, f: *rt.Frame, spills: [*]const V, comptime check_path: bool) u64 {
        const vm = f.vm;
        if (vm.needsSafepoint()) return V.empty.bits;
        const obj = Object.from(spills[plan.base.spill]);
        const path = &plan.cache.entries[0];
        if (check_path) {
            if (!path.matches(obj, true)) return V.empty.bits;
        } else if (obj.props.layout != path.layout) return V.empty.bits;
        return plan.commit(f, spills, obj, path);
    }

    inline fn commit(plan: *const Plan, f: *rt.Frame, spills: [*]const V, obj: *Object, path: *const paths.Path) u64 {
        const vm = f.vm;
        obj.transition(vm.a, path.next.?, plan.input.read(f, spills)) catch |err| {
            f.failure = err;
            return V.empty.bits;
        };
        vm.stats.transition_hits += 1;
        f.needs_poll = true;
        return V.undef.bits;
    }

    pub fn run(f: *rt.Frame, plan: *const Plan, spills: [*]const V) callconv(.c) u64 {
        const vm = f.vm;
        if (vm.needsSafepoint()) return V.empty.bits;
        const base = plan.base.read(f, spills);
        if (!base.isObject() or base.is(vm.realm.global) or base.is(vm.realm.bindings())) return V.empty.bits;
        const input = plan.input.read(f, spills);
        // transition validates the realm, extensibility, old layout and
        // each prototype through null. It also remembers old receivers
        // and clears the receiving object's revision on success.
        const applied = plan.cache.transition(vm, Object.from(base), plan.key.read(f, spills), input) catch |err| {
            f.failure = err;
            return V.empty.bits;
        };
        if (!applied) return V.empty.bits;
        f.needs_poll = true;
        return V.undef.bits;
    }
};
