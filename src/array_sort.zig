//! Stable sorting of ordinary and typed arrays. Direct sorting requires
//! proof that comparisons are pure. Arbitrary callbacks see a private
//! snapshot. Progress then depends on indices even if comparisons disagree.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("value.zig").Value;
const execution = @import("execution.zig");
const ops = @import("operations.zig");

const insertion_limit = 16;
const initial_threshold = 7;

// These comparisons cannot run JS. Use the stable block sort, which
// needs only a bounded stack buffer. Preserve every comparison on the
// normal path when conversions or callbacks could be observable.
pub const Direct = union(enum) {
    numeric: Numeric,
    strings,

    pub fn inspect(vm: *VM, cmp: V, items: []const V) Error!?Direct {
        if (cmp.is(V.undef)) {
            if (items.len < 16 or vm.metered() or vm.options.parent_interrupt != null) return null;
            for (items) |v| if (!v.isString()) return null;
            return .strings;
        }
        return .{ .numeric = try Numeric.inspect(vm, cmp, items) orelse return null };
    }

    fn less(self: Direct, x: V, y: V) bool {
        return switch (self) {
            .strings => std.mem.lessThan(u8, x.bytes(), y.bytes()),
            .numeric => |plan| plan.less(x, y),
        };
    }

    pub fn sort(self: Direct, vm: *VM, values: []V) void {
        if (self == .numeric) {
            const plan = self.numeric;
            if (vm.options.inline_counters) vm.stats.numeric_sorts += 1;
            if (values.len >= 32 and std.sort.isSorted(V, values, plan, Numeric.less)) return;
            if (plan.count(vm, values)) return;
        }
        std.mem.sort(V, values, self, less);
    }
};

// Only reorder values without callbacks after proving that every
// comparison has a consistent, side-effect-free numeric result. A NaN
// key compares equal to everything, so keep the ordinary comparison
// sequence for that case. Ties include signed zeros and equal infinities.
const Numeric = struct {
    first: u8 = none,
    second: u8 = none,
    shape: u32 = 0,
    descending: bool,
    const none = std.math.maxInt(u8);
    const Object = @import("heap.zig").Object;

    fn inspect(vm: *VM, cmp: V, items: []const V) Error!?Numeric {
        if (items.len < 4 or vm.options.jit != .auto or vm.options.threshold != rt.default_threshold or
            vm.options.baseline_first or !vm.options.adaptive_osr or vm.options.trace_jit or
            vm.options.dialect.native_syntax or vm.options.dialect.coverage != .off or
            !vm.canSkipBuiltin() or vm.options.parent_interrupt != null or vm.heap.budget != null or
            vm.options.gc_interval != 0 or vm.gc_requested or vm.call_depth + 1 >= execution.managed_start or
            !vm.canRootCallback(cmp)) return null;
        const f = vm.frame orelse return null;
        if (!f.inline_allowed or f.deopt_requested) return null;
        const function = Object.from(cmp).data.function;
        const code = function.code;
        if (code.has_tail_calls or !code.tiering.stable() or code.coverage != null) return null;
        if (code.kind == .arrow and function.context.lexical_this.tag() == .cell) return null;
        try code.prepare(vm);
        if (code.regs > vm.register_stack.len - vm.register_top) return null;
        const plan = @import("jit_leaf.zig").difference(code) orelse return null;
        var order = Numeric{ .descending = plan.descending };
        if (plan.key) |name| {
            const bindings = vm.realm.bindings();
            for (items) |v| {
                if (!v.isObject() or v.is(vm.realm.global) or v.is(bindings)) return null;
                const o = Object.from(v);
                if (o.realm != vm.realm or o.data != .ordinary) return null;
                // Compact layouts contain own data properties. Verify each
                // other shape before sharing the second offset between them.
                const layout = o.props.layout orelse return null;
                if (layout.external or o.shape != layout.id or o.shape <= @import("shapes.zig").array) return null;
                if (o.shape != order.shape) {
                    const index = layout.find(name.bytes()) orelse return null;
                    if (index >= none) return null;
                    if (order.first == none) {
                        order.shape = o.shape;
                        order.first = @intCast(index);
                    } else if (order.second == none or order.second == index) {
                        order.second = @intCast(index);
                    } else return null;
                }
                if (!number(order.field(o))) return null;
            }
        } else {
            for (items) |v| if (!number(v)) return null;
        }
        return order;
    }

    fn number(v: V) bool {
        return v.isNumber() and !std.math.isNan(v.asNum());
    }

    inline fn field(self: Numeric, o: *Object) V {
        const index = if (self.second == none or o.shape == self.shape) self.first else self.second;
        return o.props.storage.slots[index];
    }

    inline fn key(self: Numeric, v: V) f64 {
        return if (self.first == none) v.asNum() else self.field(Object.from(v)).asNum();
    }

    fn less(self: Numeric, x: V, y: V) bool {
        const a = self.key(x);
        const b = self.key(y);
        return if (self.descending) a > b else a < b;
    }

    // A narrow integral range can be sorted in one stable scatter.
    // Allocate all workspace before changing the first array element.
    fn count(self: Numeric, vm: *VM, values: []V) bool {
        if (values.len < 256 or values.len > std.math.maxInt(u32)) return false;
        var lo: i64 = std.math.maxInt(i32);
        var hi: i64 = std.math.minInt(i32);
        var can_fill = self.first == none;
        for (values) |v| {
            const x = self.key(v);
            if (x < std.math.minInt(i32) or x > std.math.maxInt(i32) or @trunc(x) != x) return false;
            if (@as(u64, @bitCast(x)) == 1 << 63) can_fill = false;
            const n: i64 = @intFromFloat(x);
            lo = @min(lo, n);
            hi = @max(hi, n);
            if (hi - lo > 8191) return false;
        }
        const width: usize = @intCast(hi - lo + 1);
        if (width > values.len *| 2) return false;
        const next = vm.temp().alloc(u32, width) catch return false;
        @memset(next, 0);
        const reverse = self.descending;
        for (values) |v| {
            const x: i64 = @intFromFloat(self.key(v));
            next[@intCast(if (reverse) hi - x else x - lo)] += 1;
        }
        if (can_fill) {
            var start: usize = 0;
            for (next, 0..) |n, i| {
                const index: i64 = @intCast(i);
                @memset(values[start..][0..n], V.int(if (reverse) hi - index else lo + index));
                start += n;
            }
            return true;
        }
        const input = vm.temp().dupe(V, values) catch return false;
        var total: u32 = 0;
        for (next) |*at| {
            const n = at.*;
            at.* = total;
            total += n;
        }
        for (input) |v| {
            const x: i64 = @intFromFloat(self.key(v));
            const slot = &next[@intCast(if (reverse) hi - x else x - lo)];
            values[slot.*] = v;
            slot.* += 1;
        }
        return true;
    }
};

