//! Guards for missing array elements. A hole can be read as undefined
//! and filled without invoking a setter only when the prototype chain
//! has no indexed properties. Watch short, ordinary chains on first use.
//! Object revisions are never recycled and do not keep the objects alive.
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const Object = @import("heap.zig").Object;
const V = bc.Value;

const watch = @import("jit_watch.zig");
const limit = watch.limit;

pub fn read(f: *rt.Frame, obj: *const Object, index: u32) ?V {
    if (index < obj.itemSlice().len) {
        const value = obj.itemSlice()[index];
        if (!value.is(V.empty)) return value;
    }
    if (!obj.array_flags.sparse_indices and clear(f, obj)) return V.undef;
    return null;
}

pub fn clear(f: *rt.Frame, obj: *const Object) bool {
    const vm = f.vm;
    if (f.optimized and !f.code.tiering.invalidated and obj.proto.isObject()) {
        if (f.code.optimized) |image| {
            if (image.indexed_guard) |guard| {
                if (guard.link != null and Object.from(obj.proto).header.revision == guard.ids[0]) {
                    vm.stats.indexed_guard_hits += 1;
                    return true;
                }
            } else if (attach(vm, f.code, image, obj.proto)) return true;
        }
    }
    return @import("property_cache.zig").prototypesClear(vm, obj);
}

fn clearChain(vm: *rt.Engine, start: V, objects: *[limit]*Object) ?usize {
    const realm = vm.realm;
    var cursor = start;
    var n: usize = 0;
    while (!cursor.is(V.nil)) : (n += 1) {
        if (n == limit or !cursor.isObject()) return null;
        const obj = Object.from(cursor);
        if (obj.realm != realm or cursor.is(realm.bindings()) or cursor.is(realm.global)) return null;
        if ((obj.data != .array and obj.data != .ordinary) or obj.itemSlice().len != 0 or obj.array_flags.sparse_indices) return null;
        for (obj.props.keys()) |key| if (@import("objects.zig").arrayIndex(key) != null) return null;
        objects[n] = obj;
        cursor = obj.proto;
    }
    return n;
}

fn attach(vm: *rt.Engine, code: *bc.Code, image: *bc.Image, start: V) bool {
    var objects: [limit]*Object = undefined;
    const n = clearChain(vm, start, &objects) orelse return false;
    image.indexed_guard = watch.install(vm, code, objects[0..n]) orelse return false;
    vm.stats.indexed_guards += 1;
    return true;
}

/// An immediate index can address a numeric array literal without
/// converting the key or testing the loaded value for a hole. Never
/// retain an address in the backing program or assume its identity.
pub fn immediate(code: *const bc.Code, pc: bc.Index) ?u32 {
    if (pc < 2) return null;
    const k = code.insts[pc - 2];
    const index = code.insts[pc - 1];
    if (index.op != .index_key or k.op != .constant or k.a != index.b or k.c != 0) return null;
    const value = code.constants[k.b];
    if (!value.isNumber()) return null;
    const i = value.asNum();
    if (!(i >= 0 and i < 1 << 24 and @trunc(i) == i)) return null;
    return @intFromFloat(i);
}

pub fn numberMiss(ptr: *anyopaque, pc: bc.Index) callconv(.c) bc.Status {
    const f: *rt.Frame = @ptrCast(@alignCast(ptr));
    // Restore the unfused key conversion on the next compilation.
    // No part of the original access has executed yet.
    f.pc = pc - 1;
    f.code.insts[pc].feedback = .generic;
    f.code.tiering.invalidated = true;
    f.vm.stats.literal_element_exits += 1;
    return .deopt;
}

pub fn numericStorage(feedback: bc.Feedback) ?Object.Elements {
    return switch (feedback) {
        .numeric_literal_element => .numeric_constants,
        .numeric_inline_element => .numeric_inline,
        else => null,
    };
}

