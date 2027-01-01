//! Literal materialization in baseline and inlined frames. Inputs are
//! already evaluated in source order. No property lookup or conversion
//! can run JS while a fresh result is being initialized.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const Object = @import("heap.zig").Object;
const recovery = @import("jit_resume.zig");
const V = bc.Value;

pub fn inputCount(ins: bc.Inst) bc.Index {
    return if (ins.op == .array and ins.e == 0) 0 else ins.c;
}

pub inline fn array(vm: *rt.Engine, code: *bc.Code, ins: bc.Inst, inputs: []const V) rt.Error!V {
    if (ins.slot == .literal_store) {
        const field = &ins.payload.literal_store.array_field;
        // The only consumer of this temporary is the enclosing object.
        // An actual array always produces an object, even for a holey
        // or empty input. Keep V.empty reserved for native side exits.
        if (field.code != null and !field.accessed) return V.undef;
    }
    // Borrow only the owning program's constant slice. Dynamic inputs
    // may point into a temporary spill area and must always be copied.
    const values = if (ins.c == 0) &.{} else if (ins.e != 0) inputs else code.constants[ins.b..][0..ins.c];
    const v = try vm.heap.literalArray(vm.proto(.array), values, ins.d, if (ins.e != 0) null else code.owner, ins.feedback == .number);
    if (vm.options.dialect.native_syntax) Object.from(v).observeLiteral(values);
    return v;
}

pub inline fn object(vm: *rt.Engine, code: *bc.Code, ins: bc.Inst, inputs: []const V) rt.Error!V {
    if (ins.c == 0) return vm.heap.plainRecord(vm.proto(.object));
    const site = &code.tables().literals[ins.d];
    if (ins.slot == .literal_store) {
        const store = ins.payload.literal_store;
        const field = &store.array_field;
        // A later initializer can re-enter this site or read an earlier
        // result. The saved operand tells us what this invocation did.
        if (inputs[field.index].is(V.undef)) {
            std.debug.assert(field.code == code and inputs.len == field.layout.names.len);
            return vm.heap.deferredRecord(vm.proto(.object), store, inputs);
        }
        const result = try vm.heap.createRecord(vm.proto(.object), site, inputs, .literal, 0);
        // Use the first ordinary allocation to establish the layout.
        // Limited heaps must charge the array at its original instruction.
        if (field.code == null and code.owner != null and vm.heap.budget == null) {
            if (site.layout) |layout| if (@import("shapes.zig").inlineSlots(layout.id)) {
                field.layout = layout;
                field.code = code;
            };
        }
        return result;
    }
    return vm.heap.createRecord(vm.proto(.object), site, inputs, .literal, 0);
}

/// Materialization has already published the empty target. Check all
/// descriptors before changing it. A miss resumes at the copy itself
/// with both evaluated operands, including the original destination.
pub const Copy = struct {
    target: recovery.Source,
    source: recovery.Source,
    assign: bool,
    proof: @import("objects.zig").AssignProof = .{},

    pub fn commit(f: *rt.Frame, plan: *Copy, spills: [*]const V) callconv(.c) u64 {
        const target = plan.target.read(f, spills);
        const source = plan.source.read(f, spills);
        const copied = @import("objects.zig").copyRecord(f.vm, target, source, plan.assign, &plan.proof) catch |err| {
            f.failure = err;
            return V.empty.bits;
        };
        return if (copied) target.bits else V.empty.bits;
    }
};