const Order = struct {
    vm: *VM,
    callback: V,
    rooted: bool = false,
    prepared: ?*execution.Comparator = null,

    fn compare(self: Order, x: V, y: V) Error!f64 {
        const result = if (self.prepared) |call| try call.invoke(x, y) else try execution.nativeCallback(self.vm, self.callback, &.{ x, y });
        if (result.isNumber()) return result.asNum();
        // Value conversion may call user code with the result held locally.
        self.vm.gc_block += 1;
        defer self.vm.gc_block -= 1;
        return self.vm.number(result);
    }

    fn less(self: Order, x: V, y: V) Error!bool {
        if (!self.callback.is(V.undef)) return try self.compare(x, y) < 0;
        // Evaluate both conversions in order, even for identical objects.
        const a = try self.vm.string(x);
        const b = try self.vm.string(y);
        try self.vm.work(32 + @min(a.len, b.len) / 4);
        return std.mem.lessThan(u8, a, b);
    }

    fn numericRightFirst(self: Order, x: V, y: V) Error!bool {
        if (!self.callback.is(V.undef)) return try self.compare(x, y) > 0;
        try self.vm.work(8);
        if (x.tag() == .bigint) return ops.truthy(try ops.binary(self.vm, .lt, y, x));
        const a = x.asNum();
        const b = y.asNum();
        return !std.math.isNan(b) and (std.math.isNan(a) or b < a or
            (a == 0 and b == 0 and std.math.signbit(b) and !std.math.signbit(a)));
    }

    // Typed arrays use a balanced merge tree with the shorter half on
    // the left. Alternating buffers avoids a copy after every merge.
    fn typed(self: Order, out: []V, input: []V) Error!void {
        if (out.len <= 1) return;
        const half = out.len / 2;
        try self.typed(input[0..half], out[0..half]);
        try self.typed(input[half..], out[half..]);
        var a: usize = 0;
        var b = half;
        for (out) |*slot| {
            if (a == half or (b < input.len and try self.numericRightFirst(input[a], input[b]))) {
                slot.* = input[b];
                b += 1;
            } else {
                slot.* = input[a];
                a += 1;
            }
        }
    }

    // Return the length of the first monotone run. Strict descent keeps
    // equal elements in input order when reversing.
    fn natural(self: Order, values: []V) Error!usize {
        if (values.len < 2) return values.len;
        const reverse = try self.less(values[1], values[0]);
        var end: usize = 2;
        while (end < values.len and (try self.less(values[end], values[end - 1])) == reverse) end += 1;
        if (reverse) std.mem.reverse(V, values[0..end]);
        return end;
    }

    fn insert(self: Order, values: []V, sorted: usize) Error!void {
        for (sorted..values.len) |i| {
            const pivot = values[i];
            var lo: usize = 0;
            var hi = i;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                if (try self.less(pivot, values[mid])) hi = mid else lo = mid + 1;
            }
            if (lo != i) {
                @memmove(values[lo + 1 .. i + 1], values[lo..i]);
                values[lo] = pivot;
            }
        }
    }

    fn beforeBound(self: Order, comptime upper: bool, pivot: V, v: V) Error!bool {
        return if (upper) !try self.less(pivot, v) else try self.less(v, pivot);
    }

    // Exponentially search from the current end of a run, then bisect
    // the remaining interval. Both directions return a left-based index.
    fn bound(self: Order, comptime upper: bool, comptime reverse: bool, pivot: V, values: []const V) Error!usize {
        var lo: usize = 0;
        var hi = values.len;
        var step: usize = 1;
        while (step <= values.len) : (step *= 2) {
            const at = if (reverse) values.len - step else step - 1;
            const left = try self.beforeBound(upper, pivot, values[at]);
            if (left) lo = at + 1 else hi = at;
            if (left == reverse) break;
        }
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (try self.beforeBound(upper, pivot, values[mid])) lo = mid + 1 else hi = mid;
        }
        return lo;
    }
};

