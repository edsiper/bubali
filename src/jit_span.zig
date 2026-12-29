//! Combine runs of dense strings, integer typed-array comparisons or copies.
//! Matching integer layouts have unique byte representations. The native
//! loop can compare a full word or vector and use the first differing byte
//! to recover the precise exit, including any pre- or post-increments.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const Object = @import("heap.zig").Object;
const Condition = @import("jit_condition.zig").Plan;
const Index = bc.Index;
const V = bc.Value;
pub const Hook = *const fn (*anyopaque, *const Program) callconv(.c) bc.Status;

const Cursor = struct {
    view: Index,
    local: Index,
    pre: bool,

    fn read(c: *const Condition, id: u8) ?Cursor {
        const get = c.nodes[id];
        if (get.op != .get) return null;
        const key = c.nodes[get.left];
        const pre = key.op == .inc;
        const src = if (pre) c.nodes[key.left] else key;
        if (src.op != .read_local or src.reg < 3) return null;
        return .{ .view = get.reg, .local = src.reg, .pre = pre };
    }
};

const Pair = struct {
    left: Cursor,
    right: Cursor,
    kind: bc.Indexed,
    in_body: bool,

    fn analyze(c: *const Condition, exit: Index) ?Pair {
        if (c.target != exit or c.reads != 2) return null;
        switch (c.op) {
            .eq, .strict_eq => if (c.on_true) return null,
            .ne, .strict_ne => if (!c.on_true) return null,
            else => return null,
        }
        const kind = c.kinds[c.left];
        if (c.kinds[c.right] != kind) return null;
        switch (kind) {
            .int8, .uint8, .int16, .uint16, .int32, .uint32 => {},
            else => return null,
        }
        const a = Cursor.read(c, c.left) orelse return null;
        const b = Cursor.read(c, c.right) orelse return null;
        const result = Pair{ .left = a, .right = b, .kind = kind, .in_body = c.writes == 0 };
        if (result.isCursor(a.view) or result.isCursor(b.view)) return null;
        var increments: u8 = 0;
        for (c.nodes[0..c.count]) |node| switch (node.op) {
            .inc => increments += 1,
            .read_local => if (node.reg != a.view and node.reg != b.view and !result.isCursor(node.reg)) return null,
            .get => {},
            else => return null,
        };
        if (increments != c.writes) return null;
        if (result.in_body) return result;
        var left = false;
        var right = false;
        for (c.stores[0..c.writes]) |store| {
            const update = c.nodes[store.value];
            if (update.op != .inc) return null;
            const src = c.nodes[update.left];
            if (src.op != .read_local or src.reg != store.reg or !result.isCursor(store.reg)) return null;
            if (store.reg == a.local) {
                if (left) return null;
                left = true;
            }
            if (store.reg == b.local) {
                if (right) return null;
                right = true;
            }
        }
        if (!left or !right) return null;
        return result;
    }

    fn isCursor(pair: Pair, reg: Index) bool {
        return pair.left.local == reg or pair.right.local == reg;
    }
};

const Bound = struct {
    cursor: Index,
    limit: Index,
    inclusive: bool,

    fn read(code: *const bc.Code, pc: Index, tail: Index) ?Bound {
        if (pc + 4 > tail) return null;
        const h = code.insts[pc..][0..4];
        if (h[0].op != .read_local or h[1].op != .read_local or h[0].a == h[1].a or
            (h[2].op != .lt and h[2].op != .le) or h[2].b != h[0].a or h[2].c != h[1].a or
            h[3].op != .if_false or h[3].b != tail + 1 or h[3].a != h[2].a or h[3].c != 1) return null;
        if (code.isBoxed(h[0].b) or code.isBoxed(h[1].b) or h[1].b < 3) return null;
        return .{ .cursor = h[0].b, .limit = h[1].b, .inclusive = h[2].op == .le };
    }
};