/// Fresh storage that both backends can take from a partly filled page.
/// The operand is the layout, the shared store of a record with a deferred
/// array or the length of a short array. A receiver also has a prototype.
pub const Fresh = enum {
    record,
    pair,
    receiver,
    deferred_record,
    deferred_pair,
    array,

    pub fn pool(comptime kind: Fresh) []const u8 {
        return switch (kind) {
            .record, .receiver, .deferred_record => "objects",
            .pair, .deferred_pair => "pairs",
            .array => "small_arrays",
        };
    }

    pub fn deferred(kind: Fresh) bool {
        return kind == .deferred_record or kind == .deferred_pair;
    }

    /// Safe builds keep a lock in each list. All its bits are clear until
    /// a caller takes it.
    pub fn listLock() ?u32 {
        const List = std.ArrayList(V);
        const empty: List = .empty;
        if (@sizeOf(@TypeOf(empty.pointer_stability)) == 0) return null;
        std.debug.assert(@backingInt(empty.pointer_stability.state) == 0 and @sizeOf(@TypeOf(empty.pointer_stability)) == 8);
        return Object.items_offset + @offsetOf(List, "pointer_stability");
    }

    /// The constant part of a new object. Backends store the other fields.
    pub fn model(comptime kind: Fresh) Object {
        return .{
            .header = .{ .kind = .object, .storage = switch (kind) {
                .record, .receiver, .deferred_record => .record,
                .pair, .deferred_pair => .pair,
                .array => .small_array,
            } },
            .proto = V.nil,
            .data = if (kind == .array) .{ .array = .{ .elements = .embedded } } else .{ .ordinary = undefined },
        };
    }
};

/// What a literal site allocates, according to its current feedback.
const Target = union(enum) {
    // The enclosing literal is the only reader of this array.
    hidden: *const ArrayField,
    deferred: *const memory.Properties.Store,
    record: struct { layout: *shapes.Layout, site: ?*const bc.Literal },
    array,

    const memory = @import("heap.zig");
    const shapes = @import("shapes.zig");
    const ArrayField = memory.Properties.ArrayField;

    fn find(vm: *rt.Engine, code: *const bc.Code, ins: bc.Inst) ?Target {
        const table = vm.heap.shapes_table orelse return null;
        if (vm.heap.budget != null or vm.options.profile) return null;
        if (ins.slot == .literal_store) {
            const store = ins.payload.literal_store;
            const field = &store.array_field;
            if (field.code == null or field.accessed) return null;
            if (ins.op == .array) return .{ .hidden = field };
            return if (field.layout.names.len == ins.c) .{ .deferred = store } else null;
        }
        if (ins.op == .array) return if (@max(ins.c, ins.d) <= shapes.inline_count and !vm.options.dialect.native_syntax) .array else null;
        if (ins.c > shapes.record_capacity) return null;
        const site = if (ins.c == 0) null else &code.tables().literals[ins.d];
        const layout = if (site) |s| s.layout orelse return null else &table.root;
        if (layout.table != table or !shapes.inlineSlots(layout.id) or layout.wider != null or layout.names.len != ins.c) return null;
        if (site) |s| if (s.sparse_indices) return null;
        if (layout.inline_capacity != shapes.pair_count and layout.inline_capacity != shapes.record_capacity) return null;
        if (ins.c > layout.inline_capacity) return null;
        return .{ .record = .{ .layout = layout, .site = site } };
    }

    // Fields whose representation the layout does not accept blindly.
    fn checks(layout: *const shapes.Layout) u32 {
        return ((@as(u32, 1) << @intCast(layout.names.len)) - 1) & ~layout.generic;
    }

    /// Leave the value in the result register. All guards come before the
    /// slot is taken. No call or exit follows until every field is stored.
    fn emit(target: Target, as: anytype, code: *const bc.Code, ins: bc.Inst, inputs: anytype, misses: *std.ArrayList(u32)) !void {
        switch (target) {
            .hidden => |field| {
                try as.freshFlag(&field.accessed, misses);
                return as.constant(V.undef);
            },
            .deferred => |store| {
                const field = &store.array_field;
                try as.freshUndefined(inputs.at(field.index), misses);
                const small = field.layout.inline_capacity == shapes.pair_count;
                try as.freshPoint(store);
                try as.freshSlot(if (small) .deferred_pair else .deferred_record, misses);
                for (0..ins.c) |i| try as.freshField(Object.payloadOffset(.ordinary), i, if (i == field.index) .{ .literal = V.empty } else inputs.at(i));
            },
            .record => |record| {
                const layout = record.layout;
                var check = checks(layout);
                while (check != 0) : (check &= check - 1) {
                    const slot = @ctz(check);
                    try as.freshNumber(inputs.at(slot), layout.doubles & (@as(u32, 1) << @intCast(slot)) == 0, misses);
                }
                try as.freshPoint(layout);
                if (record.site) |site| try as.freshLayout(&site.layout, misses);
                try as.freshSlot(if (layout.inline_capacity == shapes.pair_count) .pair else .record, misses);
                for (0..ins.c) |i| try as.freshField(Object.payloadOffset(.ordinary), i, inputs.at(i));
            },
            .array => {
                try as.freshCount(ins.c);
                try as.freshSlot(.array, misses);
                for (0..ins.c) |i| try as.freshField(Object.local_offset, i, if (ins.e == 0) .{ .literal = code.constants[ins.b + i] } else inputs.at(i));
            },
        }
        try as.freshValue();
    }
};

