//! A read-only prefix of an ordinary vector loop can use independent
//! accumulators if every addition is exact. The region guards have already
//! checked the unit step, bounds, backing storage and absence of sharing.
//! A failed group leaves its first index for the ordered pair/scalar loop.
const std = @import("std");
const bc = @import("bytecode.zig");
const loop = @import("jit_loop.zig");
const vector = @import("jit_vector.zig");
const invalid = 255;

pub const Plan = struct {
    counter: u8,
    sum: u8,
    dot: bool,
    save: u16 = 0,

    /// Only accept sum += x[i] or sum += x[i] * y[i]. An additional
    /// read can have a hole or getter even if its result is unused.
    pub fn analyze(p: *const vector.Plan, src: *const loop.Plan) ?Plan {
        const cpu = @import("builtin").cpu;
        if (comptime cpu.arch == .x86_64 and !cpu.has(.x86, .sse4_1)) return null;
        if (p.write != invalid or p.accumulate == invalid or src.num_calls != 0 or
            src.iterator_index != 0 or src.spilled or src.output != null or
            src.countdown != bc.none or src.num_regions > 2) return null;
        for (src.regions[0..src.num_regions]) |r| {
            if (r.write or (r.kind != .dense and r.kind != .float64)) return null;
        }
        const update = src.nodes[p.accumulate].next;
        const add = src.nodes[update];
        if (add.op != .add) return null;
        const dot = src.num_regions == 2;
        const term = src.nodes[add.right];
        if (dot and term.op != .mul) return null;
        const a = if (dot) term.left else add.right;
        const b = if (dot) term.right else invalid;
        if (src.nodes[a].op != .get or src.nodes[a].left != p.index) return null;
        if (dot and (src.nodes[b].op != .get or src.nodes[b].left != p.index or
            src.nodes[a].reg == src.nodes[b].reg)) return null;
        var plan = Plan{ .counter = src.nodes[p.index].slot, .sum = src.nodes[p.accumulate].slot, .dot = dot };
        for (src.nodes[0..src.len], 0..) |n, i| {
            if (i == src.comparison or i == p.step or i == update or i == add.right or i == a or i == b) continue;
            switch (n.op) {
                .read_local, .constant, .array, .index_key, .to_key => {},
                else => return null,
            }
            if (n.pinned() and n.slot != invalid) {
                if (n.slot >= 10) return null;
                plan.save |= @as(u16, 1) << @intCast(n.slot);
            }
        }
        return plan;
    }

    pub fn address(p: Plan) usize {
        return if (p.dot) @intFromPtr(&product) else @intFromPtr(&simple);
    }
};

// The two integer return registers carry the next index and the exact
// accumulator bits. These leaf routines neither allocate nor enter the VM.
const Result = extern struct { next: usize, bits: u64 };
const Base = [*]const u8;
const width = @min(8, std.simd.suggestVectorLength(f64) orelse 2);
const Vec = @Vector(width, f64);
const limit = @import("jit_reduction.zig").Plan.word_limit;

inline fn load(base: Base, i: usize) Vec {
    return @as(*align(1) const Vec, @ptrCast(base + i * 8)).*;
}

fn fold(comptime dot: bool, end: usize, start: usize, a: Base, b: Base, initial: f64) Result {
    // |initial| < 2^52 plus at most 2^20 terms of magnitude below
    // 2^32 keeps every partial sum within 2^53. Starting at -0 could
    // preserve its sign through a series of -0 terms. Keep that ordered.
    const bits: u64 = @bitCast(initial);
    if (!(@abs(initial) < 0x1p52 and @trunc(initial) == initial) or bits == 0x8000000000000000)
        return .{ .next = start, .bits = bits };
    var i = start;
    var sums: [2]Vec = @splat(@splat(0));
    const bound = @min(end, start + limit);
    outer: while (i + 2 * width <= bound) {
        inline for (0..2) |k| {
            const x = load(a, i);
            // Check the rounded product itself. The ordered range test
            // also rejects all tagged values, holes, infinities and NaNs.
            const term = if (dot) x * load(b, i) else x;
            if (!@reduce(.And, @abs(term) < @as(Vec, @splat(0x1p32))) or
                !@reduce(.And, term == @trunc(term))) break :outer;
            sums[k] += term;
            i += width;
        }
    }
    return .{ .next = i, .bits = @bitCast(initial + @reduce(.Add, sums[0] + sums[1])) };
}

fn simple(end: usize, start: usize, a: Base, b: Base, total: f64) callconv(.c) Result {
    return fold(false, end, start, a, b, total);
}

fn product(end: usize, start: usize, a: Base, b: Base, total: f64) callconv(.c) Result {
    return fold(true, end, start, a, b, total);
}

test "exact prefix stops before a failing group and keeps the initial sign" {
    const expectEqual = std.testing.expectEqual;
    var x: [4 * width]f64 = @splat(0xffffffff);
    var y: [x.len]f64 = @splat(-1);
    const a: Base = @ptrCast(&x);
    const b: Base = @ptrCast(&y);
    const initial = 0x1p52 - 1;
    for ([_]f64{ -0.0, 0.25, 0x1p52, -0x1p52, std.math.nan(f64), std.math.inf(f64) }) |bias| {
        const r = simple(x.len, 0, a, a, bias);
        try expectEqual(0, r.next);
        try expectEqual(@as(u64, @bitCast(bias)), r.bits);
    }
    const full = simple(x.len, 0, a, a, initial);
    try expectEqual(x.len, full.next);
    try expectEqual(initial + @as(f64, @floatFromInt(x.len)) * 0xffffffff, @as(f64, @bitCast(full.bits)));
    for ([_]f64{ @bitCast(@import("value.zig").Value.empty.bits), 0x1p32, -0x1p32, 1.5, std.math.inf(f64) }) |bad| {
        for (&x, 0..) |*slot, i| {
            slot.* = bad;
            const done = i - i % width;
            for ([_]Result{ simple(x.len, 0, a, a, initial), product(x.len, 0, a, b, -initial) }, 0..) |r, op| {
                try expectEqual(done, r.next);
                const expected = initial + @as(f64, @floatFromInt(done)) * 0xffffffff;
                try expectEqual(if (op == 0) expected else -expected, @as(f64, @bitCast(r.bits)));
            }
            slot.* = 0xffffffff;
        }
    }
}
