//! Dispatch adjacent literal cases in bytecode and inlined code.
//! Each entry in the generated table is an ordinary forward jump. A
//! miss continues at the next test, which may evaluate a computed label.
const std = @import("std");
const bc = @import("bytecode.zig");
const ir = @import("jit_inline.zig");
const recovery = @import("jit_resume.zig");
const V = bc.Value;
const Index = bc.Index;
const Table = @This();

// The index after the last case denotes a miss. Longer switches can use
// several tables. Short inlined strings already have cheap comparisons.
const limit = std.math.maxInt(u8);
const minimum = 8;
const inline_strings = 20;

indices: []u8,
keys: []V,

fn eligible(v: V) bool {
    if (v.isString()) return v.ptr(@import("value.zig").String).header.kind == .literal;
    return v.isNumber() or v.isBool() or v.nullish();
}

fn number(v: V) ?Index {
    if (!v.isNumber()) return null;
    const n = v.asNum();
    if (!(n >= 0 and n < limit * 2) or n != @trunc(n)) return null;
    return @intFromFloat(n);
}

// Sampling bounds the cost of a miss on a long string. Equal keys must
// hash alike across compilation units and for both encodings of zero.
fn bits(v: V) u64 {
    if (!v.isString()) return if (v.is(V.num(-0.0))) 0 else v.bits;
    const s = v.bytes();
    if (s.len < 4) {
        var value: u32 = 1;
        for (s) |c| value = (value << 8) | c;
        return value;
    }
    const head = std.mem.readInt(u32, s[0..4], .little);
    const tail = std.mem.readInt(u32, s[s.len - 4 ..][0..4], .little);
    const middle = std.mem.readInt(u32, s[(s.len - 4) / 2 ..][0..4], .little);
    return (@as(u64, head) << 32 | tail) ^ s.len ^ (@as(u64, middle) << 17);
}

fn hash(key: V) usize {
    const x = bits(key);
    return @truncate(((x ^ (x >> 31)) *% 0x9e3779b97f4a7c15) >> 32);
}

fn eql(x: V, y: V) bool {
    if (x.isString() and y.isString()) return x.is(y) or @import("text.zig").eq(x.bytes(), y.bytes());
    return if (x.isNumber() and y.isNumber()) x.asNum() == y.asNum() else x.is(y);
}

fn create(arena: recovery.Storage.Owned, count: usize) !*Table {
    const table = try arena.create(Table);
    const size = std.math.ceilPowerOfTwoAssert(usize, count * 4);
    const indices = try arena.alloc(u8, size);
    @memset(indices, @intCast(count));
    table.* = .{ .indices = indices, .keys = try arena.alloc(V, count) };
    return table;
}

fn find(t: *const Table, key: V) usize {
    const mask = t.indices.len - 1;
    var pos = hash(key) & mask;
    while (true) : (pos = (pos + 1) & mask) {
        const index = t.indices[pos];
        if (index == t.keys.len or eql(key, t.keys[index])) return pos;
    }
}

fn insert(t: *Table, i: usize, key: V) void {
    t.keys[i] = key;
    const slot = &t.indices[t.find(key)];
    if (slot.* == t.keys.len) slot.* = @intCast(i); // First label wins.
}

pub fn choose(t: *const Table, raw: u64) callconv(.c) usize {
    return t.indices[t.find(.{ .bits = raw })];
}

pub const Region = struct {
    start: Index,
    end: Index,
    reg: Index,
    upper: Index,

    pub noinline fn emit(r: Region, a: std.mem.Allocator, storage: *?*recovery.Storage, code: *const bc.Code, as: anytype) !void {
        const count = (r.end - r.start) / 3;
        const src: recovery.Source = .{ .input = r.reg };
        if (r.upper <= count * 2) {
            // Fill backwards so duplicate labels select the first case.
            var labels: [2 * limit]Index = undefined;
            @memset(labels[0..r.upper], r.end);
            var i = r.end;
            while (i > r.start) {
                i -= 3;
                const key = code.constants[code.insts[i].b];
                labels[number(key).?] = code.insts[i + 2].b;
            }
            const misses = try as.switchIndex(src, r.upper);
            for (labels[0..r.upper]) |label| try as.jumpTo(label);
            for (misses) |miss| as.resolveCall(miss);
            return;
        }
        const saved = try recovery.Storage.ensure(a, storage);
        const table = try create(saved.owned(), count);
        try as.switchTable(src, table, 0);
        for (0..count) |i| {
            const pc = r.start + 3 * i;
            table.insert(i, code.constants[code.insts[pc].b]);
            try as.jumpTo(code.insts[pc + 2].b);
        }
    }
};