/// At most four values need inspection for an embedded array. Enroll
/// it on a profiled read only. The next mutation clears the tag before
/// changing any element. Large literals already have a shared read-only
/// representation and their owner keeps the backing storage alive.
fn numericArray(array: *Object) bc.Feedback {
    switch (array.elementStorage()) {
        .embedded => {
            for (array.itemSlice()) |v| if (!v.isNumber()) return .generic;
            array.data.array.elements = .numeric_inline;
            array.array_flags.store_barrier = true;
            return .numeric_inline_element;
        },
        .numeric_inline => return .numeric_inline_element,
        .numeric_constants => return .numeric_literal_element,
        else => return .generic,
    }
}

/// A terminal packed load can write the function's result directly.
/// Other fixed indices can specialize on a profiled numeric array.
pub fn observeReturn(f: *rt.Frame, ins: bc.Inst, array: *Object, key: V) void {
    if (ins.op != .get or ins.feedback == .generic or ins.d != bc.none) return;
    const pc = f.pc;
    if (pc + 1 >= f.code.insts.len) return;
    const ret = f.code.insts[pc + 1];
    const site = &f.code.insts[pc];
    if (ret.op != .ret or ret.a != ins.a) {
        if (!f.code.hasFeedback()) return;
        const offset = immediate(f.code, pc) orelse return;
        if (offset >= array.itemSlice().len) {
            site.feedback = .generic;
        } else if (ins.feedback == .cold) {
            site.feedback = numericArray(array);
        } else if (numericStorage(ins.feedback)) |storage| {
            // A write between training calls rules out this speculation.
            if (storage != array.elementStorage()) site.feedback = .generic;
        }
        return;
    }
    const index = key.asNum();
    const data = array.itemSlice();
    if (index >= 0 and index < @as(f64, @floatFromInt(data.len)) and @trunc(index) == index and
        !data[@intFromFloat(index)].is(V.empty))
    {
        site.feedback = .present_element;
    } else site.feedback = .generic;
}

/// The fused key conversion and read have made no writes, including to
/// the key register. The next attempt can use the general indexed path.
pub fn returnMiss(ptr: *anyopaque, pc: bc.Index) callconv(.c) bc.Status {
    const f: *rt.Frame = @ptrCast(@alignCast(ptr));
    // A hole inside the current backing store is still a bounded read.
    // Keep the compiled path if the indexed prototype guard proves
    // absence. Outside that store retrain for the general load.
    const ins = f.code.insts[pc];
    const key = f.code.insts[pc - 1];
    const raw = f.registers[key.b];
    const base = f.registers[ins.b];
    const normalized = if (raw.isString()) blk: {
        const index = @import("objects.zig").arrayIndex(raw.bytes()) orelse break :blk raw;
        break :blk V.int(index);
    } else raw;
    if (base.isObject() and normalized.isNumber()) {
        const array = Object.from(base);
        const i = normalized.asNum();
        // A canonical decimal string performs no observable coercion.
        // Keep the numeric path installed and read the actual element.
        if (raw.isString() and array.data == .array and i < @as(f64, @floatFromInt(array.itemSlice().len))) {
            const value = array.itemSlice()[@intFromFloat(i)];
            if (!value.is(V.empty)) {
                f.registers[key.a] = normalized;
                f.registers[ins.a] = value;
                if (f.vm.options.inline_counters) f.vm.stats.element_hits += 1;
                return .done;
            }
        }
        if (array.data == .array and !array.array_flags.sparse_indices and i >= 0 and
            i < @as(f64, @floatFromInt(array.itemSlice().len)) and @trunc(i) == i and
            array.itemSlice()[@intFromFloat(i)].is(V.empty) and clear(f, array))
        {
            // Any later compilation must allow holes, including after
            // an indexed prototype mutation retires this image.
            f.code.insts[pc].feedback = .generic;
            f.registers[key.a] = normalized;
            f.registers[ins.a] = V.undef;
            if (f.vm.options.inline_counters) f.vm.stats.element_hits += 1;
            return .done;
        }
    }
    f.pc = pc - 1;
    f.code.insts[pc].feedback = .generic;
    f.code.tiering.invalidated = true;
    f.vm.stats.element_return_exits += 1;
    return .deopt;
}

