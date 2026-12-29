//! Scalar replacement at the last expression in a function. All
//! initializers have already run in source order. The fresh object
//! never escapes, and an own data property cannot invoke a prototype
//! getter. A hole, missing property or computed conversion fails the
//! proof and leaves ordinary object creation and lookup in place.
const std = @import("std");
const bc = @import("bytecode.zig");
const V = bc.Value;
const Index = bc.Index;

const Value = union(enum) { constant: V, slot: Index };

fn field(code: *const bc.Code, init: bc.Inst, key: V) ?Value {
    if (init.op == .object) {
        if (init.c == 0 or init.slot == .literal_store or !key.isString()) return null;
        for (code.tables().literals[init.d].names, 0..) |name, i| {
            if (std.mem.eql(u8, name, key.bytes())) return .{ .slot = init.b + @as(Index, @intCast(i)) };
        }
        return null;
    }
    if (init.c == 0 and init.d != 0) return null;
    const index: u32 = if (key.isString()) blk: {
        if (std.mem.eql(u8, key.bytes(), "length")) return .{ .constant = V.int(init.c) };
        break :blk @import("objects.zig").arrayIndex(key.bytes()) orelse return null;
    } else if (key.isNumber() and key.asNum() >= 0 and key.asNum() < @as(f64, @floatFromInt(init.c)) and @trunc(key.asNum()) == key.asNum())
        @intFromFloat(key.asNum())
    else
        return null;
    if (index >= init.c) return null;
    if (init.e != 0) return if (init.e == 1) .{ .slot = init.b + index } else null;
    const value = code.constants[init.b + index];
    if (value.is(V.empty)) return null;
    return .{ .constant = value };
}

pub const Plan = struct {
    result: Value,
    end: Index,

    pub fn analyze(code: *const bc.Code, joins: []const bool, pc: Index) ?Plan {
        const plan = match(code, pc) orelse return null;
        for (pc + 1..plan.end) |j| if (joins[j]) return null;
        return plan;
    }

    /// The caller proves that the chosen suffix has no incoming edges
    /// except the fallthrough from the creation of this literal.
    pub fn match(code: *const bc.Code, pc: Index) ?Plan {
        const init = code.insts[pc];
        const rest = code.insts[pc + 1 ..];
        if (rest.len < 3 or rest[0].op != .constant or rest[0].a == init.a) return null;
        const indexed = rest[1].op == .index_key;
        if (indexed and (rest.len < 4 or rest[1].b != rest[0].a or rest[1].c != init.a or rest[1].a == init.a)) return null;
        const i: Index = if (indexed) 2 else 1;
        const get = rest[i];
        const ret = rest[i + 1];
        if (get.op != .get or get.b != init.a or get.d != bc.none or get.c != rest[i - 1].a or
            ret.op != .ret or ret.a != get.a) return null;
        if (!indexed and (get.e == 0 or get.e - 1 != rest[0].b)) return null;
        const end = pc + i + 3;
        return .{ .result = field(code, init, code.constants[rest[0].b]) orelse return null, .end = end };
    }

    pub fn emit(self: Plan, as: anytype) !void {
        const source = switch (self.result) {
            .constant => |v| blk: {
                try as.constant(v);
                try as.store(0);
                break :blk @as(Index, 0);
            },
            .slot => |r| r,
        };
        try as.projectedReturn(source);
    }
};
