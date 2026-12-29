//! Add a field to a guarded ordinary object in an SSA region. The
//! cache contains only layouts and revision numbers, never JS pointers.
//! A failed check leaves the receiver unchanged for baseline [[Set]].
const bc = @import("bytecode.zig");
const paths = @import("access_path.zig");
const rt = @import("vm.zig");
const Object = @import("heap.zig").Object;
const Source = @import("jit_resume.zig").Source;
const V = bc.Value;

pub const Check = enum { full, path, layout };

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
    pub fn sameChain(current: *const paths.Cache, prior: *const paths.Cache) bool {
        if (current.count != 1 or prior.count != 1) return false;
        const a = &current.entries[0];
        const b = &prior.entries[0];
        return a.depth == b.depth and @import("std").mem.eql(u32, a.links[0..a.depth], b.links[0..b.depth]);
    }

    pub fn entry(plan: *const Plan, check: Check) usize {
        if (plan.cache.count != 1 or plan.base != .spill) return @intFromPtr(&run);
        return switch (check) {
            .full => @intFromPtr(&run),
            .path => @intFromPtr(&appendChecked),
            .layout => @intFromPtr(&appendNext),
        };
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