/// Recognize an arithmetic use of a dynamic element load. This is a
/// profitability heuristic. The runtime checks the actual tag of each
/// operand and does not assume anything about aliases or control flow.
pub fn mayHaveHole(code: *const bc.Code, pc: bc.Index, ins: bc.Inst) bool {
    switch (ins.op) {
        .add, .sub, .mul, .div, .mod => {},
        else => return false,
    }
    if (ins.feedback != .number and ins.feedback != .word and ins.feedback != .wide_offset and ins.feedback != .cold) return false;
    return fromElement(code, pc, ins.b) or fromElement(code, pc, ins.c);
}

fn fromElement(code: *const bc.Code, pc: bc.Index, operand: bc.Index) bool {
    var reg = operand;
    var i = pc;
    while (i > pc -| 16) {
        i -= 1;
        const ins = code.insts[i];
        if (ins.a != reg) continue;
        switch (ins.op) {
            .move, .read_local, .init_local, .write_local => reg = ins.b,
            .get => return ins.e == 0 and ins.indexed == .dense,
            else => return false,
        }
    }
    return false;
}

/// Only the arithmetic use converts undefined to NaN. Other uses of
/// the same register, including equality and property access, must still
/// observe the original undefined. A string or object takes the complete
/// addition path with its usual conversions.
pub fn arithmeticMiss(ptr: *anyopaque, pc: bc.Index) callconv(.c) bc.Status {
    const f: *rt.Frame = @ptrCast(@alignCast(ptr));
    const ins = &f.code.insts[pc];
    const l = f.registers[ins.b];
    const r = f.registers[ins.c];
    if ((l.is(V.undef) and (r.isNumber() or r.is(V.undef))) or (r.is(V.undef) and l.isNumber())) {
        f.registers[ins.a] = V.nan;
        if (f.vm.options.inline_counters) f.vm.stats.undefined_arithmetic += 1;
        return .done;
    }
    return @import("execution.zig").deoptStub(ptr, pc);
}

pub fn coldArithmetic(as: anytype, ins: bc.Inst, pc: bc.Index, left: ?u32, right: ?u32) !void {
    var guards: [2]u32 = undefined;
    var n: usize = 0;
    for ([_]?u32{ left, right }) |guard| if (guard) |offset| {
        guards[n] = offset;
        n += 1;
    };
    if (n > 0) try as.cold.add(as, guards[0..n], ins.op, pc, .{ .builtin = arithmeticMiss });
}

/// A fixed offset into a captured or global array can avoid converting
/// the key and publishing temporary slots. Guard both the live extent
/// and the current element. A different closure may use the same code.
/// Neither backing storage nor any reference is embedded in the image.
pub const Fixed = struct {
    extent: u32,
    offset: u32,
    value: V,
};

pub fn fixed(vm: *rt.Engine, code: *const bc.Code, pc: bc.Index) ?Fixed {
    if (vm.copied) |job| return job.element(pc);
    if (pc < 3) return null;
    const read_op = code.insts[pc];
    const index = code.insts[pc - 1];
    const k = code.insts[pc - 2];
    const load = code.insts[pc - 3];
    if (index.op != .index_key or k.op != .constant or k.c != 0 or k.a != index.b or load.a != read_op.b) return null;
    const key = code.constants[k.b];
    if (!key.isNumber()) return null;
    const offset = key.asNum();
    if (!(offset >= 0 and offset < 1 << 24 and @trunc(offset) == offset)) return null;
    const base = switch (load.op) {
        .read_up => blk: {
            const f = vm.frame orelse return null;
            if (f.code != code or !f.callee.isObject()) return null;
            const obj = Object.from(f.callee);
            if (obj.data != .function or load.b >= obj.data.function.context.captures.len) return null;
            break :blk obj.data.function.context.captures[load.b].ptr(@import("value.zig").Cell).value;
        },
        .read_global => @import("jit_view.zig").global(vm, code, pc, read_op.b) orelse return null,
        else => return null,
    };
    if (!base.isObject()) return null;
    const array = Object.from(base);
    if (array.data != .array or array.realm != vm.realm or array.array_flags.sparse_indices) return null;
    const data = array.itemSlice();
    const slot: u32 = @intFromFloat(offset);
    if (slot >= data.len or data.len >= 1 << 31) return null;
    const v = data[slot];
    if (!v.isNumber() and !v.nullish() and !v.isBool()) return null;
    return .{ .extent = @intCast(data.len), .offset = slot * 8, .value = v };
}

