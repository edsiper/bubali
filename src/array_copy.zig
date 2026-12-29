//! Bulk copies for ordinary arrays. No user code may execute between the
//! first guard and publication of the result. The JIT and the runtime use
//! the same guards, including on interpreter re-entry after an accessor.
const std = @import("std");
const rt = @import("vm.zig");
const Object = @import("heap.zig").Object;
const bc = @import("bytecode.zig");
const V = bc.Value;
const VM = rt.Engine;

pub fn direct(vm: *VM, v: V) ?*Object {
    if (!v.isObject()) return null;
    const obj = Object.from(v);
    if (obj.data != .array or obj.realm != vm.realm or obj.array_flags.sparse_indices or
        !@import("property_cache.zig").prototypesClear(vm, obj)) return null;
    return obj;
}

// Keep the logical length from before argument conversion. The backing
// prefix can be shorter if valueOf shrank the array. A trailing run of
// holes needs no storage, even for a length near 2**32.
pub fn slice(vm: *VM, value: V, start: usize, count: usize) rt.Error!?V {
    if (!vm.protectors.array_species or !vm.canSkipBuiltin()) return null;
    const src = direct(vm, value) orelse return null;
    const data = src.itemSlice();
    const begin = @min(start, data.len);
    const n = @min(count, data.len - begin);
    const dst = try vm.array(data[begin..][0..n]);
    Object.from(dst).data.array.length = @intCast(count);
    if (vm.options.dialect.native_syntax) {
        Object.from(dst).array_flags.profile = src.elementProfile();
        Object.from(dst).array_flags.had_holes = src.array_flags.had_holes or n < count;
    }
    return dst;
}

// Array.from consumes an iterator. Holes are visited as undefined. Both
// the iterator factory and next must still be the original methods.
pub fn from(vm: *VM, ctor: V, value: V) rt.Error!?V {
    if (!ctor.is(vm.realm.array_ctor) or !vm.protectors.array_iterator or !vm.canSkipBuiltin()) return null;
    const src = direct(vm, value) orelse return null;
    if (src.itemSlice().len != src.indexedLength()) return null;
    const dst = try vm.array(src.itemSlice());
    for (Object.from(dst).itemSlice()) |*v| {
        if (v.is(V.empty)) v.* = V.undef;
    }
    return dst;
}

fn partLength(vm: *VM, v: V) ?usize {
    if (!v.isObject()) return 1;
    const obj = Object.from(v);
    if (obj.data == .ordinary and obj.realm == vm.realm and
        (obj.proto.is(V.nil) or (obj.proto.is(vm.proto(.object)) and Object.from(obj.proto).proto.is(V.nil)))) return 1;
    const a = direct(vm, v) orelse return null;
    if (a.indexedLength() != a.itemSlice().len) return null;
    return a.indexedLength();
}

// Validate every operand first. In particular, a proxy or a spread
// getter on a later operand must see every effect of earlier operands.
pub fn concat(vm: *VM, value: V, args: []const V) rt.Error!?V {
    if (!vm.protectors.array_species or !vm.protectors.concat_spreadable or !vm.canSkipBuiltin()) return null;
    const first = direct(vm, value) orelse return null;
    if (first.itemSlice().len != first.indexedLength()) return null;
    var total: usize = first.indexedLength();
    for (args) |v| {
        const len = partLength(vm, v) orelse return null;
        if (len > std.math.maxInt(u32) - total) return null;
        total += len;
    }
    const dst = try vm.arrayWithCapacity(first.itemSlice(), total);
    const out = Object.from(dst);
    if (vm.options.dialect.native_syntax and first.indexedLength() != 0) out.inheritElements(first);
    for (args) |v| {
        if (v.isObject() and Object.from(v).data == .array) {
            const source = Object.from(v);
            out.itemList().appendSliceAssumeCapacity(source.itemSlice());
            if (vm.options.dialect.native_syntax and source.indexedLength() != 0) out.inheritElements(source);
        } else {
            out.itemList().appendAssumeCapacity(v);
            if (vm.options.dialect.native_syntax) out.observeElement(v);
        }
    }
    out.data.array.length = @intCast(total);
    return dst;
}

pub fn index(v: V, len: usize, fallback: usize) ?usize {
    if (v.is(V.undef)) return fallback;
    if (!v.isNumber()) return null;
    return @import("operations.zig").relative(v.asNum(), len);
}

pub fn apply(comptime kind: bc.Intrinsic, f: *rt.Frame, receiver: V, args: []const V) rt.Error!?V {
    const vm = f.vm;
    if (vm.needsSafepoint() or vm.realm.profiler.recording != null or vm.options.max_call_depth -| vm.call_depth < 3 or
        !vm.nativeRoom(3)) return null;
    const dst = switch (kind) {
        .array_slice => blk: {
            if (!receiver.isObject() or Object.from(receiver).data != .array) return null;
            const len = Object.from(receiver).indexedLength();
            const begin = if (args.len == 0) 0 else index(args[0], len, 0) orelse return null;
            const end = if (args.len < 2) len else index(args[1], len, len) orelse return null;
            break :blk try slice(vm, receiver, begin, end -| begin);
        },
        .array_concat => try concat(vm, receiver, args),
        .array_from => if (args.len == 0 or (args.len > 1 and !args[1].is(V.undef))) return null else try from(vm, receiver, args[0]),
        else => unreachable,
    } orelse return null;
    f.needs_poll = true;
    if (vm.options.inline_counters) vm.stats.array_copies += 1;
    return dst;
}
