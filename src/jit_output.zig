//! Build an array from an analyzed counted loop. No JS runs between the
//! reservation and commit. On exit, only iterations which advanced the
//! induction variable become visible. Object fields use scratch columns,
//! so no fresh object exists until all its initializers have succeeded.
const std = @import("std");
const rt = @import("vm.zig");
const bc = @import("bytecode.zig");
const V = bc.Value;
const Object = @import("heap.zig").Object;
const Frame = rt.Frame;
const load = @import("execution.zig").regionInput;
const index = @import("execution.zig").initialIndex;
const Output = @import("jit_loop.zig").Output;

pub const State = struct {
    plan: *const Output,
    destination: *Object,
    first: u32,
    end: u32,
    offset: u32,
    origin: i32,
    key_data: ?[*]const V = null,
    columns: []V,

    pub fn region(s: State, vm: *rt.Engine, slot: u8) @import("jit.zig").ArrayRegion {
        if (slot > 1 and s.plan.extra_count != 0) {
            const dst = vm.output_extra[slot - 2];
            return .{ .address = @intFromPtr(dst.items.items.ptr), .length = s.end };
        }
        const column = (slot - 1) * @as(usize, s.end - s.first);
        const base = @intFromPtr(s.columns.ptr + column);
        return .{ .address = base -% (@as(usize, s.first) * @sizeOf(V)), .length = s.end };
    }
};

fn length(v: V) ?usize {
    if (v.isString()) return v.ptr(@import("value.zig").String).length;
    if (!v.isObject()) return null;
    const obj = Object.from(v);
    return switch (obj.data) {
        .array => @min(obj.items.items.len, obj.length),
        .view => |view| if (view.backing().shared or view.kind == .data) null else view.length(),
        else => null,
    };
}

fn pushMethod(vm: *rt.Engine, dst: *Object) bool {
    const own = dst.props.get("push");
    const d = own orelse Object.from(vm.proto(.array)).props.get("push") orelse return false;
    if (d.accessor or !d.value.isObject() or vm.call_depth >= vm.options.max_call_depth) return false;
    const method = Object.from(d.value);
    if (method.realm != vm.realm or method.data != .native) return false;
    return method.data.native.family == .array and std.mem.eql(u8, method.data.native.name, "push");
}

fn canBuild(vm: *rt.Engine, dst: *Object) bool {
    return dst.data == .array and dst.extensible and dst.array_flags.length_writable and !dst.array_flags.sparse_indices and
        @import("property_cache.zig").prototypesClear(vm, dst);
}