/// A missing-store edge can fill a hole inside the logical length using
/// existing capacity. The generated path has checked the receiver, key
/// and numeric value. This helper must never enter JS, allocate, change
/// the backing address or invalidate any earlier shape or bounds proof.
pub const Insertion = struct {
    const Source = @import("jit_resume.zig").Source;
    base: Source,
    key: Source,
    input: Source,

    pub fn fill(f: *rt.Frame, s: *const Insertion, spills: [*]const V) callconv(.c) u64 {
        const vm = f.vm;
        const obj = Object.from(s.base.read(f, spills));
        const offset = s.key.read(f, spills).asNum();
        if (!(offset >= 0 and offset < @as(f64, @floatFromInt(obj.indexedLength())))) return V.empty.bits;
        const index: u32 = @intFromFloat(offset);
        const n = obj.itemSlice().len;
        if (index >= obj.itemList().capacity or index > n + 16 or !obj.flags.extensible or
            obj.array_flags.sparse_indices or obj.array_flags.intrinsic_prototype or
            obj.realm != vm.realm or !obj.denseIndex(index) or
            !@import("property_cache.zig").prototypesClear(vm, obj)) return V.empty.bits;
        if (index >= n) {
            obj.itemList().items.len = index + 1;
            @memset(obj.itemSlice()[n..index], V.empty);
        }
        obj.itemSlice()[index] = s.input.read(f, spills);
        vm.stats.indexed_insertions += 1;
        return V.undef.bits;
    }
};

/// Push and pop are leaf operations only on direct, unwatched arrays.
/// Failure precedes the first observable effect. No safepoint can occur
/// until the live SSA values are restored or linked as baseline frames.
pub const Resize = struct {
    // Both native backends use the same conservative subset of
    // canPush and writableElements. Only young or remembered
    // arrays with spare writable storage can bypass the runtime.
    const Flags = @FieldType(Object, "array_flags");
    pub const flags_required: u16 = 1 << @bitOffsetOf(Flags, "length_writable");
    pub const blocked: u16 = 1 << @bitOffsetOf(Flags, "store_barrier");
    pub const intercepted = blocked | (1 << @bitOffsetOf(Flags, "watched"));
    pub const flags_mask = flags_required | intercepted |
        (1 << @bitOffsetOf(Flags, "intrinsic_prototype")) | (1 << @bitOffsetOf(Flags, "sealed")) |
        (1 << @bitOffsetOf(Flags, "frozen")) | (1 << @bitOffsetOf(Flags, "sparse_indices"));
    comptime {
        @import("std").debug.assert(@sizeOf(Flags) == 2 and @backingInt(Object.Elements.dynamic) == 0 and @backingInt(Object.Elements.embedded) == 1);
    }

    const Source = @import("jit_resume.zig").Source;
    base: Source,
    input: Source,

    inline fn array(f: *rt.Frame, s: *const Resize, spills: [*]const V) ?*Object {
        const receiver = s.base.read(f, spills);
        if (!receiver.isObject()) return null;
        const arr = Object.from(receiver);
        if (arr.data != .array or arr.realm != f.vm.realm or arr.array_flags.intrinsic_prototype or
            arr.array_flags.watched or arr.array_flags.store_barrier) return null;
        return arr;
    }

    pub fn pop(f: *rt.Frame, s: *const Resize, spills: [*]const V) callconv(.c) u64 {
        const arr = array(f, s, spills) orelse return V.empty.bits;
        return (@import("arrays.zig").popPacked(arr) orelse V.empty).bits;
    }

    pub fn push(f: *rt.Frame, s: *const Resize, spills: [*]const V) callconv(.c) u64 {
        const arrays = @import("arrays.zig");
        const vm = f.vm;
        const arr = array(f, s, spills) orelse return V.empty.bits;
        if (arr.array_flags.sealed or !arrays.canPush(vm, arr, 1)) return V.empty.bits;
        if (arr.itemSlice().len == arr.itemList().capacity) {
            if (vm.needsSafepoint()) return V.empty.bits;
            f.needs_poll = true;
        }
        const input = s.input.read(f, spills);
        // Growing external storage may fail, but never runs a collection
        // or publishes the element before the reservation succeeds.
        return (arrays.push(vm, arr, &.{input}) catch return V.empty.bits).bits;
    }
};