/// Allocate a literal in machine code outside an inlined region.
pub fn emit(as: anytype, code: *const bc.Code, ins: bc.Inst, pc: bc.Index) !bool {
    if (as.hooks.counters == null or as.hooks.tier_controls) return false;
    const target = Target.find(as.hooks.engine orelse return false, code, ins) orelse return false;
    var misses: std.ArrayList(u32) = .empty;
    defer misses.deinit(as.allocator);
    const inputs: struct {
        first: bc.Index,
        fn at(self: @This(), i: usize) recovery.Source {
            return .{ .input = self.first + @as(bc.Index, @intCast(i)) };
        }
    } = .{ .first = ins.b };
    try target.emit(as, code, ins, inputs, &misses);
    try as.store(ins.a);
    const done = try as.decisionJump();
    for (misses.items) |at| as.resolveCall(at);
    try as.slow(ins.op, pc);
    as.resolveCall(done);
    return true;
}

pub const Plan = struct {
    code: *bc.Code,
    pc: bc.Index,
    inputs: recovery.Inputs,

    /// The same allocation with SSA operands. The helper handles a miss
    /// from the beginning, including one caused by a pending collection.
    pub fn lower(plan: *const Plan, as: anytype, live: u16, misses: *std.ArrayList(u32)) !void {
        const address = @intFromPtr(&commit);
        const ins = plan.code.insts[plan.pc];
        const target = (if (as.hooks.counters == null or as.hooks.tier_controls) null else if (as.hooks.engine) |vm| Target.find(vm, plan.code, ins) else null) orelse
            return as.ssaLeaf(live, @intFromPtr(plan), address, misses);
        var local: std.ArrayList(u32) = .empty;
        defer local.deinit(as.allocator);
        try as.pendingCollection(&local);
        try target.emit(as, plan.code, ins, plan.inputs, &local);
        const done = try as.decisionJump();
        for (local.items) |at| as.resolveCall(at);
        try as.ssaLeaf(live, @intFromPtr(plan), address, misses);
        as.resolveCall(done);
    }

    pub inline fn create(plan: *const Plan, f: *rt.Frame, spills: [*]const V) rt.Error!V {
        const ins = plan.code.insts[plan.pc];
        var scratch: [recovery.max_frame]V = undefined;
        const items = plan.inputs.read(f, spills, scratch[0..inputCount(ins)]);
        return switch (ins.op) {
            .object => object(f.vm, plan.code, ins, items),
            .array => array(f.vm, plan.code, ins, items),
            else => unreachable,
        };
    }

    pub fn commit(f: *rt.Frame, plan: *const Plan, spills: [*]const V) callconv(.c) u64 {
        // Only baseline may collect, after every live value has a root.
        // A miss at this point resumes at the literal itself. Once the
        // object is published all later exits recover the same identity.
        // Literal creation itself never uses VM scratch. A preceding
        // operation's scratch cleanup can wait until the next poll.
        if (f.vm.needsCollection()) return V.empty.bits;
        const result = plan.create(f, spills) catch |err| {
            f.failure = err;
            return V.empty.bits;
        };
        f.needs_poll = true;
        return result.bits;
    }
};