// Increment-only loop bodies advance on equality. An update inside the
// comparison advances even when its comparison stops the loop.
fn increment(code: *const bc.Code, pc: Index, tail: Index) ?Index {
    if (pc + 4 > tail) return null;
    const h = code.insts[pc..][0..4];
    if (h[0].op != .read_local or h[1].op != .to_numeric or h[2].op != .inc or h[3].op != .write_local or
        h[1].b != h[0].a or h[2].b != h[1].a or h[3].b != h[2].a or h[3].a != h[0].b or code.isBoxed(h[0].b)) return null;
    return h[0].b;
}

const Copy = @import("jit_copy_loop.zig").Copy;
const Join = @import("jit_string_loop.zig");
pub const Program = struct {
    tail: Index,
    op: union(enum) {
        copy: Copy,
        compare: Compare,
        join: Join,
        rows: *@import("jit_rows.zig").Program,
        string_map: *const @import("jit_string_map.zig"),
    },
    pub fn analyze(code: *const bc.Code, tail: Index, conditions: *const std.AutoHashMapUnmanaged(Index, *Condition)) ?Program {
        const head = code.insts[tail].a;
        if (head >= tail or tail + 1 >= code.insts.len) return null;
        if (conditions.count() != 0) if (Compare.analyze(code, tail, conditions)) |c| return .{ .tail = tail, .op = .{ .compare = c } };
        if (Join.analyze(code, head, tail)) |j| return .{ .tail = tail, .op = .{ .join = j } };
        const copy = Copy.analyze(code, head, tail) orelse return null;
        return .{ .tail = tail, .op = .{ .copy = copy } };
    }
};
const Compare = struct {
    pair: Pair,
    bound: Bound,
    leading: bool,
    group: u8,

    pub fn analyze(code: *const bc.Code, tail: Index, conditions: *const std.AutoHashMapUnmanaged(Index, *Condition)) ?Compare {
        const head = code.insts[tail].a;
        var pc = head;
        const leading = Bound.read(code, head, tail);
        if (leading != null) pc += 4;
        const first = conditions.get(pc) orelse return null;
        const pair = Pair.analyze(first, tail + 1) orelse return null;
        pc = first.branch + 1;
        var group: u8 = 1;
        if (pair.in_body) {
            const a = increment(code, pc, tail) orelse return null;
            if (!pair.isCursor(a)) return null;
            pc += 4;
            if (pair.left.local != pair.right.local) {
                const b = increment(code, pc, tail) orelse return null;
                if (!pair.isCursor(b) or b == a) return null;
                pc += 4;
            }
        } else {
            while (pc < tail) {
                const next = conditions.get(pc) orelse break;
                const current = Pair.analyze(next, tail + 1) orelse return null;
                if (!std.meta.eql(pair, current) or group == 64) return null;
                group += 1;
                pc = next.branch + 1;
            }
        }
        const bound = leading orelse blk: {
            const last = Bound.read(code, pc, tail) orelse return null;
            pc += 4;
            break :blk last;
        };
        if (pc != tail or !pair.isCursor(bound.cursor) or pair.isCursor(bound.limit)) return null;
        return .{ .pair = pair, .bound = bound, .leading = leading != null, .group = group };
    }
};

fn integer(v: V) ?i64 {
    if (!v.isNumber()) return null;
    const n = v.asNum();
    if (!(n >= -1 and n <= std.math.maxInt(u32) and @trunc(n) == n)) return null;
    return @intFromFloat(n);
}

fn bytes(v: V, kind: bc.Indexed, start: i64) ?[]const u8 {
    if (start < 0 or !v.isObject()) return null;
    const obj = Object.from(v);
    if (obj.directKind() != kind) return null;
    const view = obj.data.view;
    const buffer = view.direct_buffer;
    const index: usize = @intCast(start);
    if (buffer.detached or index >= view.direct_len) return null;
    const scale: u6 = @intCast(kind.scale());
    return buffer.bytes[view.offset + (index << scale) .. view.offset + (view.direct_len << scale)];
}