pub fn prepare(ptr: *anyopaque, plan: *const Output) callconv(.c) bc.Status {
    const f: *Frame = @ptrCast(@alignCast(ptr));
    const vm = f.vm;
    const value = load(f, plan.reg) orelse return .failed;
    if (!value.isObject()) return .failed;
    const dst = Object.from(value);
    const collection = plan.sink != .array;
    if (collection) {
        const tables = @import("collections.zig");
        const check = if (plan.key_source == bc.none) &tables.positionalMethod else &tables.nativeMethod;
        if (plan.sink == .map) {
            if (!check(vm, dst, "set", .map)) return .failed;
        } else if (!check(vm, dst, "add", .set)) return .failed;
    } else {
        if (!canBuild(vm, dst)) return .failed;
        if (plan.push and (dst.items.items.len != dst.length or !pushMethod(vm, dst))) return .failed;
    }

    var source = V.undef;
    const start: usize = if (plan.iterator != bc.none) blk: {
        const rec = f.registers[plan.iterator];
        if (!rec.isObject() or Object.from(rec).data != .iterator) return .failed;
        const it = Object.from(rec).data.iterator;
        if (it.done or it.kind != .values) return .failed;
        source = it.target;
        break :blk it.index;
    } else @intCast(index(f.registers[plan.counter]) orelse return .failed);

    // Parallel outputs reserve contiguous storage independently. A
    // destination alias would expose writes in a later read, so use the
    // ordinary path when any destination also occurs as another region.
    for (plan.extra[0..plan.extra_count], 0..) |reg, i| {
        const v = load(f, reg) orelse return .failed;
        if (!v.isObject() or v.is(value)) return .failed;
        const target = Object.from(v);
        if (!canBuild(vm, target) or start > target.items.items.len) return .failed;
        for (vm.output_extra[0..i]) |other| if (target == other) return .failed;
        vm.output_extra[i] = target;
    }
    for (plan.other[0..plan.other_count]) |input| {
        const other = if (input == plan.iterator) source else load(f, input) orelse return .failed;
        if (other.is(value)) return .failed;
        for (vm.output_extra[0..plan.extra_count]) |target| if (other.is(target.valueOf())) return .failed;
    }
    const bound: usize = switch (plan.limit) {
        .constant => |v| @intCast(index(v) orelse return .failed),
        .local => |reg| @intCast(index(f.registers[reg]) orelse return .failed),
        .field => |slot| @intCast(index(f.scratch.field_slots[slot].*) orelse return .failed),
        .region => |reg| length(if (reg == plan.iterator) source else load(f, reg) orelse return .failed) orelse return .failed,
    };
    const end = bound + @as(usize, @intFromBool(plan.inclusive));
    if (end <= start or end > std.math.maxInt(u32)) return .failed;
    const n = end - start;
    const initialized = if (collection) dst.items.items.len / 2 else dst.items.items.len;
    var origin: i32 = 0;
    var keys: ?[*]const V = null;
    const offset: usize = if (plan.key_source != bc.none) blk: {
        const key_input = if (plan.key_source == plan.iterator) source else load(f, plan.key_source) orelse return .failed;
        if (!key_input.isObject()) return .failed;
        const array = Object.from(key_input);
        if (array.data != .array or end > @min(array.items.items.len, array.length)) return .failed;
        keys = array.items.items.ptr + start;
        break :blk initialized;
    } else if (collection) blk: {
        const first_key = @import("execution.zig").regionStart(f, plan.key) orelse return .failed;
        origin = if (initialized == 0) std.math.cast(i32, first_key) orelse return .failed else dst.collection().origin;
        break :blk std.math.cast(usize, first_key - origin) orelse return .failed;
    } else if (plan.push) dst.length else start;
    if (offset > initialized or offset + n > std.math.maxInt(u32)) return .failed;
    // Bound speculative reservations. Larger loops will use their usual
    // iteration until the remaining prefix fits the allocation budget.
    if (n * (1 + plan.extra_count) > 1024 * 1024 or (plan.literal != bc.none and n > 32768)) return .failed;
    for (vm.output_extra[0..plan.extra_count]) |target| target.writableElements(&vm.heap, end) catch return .failed;
    if (plan.affix) |a| if (n > 32768 or a.literal.bytes().len + 64 > (8 * 1024 * 1024) / n) return .failed;
    const scratch = plan.literal != bc.none or plan.affix != null or collection;
    if (scratch) vm.output_scratch.ensureTotalCapacity(vm.a, n * plan.width) catch return .failed;
    if (collection) dst.ensureItems(&vm.heap, (offset + n) * 2) catch return .failed else dst.writableElements(&vm.heap, offset + n) catch return .failed;
    const slots = if (scratch) vm.output_scratch.items.ptr[0 .. n * plan.width] else dst.items.items.ptr[offset..][0..n];
    f.scratch.output = .{
        .plan = plan,
        .destination = dst,
        .first = @intCast(start),
        .end = @intCast(end),
        .offset = @intCast(offset),
        .origin = origin,
        .key_data = keys,
        .columns = slots,
    };
    f.needs_poll = true;
    return .done;
}

fn materialize(vm: *rt.Engine, site: *bc.Literal, columns: []const V, stride: usize, width: u8, output: []V) rt.Error!void {
    for (output, 0..) |*value, i| {
        var fields: [@import("shapes.zig").inline_count]V = undefined;
        for (0..width) |k| fields[k] = columns[k * stride + i];
        const v = try vm.heap.plain(vm.proto(.object), .ordinary);
        try Object.from(v).initLiteral(vm.a, site, fields[0..width]);
        value.* = v;
    }
}