fn edge(comptime reverse: bool, input: []V) V {
    return if (reverse) input[input.len - 1] else input[0];
}

fn take(comptime reverse: bool, dest: *[]V, src: *[]V, n: usize) void {
    if (n == 0) return;
    const from = if (reverse) src.len - n else 0;
    const to = if (reverse) dest.len - n else 0;
    if (n == 1) {
        dest.*[to] = src.*[from];
    } else {
        @memmove(dest.*[to..][0..n], src.*[from..][0..n]);
    }
    src.* = if (reverse) src.*[0..from] else src.*[n..];
    dest.* = if (reverse) dest.*[0..to] else dest.*[n..];
}

fn remaining(comptime reverse: bool, a: []V, b: []V) bool {
    return if (reverse) a.len > 0 and b.len > 1 else a.len > 1 and b.len > 0;
}

const Sort = struct {
    order: Order,
    scratch: []V,
    threshold: usize = initial_threshold,

    fn combine(self: *Sort, comptime reverse: bool, target: []V, mid: usize) Error!void {
        var dest = target;
        var a = target[0..mid];
        var b = target[mid..];
        const smaller = if (reverse) &b else &a;
        const larger = if (reverse) &a else &b;
        const tmp = self.scratch[0..smaller.len];
        @memcpy(tmp, smaller.*);
        smaller.* = tmp;

        // Moving the larger run can overwrite the only remaining reference
        // in the snapshot. Trace just the initialized part of the buffer.
        var roots = rt.NativeRoots{ .values = tmp };
        if (self.order.rooted) roots.link(self.order.vm);
        defer if (self.order.rooted) roots.unlink(self.order.vm);

        // Trimming established the two endpoints. Reserve the final
        // element of the smaller run until its neighbors are in place.
        take(reverse, &dest, larger, 1);
        outer: while (remaining(reverse, a, b)) {
            var from_a: usize = 0;
            var from_b: usize = 0;
            while (@max(from_a, from_b) < self.threshold) {
                if (try self.order.less(edge(reverse, b), edge(reverse, a)) == reverse) {
                    take(reverse, &dest, &a, 1);
                    from_a += 1;
                    from_b = 0;
                } else {
                    take(reverse, &dest, &b, 1);
                    from_b += 1;
                    from_a = 0;
                }
                if (!remaining(reverse, a, b)) break :outer;
            }
            // A streak of wins makes a range search worthwhile. Keep
            // the threshold across merges to adapt to the input.
            self.threshold += 1;
            while (true) {
                if (self.threshold > 1) self.threshold -= 1;
                const cut_a = try self.order.bound(true, reverse, edge(reverse, b), a);
                from_a = if (reverse) a.len - cut_a else cut_a;
                take(reverse, &dest, &a, from_a);
                if (!remaining(reverse, a, b)) break :outer;
                take(reverse, &dest, &b, 1);
                if (!remaining(reverse, a, b)) break :outer;
                const cut_b = try self.order.bound(false, reverse, edge(reverse, a), b);
                from_b = if (reverse) b.len - cut_b else cut_b;
                take(reverse, &dest, &b, from_b);
                if (!remaining(reverse, a, b)) break :outer;
                take(reverse, &dest, &a, 1);
                if (!remaining(reverse, a, b)) break :outer;
                if (@max(from_a, from_b) < initial_threshold) break;
            }
            self.threshold += 1;
        }
        take(reverse, &dest, larger, larger.len);
        take(reverse, &dest, smaller, smaller.len);
    }

    fn merge(self: *Sort, values: []V, mid: usize) Error!void {
        const first = try self.order.bound(true, false, values[mid], values[0..mid]);
        if (first == mid) return;
        const right = try self.order.bound(false, true, values[mid - 1], values[mid..]);
        if (right == 0) return;
        const range = values[first .. mid + right];
        const left = mid - first;
        if (left <= right) {
            try self.combine(false, range, left);
        } else {
            try self.combine(true, range, left);
        }
    }

    // Powersort assigns each boundary the first level of a perfect binary
    // tree that separates the two run midpoints. Use doubled offsets to
    // keep half-element midpoints exact.
    fn power(total: usize, start: usize, mid: usize, end: usize) usize {
        var x = start + mid;
        var y = mid + end;
        var level: usize = 1;
        while ((x >= total) == (y >= total)) : (level += 1) {
            if (x >= total) {
                x -= total;
                y -= total;
            }
            x *= 2;
            y *= 2;
        }
        return level;
    }

    fn adaptive(self: *Sort, values: []V) Error!void {
        const n = values.len;
        const Boundary = struct { start: usize, level: usize };
        var stack: [@bitSizeOf(usize)]Boundary = undefined;
        var depth: usize = 0;
        // Distribute the remainder across runs. For example, 130 elements
        // have target lengths 32, 33, 32 and 33.
        const blocks = std.math.floorPowerOfTwo(usize, @max(1, n / 32));
        var remainder: usize = 0;
        var prev: usize = 0;
        var mid: usize = 0;
        while (mid < n) {
            remainder += n % blocks;
            const want = n / blocks + remainder / blocks;
            remainder %= blocks;
            const natural = try self.order.natural(values[mid..]);
            const end = mid + @min(n - mid, @max(want, natural));
            if (end - mid > natural) try self.order.insert(values[mid..end], natural);
            if (mid > 0) {
                const level = power(n, prev, mid, end);
                while (depth > 0 and stack[depth - 1].level > level) {
                    depth -= 1;
                    const first = stack[depth].start;
                    try self.merge(values[first..mid], prev - first);
                    prev = first;
                }
                stack[depth] = .{ .start = prev, .level = level };
                depth += 1;
            }
            prev = mid;
            mid = end;
        }
        while (depth > 0) {
            depth -= 1;
            const first = stack[depth].start;
            try self.merge(values[first..], prev - first);
            prev = first;
        }
    }
};

