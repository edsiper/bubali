//! Stable sorting of private snapshots. A comparison can run arbitrary JS,
//! throw, or even disagree with an earlier comparison. Progress depends on
//! indices, never on the comparator defining a consistent order.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("value.zig").Value;
const execution = @import("execution.zig");
const ops = @import("operations.zig");

const insertion_limit = 16;
const initial_threshold = 7;

const Order = struct {
    vm: *VM,
    callback: V,

    fn compare(self: Order, x: V, y: V) Error!f64 {
        return self.vm.number(try execution.nativeCallback(self.vm, self.callback, &.{ x, y }));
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

pub fn ordinary(vm: *VM, values: []V, cmp: V) Error!void {
    if (values.len < 2) return;
    const order = Order{ .vm = vm, .callback = cmp };
    if (values.len <= insertion_limit) return order.insert(values, 1);
    var sort = Sort{ .order = order, .scratch = if (values.len < 64) &.{} else try vm.temp().alloc(V, values.len / 2) };
    try sort.adaptive(values);
}

pub fn typed(vm: *VM, values: []V, cmp: V) Error!void {
    if (values.len < 2) return;
    const order = Order{ .vm = vm, .callback = cmp };
    const tmp = try vm.temp().dupe(V, values);
    try order.typed(values, tmp);
}