/// A positional table has no index to update. Form four exact consecutive
/// keys at a time and zip them with the committed values. The key range
/// fits in 34 signed bits. Values are copied as bits, including -0 and
/// tagged references. The caller keeps the input column separate from
/// the destination and restricts the latter to completed iterations.
fn writePairs(dst: []V, first: i64, column: []const V, comptime map: bool) void {
    const count = dst.len / 2;
    const Numbers = @Vector(4, f64);
    const Bits = @Vector(4, u64);
    var i: usize = 0;
    if (count >= 4) {
        const src: [*]const u64 = @ptrCast(column.ptr);
        const out: [*]u64 = @ptrCast(dst.ptr);
        const origin: Numbers = @splat(@floatFromInt(first));
        var keys = origin + Numbers{ 0, 1, 2, 3 };
        while (i + 4 <= count) : (i += 4) {
            const k: Bits = @bitCast(keys);
            const values: Bits = if (map) src[i..][0..4].* else k;
            out[2 * i ..][0..8].* = @shuffle(u64, k, values, @Vector(8, i32){ 0, -1, 1, -2, 2, -3, 3, -4 });
            keys += @as(Numbers, @splat(4));
        }
    }
    while (i < count) : (i += 1) {
        const key = V.int(first + @as(i64, @intCast(i)));
        dst[2 * i] = key;
        dst[2 * i + 1] = if (map) column[i] else key;
    }
}

fn publish(f: *Frame) rt.Error!void {
    const s = f.scratch.output;
    const vm = f.vm;
    const dst = s.destination;
    const plan = s.plan;
    const cursor: u32 = @intFromFloat(f.registers[plan.counter].asNum());
    std.debug.assert(cursor >= s.first and cursor <= s.end);
    if (cursor == s.first) return;
    const n = cursor - s.first;
    if (plan.affix) |affix| {
        const literal = affix.literal.bytes();
        for (0..n) |i| {
            var buf: [64]u8 = undefined;
            const value = s.columns[i];
            const number = @import("text.zig").number(&buf, value.asNum());
            const result = if (affix.prefix) try vm.heap.concatenate(affix.literal, literal, number) else try vm.heap.concatenate(value, number, literal);
            if (plan.sink == .array) dst.items.items.ptr[s.offset + i] = result else s.columns[i] = result;
        }
    }
    if (plan.literal != bc.none) {
        const site = &f.code.literals[plan.literal];
        const stride = s.end - s.first;
        const output = if (plan.sink == .array) dst.items.items.ptr[s.offset..][0..n] else s.columns[0..n];
        const ready = if (site.layout) |shape| @import("shapes.zig").inlineSlots(shape.id) and shape.names.len == plan.width else false;
        if (ready) {
            try vm.heap.literalBatch(vm.proto(.object), site, s.columns, stride, output);
        } else try materialize(vm, site, s.columns, stride, plan.width, output);
    }
    if (s.key_data) |keys| {
        try dst.collection().putBatch(&vm.heap, dst, keys[0..n], if (plan.sink == .map) s.columns[0..n] else null);
        vm.stats.collection_writes += n;
        vm.stats.collection_key_writes += n;
    } else if (plan.sink != .array) {
        const pairs = dst.items.items.ptr[2 * @as(usize, s.offset) ..][0 .. 2 * @as(usize, n)];
        const first = @as(i64, s.origin) + s.offset;
        if (plan.sink == .map) writePairs(pairs, first, s.columns, true) else writePairs(pairs, first, s.columns, false);
        const table = dst.collection();
        table.origin = s.origin;
        table.size = @max(table.size, s.offset + n);
        dst.items.items.len = 2 * @as(usize, table.size);
        vm.stats.collection_writes += n;
    } else {
        dst.items.items.len = @max(dst.items.items.len, s.offset + n);
        dst.length = @max(dst.length, s.offset + n);
        for (vm.output_extra[0..plan.extra_count]) |target| {
            target.items.items.len = @max(target.items.items.len, cursor);
            target.length = @max(target.length, cursor);
        }
        vm.stats.array_builds += 1 + plan.extra_count;
        vm.stats.array_appends += n * (1 + plan.extra_count);
    }
    if (plan.push) f.vm.stats.inline_hits += n;
}

pub fn commit(ptr: *anyopaque, pc: bc.Index) callconv(.c) bc.Status {
    const f: *Frame = @ptrCast(@alignCast(ptr));
    publish(f) catch |err| {
        f.pc = pc;
        f.failure = err;
        return .failed;
    };
    return .done;
}
