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
    // Borrow only the owning program's constant slice. Dynamic inputs
    // may point into a temporary spill area and must always be copied.
    const values = if (ins.c == 0) &.{} else if (ins.e != 0) inputs else code.constants[ins.b..][0..ins.c];
    const v = try vm.heap.plain(vm.proto(.array), .array);
    const obj = Object.from(v);
    try obj.initElements(&vm.heap, values, ins.d, if (ins.e != 0) null else code.owner);
    if (obj.elements == .constants and ins.feedback == .number) obj.elements = .numeric_constants;
    if (vm.options.dialect.native_syntax) obj.observeLiteral(values);
    return v;
}

pub inline fn object(vm: *rt.Engine, code: *bc.Code, ins: bc.Inst, inputs: []const V) rt.Error!V {
    if (ins.c == 0) return vm.heap.plain(vm.proto(.object), .ordinary);
    return vm.heap.createRecord(vm.proto(.object), &code.literals[ins.d], inputs, .literal, 0);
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

pub const Plan = struct {
    code: *bc.Code,
    pc: bc.Index,
    inputs: recovery.Inputs,

    pub fn create(plan: *const Plan, f: *rt.Frame, spills: [*]const V) rt.Error!V {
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