fn mismatch(a: []const u8, b: []const u8) usize {
    std.debug.assert(a.len == b.len);
    var i: usize = 0;
    const Block = @Vector(16, u8);
    while (i + 16 <= a.len) : (i += 16) {
        const lhs: Block = a[i..][0..16].*;
        const rhs: Block = b[i..][0..16].*;
        const different: u16 = @bitCast(lhs != rhs);
        if (different != 0) return i + @ctz(different);
    }
    if (i + 8 <= a.len) {
        const d = std.mem.readInt(u64, a[i..][0..8], .little) ^ std.mem.readInt(u64, b[i..][0..8], .little);
        if (d != 0) return i + @ctz(d) / 8;
        i += 8;
    }
    while (i < a.len and a[i] == b[i]) i += 1;
    return i;
}

pub fn run(ptr: *anyopaque, program: *const Program) callconv(.c) bc.Status {
    const f: *rt.Frame = @ptrCast(@alignCast(ptr));
    if (f.fuel_limited or f.vm.options.profile or f.vm.needsSafepoint()) return .deopt;
    const p = switch (program.op) {
        .rows => |r| return r.run(f),
        .copy => |copy| return copy.run(f),
        .join => |join| return join.run(f),
        .string_map => |map| return map.run(f),
        .compare => |*c| c,
    };
    const regs = f.registers;
    const left = p.pair.left;
    const right = p.pair.right;
    const i = integer(regs[left.local]) orelse return .deopt;
    const j = integer(regs[right.local]) orelse return .deopt;
    const limit = integer(regs[p.bound.limit]) orelse return .deopt;
    const remaining = limit + @as(i64, @intFromBool(p.bound.inclusive)) - (if (p.bound.cursor == left.local) i else j);
    if (remaining <= 0 and p.leading) return .deopt;
    const a = bytes(regs[left.view], p.pair.kind, i + @as(i64, @intFromBool(left.pre))) orelse return .deopt;
    const b = bytes(regs[right.view], p.pair.kind, j + @as(i64, @intFromBool(right.pre))) orelse return .deopt;
    const scale: u6 = @intCast(p.pair.kind.scale());
    const group: usize = p.group;
    const requested = (@as(usize, @intCast(@max(1, remaining))) + group - 1) / group;
    // Never speculate beyond either view, including the final unrolled
    // comparison. Fall back at a group boundary for out-of-bounds JS reads.
    const available = @min(@min(a.len, b.len) >> scale, 1 << 22) / group;
    const count = @min(requested, available) * group;
    if (count == 0) return .deopt;
    const len = count << scale;
    const equal = mismatch(a[0..len], b[0..len]) >> scale;
    const stop = equal < count;
    const compared = equal + @intFromBool(stop);
    const advance: i64 = @intCast(if (p.pair.in_body) equal else compared);
    if (advance != 0) {
        regs[left.local] = V.int(i + advance);
        regs[right.local] = V.int(j + advance);
    }
    f.vm.stats.register_loop_entries += 1;
    f.vm.stats.typed_spans += 1;
    f.vm.stats.typed_pairs += compared;
    if (f.vm.options.inline_counters) {
        f.vm.stats.typed_hits += 2 * compared;
        f.vm.stats.typed_conditions += compared;
    }
    return if (stop or requested <= available) .done else .deopt;
}

test "integer span mismatch identifies the first differing byte including unaligned tails" {
    const a: [85]u8 = @splat(91);
    var b = a;
    for (0..80) |len| {
        const lhs = a[1..][0..len];
        const rhs = b[3..][0..len];
        try std.testing.expectEqual(len, mismatch(lhs, rhs));
        for (0..len) |index| {
            rhs[index] ^= 0x80;
            try std.testing.expectEqual(index, mismatch(lhs, rhs));
            rhs[index] ^= 0x80;
        }
    }
}
