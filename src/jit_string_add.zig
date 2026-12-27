//! Addition of primitive or boxed strings. Check both operands before
//! attempting their conversion. A failed guard resumes at the add, where
//! ToPrimitive can run observable code from left to right.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const watch = @import("jit_watch.zig");
const Object = @import("heap.zig").Object;
const V = bc.Value;
const ops = @import("operations.zig");
const Source = @import("jit_resume.zig").Source;

pub fn observe(left: V, right: V) bc.Feedback {
    if (left.isString() and right.isSmallInteger() or right.isString() and left.isSmallInteger()) return .integer_join;
    return if (candidate(left) and candidate(right)) .string_add else .generic;
}

fn candidate(v: V) bool {
    if (v.isString()) return true;
    if (!v.isObject()) return false;
    const obj = Object.from(v);
    return obj.data == .boxed and obj.data.boxed.isString();
}

fn attach(f: *rt.Frame) ?*watch.Watch {
    const vm = f.vm;
    const strings = Object.from(vm.proto(.string));
    const base = Object.from(vm.proto(.object));
    if (!strings.proto.is(base.valueOf()) or !base.proto.is(V.nil)) return null;
    const symbol = vm.sym(.toPrimitive).bytes();
    if (strings.props.contains(symbol) or base.props.contains(symbol)) return null;
    const desc = strings.props.get("valueOf") orelse return null;
    if (desc.accessor or !desc.value.isObject()) return null;
    const method = Object.from(desc.value);
    if (method.realm != vm.realm or method.data != .native or method.data.native.family != .string or
        !std.mem.eql(u8, method.data.native.name, "valueOf")) return null;
    // A dictionary update retires the holder revision even for a change
    // to an existing data property. A compact slot could be written directly.
    if (strings.props.layout != null) return null;
    return watch.install(vm, f.code, &.{ strings, base });
}

fn unbox(f: *rt.Frame, v: V) ?V {
    if (v.isString()) return v;
    if (!v.isObject() or !f.inline_allowed or f.vm.callLimitReached() or f.code.tiering.invalidated) return null;
    const obj = Object.from(v);
    if (obj.data != .boxed or !obj.data.boxed.isString() or obj.realm != f.vm.realm or
        !obj.proto.is(f.vm.proto(.string))) return null;
    const image = f.code.optimized orelse return null;
    if (image.string_guard == null) image.string_guard = attach(f) orelse return null;
    const guard = image.string_guard.?;
    if (guard.link == null or guard.realm != f.vm.realm) return null;

    // Two slots name the shared prototypes. The rest cache previously
    // validated wrappers by weak revision. Additional wrappers can still
    // use the fast path after checking for both own overrides.
    if (std.mem.findScalar(u32, guard.ids[2..guard.len], obj.header.revision) == null) {
        if (obj.props.contains("valueOf") or obj.props.contains(f.vm.sym(.toPrimitive).bytes())) return null;
        if (guard.len < guard.ids.len) {
            guard.ids[guard.len] = f.vm.heap.revision(obj) orelse return null;
            guard.len += 1;
            obj.array_flags.watched = true;
        }
    }
    return obj.data.boxed;
}

fn miss(f: *rt.Frame, ins: *bc.Inst) bc.Status {
    ins.feedback = .generic;
    f.code.tiering.invalidated = true;
    return .deopt;
}

pub fn run(ptr: *anyopaque, pc: bc.Index) callconv(.c) bc.Status {
    const f: *rt.Frame = @ptrCast(@alignCast(ptr));
    const ins = &f.code.insts[pc];
    f.pc = pc;
    const left = f.registers[ins.b];
    const right = f.registers[ins.c];
    const a = unbox(f, left) orelse return miss(f, ins);
    const b = unbox(f, right) orelse return miss(f, ins);
    f.needs_poll = true;
    f.registers[ins.a] = ops.addStrings(f.vm, a, b) catch |err| {
        f.failure = err;
        return .failed;
    };
    if (f.vm.options.inline_counters) {
        f.vm.stats.string_adds += 1;
        if (left.isObject()) f.vm.stats.unboxed_strings += 1;
        if (right.isObject()) f.vm.stats.unboxed_strings += 1;
    }
    return .done;
}