pub fn analyze(code: *const bc.Code, joins: []const bool, pc: Index) ?Region {
    if (code.insts.len - pc <= 3 * minimum or code.insts[pc + 1].op != .strict_eq) return null;
    const reg = code.insts[pc + 1].b;
    var i = pc;
    var upper: Index = 0;
    while (code.insts.len - i > 3 and i - pc < 3 * limit) : (i += 3) {
        if ((i != pc and joins[i]) or joins[i + 1] or joins[i + 2]) break;
        const v = code.insts[i];
        const cmp = code.insts[i + 1];
        const eq = code.insts[i + 2];
        // testJump records the start of the condition and the first
        // temporary that can be discarded on either successor.
        if (v.op != .constant or v.c != 0 or cmp.op != .strict_eq or cmp.b != reg or cmp.c != v.a or
            eq.op != .if_true or eq.a != cmp.a or eq.c != 1 or eq.d != i + 1 or eq.e <= reg or
            v.a < eq.e or cmp.a < eq.e or eq.b <= i + 2) break;
        const key = code.constants[v.b];
        if (!eligible(key)) break;
        upper = if (number(key)) |n| @max(upper, 1 + n) else bc.none;
    }
    if (i - pc < 3 * minimum) return null;
    return .{ .start = pc, .end = i, .reg = reg, .upper = upper };
}

// Only the fused predicate and its own taken edge may disappear. The
// join still resolves that edge and performs its original parallel copies.
fn caseKey(s: ir.Step, next: ir.Step, values: []const recovery.Source) ?V {
    const edge = s.branch orelse return null;
    if (s.invert or s.before != null or s.alternate != null or s.insertion != null or
        next.op != .edge or next.op.edge != edge or next.x != s.result or edge.branch != null or
        edge.condition != .yes or edge.copy_at != 0 or edge.primitive != null) return null;
    switch (s.op) {
        .identity, .strict => {},
        .compare => |op| if (op != .strict_eq) return null,
        else => return null,
    }
    if (values[s.y] != .literal) return null;
    const key = values[s.y].literal;
    // literalEquality turns an exact nonzero number into a bit comparison.
    if (s.op == .identity and (!key.isNumber() or key.asNum() == 0 or std.math.isNan(key.asNum()))) return null;
    return if (eligible(key)) key else null;
}

pub noinline fn lower(as: anytype, g: *const ir.Graph, steps: []const ir.Step, arena: recovery.Storage.Owned) !usize {
    if (steps.len < minimum * 2) return 0;
    const first = steps[0];
    const values = g.sources.items;
    const src = values[first.x];
    if (src == .global) return 0;
    var order: [limit]u8 = @splat(limit);
    var count: usize = 0;
    var dense = true;
    var upper: usize = 0;
    while (count < limit and count * 2 + 1 < steps.len) : (count += 1) {
        const i = count * 2;
        if (steps[i].x != first.x) break;
        const key = caseKey(steps[i], steps[i + 1], values) orelse break;
        const n = number(key) orelse limit;
        if (n >= limit or order[n] != limit) {
            dense = false;
            // Only a strict helper call has a live register mask.
            if (first.op != .strict) return 0;
        } else {
            order[n] = @intCast(count);
            upper = @max(upper, n + 1);
        }
    }
    if (count < minimum) return 0;
    if (dense and upper == count) {
        const misses = try as.switchIndex(src, @intCast(count));
        for (order[0..count]) |i| steps[2 * @as(usize, i)].branch.?.branch = try as.decisionJump();
        for (misses) |miss| as.resolveCall(miss);
    } else {
        if (first.op != .strict or count < inline_strings) return 0;
        const table = try create(arena, count);
        try as.switchTable(src, table, first.live_regs);
        for (0..count) |i| {
            const s = steps[i * 2];
            table.insert(i, values[s.y].literal);
            s.branch.?.branch = try as.decisionJump();
        }
    }
    return count * 2;
}

test "literal dispatch retains the first matching case and checks collisions" {
    var storage = recovery.Storage{ .arena = .init(std.testing.allocator) };
    defer storage.arena.deinit();
    const a = storage.arena.allocator();
    const one = try V.literal(a, "abcd11MMMM11wxyz");
    const two = try V.literal(a, "abcd22MMMM22wxyz");
    const miss = try V.literal(a, "abcd33MMMM33wxyz");
    try std.testing.expectEqual(bits(one), bits(two));
    try std.testing.expectEqual(bits(one), bits(miss));
    const keys = [_]V{ one, V.num(-0.0), two, V.zero, V.nan, V.nil, V.no, one };
    const table = try create(storage.owned(), keys.len);
    for (keys, 0..) |v, i| table.insert(i, v);
    const copy = try V.literal(a, one.bytes());
    try std.testing.expectEqual(0, table.choose(copy.bits));
    try std.testing.expectEqual(1, table.choose(V.zero.bits));
    try std.testing.expectEqual(2, table.choose(two.bits));
    try std.testing.expectEqual(5, table.choose(V.nil.bits));
    try std.testing.expectEqual(6, table.choose(V.no.bits));
    for ([_]V{ miss, V.nan, V.undef, V.yes, V.int(1) }) |v| {
        try std.testing.expectEqual(keys.len, table.choose(v.bits));
    }
}
