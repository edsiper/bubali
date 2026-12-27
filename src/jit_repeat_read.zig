//! Reuse an own-property read or its layout guard on the fall-through side of a
//! conditional. Only a direct data hit is pure. When the guard misses,
//! a getter or proxy may change the object, so emit both reads in order.
const std = @import("std");
const bc = @import("bytecode.zig");
const Index = bc.Index;
const V = bc.Value;

pub const Plan = struct {
    code: *const bc.Code,
    offsets: []u32,
    first: Index,
    branch: Index,
    last: Index,
    reload_from: Index = bc.none,
    sibling: ?bc.PropertyEntry = null,

    pub fn analyze(code: *const bc.Code, offsets: []u32, joins: []const bool, locals: @import("jit_locals.zig"), pc: Index) ?Plan {
        const sequence = code.insts;
        const read = sequence[pc];
        if (pc + 2 >= sequence.len or read.op != .get or read.e == 0 or
            read.d != bc.none or read.a == read.b) return null;
        const key = code.constants[read.e - 1];
        if (!key.isString()) return null;
        var at = pc + 1;
        const test_start = sequence[at];
        if (test_start.op == .constant) {
            if (at + 2 >= sequence.len or test_start.c == 1 or test_start.a == read.b or test_start.a == read.a) return null;
            const cmp = sequence[at + 1];
            const strict = cmp.op == .strict_eq or cmp.op == .strict_ne;
            const value = code.constants[test_start.b];
            // Abstract equality with null or undefined never coerces the
            // other operand. Only strict equality is safe for booleans.
            if ((!strict and cmp.op != .eq and cmp.op != .ne) or
                (!value.nullish() and !(strict and value.isBool())) or cmp.a == read.b) return null;
            if (!(cmp.b == read.a and cmp.c == test_start.a) and
                !(cmp.c == read.a and cmp.b == test_start.a)) return null;
            at += 2;
            const use = sequence[at];
            if ((use.op != .if_true and use.op != .if_false) or use.a != cmp.a or use.c != 1) return null;
        } else {
            switch (test_start.op) {
                .if_true, .if_false, .if_nullish, .if_not_nullish, .if_defined => {},
                else => return null,
            }
            if (test_start.a != read.a) return null;
        }
        const branch = at;
        at += 1;
        var reload_from: Index = bc.none;
        // Compound assignments commonly reload an accumulator before
        // the second receiver. Only a definitely initialized local can
        // be copied without another TDZ check or an observable effect.
        while (at + 1 < sequence.len and sequence[at].op == .read_local and sequence[at + 1].op == .read_local) : (at += 1) {
            const extra = sequence[at];
            if (at - branch > 3 or extra.a == read.a or extra.b == read.a or code.isBoxed(extra.b) or !locals.ready(at, extra.b))
                return null;
        }
        var second_base = read.b;
        if (at < sequence.len and (sequence[at].op == .read_local or sequence[at].op == .read_up)) {
            // The compiler may have copied the receiver into a temporary.
            // The source must be identical and must still dominate the
            // first access. Neither the condition nor the load can change it.
            const local = sequence[at];
            if (local.a == read.a or pc == 0 or joins[pc]) return null;
            var before = pc - 1;
            if (sequence[before].op == .constant and sequence[before].c == 1) {
                if (before == 0 or joins[before]) return null;
                before -= 1;
            }
            const prior = sequence[before];
            if (prior.op != local.op or prior.a != read.b or prior.b != local.b) return null;
            second_base = local.a;
            reload_from = read.b;
            if (at > branch + 1) {
                if (local.op != .read_local or code.isBoxed(local.b)) return null;
                for (sequence[branch + 1 .. at]) |extra| if (extra.a == local.b) return null;
                reload_from = local.b;
            }
            if (local.op == .read_local) {
                if (local.b == read.a or (local.a == local.b and code.isBoxed(local.b))) return null;
                if (branch != pc + 1 and (local.b == test_start.a or local.b == sequence[branch - 1].a)) return null;
            }
            at += 1;
        }
        if (at < sequence.len and sequence[at].op == .constant and sequence[at].c == 1) at += 1;
        if (at >= sequence.len) return null;
        const again = sequence[at];
        if (again.op != .get or again.e == 0 or again.d != bc.none or again.b != second_base) return null;
        const other = code.constants[again.e - 1];
        if (!other.isString()) return null;
        var sibling: ?bc.PropertyEntry = null;
        if (!std.mem.eql(u8, key.bytes(), other.bytes())) {
            // Both slots are plain data on exactly the same guarded
            // layout. No JavaScript can run in the fallthrough test.
            const entry = @import("jit_field_reads.zig").entry;
            const a = entry(code, read) orelse return null;
            const b = entry(code, again) orelse return null;
            if (a.shape != b.shape) return null;
            sibling = b;
        }
        for (joins[pc + 1 .. at + 1]) |join| if (join) return null;
        return .{ .code = code, .offsets = offsets, .first = pc, .branch = branch, .last = at, .reload_from = reload_from, .sibling = sibling };
    }

    pub fn hot(p: *const Plan, as: anytype, known: []bool) !void {
        const sequence = p.code.insts;
        const read = sequence[p.first];
        const use = sequence[p.branch];
        known[read.a] = false;
        known[read.b] = false;
        if (p.branch > p.first + 1) {
            const constant = sequence[p.first + 1];
            const value = p.code.constants[constant.b];
            const cmp = sequence[p.branch - 1];
            try as.constant(value);
            try as.store(constant.a);
            known[constant.a] = false;
            try as.singletonEqual(cmp, read.a, value, cmp.op == .strict_eq or cmp.op == .strict_ne, use);
            // The branch consumes the comparison flags. The original
            // property value remains intact in its frame slot.
            known[cmp.a] = false;
        } else if (p.sibling != null and (use.op == .if_true or use.op == .if_false)) {
            try as.siblingTest(use);
        } else try p.testValue(as, use);
        if (p.reload_from != bc.none) {
            var load = p.last - 1;
            if (sequence[load].op == .constant) load -= 1;
            for (sequence[p.branch + 1 .. load]) |extra| {
                try as.move(extra.a, extra.b);
                known[extra.a] = false;
            }
            try as.move(sequence[load].a, p.reload_from);
            known[sequence[load].a] = false;
        }
        const dst = sequence[p.last].a;
        if (p.sibling) |slot| {
            const get = sequence[p.last];
            const cache = get.cache().?;
            cache.compiled_shapes = 1;
            cache.compiled_paths = 0;
            try as.readSibling(slot, dst);
        } else try as.move(dst, read.a);
        known[dst] = false;
    }

    fn testValue(p: *const Plan, as: anytype, use: bc.Inst) !void {
        if (use.op == .if_true or use.op == .if_false) {
            try as.truthTest(use, false);
        } else try as.condition(use, p.branch);
    }

    /// The first read has already executed. Preserve separate addresses
    /// for resuming at any instruction after that read, including a branch
    /// whose Boolean has already been materialized.
    pub fn cold(p: *const Plan, as: anytype) !void {
        const sequence = p.code.insts;
        const use = sequence[p.branch];
        const read = sequence[p.first];
        if (p.branch > p.first + 1) {
            const constant = sequence[p.first + 1];
            const cmp = sequence[p.branch - 1];
            const value = p.code.constants[constant.b];
            p.offsets[p.first + 1] = as.position();
            try as.constant(value);
            try as.store(constant.a);
            p.offsets[p.branch - 1] = as.position();
            try as.singletonEqual(cmp, read.a, value, cmp.op == .strict_eq or cmp.op == .strict_ne, null);
            p.offsets[p.branch] = as.position();
            try as.booleanBranch(use);
        } else {
            p.offsets[p.branch] = as.position();
            try p.testValue(as, use);
        }
        // A getter on the miss path can change a captured binding,
        // including the very local or upvalue used as the receiver.
        for (sequence[p.branch + 1 .. p.last], p.branch + 1..) |ins, pc| {
            p.offsets[pc] = as.position();
            if (ins.op != .constant) try as.slow(ins.op, @intCast(pc));
        }
        p.offsets[p.last] = as.position();
        try as.slow(.get, p.last);
    }
};

