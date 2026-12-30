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

/// A fixed addition uses a spare slot with a final generic layout.
/// The constructor or a preceding addition proved the receiver is
/// ordinary, extensible and in the current realm. This store cannot
/// allocate or invoke JavaScript. A miss resumes before [[Set]].
pub const Fixed = struct {
    const Step = @import("jit_inline.zig").Step;
    const Layout = @import("shapes.zig").Layout;

    path: *const paths.Path,
    target: *const Layout,
    guard: enum { path, layout, installed },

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