/// Keep the extra guards off overwrite-only sites. Developer element
/// profiles require every insertion to go through the observing helper.
pub fn inlineInsert(ins: bc.Inst, hooks: *const @import("jit.zig").Hooks) bool {
    if (ins.op != .set or ins.feedback != .missing_store or hooks.tier_controls or hooks.global == null) return false;
    return (ins.cache() orelse return false).observed.dense_insert;
}

// A store trained on a present element can hit a hole after delete.
pub fn observeStore(f: *rt.Frame, obj: *const Object) void {
    const site = &f.code.insts[f.pc];
    if (site.feedback != .cold) return;
    var chain: [limit]*Object = undefined;
    const plain = !obj.array_flags.sparse_indices and (@import("property_cache.zig").prototypesClear(f.vm, obj) or
        clearChain(f.vm, obj.proto, &chain) != null);
    site.feedback = if (plain) .missing_store else .generic;
}

// An existing element is always an own data property. Only insertion
// needs the full prototype check. Learn that distinction in the baseline
// tier so a setter installed between warmup and the first miss can retire
// optimistic code without running the setter a second time.
pub fn insert(f: *rt.Frame, obj: *Object, index: u32, value: V) rt.Error!bool {
    const vm = f.vm;
    const site = &f.code.insts[f.pc];
    const n = obj.itemSlice().len;
    if (!obj.denseIndex(index) or (index >= obj.indexedLength() and !obj.array_flags.length_writable) or
        !obj.flags.extensible or obj.array_flags.sparse_indices) return false;
    var plain = clear(f, obj);
    if (!plain and site.feedback != .generic) {
        var chain: [limit]*Object = undefined;
        plain = clearChain(vm, obj.proto, &chain) != null;
    }
    if (!plain) {
        if (site.feedback == .missing_store and f.optimized) {
            f.code.tiering.invalidated = true;
            f.deopt_requested = true;
            vm.stats.indexed_store_exits += 1;
        }
        site.feedback = .generic;
        return false;
    }
    if (site.feedback == .cold) site.feedback = .missing_store;
    if (site.cache()) |cache| cache.observed.dense_insert = true;

    // Reserve before publishing the new length. A sparse gap in the
    // initialized prefix contains holes, never actual undefined values.
    try obj.writableIndex(&vm.heap, index, value);
    if (index >= n) {
        obj.itemList().items.len = index + 1;
        @memset(obj.itemSlice()[n..index], V.empty);
        if (index > obj.indexedLength()) obj.array_flags.had_holes = true;
        obj.data.array.length = @max(obj.indexedLength(), index + 1);
    }
    obj.itemSlice()[index] = value;
    if (vm.options.dialect.native_syntax) obj.observeElement(value);
    if (f.optimized) vm.stats.indexed_insertions += 1;
    return true;
}