/// Primitive addition cannot call user code for a string and a small
/// integer. Format directly from a word and copy both spans into the
/// string cache. Any other input must repeat the original addition.
pub fn joinInteger(ptr: *anyopaque, pc: bc.Index) callconv(.c) bc.Status {
    const f: *rt.Frame = @ptrCast(@alignCast(ptr));
    const ins = &f.code.insts[pc];
    f.pc = pc;
    const value = integer(f.vm, f.registers[ins.b], f.registers[ins.c]) catch |err| {
        f.failure = err;
        return .failed;
    };
    f.registers[ins.a] = value orelse return miss(f, ins);
    f.needs_poll = true;
    if (f.vm.options.inline_counters) f.vm.stats.integer_joins += 1;
    return .done;
}

fn integer(vm: *rt.Engine, left: V, right: V) error{OutOfMemory}!?V {
    const suffix = left.isString();
    const n = if (suffix) right else left;
    const s = if (suffix) left else right;
    if (!s.isString() or !n.isSmallInteger()) return null;
    var buf: [11]u8 = undefined;
    const digits = @import("text.zig").shortInteger(&buf, @intFromFloat(n.asNum()));
    const bytes = s.bytes();
    if (digits.len + bytes.len > ops.max_string_bytes) return null;
    return try vm.heap.concatenate(left, if (suffix) bytes else digits, if (suffix) digits else bytes);
}

/// A concatenation cannot run JS or collect while unrooted values are
/// in registers. Fall back before conversions, length errors, and GC.
pub const Inline = struct {
    kind: Kind,
    left: Source,
    right: Source,

    pub const Kind = enum { strings, integer };

    pub fn commit(f: *rt.Frame, plan: *const Inline, spills: [*]const V) callconv(.c) u64 {
        const vm = f.vm;
        if (vm.needsCollection()) return V.empty.bits;
        const left = plan.left.read(f, spills);
        const right = plan.right.read(f, spills);
        const value = switch (plan.kind) {
            .strings => blk: {
                std.debug.assert(left.isString() and right.isString());
                break :blk ops.tryAddStrings(vm, left, right);
            },
            .integer => integer(vm, left, right),
        } catch |err| {
            f.failure = err;
            return V.empty.bits;
        };
        const result = value orelse return V.empty.bits;
        f.needs_poll = true;
        if (vm.options.inline_counters) switch (plan.kind) {
            .strings => vm.stats.string_adds += 1,
            .integer => vm.stats.integer_joins += 1,
        };
        return result.bits;
    }
};

test "SSA string allocation exits before GC and propagates an allocator failure" {
    var allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var vm = try rt.Engine.init(allocator.allocator(), .{});
    defer vm.deinit();
    try vm.safepoint();
    var frame: rt.Frame = undefined;
    frame.vm = &vm;
    frame.failure = null;
    frame.needs_poll = false;
    const plan = Inline{ .left = .{ .spill = 0 }, .right = .{ .spill = 1 }, .kind = .strings };
    const suffix: [512]u8 = @splat('s');
    const spills = [_]V{ try vm.str("prefix"), try vm.str(&suffix) };

    vm.gc_requested = true;
    const live = vm.heap.live;
    try std.testing.expectEqual(V.empty.bits, Inline.commit(&frame, &plan, &spills));
    try std.testing.expect(frame.failure == null and !frame.needs_poll);
    try std.testing.expectEqual(live, vm.heap.live);
    vm.gc_requested = false;

    allocator.fail_index = allocator.alloc_index;
    allocator.resize_fail_index = allocator.resize_index;
    try std.testing.expectEqual(V.empty.bits, Inline.commit(&frame, &plan, &spills));
    try std.testing.expect(frame.failure != null and frame.failure.? == error.OutOfMemory);
    allocator.fail_index = std.math.maxInt(usize);
    allocator.resize_fail_index = std.math.maxInt(usize);
    try vm.collect();
}