/// Supply the destination only for a direct call with a rootable comparator.
/// Its input array may be emptied by the first comparison.
pub fn ordinary(vm: *VM, values: []V, cmp: V, destination: ?V) Error!void {
    if (values.len < 2) return;
    const scratch: []V = if (values.len < 64) &.{} else try vm.temp().alloc(V, values.len / 2);
    var scope = rt.CallbackScope{ .roots = .{ .values = &.{ cmp, destination orelse V.undef }, .args = values } };
    if (destination != null) scope.enter(vm);
    defer if (destination != null) scope.leave(vm);
    var prepared: execution.Comparator = undefined;
    const order = Order{
        .vm = vm,
        .callback = cmp,
        .rooted = destination != null,
        .prepared = if (values.len >= 8) prepared.prepare(vm, cmp) else null,
    };
    defer if (order.prepared) |active| active.finish();
    if (values.len <= insertion_limit) return order.insert(values, 1);
    var sort = Sort{ .order = order, .scratch = scratch };
    try sort.adaptive(values);
}

pub fn typed(vm: *VM, values: []V, cmp: V) Error!void {
    if (values.len < 2) return;
    if (try Numeric.inspect(vm, cmp, values)) |plan| return (Direct{ .numeric = plan }).sort(vm, values);
    const order = Order{ .vm = vm, .callback = cmp };
    const tmp = try vm.temp().dupe(V, values);
    try order.typed(values, tmp);
}