test "conditional siblings reload changed bindings and preserve getters at both PCs" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try @import("vm.zig").Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[],o={ok:"yes",value:11},wide={ok:1,a:2,b:3,c:4,d:5,e:6,f:7,g:8,value:13};
        \\function read(x){if(x.ok)return x.value;return 0}
        \\function take(x){if(x.ok!=null)return x.value;return 0}
        \\function captured(x){return [function(){if(x.ok)return x.value;return 0},v=>{x=v}]}
        \\let [pick,replace]=captured(o),v=0;
        \\for(let i=0;i<500;i++)v+=read.call(null,o)+take.call(null,wide)+pick.call(null);
        \\log.push(v);
        \\Object.defineProperty(o,"ok",{get(){log.push("ok");replace({ok:true,value:17});return 2}});
        \\log.push(pick(),read(o),pick());
        \\Object.defineProperty(wide,"value",{get(){log.push("bad");throw "stop"}});
        \\try{take(wide)}catch(e){log.push(e)}
        \\wide.ok=null;
        \\log.push(take(wide));
        \\log.join()
    , "conditional-siblings.js");
    try std.testing.expectEqualStrings("17500,ok,ok,17,11,17,bad,stop,0", result.bytes());
    try std.testing.expect(vm.stats.grouped_reads >= 2);
}