test "failed deferred array allocation can be retried without losing the record" {
    var fail = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var vm = try rt.Engine.init(fail.allocator(), .{});
    defer vm.deinit();
    const other = try vm.createRealm();
    const first = vm.enterRealm(other);
    const value = try vm.eval("function make(){return {list:[0,1,2,3,4], n:7}} make();make()", "retry.js");
    _ = vm.enterRealm(first);
    const obj = Object.from(value);
    try std.testing.expect(obj.deferredArray());
    try std.testing.expectEqual(@as(usize, 2), obj.inlineSlots().len);

    // Make the next allocation grow the tracking array.
    while (vm.heap.live < vm.heap.members.len) _ = try vm.heap.plainRecord(V.nil);
    fail.fail_index = fail.alloc_index;
    fail.resize_fail_index = fail.resize_index;
    try std.testing.expectError(error.OutOfMemory, vm.get(value, "list"));
    try std.testing.expect(obj.deferredArray() and vm.realm == first);
    try std.testing.expect(obj.props.get("list").?.value.is(V.empty));
    fail.fail_index = std.math.maxInt(usize);
    fail.resize_fail_index = std.math.maxInt(usize);
    try vm.collect();
    const list = try vm.get(value, "list");
    try std.testing.expect(Object.from(list).realm == other and vm.realm == first);
    try std.testing.expect((try vm.get(value, "list")).is(list));
    try std.testing.expect((try vm.get(value, "n")).is(V.int(7)));
}

test "SSA literal commit separates pending safepoints from terminal allocation failures" {
    var fail = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var vm = try rt.Engine.init(fail.allocator(), .{});
    defer vm.deinit();
    try vm.safepoint();

    var f: rt.Frame = undefined;
    f.vm = &vm;
    f.failure = null;
    f.needs_poll = false;
    var code: bc.Code = undefined;
    var body = [_]bc.Inst{.{ .op = .array, .d = 256, .e = 1 }};
    code.insts = &body;
    const plan = Plan{ .code = &code, .pc = 0, .inputs = .{ .mapped = &.{} } };
    const spills = [_]V{V.undef};
    vm.gc_requested = true;
    const live = vm.heap.live;
    try std.testing.expectEqual(V.empty.bits, Plan.commit(&f, &plan, &spills));
    try std.testing.expect(f.failure == null and !f.needs_poll);
    try std.testing.expectEqual(live, vm.heap.live);

    vm.gc_requested = false;
    _ = try vm.temp().alloc(u8, 1);
    try std.testing.expect(vm.needsSafepoint() and !vm.needsCollection());
    const v = V{ .bits = Plan.commit(&f, &plan, &spills) };
    try std.testing.expect(v.isObject() and vm.scratch_used and f.needs_poll);
    try vm.safepoint();
    fail.fail_index = fail.alloc_index;
    fail.resize_fail_index = fail.resize_index;
    try std.testing.expectEqual(V.empty.bits, Plan.commit(&f, &plan, &spills));
    try std.testing.expect(f.failure != null and f.failure.? == error.OutOfMemory);
    fail.fail_index = std.math.maxInt(usize);
    fail.resize_fail_index = std.math.maxInt(usize);
    try vm.collect();
}

test "SSA short record publication retains field feedback and copies inline slots" {
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const proto = vm.proto(.object);
    var site = bc.Literal{ .names = &.{ "a", "b", "c", "d" }, .sparse_indices = false };
    var inputs = [_]V{ V.int(2), V.int(3), V.int(4), V.int(5) };
    const first = try vm.heap.createRecord(proto, &site, &inputs, .literal, 0);
    const live = vm.heap.live;
    inputs = .{ V.num(-0.0), V.num(1.5), first, V.nil };
    const second = try vm.heap.createRecord(proto, &site, &inputs, .literal, 0);
    try std.testing.expectEqual(live + 1, vm.heap.live);
    const obj = Object.from(second);
    try std.testing.expect(!first.is(second) and obj.proto.is(proto));
    try std.testing.expectEqual(@intFromPtr(&obj.data.ordinary), @intFromPtr(obj.props.storage.slots));
    try std.testing.expectEqual(site.layout.?, obj.props.layout.?);
    try std.testing.expectEqual(site.layout.?.id, obj.shape);
    try std.testing.expect(site.layout.?.doubles & 2 != 0 and site.layout.?.generic & 12 == 12);
    try std.testing.expectEqualSlices(V, &inputs, obj.props.storage.slots[0..inputs.len]);
    try std.testing.expect(Object.from(first).props.storage.slots[1].is(V.int(3)));
}

test "SSA record feedback observes widening and later generic inputs despite partial proofs" {
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const proto = vm.proto(.object);
    var site = bc.Literal{ .names = &.{ "x", "y", "z" }, .sparse_indices = false };
    const first = try vm.heap.createRecord(proto, &site, &.{ V.int(1), V.int(2), V.nil }, .constructor, 3);
    const narrow = site.layout.?;
    const second = try vm.heap.createRecord(proto, &site, &.{ V.num(0.5), V.num(3.75), first }, .constructor, 3);
    const wide = site.layout.?;
    try std.testing.expect(wide != narrow and narrow.current() == wide);
    try std.testing.expect(wide.doubles & 3 == 3 and wide.generic & 4 != 0);
    site.layout = narrow;
    const third = try vm.heap.createRecord(proto, &site, &.{ V.num(-0.0), V.int(42), second }, .constructor, 3);
    try std.testing.expectEqual(wide, Object.from(third).props.layout.?);
    const other = try vm.heap.createRecord(proto, &site, &.{ third, V.num(9.25), V.undef }, .constructor, 2);
    try std.testing.expect(wide.generic & 1 != 0);
    const values = [_]V{ first, V.num(-0.0), second };
    const last = try vm.heap.createRecord(proto, &site, &values, .constructor, 2);
    try std.testing.expect(!last.is(other));
    try std.testing.expectEqualSlices(V, &values, Object.from(last).props.storage.slots[0..3]);
}

test "batch records can replace the first column across pool pages at every supported batch width" {
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const proto = vm.proto(.object);
    const names = [_][]const u8{ "x", "y", "z", "w" };
    const stride = 537;
    const count = stride - 3;
    var columns: [stride * names.len]V = undefined;
    for (1..names.len + 1) |width| {
        var site = bc.Literal{ .names = names[0..width], .sparse_indices = false };
        for (&columns, 0..) |*p, i| p.* = V.int(i);
        _ = try vm.heap.createRecord(proto, &site, columns[0..width], .literal, 0);
        const before = vm.heap.live;
        const output = columns[0..count];
        try vm.heap.literalBatch(proto, &site, &columns, stride, output);
        try std.testing.expectEqual(before + count, vm.heap.live);
        for (output, 0..) |value, i| {
            const obj = Object.from(value);
            try std.testing.expectEqual(&obj.header, vm.heap.members[before + i]);
            try std.testing.expectEqual(@intFromPtr(&obj.data.ordinary), @intFromPtr(obj.props.storage.slots));
            try std.testing.expectEqual(width, obj.props.count());
            try std.testing.expectEqual(site.layout.?.inline_capacity, obj.inlineSlots().len);
            for (site.names, 0..) |key, k| try std.testing.expect(obj.props.get(key).?.value.is(V.int(k * stride + i)));
        }
        try std.testing.expect(columns[count].is(V.int(count)));
        try vm.collect();
    }
}
