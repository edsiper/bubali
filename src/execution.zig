//! Call frames, interpreter and tier transitions. The register file belongs
//! to the frame, so a side exit can resume at an exact bytecode boundary.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Frame = rt.Frame;
const Error = rt.Error;
const bc = @import("bytecode.zig");
const equality = @import("jit_equality.zig");
const Leaf = @import("jit_leaf.zig");
const V = bc.Value;
const Index = bc.Index;
const none = bc.none;
const jit = @import("jit.zig");
const Cell = @import("value.zig").Cell;
const mem = @import("heap.zig");
const Object = mem.Object;
const Name = mem.Name;
const empty_name = @import("value.zig").String{ .header = .{ .kind = .literal }, .data = "" };
const uninitialized_this = "Must call super constructor in derived class before accessing 'this' or returning from derived constructor";
const ops = @import("operations.zig");
const property = @import("property_cache.zig");
const objects = @import("objects.zig");
const iterator = @import("iterator.zig");
const bigint = @import("bigint.zig");
const text = @import("text.zig");
const promises = @import("promises.zig");
const builtins = @import("builtins.zig");

fn profileStub(ptr: *anyopaque, pc: Index) callconv(.c) bc.Status {
    const frame: *Frame = @ptrCast(@alignCast(ptr));
    if (frame.code.profile) |row| row.helpers[@backingInt(frame.code.insts[pc].op)] += 1;
    return runtimeStub(ptr, pc);
}

fn hooks(profile: bool) jit.Hooks {
    var stubs: [std.meta.tags(bc.Op).len]jit.Stub = @splat(runtimeStub);
    // The JIT knows the opcode at each call site. Specialize the common
    // slow paths without duplicating the interpreter's semantics.
    inline for ([_]bc.Op{
        .get,         .set,           .loop,        .call,    .argument_get, .object,    .array,    .next,
        .read_global, .write_global,  .construct,   .closure, .push,         .index_key, .iterator, .arguments,
        .regexp,      .declare_local, .clone_local, .add,
    }) |op| {
        stubs[@backingInt(op)] = struct {
            fn run(ptr: *anyopaque, pc: Index) callconv(.c) bc.Status {
                return dispatch(ptr, pc, op);
            }
        }.run;
    }
    stubs[@backingInt(bc.Op.loop)] = optimizedBackedge;
    if (profile) stubs = @splat(profileStub);
    return .{ .regs = @offsetOf(Frame, "registers"), .counters = .{ .vm = @offsetOf(Frame, "vm"), .stats = @offsetOf(VM, "stats") }, .stubs = stubs, .deopt = deoptStub, .builtin_stub = @import("jit_builtin.zig").stub, .construct = @import("jit_construct.zig").commit, .bigint = @import("jit_bigint.zig").run, .bigint_scalar = @import("jit_bigint.zig").scalar, .series_loop = @import("jit_series.zig").run, .capture_loop = @import("jit_capture.zig").run, .collection_loop = @import("jit_collection.zig").run, .guard_loop = @import("jit_fusion.zig").enter, .state_loop = @import("jit_state.zig").run, .span_loop = @import("jit_span.zig").run, .cumulative_loop = @import("jit_cumulative.zig").run, .limited_offset = @offsetOf(Frame, "fuel_limited"), .entries_offset = @offsetOf(rt.Stats, "register_loop_entries"), .countdown_entries = @offsetOf(rt.Stats, "countdown_entries"), .spill_entries = @offsetOf(rt.Stats, "spill_loop_entries"), .integer_entries = @offsetOf(rt.Stats, "integer_loop_entries"), .vector_iterations = @offsetOf(rt.Stats, "vector_iterations"), .sum_iterations = @offsetOf(rt.Stats, "sum_iterations"), .word_reductions = @offsetOf(rt.Stats, "word_reductions"), .scan_iterations = @offsetOf(rt.Stats, "scan_iterations"), .unrolled_iterations = @offsetOf(rt.Stats, "unrolled_iterations"), .poll_offset = @offsetOf(Frame, "needs_poll"), .args_offset = @offsetOf(Frame, "args"), .callee_offset = @offsetOf(Frame, "callee"), .captures_offset = @offsetOf(Frame, "captures"), .property_hits_offset = @offsetOf(rt.Stats, "property_hits"), .prototype_hits_offset = @offsetOf(rt.Stats, "prototype_hits"), .path_hits = @offsetOf(rt.Stats, "path_hits"), .missing_hits = @offsetOf(rt.Stats, "missing_hits"), .primitive_hits_offset = @offsetOf(rt.Stats, "primitive_hits"), .character_hits = @offsetOf(rt.Stats, "character_hits"), .character_wrappers = @offsetOf(rt.Stats, "character_wrappers"), .accessor_hits = @offsetOf(rt.Stats, "accessor_hits"), .characters = @offsetOf(VM, "characters"), .small_strings = @offsetOf(VM, "heap") + @offsetOf(mem.Heap, "small_strings"), .global = .{ .realm = @offsetOf(VM, "realm"), .epoch = @offsetOf(rt.Realm, "global_epoch"), .hits = @offsetOf(rt.Stats, "global_hits") }, .element_hits_offset = @offsetOf(rt.Stats, "element_hits"), .typed_hits = @offsetOf(rt.Stats, "typed_hits"), .typed_fields = @offsetOf(rt.Stats, "typed_fields"), .runtime_key_hits = @offsetOf(rt.Stats, "runtime_key_hits"), .dictionary_hits = @offsetOf(rt.Stats, "dictionary_hits"), .keyed_calls = @offsetOf(rt.Stats, "keyed_calls"), .literal_element_hits = @offsetOf(rt.Stats, "literal_element_hits"), .typed_conditions = @offsetOf(rt.Stats, "typed_conditions"), .binding_hits = @offsetOf(rt.Stats, "binding_hits"), .inline_allowed = @offsetOf(Frame, "inline_allowed"), .inline_hits = @offsetOf(rt.Stats, "inline_hits"), .decision_hits = @offsetOf(rt.Stats, "decision_hits"), .predicate_hits = @offsetOf(rt.Stats, "predicate_hits"), .predicate_branches = @offsetOf(rt.Stats, "predicate_branches"), .boolean_guards = @offsetOf(rt.Stats, "boolean_guards"), .interned_comparisons = @offsetOf(rt.Stats, "interned_comparisons"), .captured_nulls = @offsetOf(rt.Stats, "captured_nulls"), .literal_returns = @offsetOf(rt.Stats, "literal_returns"), .lexical_numbers = @offsetOf(rt.Stats, "lexical_numbers"), .grouped_stores = @offsetOf(rt.Stats, "grouped_stores"), .shared_field_guards = @offsetOf(rt.Stats, "shared_field_guards"), .tail_calls = @offsetOf(rt.Stats, "tail_calls"), .recursive_guard = recursiveGuard, .recursive_hits = @offsetOf(rt.Stats, "recursive_hits"), .memo_hits = @offsetOf(rt.Stats, "memo_hits"), .fixed_elements = @offsetOf(rt.Stats, "fixed_elements"), .unchanged_writes = @offsetOf(rt.Stats, "unchanged_writes"), .word_hits = @offsetOf(rt.Stats, "word_hits"), .word_chains = @offsetOf(rt.Stats, "word_chains"), .field_slots = Frame.scratchOffset("field_slots"), .field_guard = fieldGuard, .loop_target = loopTarget, .array_region = arrayRegion, .iterator_open = if (profile) null else openDirect, .iterator_commit = commitIterator, .prepare_output = @import("jit_output.zig").prepare, .commit_output = @import("jit_output.zig").commit, .region_bases = Frame.scratchOffset("region_bases"), .region_lengths = Frame.scratchOffset("region_lengths"), .region_kinds = Frame.scratchOffset("region_kinds") };
}

/// Direct native recursion can elide a binding read only when it resolves
/// to this very closure. Functions with identical code can capture different
/// self bindings. Reject accessor or inherited global properties.
fn recursiveGuard(ptr: *anyopaque, pc: Index) callconv(.c) u32 {
    const f: *Frame = @ptrCast(@alignCast(ptr));
    if (!f.inline_allowed or !f.callee.isObject()) return 0;
    if (!@import("jit_function.zig").bound(f.vm, f.code, f.callee, pc)) return 0;
    return @intCast(1 + @min(512, f.vm.options.max_call_depth - f.vm.call_depth));
}

/// Avoid the observable property lookup if it would run user code.
pub fn invariantBinding(f: *Frame, ins: bc.Inst) ?V {
    const realm = f.vm.realm;
    switch (ins.op) {
        .read_local => return f.registers[ins.b],
        .read_up => return upvalue(f, ins.b).*,
        .read_global => {
            if (Leaf.global(f.vm, f.code, ins.b)) |value| return value;
            const key = f.code.keys[ins.b];
            if (realm.lexical.get(key)) |b| return b.value;
            const d = Object.from(realm.bindings()).props.get(key) orelse return null;
            return if (d.accessor) null else d.value;
        },
        else => return null,
    }
}

pub fn loopTarget(ptr: *anyopaque, load: Index, site: Index) callconv(.c) bc.Status {
    const f: *Frame = @ptrCast(@alignCast(ptr));
    const ins = f.code.insts[load];
    if (ins.op == .get) {
        const key = f.code.constants[f.code.insts[load - 1].b].bytes();
        // A map's method and storage are checked together in regionData.
        if (text.eq(key, "get")) return .done;
        const string = text.eq(key, "charCodeAt") or text.eq(key, "codePointAt");
        const receiver = if (string) f.vm.proto(.string) else invariantBinding(f, f.code.insts[load - 2]) orelse return .failed;
        if (!receiver.isObject()) return .failed;
        const obj = Object.from(receiver);
        if (!string and obj.data != .ordinary) return .failed;
        const d = obj.props.get(key) orelse return .failed;
        if (d.accessor or !d.value.isObject()) return .failed;
        const method = Object.from(d.value);
        const family: mem.Family = if (string) .string else .math;
        return if (method.data == .native and method.data.native.family == family and text.eq(method.data.native.name, key)) .done else .failed;
    }
    const value = invariantBinding(f, ins) orelse return .failed;
    const code = f.code.insts[site].callTarget() orelse return .failed;
    return if (value.isObject() and Object.from(value).functionCode() == code and code.tiering.request == .normal) .done else .failed;
}

const binding_flag = @import("jit_loop.zig").binding_flag;
pub fn regionInput(f: *Frame, reg: Index) ?V {
    if (reg & binding_flag == 0) return f.registers[reg];
    return invariantBinding(f, f.code.insts[reg & ~binding_flag]);
}

fn fieldPointer(f: *Frame, reg: Index, key: Index, write: bool) ?*V {
    if (key == bc.none) {
        if (write or reg & binding_flag == 0) return null;
        const ins = f.code.insts[reg & ~binding_flag];
        if (ins.op == .read_up) return upvalue(f, ins.b);
        if (ins.op != .read_global) return null;
        const realm = f.vm.realm;
        if (Leaf.globalSlot(f.vm, f.code, ins.b)) |ptr| return ptr;
        const name = f.code.keys[ins.b];
        if (realm.lexical.getPtr(name)) |cell| return &cell.value;
        return Object.from(realm.bindings()).props.valuePtr(name, false);
    }
    const object = regionInput(f, reg) orelse return null;
    if (!object.isObject()) return null;
    const obj = Object.from(object);
    if (!Leaf.directField(obj, write) or obj.realm != f.vm.realm or object.is(f.vm.realm.global) or object.is(f.vm.realm.bindings())) return null;
    return obj.props.valuePtr(f.code.constants[key].bytes(), write);
}

fn inlineField(f: *Frame, reg: Index, pc: Index, flags: u32) ?*V {
    // The machine code has already checked the function code pointer.
    const callee = Object.from(f.registers[reg]);
    const fn_data = callee.data.function;
    const code = fn_data.code;
    const ins = code.insts[pc];
    if (callee.realm != f.vm.realm) return null;
    switch (ins.op) {
        .read_up => return &fn_data.context.captures[ins.b].ptr(Cell).value,
        .read_global => return Leaf.globalSlot(f.vm, code, ins.b),
        .get => {
            const value = f.scratch.field_slots.fields[flags >> 16].*;
            const name = code.constants[code.insts[pc - 1].b].bytes();
            if (text.eq(name, "length")) {
                const len: ?usize = if (value.isString()) value.ptr(@import("value.zig").String).length else if (value.isObject() and Object.from(value).data == .array) Object.from(value).indexedLength() else null;
                if (len) |n| {
                    const output = &f.vm.inline_lengths[flags & 255];
                    output.* = V.int(n);
                    return output;
                }
            }
            if (!value.isObject()) return null;
            const o = Object.from(value);
            if (!Leaf.directField(o, false) or o.realm != f.vm.realm or value.is(f.vm.realm.global) or value.is(f.vm.realm.bindings())) return null;
            return o.props.valuePtr(name, false);
        },
        else => unreachable,
    }
}

pub fn fieldGuard(ptr: *anyopaque, reg: Index, key: Index, flags: u32) callconv(.c) bc.Status {
    const f: *Frame = @ptrCast(@alignCast(ptr));
    if (flags & 512 != 0) {
        const ptr_value = inlineField(f, reg, key, flags) orelse return .failed;
        const v = ptr_value.*;
        if (v.is(V.empty) or (flags & 1024 != 0 and !v.isNumber())) return .failed;
        f.scratch.field_slots.fields[flags & 255] = ptr_value;
        return .done;
    }
    const value = fieldPointer(f, reg, key, flags & 256 != 0) orelse return .failed;
    if (!value.isNumber()) return .failed;
    const slot = flags & 255;
    for (f.scratch.field_slots.fields[0..slot]) |earlier| if (earlier == value) return .failed;
    f.scratch.field_slots.fields[slot] = value;
    return .done;
}

pub fn regionStart(f: *Frame, flags: @import("jit_loop.zig").RegionFlags) ?i64 {
    if (flags.shift == .none) {
        const index = initialIndex(f.registers[flags.secondary]) orelse return null;
        return index + flags.offset;
    }
    const value = switch (flags.shift) {
        .add_local, .sub_local => f.registers[flags.secondary],
        .add_field, .sub_field => f.scratch.field_slots.fields[flags.secondary].*,
        .none => unreachable,
    };
    if (!value.isNumber()) return null;
    const x = value.asNum();
    if (!(@abs(x) <= std.math.maxInt(u32) and x == @trunc(x))) return null;
    const delta: i64 = @intFromFloat(x);
    const index = initialIndex(f.registers[flags.counter]) orelse return null;
    const subtract = flags.shift == .sub_field or flags.shift == .sub_local;
    return index + (if (subtract) -delta else delta) + flags.offset;
}

/// A callback uses its own region numbering. Only the ordinary hook
/// takes a frame register as the source of an array.
pub fn arrayRegionEntry(entry: @TypeOf(&arrayRegion), region: @import("jit_loop.zig").Region) usize {
    const flags = region.flags;
    if (entry == &arrayRegion and region.arguments) return @intFromPtr(&argumentRegion);
    if (entry == &arrayRegion and region.reg & binding_flag == 0 and flags.kind == .dense and
        (region.kinds == 0 or region.kinds == bc.Indexed.dense.mask()) and flags.shift == .none and flags.output == 0 and
        flags.iterator_index == 0) return @intFromPtr(&denseRegion);
    return @intFromPtr(entry);
}

// A getter on a missing key before the loop may already have changed
// the length or any indexed property. Fall back to ordinary property reads.
fn argumentRegion(ptr: *anyopaque, reg: Index, _: u64, _: ?*bc.PropertyCache, _: u32) callconv(.c) jit.ArrayRegion {
    const f: *Frame = @ptrCast(@alignCast(ptr));
    if (!f.registers[reg].is(V.undef) or f.args.len > std.math.maxInt(u32)) return .{};
    return .{ .address = @intFromPtr(f.args.ptr), .length = f.args.len };
}

fn denseRegion(ptr: *anyopaque, reg: Index, bits: u64, cache: ?*bc.PropertyCache, known: u32) callconv(.c) jit.ArrayRegion {
    const f: *Frame = @ptrCast(@alignCast(ptr));
    const flags: @import("jit_loop.zig").RegionFlags = @bitCast(bits);
    const value = f.registers[reg];
    // Let the general helper record a new representation and request
    // recompilation before falling back to ordinary element accesses.
    if (!value.isObject() or Object.from(value).data != .array) return arrayRegion(ptr, reg, bits, cache, known);
    if (known != 0) {
        cache.?.element_kinds |= bc.Indexed.dense.mask();
        f.scratch.region_kinds[flags.profile_slot] = .dense;
    }
    const region = denseData(Object.from(value), flags.write, flags.bound);
    if (flags.counter == 0 or region.length == 0) return region;
    const primary = initialIndex(f.registers[flags.counter]) orelse return .{};
    const secondary = initialIndex(f.registers[flags.secondary]) orelse return .{};
    return adjustRegion(region, primary, secondary + flags.offset, .dense);
}

/// A register loop performs no allocations or callbacks. Thus a validated
/// non-shared region stays stable until it returns to ordinary bytecode.
fn arrayRegion(ptr: *anyopaque, reg: Index, bits: u64, cache: ?*bc.PropertyCache, known: u32) callconv(.c) jit.ArrayRegion {
    const f: *Frame = @ptrCast(@alignCast(ptr));
    var flags: @import("jit_loop.zig").RegionFlags = @bitCast(bits);
    if (flags.output != 0) return f.scratch.output.region(f.vm, flags.output);
    // Dynamic reads may select a representation before testing the zero
    // length returned on a guard failure. Keep this byte initialized.
    if (known != 0) f.scratch.region_kinds[flags.profile_slot] = .dense;
    const value = regionInput(f, reg) orelse return .{};
    if (flags.iterator_index != 0) {
        if (flags.check_undefined) {
            const realm = f.vm.realm;
            if (realm.lexical.contains("undefined")) return .{};
            const global = Object.from(realm.bindings());
            const binding = global.props.valuePtr("undefined", false) orelse return .{};
            if (!binding.is(V.undef)) return .{};
        }
        if (!value.isObject()) return .{};
        const record = Object.from(value);
        // openDirect left the target itself in the hidden iterator slot.
        // Its first next already has a zero cursor in the done register.
        if (record.data == .array and flags.kind == .dense and !flags.write) return denseData(record, false, false);
        if (record.data != .iterator) return .{};
        const it = record.data.iterator;
        if (it.kind != .values or it.done or flags.write) return .{};
        const region = regionData(f, it.target, flags.kind, false, false);
        if (it.index >= region.length) return .{};
        f.registers[flags.iterator_index] = V.int(it.index);
        return region;
    }
    var characters: ?jit.ArrayRegion = null;
    if (flags.kind.isCharacter()) {
        if (known == 0 or flags.write or !value.isString()) return .{};
        const str = value.ptr(@import("value.zig").String);
        const point = flags.kind == .char_point;
        if (str.length == str.data.len) {
            flags.kind = .ascii;
            characters = .{ .address = @intFromPtr(str.data.ptr), .length = str.length };
        } else {
            const region = &f.vm.text_regions[flags.profile_slot];
            const address = region.view(f.vm.a, str, point) orelse return .{};
            flags.kind = .uint32;
            characters = .{ .address = address, .length = str.length };
        }
        f.scratch.region_kinds[flags.profile_slot] = flags.kind;
    } else if (known != 0) {
        if (!value.isObject()) return .{};
        const actual: bc.Indexed = switch (Object.from(value).data) {
            .array => .dense,
            .view => |v| bc.Indexed.from(v.kind) orelse return .{},
            else => return .{},
        };
        cache.?.element_kinds |= actual.mask();
        if (actual.mask() & known == 0) {
            // Returning a zero length rejects the current entry before
            // reading. Rebuild at the next safe boundary, even when the
            // fallback bytecode has an entirely native backedge.
            if (!f.code.tiering.invalidated) f.vm.stats.element_recompiles += 1;
            f.code.tiering.invalidated = true;
            f.needs_poll = true;
            return .{};
        }
        flags.kind = actual;
        f.scratch.region_kinds[flags.profile_slot] = actual;
    }
    const region = characters orelse regionData(f, value, flags.kind, flags.write, flags.bound);
    if (flags.counter == 0 or region.length == 0) return region;
    const primary = initialIndex(f.registers[flags.counter]) orelse return .{};
    const logical = regionStart(f, flags) orelse return .{};
    const origin = if (flags.kind == .map_value) Object.from(value).collection().origin else 0;
    return adjustRegion(region, primary, logical - origin, flags.kind);
}

inline fn adjustRegion(region: jit.ArrayRegion, primary: i64, start: i64, kind: bc.Indexed) jit.ArrayRegion {
    if (start < 0 or start >= region.length) return .{};
    // For each k >= 0, address + (primary+k)*stride must be the
    // physical address of items[start+k]. The adjusted end makes the
    // normal counter bounds check cover the entire accessed range.
    const delta = primary - start;
    const stride = @as(i64, 1) << @intCast(kind.scale());
    const bytes: usize = @bitCast(delta * stride);
    return .{ .address = region.address -% bytes, .length = @intCast(@as(i64, @intCast(region.length)) + delta) };
}

/// An unexposed iterator over a complete array can take the finished
/// branch immediately. A sparse tail or an exposed record needs next.
fn commitIterator(ptr: *anyopaque, pc: Index) callconv(.c) bc.Status {
    const f: *Frame = @ptrCast(@alignCast(ptr));
    const step = f.code.insts[pc];
    const rec = Object.from(f.registers[step.b]);
    if (rec.data == .array) {
        if (f.registers[step.c].asNum() == @as(f64, @floatFromInt(rec.indexedLength()))) {
            f.registers[step.b] = V.undef;
            f.registers[step.a] = V.undef;
            f.registers[step.c] = V.yes;
            f.vm.stats.iterator_elisions += 1;
            return .taken;
        }
        return .done;
    }
    const it = rec.data.iterator;
    it.index = @intFromFloat(f.registers[step.c].asNum());
    return .done;
}

pub fn initialIndex(v: V) ?i64 {
    if (!v.isNumber()) return null;
    const x = v.asNum();
    if (!(x >= 0 and x <= 4294967295 and x == @trunc(x))) return null;
    return @intFromFloat(x);
}

pub fn directTypedLength(f: *Frame, obj: *Object) bool {
    const v = obj.data.view;
    // Length is an ordinary prototype getter on typed arrays. Its
    // lookup can be replaced by a user-defined property at any level.
    const proto = f.vm.realm.typed_protos[@backingInt(v.kind)];
    if (!obj.proto.is(proto) or obj.props.contains("length")) return false;
    const concrete = Object.from(proto);
    const shared = f.vm.proto(.typed_array);
    if (!concrete.proto.is(shared) or concrete.props.contains("length")) return false;
    const d = Object.from(shared).props.get("length") orelse return false;
    if (!d.accessor or !d.get.isObject()) return false;
    const getter = Object.from(d.get);
    if (getter.data != .native or getter.data.native.family != .typed_array or !text.eq(getter.data.native.name, "get length")) return false;
    return true;
}

inline fn denseData(obj: *const Object, write: bool, check_length: bool) jit.ArrayRegion {
    if (write and obj.array_flags.store_barrier) return .{};
    const items = obj.itemSlice();
    if (check_length and obj.indexedLength() > items.len) return .{};
    return .{ .address = @intFromPtr(items.ptr), .length = @min(obj.indexedLength(), items.len) };
}

fn regionData(f: *Frame, value: V, expected: bc.Indexed, write: bool, check_length: bool) jit.ArrayRegion {
    if (expected.isCharacter()) return .{};
    if (!value.isObject()) return .{};
    const obj = Object.from(value);
    if (expected == .map_value) {
        if (write or check_length or !@import("collections.zig").positionalMethod(f.vm, obj, "get", .map)) return .{};
        return .{ .address = @intFromPtr(obj.itemSlice().ptr) +% @sizeOf(V), .length = obj.itemSlice().len / 2 };
    }
    if (expected == .dense) {
        if (obj.data != .array) return .{};
        return denseData(obj, write, check_length);
    }
    if (obj.data != .view) return .{};
    const v = obj.data.view.*;
    if (bc.Indexed.from(v.kind) != expected) return .{};
    if (check_length and !directTypedLength(f, obj)) return .{};
    const buf = v.backing();
    if (buf.shared or buf.detached or (write and buf.immutable)) return .{};
    const size = v.byteLength() orelse return .{};
    return .{ .address = @intFromPtr(buf.bytes.ptr) + v.offset, .length = size / v.kind.size() };
}

fn refreshShapes(f: *Frame, ins: bc.Inst) void {
    if (!f.optimized) return;
    const cache = ins.cache() orelse return;
    if (ins.e == 0) return;
    const n = cache.compiled_shapes;
    const paths: u8 = if (ins.op == .get and cache.paths != null) cache.paths.?.count else 0;
    const count = paths + @as(u8, @intFromBool(cache.readPrototype().revision != 0));
    // Recompile only as the number of observed alternatives grows.
    if (count > cache.compiled_paths or (n != 0 and n < cache.entries.len and cache.entries[n].shape != 0)) {
        if (f.postponeShapeRefresh()) return;
        f.code.tiering.invalidated = true;
    }
}

fn observeIndex(f: *Frame, ins: bc.Inst, base: V, key: V) void {
    if (ins.indexed != .dense or ins.e != 0) return;
    const cache = ins.cache() orelse return;
    const numeric = key.isNumber() and base.isObject();
    const guarded = cache.key.computed;
    if (!guarded.is(V.undef) and !cache.observed.mixed_keys and !key.is(guarded)) {
        // Equal string keys may come from different scripts. Symbols
        // compare by identity only, without following a weak pointer.
        if (!(key.isString() and guarded.isString() and
            std.mem.eql(u8, key.bytes(), guarded.bytes())))
        {
            cache.observed.mixed_keys = true;
            if (f.optimized) f.code.tiering.invalidated = true;
        }
    }
    if (cache.array_access != .mixed) {
        if (numeric and Object.from(base).data == .array) {
            @import("jit_indexed.zig").observeReturn(f, ins, Object.from(base), key);
            cache.array_access = .dense;
        } else {
            if (cache.array_access == .dense and f.optimized) f.code.tiering.invalidated = true;
            cache.array_access = .mixed;
        }
    }
    if (!numeric) return;
    const o = Object.from(base);
    if (o.data != .view) return;
    const kind = bc.Indexed.from(o.data.view.kind) orelse return;
    f.code.insts[f.pc].indexed = kind;
    if (f.optimized) f.code.tiering.invalidated = true;
}

pub fn deoptStub(ptr: *anyopaque, pc: Index) callconv(.c) bc.Status {
    const f: *Frame = @ptrCast(@alignCast(ptr));
    f.pc = pc;
    const ins = &f.code.insts[pc];
    ins.feedback = if (ins.feedback == .cold and @import("jit_bigint.zig").scalar(ins.op) != null and
        f.registers[ins.b].tag() == .bigint and f.registers[ins.c].tag() == .bigint)
        .bigint
    else if (ins.feedback == .cold and ins.op == .add)
        @import("jit_string_add.zig").observe(f.registers[ins.b], f.registers[ins.c])
    else if (ins.feedback == .cold and (ins.op == .eq or ins.op == .ne))
        equality.classify(ins.op, f.registers[ins.b], f.registers[ins.c]) orelse .generic
    else
        .generic;
    f.code.tiering.invalidated = true;
    return .deopt;
}

/// A dense load can miss for a hole, an index beyond the storage, or
/// a decimal string key. All three cases can complete without calling
/// JavaScript when the indexed prototype chain is clear. Retain both
/// bytecode boundaries for observable conversions and exception handlers.
pub fn denseReadMiss(ptr: *anyopaque, pc: Index) callconv(.c) bc.Status {
    const f: *Frame = @ptrCast(@alignCast(ptr));
    const access = f.code.insts[pc];
    const key = f.code.insts[pc - 1];
    std.debug.assert(key.op == .index_key and access.op == .get and access.d == none);
    const regs = f.registers;
    const base = regs[access.b];
    const raw = regs[key.b];
    if (base.isObject() and Object.from(base).data == .array) {
        const index: ?u32 = if (raw.isString())
            objects.arrayIndex(raw.bytes())
        else if (property.numericIndex(raw))
            @intFromFloat(raw.asNum())
        else
            null;
        if (index) |i| {
            regs[key.a] = if (raw.isNumber()) raw else V.int(i);
            if (@import("jit_indexed.zig").read(f, Object.from(base), i)) |item| {
                regs[access.a] = item;
                if (f.vm.options.inline_counters) f.vm.stats.element_hits += 1;
                return .done;
            }
            return dispatch(ptr, pc, .get);
        }
    }
    const status = dispatch(ptr, pc - 1, .index_key);
    if (status != .done) return status;
    return dispatch(ptr, pc, .get);
}

// The compiled store rejected a hole or a growing array. Reuse the
// numeric key, but preserve conversion and store as separate bytecode
// boundaries for arbitrary keys and for the normalized resume entry.
pub fn denseWriteMiss(ptr: *anyopaque, pc: Index) callconv(.c) bc.Status {
    const f: *Frame = @ptrCast(@alignCast(ptr));
    const access = f.code.insts[pc];
    const key = f.code.insts[pc - 1];
    std.debug.assert(key.op == .index_key and access.op == .set and access.d == none and access.e == 0);
    const regs = f.registers;
    const base = regs[access.a];
    const raw = regs[key.b];
    if (base.isObject() and Object.from(base).data == .array and property.numericIndex(raw)) {
        regs[key.a] = raw;
        f.pc = pc;
        f.needs_poll = true;
        observeIndex(f, access, base, raw);
        // Match the ordinary .set entry. A setter may release only the
        // block belonging to this instruction.
        f.vm.gc_block += 1;
        defer f.vm.gc_block -= 1;
        property.setArray(f, base, @intFromFloat(raw.asNum()), regs[access.c], access.flags.strict) catch |err| {
            f.failure = err;
            return .failed;
        };
        return if (f.deopt_requested) deoptAfter(f) else .done;
    }
    const status = dispatch(ptr, pc - 1, .index_key);
    if (status != .done) return status;
    return dispatch(ptr, pc, .set);
}

pub fn arrayFallback(ptr: *anyopaque, pc: Index) bc.Status {
    const f: *Frame = @ptrCast(@alignCast(ptr));
    return if (f.code.insts[pc].op == .construct) dispatch(ptr, pc, .construct) else dispatch(ptr, pc, .call);
}

/// A fixed-name assignment on a fresh object commonly adds a field.
/// Cache.transition checks the current layout, realm, extensibility
/// and each prototype before committing the write and its barrier.
pub fn transitionStub(ptr: *anyopaque, pc: Index) callconv(.c) bc.Status {
    return transition(ptr, pc, false);
}

pub fn computedTransitionStub(ptr: *anyopaque, pc: Index) callconv(.c) bc.Status {
    return transition(ptr, pc, true);
}

inline fn transition(ptr: *anyopaque, pc: Index, comptime computed: bool) bc.Status {
    const f: *Frame = @ptrCast(@alignCast(ptr));
    const ins = &f.code.insts[pc];
    const receiver = f.registers[ins.a];
    if (receiver.isObject()) {
        if (ins.cache().?.paths) |paths| {
            f.pc = pc;
            f.needs_poll = true;
            const key = if (computed) f.registers[ins.b] else f.code.constants[ins.e - 1];
            if (computed) observeIndex(f, ins.*, receiver, key);
            const hit = paths.transition(f.vm, Object.from(receiver), key, f.registers[ins.c]) catch |err| {
                f.failure = err;
                return .failed;
            };
            if (hit) return if (f.deopt_requested) deoptAfter(f) else .done;
        }
    }
    return dispatch(ptr, pc, .set);
}

pub fn callFallback(ptr: *anyopaque, pc: Index) bc.Status {
    return dispatch(ptr, pc, .call);
}

fn runtimeStub(ptr: *anyopaque, pc: Index) callconv(.c) bc.Status {
    return dispatch(ptr, pc, null);
}

// A valid optimized image can continue when tick and safepoint
// have no work. Keep the bytecode PC and saturating heat counter
// identical to execute. All other cases use the normal loop handler.
fn optimizedBackedge(ptr: *anyopaque, pc: Index) callconv(.c) bc.Status {
    const f: *Frame = @ptrCast(@alignCast(ptr));
    const vm = f.vm;
    const code = f.code;
    f.pc = pc;
    if (f.optimized and !f.fuel_limited and !f.deopt_requested and !f.recovering_inline and
        !vm.metered() and vm.options.parent_interrupt == null and
        !vm.needsSafepoint() and vm.realm.profiler.recording == null and !code.tiering.invalidated)
    {
        @branchHint(.likely);
        f.needs_poll = false;
        code.heat +|= 1;
        return .done;
    }
    return dispatch(ptr, pc, .loop);
}

inline fn dispatch(ptr: *anyopaque, pc: Index, comptime op: ?bc.Op) bc.Status {
    const f: *Frame = @ptrCast(@alignCast(ptr));
    f.pc = pc;
    f.needs_poll = true;
    if (op) |expected| std.debug.assert(f.code.insts[pc].op == expected);
    const status = execute(f, op) catch |err| {
        f.failure = err;
        return .failed;
    };
    if (f.deopt_requested and status == .done) return deoptAfter(f);
    return status;
}

// A diagnostic request can arrive from a callback. The current
// instruction, including its result assignment, has already completed.
pub noinline fn deoptAfter(f: *Frame) bc.Status {
    const ins = f.code.insts[f.pc];
    f.pc = if (ins.op == .loop) ins.a else f.pc + 1;
    f.deopt_requested = false;
    return .deopt;
}

pub fn compilerHooks(vm: *VM, tier: bc.Tier) jit.Hooks {
    var native_hooks = hooks(vm.options.profile);
    native_hooks.engine = vm;
    native_hooks.tier_controls = vm.options.dialect.native_syntax;
    native_hooks.inline_counters = vm.options.inline_counters;
    if (tier == .optimized and !vm.options.profile) {
        native_hooks.stubs[@backingInt(bc.Op.call)] = if (vm.metered()) meteredCallStub else fastCallStub;
        native_hooks.known_call = knownCallStub;
        native_hooks.arrow_call = arrowCallStub;
        native_hooks.transfer_call = transferCallStub;
        native_hooks.polymorphic_call = polymorphicCallStub;
    }
    return native_hooks;
}

noinline fn image(f: *Frame, tier: bc.Tier) Error!?*const bc.Image {
    const vm = f.vm;
    const code = f.code;
    const slot = if (tier == .baseline) &code.baseline else &code.optimized;
    // A callback may re-enter this function while an older optimized
    // image is still executing. Retire it only after all native returns.
    if (tier == .optimized and code.tiering.invalidated and code.optimized_depth == 0) {
        if (slot.*) |old| old.destroy(vm.a);
        slot.* = null;
        code.tiering.invalidated = false;
    }
    if (slot.*) |img| return img;
    if (code.jit_failed or !bc.supported) return null;
    // A large script or a stream of source units can enter thousands of
    // initializers just once. Dynamic functions also start with a wrapper.
    // Collect their usual feedback without a native mapping per function.
    // A hot entry still gets optimized code, and a side exit can request
    // a real baseline image while that optimized image is installed.
    const options = &vm.options;
    if (tier == .baseline and code.optimized == null and options.jit == .auto and
        options.threshold == rt.default_threshold and options.adaptive_osr and
        !options.baseline_first and !options.profile and !options.dialect.native_syntax and
        code.owner != null and (vm.worker_thread or code.owner.?.script.source.len >= 8 * 1024 or
        vm.programs.items.len >= 128 or code.owner.?.script.origin != null))
    {
        code.interpreted_feedback = true;
        return null;
    }
    // A failed guard can resume near the end of a large body.
    // Reuse the feedback interpreter for a bounded number of exits
    // before paying for a whole new baseline mapping. The interpreter
    // performs the same loop polling and can still transfer on stack.
    if (tier == .baseline and code.insts.len >= 256 and f.deoptimized and
        code.optimized != null and code.deferred_exits < 4 and
        (f.feedback_wait != 0 or f.recovering_inline) and code.interpreted_feedback and
        options.jit == .auto and options.adaptive_osr and options.threshold == rt.default_threshold and
        !options.baseline_first and !options.profile and !options.dialect.native_syntax and
        code.tiering.request == .normal and !vm.metered() and !f.fuel_limited and
        options.parent_interrupt == null and !code.tiering.retire_image)
    {
        code.deferred_exits += 1;
        return null;
    }
    const native_hooks = compilerHooks(vm, tier);
    const checked = if (tier == .optimized and vm.options.jit_background == .check) @import("jit_background.zig").Check.run(vm, code, &native_hooks) else null;
    const img = (checked orelse jit.compile(vm.a, code, tier, &native_hooks)) catch |err| {
        if (err == error.OutOfMemory) {
            // Native code is optional. Keep interpreting if only the heap
            // limit stands in the way of compiling this function.
            const b = vm.heap.budget orelse return error.OutOfMemory;
            if (!b.denied or vm.options.jit != .auto) return error.OutOfMemory;
            b.denied = false;
        }
        if (vm.options.jit != .auto) return error.JitUnavailable;
        vm.stats.fallbacks += 1;
        code.jit_failed = true;
        if (vm.options.trace_jit) std.debug.print("[jit] interpreter fallback for {s} ({t})\n", .{ code.name, err });
        return null;
    };
    return try install(vm, code, tier, img);
}

/// Publish a compiled image as the entry point of its tier.
pub fn install(vm: *VM, code: *bc.Code, tier: bc.Tier, img: bc.Image) error{OutOfMemory}!*bc.Image {
    const slot = if (tier == .baseline) &code.baseline else &code.optimized;
    std.debug.assert(slot.* == null);
    errdefer img.deinit(vm.a);
    const entry = try vm.a.create(bc.Image);
    entry.* = img;
    entry.trained_at = code.heat;
    slot.* = entry;
    if (entry.global_call_sites or entry.binding_guard != null) @import("jit_global.zig").attach(vm, code, entry);
    if (tier == .baseline) vm.stats.baseline_compilations += 1 else vm.stats.optimized_compilations += 1;
    vm.stats.code_bytes += img.memory.len;
    vm.stats.specializations += img.specializations;
    vm.stats.shape_sites += img.shape_sites;
    vm.stats.forwarded_reads += img.forwarded_reads;
    vm.stats.reused_reads += img.reused_reads;
    vm.stats.grouped_reads += img.grouped_reads;
    vm.stats.view_sites += img.view_sites;
    vm.stats.dense_sites += img.dense_sites;
    vm.stats.branch_sites += img.branch_sites;
    vm.stats.register_loops += img.register_loops;
    vm.stats.inline_sites += img.inline_sites;
    if (img.inline_data) |storage| vm.stats.ssa.merge(storage.stats);
    vm.stats.recursive_sites += img.recursive_sites;
    if (vm.options.trace_jit)
        std.debug.print("[jit] {t} {s}  {d} bytes, {d} numeric specializations, {d} register loops\n", .{ tier, code.name, img.memory.len, img.specializations, img.register_loops });
    return entry;
}

fn hot(vm: *VM, code: *bc.Code) bool {
    if (!hotNow(vm, code)) return false;
    if (vm.options.jit_background == .on and (code.optimized == null or code.tiering.invalidated))
        return @import("jit_background.zig").ready(vm, code);
    return true;
}

fn hotNow(vm: *VM, code: *bc.Code) bool {
    if (code.tiering.request == .never or code.tiering.retire_image) return false;
    return atThreshold(vm, code);
}

inline fn atThreshold(vm: *VM, code: *bc.Code) bool {
    if (vm.options.jit != .auto) return vm.options.jit == .optimized;
    if (code.optimized != null and !code.tiering.invalidated) return true;
    if (code.tiering.request == .next) return true;

    // A few calls or a short loop can pay for optimizing a small function.
    // Compiling an entire large initializer also lowers all its cold paths.
    // Scale only the first automatic tier change for interpreted scripts.
    var threshold = vm.tier_threshold;
    if (code.interpreted_feedback and code.insts.len > 256 and code.optimized == null and code.tiering.request == .normal) {
        const factor: u32 = @intCast(@min(4, 1 + code.insts.len / 256));
        threshold *|= factor;
    }
    return code.heat >= threshold;
}

/// Numeric callback loops have only two regions. The dense input can
/// contain a hole or an object, which forces a side exit. The output is
/// uncommitted capacity, invisible to user code until the loop succeeds.
fn callbackRegion(ptr: *anyopaque, region: Index, _: u64, _: ?*bc.PropertyCache, _: u32) callconv(.c) jit.ArrayRegion {
    const f: *Frame = @ptrCast(@alignCast(ptr));
    return .{ .address = f.scratch.region_bases[region], .length = f.args.len };
}

pub const CallbackMode = enum { map, filter, reduce };
pub fn arrayCallback(vm: *VM, source: V, len: usize, callback: V, mode: CallbackMode, dst: V, initial: V) Error!?V {
    if (comptime !bc.supported) return null;
    if (len < 8 or !source.isObject() or !callback.isObject() or vm.options.fuel != 0 or vm.options.interrupt != null or
        vm.call_depth >= vm.options.max_call_depth or vm.options.jit == .off or vm.options.jit == .baseline) return null;
    const array = Object.from(source);
    if (array.data != .array or len > array.itemSlice().len or len > array.indexedLength()) return null;
    const fun = Object.from(callback);
    if (fun.realm != vm.realm) return null;
    const code = fun.functionCode() orelse return null;
    if (!hotNow(vm, code) or code.tiering.request != .normal) return null;
    const reduce = mode == .reduce;
    const items = array.itemSlice()[0..len];
    const from: usize = @intFromBool(reduce and initial.is(V.empty));
    const accumulator = if (!reduce) V.zero else if (from != 0) items[0] else initial;
    if (!accumulator.isNumber()) return null;
    if (!reduce) {
        if (!dst.isObject()) return null;
        const result = Object.from(dst);
        if (result.data != .array or result.array_flags.sparse_indices or !result.flags.extensible or !result.array_flags.length_writable or
            result.itemSlice().len != 0 or result.indexedLength() != if (mode == .map) len else @as(usize, 0)) return null;
    }
    if (code.callbacks == null) {
        const cache = try vm.a.create(bc.Callbacks);
        cache.* = .{};
        code.callbacks = cache;
    }
    const cache = code.callbacks.?;
    const slot: usize = @intFromBool(reduce);
    if (!cache.tried[slot]) {
        var h = hooks(vm.options.profile);
        h.inline_counters = vm.options.inline_counters;
        h.array_region = callbackRegion;
        cache.images[slot] = jit.compileCallback(vm.a, code, reduce, &h) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (vm.options.jit == .optimized) return error.JitUnavailable;
            vm.stats.fallbacks += 1;
            return null;
        };
        cache.tried[slot] = true;
        if (cache.images[slot]) |img| {
            vm.stats.optimized_compilations += 1;
            vm.stats.code_bytes += img.memory.len;
            vm.stats.specializations += 1;
            vm.stats.inline_sites += 1;
            vm.stats.register_loops += 1;
            if (vm.options.trace_jit) std.debug.print("[jit] optimized array {t} callback {s}  {d} bytes\n", .{ mode, code.name, img.memory.len });
        }
    }
    const img = cache.images[slot] orelse return null;
    var regs = [_]V{ V.empty, V.undef, V.undef, V.int(from), V.int(len), V.undef, V.undef, accumulator };
    var frame = Frame{ .vm = vm, .parent = vm.frame, .code = code, .registers = &regs, .callee = callback, .args = items };
    frame.scratch.region_bases[0] = @intFromPtr(items.ptr);
    var output: []V = &.{};
    if (!reduce) {
        const dest = Object.from(dst);
        try dest.writableElements(&vm.heap, len);
        output = dest.itemList().unusedCapacitySlice()[0..len];
        frame.scratch.region_bases[1] = @intFromPtr(output.ptr);
    }
    vm.stats.optimized_entries += 1;
    vm.stats.native_entries += 1;
    const status = img.enter(&frame, 0);
    std.debug.assert(status == .done);
    if (regs[0].is(V.empty)) return null;
    vm.stats.inline_hits += len - from;
    vm.stats.callback_loops += 1;
    vm.stats.callback_items += len - from;
    if (reduce) return regs[0];
    const dest = Object.from(dst);
    var count: usize = 0;
    if (mode == .map) {
        count = len;
        for (output) |*element| {
            const n: f64 = @bitCast(element.bits);
            element.* = if (img.boolean_result) V.boolean(n != 0) else V.num(n);
        }
    } else {
        for (output, items) |predicate, item| {
            const n: f64 = @bitCast(predicate.bits);
            if (n != 0 and !std.math.isNan(n)) {
                output[count] = item;
                count += 1;
            }
        }
    }
    dest.itemList().items.len = count;
    dest.data.array.length = @intCast(count);
    return dst;
}

/// Operations that can finish without allocating, polling or running JS.
/// On a miss, leave all operands intact. The runtime handles allocation,
/// coercion, feedback and temporal dead zone errors at the original PC.
inline fn registerOp(f: *Frame, ins: *bc.Inst, comptime hint: ?bc.Op, comptime mode: enum { execute, leaf }) bool {
    const pure = mode == .leaf;
    const op = hint orelse ins.op;
    const regs = f.registers;
    const a = ins.a;
    const b = ins.b;
    switch (op) {
        .constant => regs[a] = f.code.constants[b],
        .move => regs[a] = regs[b],
        .argument => regs[a] = if (b < f.args.len) f.args[b] else V.undef,
        .callee => regs[a] = f.callee,
        .declare_local => {
            if (f.code.isBoxed(a)) return false;
            regs[a] = if (b == 1) V.undef else V.empty;
        },
        .read_local, .read_up => {
            const v = if (op == .read_local) local(f, b).* else upvalue(f, b).*;
            if (v.is(V.empty)) return false;
            regs[a] = v;
        },
        .init_local, .write_local => {
            if (op == .write_local and local(f, a).is(V.empty)) return false;
            if (f.code.isBoxed(a)) {
                if (pure) return false;
                f.vm.heap.setCell(regs[a], regs[b]);
            } else regs[a] = regs[b];
        },
        .write_up => {
            if (pure) return false;
            if (upvalue(f, a).is(V.empty)) return false;
            f.vm.heap.setCell(Object.from(f.callee).data.function.context.captures[a], regs[b]);
        },
        .inc, .dec, .neg => {
            if (!regs[b].isNumber()) return false;
            regs[a] = ops.numberUnary(op, regs[b].asNum());
        },
        .to_numeric, .pos => {
            if (!regs[b].isNumber()) return false;
            regs[a] = V.num(regs[b].asNum());
        },
        .not => {
            if (!pure and !regs[b].isNumber()) ins.feedback = .generic;
            regs[a] = V.boolean(!ops.truthy(regs[b]));
        },
        .type_is => regs[a] = V.boolean((@backingInt(ops.runtimeType(regs[b])) == ins.c) != (ins.d != 0)),
        .add, .sub, .mul, .div, .mod, .pow, .band, .bor, .bxor, .shl, .shr, .ushr, .eq, .ne, .strict_eq, .strict_ne, .lt, .le, .gt, .ge => {
            // Only these two feedback states are unchanged by a numeric
            // pair. Leave word range checks and mask profiling to execute.
            const lhs = regs[b];
            const rhs = regs[ins.c];
            if (!lhs.isNumber() or !rhs.isNumber() or (!pure and ins.feedback != .number and ins.feedback != .generic)) return false;
            regs[a] = @import("arithmetic.zig").binary(op, lhs.asNum(), rhs.asNum());
        },
        else => return false,
    }
    return true;
}

// An interpreted target of a native call may be one of thousands of
// distinct closures. A small, pure body can stay on the register stack
// without installing another native image or publishing a callee frame.
noinline fn callLeaf(parent: *Frame, code: *bc.Code, callee: V, receiver: V, target: V, args: []const V, regs: []V) ?V {
    const vm = parent.vm;
    if (code.leaf.state == .skip or code.heat == 0 or !code.activated or parent.deopt_requested or
        vm.options.parent_interrupt != null or vm.heap.budget != null or
        vm.realm.profiler.recording != null or vm.call_depth + 1 >= managed_start or vm.options.jit != .auto or
        vm.options.threshold != rt.default_threshold or vm.options.baseline_first or
        !vm.options.adaptive_osr or vm.options.dialect.native_syntax or
        vm.options.dialect.coverage != .off or code.coverage != null) return null;
    if (code.leaf.state == .unknown) code.leaf = Leaf.analyze(code);
    const value = switch (code.leaf.state) {
        .skip, .unknown => return null,
        .direct, .choice => code.leaf.run(code, args) orelse return null,
        .scan => scanLeaf(parent, code, callee, receiver, target, args, regs) orelse return null,
    };
    if (vm.options.inline_counters) vm.stats.leaf_calls += 1;
    return value;
}

// All bindings are private and unboxed. Only forward branches and
// register operations with no visible effects can succeed. On a miss
// normal entry reinitializes the same register range before replay.
fn scanLeaf(parent: *Frame, code: *bc.Code, callee: V, receiver: V, target: V, args: []const V, regs: []V) ?V {
    std.debug.assert(code.boxed.len == 0 and code.call_sites <= 1);
    var temp = Leaf.Temporary{};
    var local_frame = Frame{
        .vm = parent.vm,
        .parent = parent,
        .code = code,
        .registers = regs.ptr,
        .args = args,
        .callee = callee,
    };
    initRegisters(regs, receiver, target);
    var pc: Index = 0;
    while (true) {
        const ins = &code.insts[pc];
        switch (ins.op) {
            .read_global => regs[ins.a] = Leaf.global(parent.vm, code, ins.b) orelse return null,
            .get => regs[ins.a] = Leaf.get(parent.vm, code, ins, regs[ins.b]) orelse return null,
            .call => regs[ins.a] = temp.call(parent.vm, regs.ptr, ins) orelse return null,
            .ret => return temp.returned(regs[ins.a]),
            .jump => {
                if (ins.a <= pc) return null;
                pc = ins.a;
                continue;
            },
            .if_true, .if_false, .if_nullish, .if_not_nullish, .if_defined => {
                if (ins.b <= pc) return null;
                if (takeBranch(ins.op, regs[ins.a])) {
                    pc = ins.b;
                    continue;
                }
            },
            inline else => |op| if (!registerOp(&local_frame, ins, op, .leaf)) return null,
        }
        pc += 1;
    }
}

inline fn takeBranch(op: bc.Op, value: V) bool {
    return switch (op) {
        .if_true => ops.truthy(value),
        .if_false => !ops.truthy(value),
        .if_nullish => value.nullish(),
        .if_not_nullish => !value.nullish(),
        .if_defined => !value.is(V.undef),
        else => unreachable,
    };
}

fn interpret(f: *Frame) bc.Status {
    // Avoid reserving the unoptimized scratch space of every opcode
    // throughout nested JS calls. The stubs use the same operations.
    if (@import("builtin").mode == .debug) return interpretLoop(f, true);
    // Retain per-opcode helper counts and the pending deoptimization check.
    if (f.code.profile != null or f.deopt_requested) return interpretLoop(f, true);
    return interpretLoop(f, false);
}

/// Stay on a local cursor between calls. Only a stub, return or
/// suspension makes the PC visible outside this loop. Each register
/// operation dispatches directly to its successor.
inline fn interpretLoop(f: *Frame, comptime use_stubs: bool) bc.Status {
    const stubs = comptime blk: {
        @setEvalBranchQuota(20_000);
        break :blk hooks(false).stubs;
    };
    const base = f.code.insts;
    var pc = f.pc;
    while (true) {
        step: switch (base[pc].op) {
            .ret => {
                f.pc = pc;
                f.registers[0] = f.registers[base[pc].a];
                return .done;
            },
            .jump => {
                pc = base[pc].a;
                continue :step base[pc].op;
            },
            inline .if_true, .if_false, .if_nullish, .if_not_nullish, .if_defined => |op| {
                if (!use_stubs) {
                    const ins = &base[pc];
                    f.needs_poll = true;
                    pc = if (takeBranch(op, f.registers[ins.a])) ins.b else pc + 1;
                    continue :step base[pc].op;
                }
            },
            .index_key => {
                const ins = &base[pc];
                const key = f.registers[ins.b];
                if (!use_stubs and !f.registers[ins.c].nullish() and property.numericIndex(key)) {
                    f.registers[ins.a] = key;
                    f.needs_poll = true;
                    pc += 1;
                    continue :step base[pc].op;
                }
            },
            inline .constant,
            .move,
            .argument,
            .callee,
            .declare_local,
            .read_local,
            .read_up,
            .init_local,
            .write_local,
            .write_up,
            .inc,
            .dec,
            .neg,
            .pos,
            .to_numeric,
            .not,
            .type_is,
            .add,
            .sub,
            .mul,
            .div,
            .mod,
            .pow,
            .band,
            .bor,
            .bxor,
            .shl,
            .shr,
            .ushr,
            .eq,
            .ne,
            .strict_eq,
            .strict_ne,
            .lt,
            .le,
            .gt,
            .ge,
            => |op| if (!use_stubs and registerOp(f, &base[pc], op, .execute)) {
                f.needs_poll = true;
                pc += 1;
                continue :step base[pc].op;
            },
            else => {},
        }
        const ins = &base[pc];
        const status = if (use_stubs and f.code.profile != null)
            profileStub(f, pc)
        else
            stubs[@backingInt(ins.op)](f, pc);
        switch (status) {
            .done => pc = if (ins.op == .loop) ins.a else pc + 1,
            .taken => pc = ins.b,
            else => return status,
        }
    }
}

// JavaScript calls move to the managed stack from this depth, in the same
// execution tier. Keep a margin of native stack for runtime helpers, native
// callbacks and exception formatting.
pub const managed_start = rt.native_call_limit - 192;

fn runFrame(f: *Frame) Error!bc.Status {
    const vm = f.vm;
    const code = f.code;
    const old = vm.frame;
    vm.frame = f;
    defer vm.frame = old;
    // Arrows and direct eval share the derived constructor's this binding.
    // It may be initialized after an arrow escapes or while it is suspended.
    if (code.kind == .derived) {
        f.this_cell = try vm.heap.cell(f.registers[1]);
    } else if (f.callee.isObject() and (code.kind == .arrow or code.eval_mode)) {
        const this = Object.from(f.callee).data.function.context.lexical_this;
        if (this.tag() == .cell) {
            f.this_cell = this;
            f.registers[1] = this.ptr(Cell).value;
        }
    }
    if (f.callee.isObject() and Object.from(f.callee).data == .function)
        f.captures = Object.from(f.callee).data.function.context.captures.ptr;
    f.fuel_limited = vm.options.fuel != 0 or vm.options.interrupt != null;
    f.managed = vm.call_depth >= managed_start;
    f.inline_allowed = !f.managed and !f.fuel_limited and vm.call_depth < vm.options.max_call_depth;
    if (f.managed) return runManaged(f);
    return driveFrame(f);
}

// Managed children retain the same parent and argument links as normal
// calls. Their caller remains paused at the call PC for stack inspection,
// precise collection and exception routing, including across re-entry.
pub const Managed = struct {
    frame: Frame = undefined,
    tail: rt.TailCall = .{},
    storage: []V = &.{},

    // Only active frames are roots. Reuse bounded scratch space at each
    // depth, never moving registers that belong to a suspended caller.
    fn reserve(vm: *VM, n: usize) Error!struct { *Managed, []V } {
        if (vm.managed_cache.len == 0) {
            const capacity = @min(128, vm.options.max_managed_stack_bytes / @sizeOf(Managed));
            vm.managed_cache = try vm.a.alloc(Managed, capacity);
            for (vm.managed_cache) |*entry| entry.storage = &.{};
        }
        if (vm.managed_depth < vm.managed_cache.len) {
            const node = &vm.managed_cache[vm.managed_depth];
            if (node.storage.len >= n) {
                vm.stats.reused_frames += 1;
                return .{ node, node.storage[0..n] };
            }
            if (n > 512) return .{ node, try vm.a.alloc(V, n) };
            const fresh = try vm.a.alloc(V, std.math.ceilPowerOfTwoAssert(usize, n));
            vm.a.free(node.storage);
            node.storage = fresh;
            return .{ node, fresh[0..n] };
        }
        const node = try vm.a.create(Managed);
        errdefer vm.a.destroy(node);
        return .{ node, try vm.a.alloc(V, n) };
    }
};

fn canPushChild(f: *Frame, value: V) bool {
    if (!value.isObject()) return false;
    const obj = Object.from(value);
    const code = obj.functionCode() orelse return false;
    if (obj.realm != f.vm.realm or code.generator or code.async_fn or code.eval_mode) return false;
    return code.kind == .function or code.kind == .method or code.kind == .arrow;
}

fn pushChild(parent: *Frame) Error!*Frame {
    const vm = parent.vm;
    try vm.tick();
    if (vm.call_depth >= vm.options.max_call_depth) return vm.rangeError("Maximum call stack size exceeded");
    const ins = parent.code.insts[parent.pc];
    const regs = parent.registers;
    const callee = regs[ins.b];
    const closure = Object.from(callee).data.function;
    const code = closure.code;
    const arrow = code.kind == .arrow;
    var receiver = if (arrow) closure.context.lexical_this else callReceiver(parent, ins.c);
    var cell = V.undef;
    if (arrow and receiver.tag() == .cell) {
        cell = receiver;
        receiver = cell.ptr(Cell).value;
    } else if (!arrow and !code.strict and !receiver.isObject()) {
        receiver = if (receiver.nullish()) vm.realm.global else try objects.box(vm, receiver);
    }
    try code.prepare(vm);
    const size = @sizeOf(Managed) + @as(usize, code.regs) * @sizeOf(V);
    if (size > vm.options.max_managed_stack_bytes -| vm.managed_stack_bytes)
        return vm.rangeError("Maximum call stack size exceeded");
    const child, const slots = try Managed.reserve(vm, code.regs);
    initRegisters(slots, receiver, if (arrow) closure.context.lexical_target else V.undef);
    child.tail = .{};
    child.frame = .{
        .vm = vm,
        .parent = parent,
        .code = code,
        .callee = callee,
        .registers = slots.ptr,
        .captures = closure.context.captures.ptr,
        .args = if (ins.e == none) Object.from(regs[ins.d]).itemSlice() else regs[ins.d..][0..ins.e],
        .this_cell = cell,
        .managed = true,
        .fuel_limited = parent.fuel_limited,
    };
    if (code.has_tail_calls) child.frame.tail = &child.tail;
    vm.call_depth += 1;
    vm.managed_depth += 1;
    vm.managed_stack_bytes += size;
    vm.stats.heap_calls += 1;
    vm.frame = &child.frame;
    return &child.frame;
}

fn popChild(child: *Frame, outcome: Error!bc.Status) Error!V {
    const vm = child.vm;
    const node: *Managed = @fieldParentPtr("frame", child);
    // A tail target can reuse this node immediately and collect the
    // caller's code. Detach its argument buffer before unlinking.
    var tail = node.tail;
    const regs = child.regs();
    const result = regs[0];
    vm.call_depth -= 1;
    vm.managed_depth -= 1;
    vm.managed_stack_bytes -= @sizeOf(Managed) + regs.len * @sizeOf(V);
    vm.frame = child.parent;
    if (vm.managed_depth >= vm.managed_cache.len) {
        vm.a.free(regs);
        vm.a.destroy(node);
    } else if (regs.ptr != node.storage.ptr) vm.a.free(regs);
    defer tail.args.deinit(vm.a);
    const status = try outcome;
    if (status == .tail) {
        vm.stats.tail_calls += 1;
        return vm.call(tail.callee, tail.receiver, tail.args.items());
    }
    std.debug.assert(status == .done);
    return result;
}

pub fn resumeCaller(parent: *Frame, result: Error!V) Error!bc.Status {
    const vm = parent.vm;
    const ins = parent.code.insts[parent.pc];
    parent.registers[ins.a] = result catch |err| {
        parent.failure = err;
        return resumeFrame(parent, .failed);
    };
    if (vm.gc_requested and vm.gc_block == 0) vm.completeCollection() catch |err| {
        parent.failure = err;
        return resumeFrame(parent, .failed);
    };
    if (parent.deopt_requested) return resumeFrame(parent, deoptAfter(parent));
    parent.pc += 1;
    return resumeFrame(parent, null);
}

noinline fn runManaged(root: *Frame) Error!bc.Status {
    var current = root;
    var outcome = driveFrame(root);
    while (true) {
        if (outcome) |status| {
            if (status == .call_child) {
                current = pushChild(current) catch |err| {
                    outcome = resumeCaller(current, err);
                    continue;
                };
                outcome = driveFrame(current);
                continue;
            }
        } else |_| {}
        if (current == root) return outcome;
        const parent = current.parent.?;
        const result = popChild(current, outcome);
        current = parent;
        outcome = resumeCaller(parent, result);
    }
}

// Both ordinary and direct entries share the exact same resume, exception,
// on-stack replacement and deoptimization transitions.
inline fn driveFrame(f: *Frame) Error!bc.Status {
    const vm = f.vm;
    const code = f.code;
    if (!code.activated) try code.activate(vm);
    code.heat +|= 1;
    if (vm.options.dialect.coverage != .off and f.pc == 0) @import("coverage.zig").previousEntry(vm, code);
    // Keep a hot entry independent of compilation, profiling and
    // exceptional exits. Reuse the ordinary resume logic on a side exit.
    if (!f.deoptimized) {
        if (takeOptimized(vm, code)) |img| return enterOptimized(vm, code, f, img, f.pc);
    }
    return resumeFrame(f, null);
}

// Consume a one-shot request only when an installed image is about to
// execute. A known target already checked the entire tier state, including
// the absence of any request, before reserving its register range.
inline fn takeOptimized(vm: *VM, code: *bc.Code) ?*const bc.Image {
    if (vm.options.profile or code.tiering.invalidated or !hot(vm, code)) return null;
    const img = code.optimized orelse return null;
    if (code.tiering.request == .next) code.tiering.request = .normal;
    return img;
}

inline fn enterOptimized(vm: *VM, code: *bc.Code, f: *Frame, img: *const bc.Image, pc: Index) Error!bc.Status {
    std.debug.assert(vm == f.vm and code == f.code and code.tiering.request != .next);
    f.optimized = true;
    code.optimized_depth += 1;
    vm.stats.native_entries += 1;
    vm.stats.optimized_entries += 1;
    const status = img.enter(f, pc);
    leaveOptimized(vm, code);
    switch (status) {
        .done, .tail, .suspended, .call_child => return status,
        else => {
            f.reusable_comparator = false;
            return resumeFrame(f, status);
        },
    }
}

inline fn leaveOptimized(vm: *VM, code: *bc.Code) void {
    code.optimized_depth -= 1;
    if (code.tiering.retire_image) @import("intrinsics.zig").retire(vm, code);
}

pub noinline fn resumeFrame(f: *Frame, prior: ?bc.Status) Error!bc.Status {
    const vm = f.vm;
    const code = f.code;
    var initial = prior;
    // A different tier can expose a formerly private string. Never
    // extend a buffer across a side exit or a managed continuation.
    if (!code.generator and !code.async_fn) f.pending_value = V.undef;
    var sample: @import("profile.zig").Sample = undefined;
    const profiling = vm.options.profile;
    if (profiling) try sample.begin(vm, code);
    defer if (profiling) sample.end(vm);
    while (true) {
        const status = if (initial) |previous| blk: {
            initial = null;
            break :blk previous;
        } else run: {
            const tier: bc.Tier = if (!f.deoptimized and hot(vm, code)) .optimized else .baseline;
            const img = if (vm.options.jit == .off) null else if (tier == .optimized and !code.tiering.invalidated and code.optimized != null) code.optimized.? else try image(f, tier);
            f.optimized = img != null and tier == .optimized;
            break :run if (img) |native| blk: {
                vm.stats.native_entries += 1;
                if (profiling) sample.row.native += 1;
                if (f.optimized) {
                    vm.stats.optimized_entries += 1;
                    if (code.tiering.request == .next) code.tiering.request = .normal;
                    code.optimized_depth += 1;
                }
                defer if (f.optimized) leaveOptimized(vm, code);
                break :blk native.enter(f, f.pc);
            } else blk: {
                vm.stats.interpreted_entries += 1;
                break :blk interpret(f);
            };
        };
        switch (status) {
            .done, .tail, .suspended, .call_child => return status,
            .taken => unreachable,
            .failed => {
                const err = f.failure.?;
                f.failure = null;
                const ins = code.insts[f.pc];
                if (err == error.Exception and ins.handler != none) {
                    f.pc = ins.handler;
                    if (f.deopt_requested) {
                        f.deoptimized = true;
                        f.deopt_requested = false;
                        vm.stats.deoptimizations += 1;
                    }
                    vm.diagnostic = .{};
                    continue;
                }
                if (vm.diagnostic.message.len == 0) {
                    vm.filename = code.filename;
                    vm.diagnostic = .{ .loc = code.positions.at(f.pc), .message = @errorName(err) };
                }
                return err;
            },
            .optimize => {
                vm.stats.loop_transfers += 1;
                if (vm.options.trace_jit) std.debug.print("[jit] on-stack replacement {s} pc={d}\n", .{ code.name, f.pc });
            },
            .deopt => {
                // Collect a short run of baseline feedback after a failed
                // speculation. Adjacent misses in one burst should not each
                // pay for a full recompilation. Explicit requests still win.
                if (vm.options.jit == .auto and code.tiering.invalidated and code.tiering.request == .normal) {
                    code.heat = @min(code.heat, vm.tier_threshold -| 8);
                    if (!f.recovering_inline and !f.deopt_requested and !f.fuel_limited and
                        !vm.options.dialect.native_syntax and !code.tiering.retire_image and f.feedback_tries < 2)
                    {
                        f.feedback_tries += 1;
                        f.feedback_wait = 32;
                    }
                }
                f.deoptimized = true;
                f.deopt_requested = false;
                vm.stats.deoptimizations += 1;
                if (vm.options.trace_jit) std.debug.print("[jit] deopt {s} pc={d} ({t})\n", .{ code.name, f.pc, code.insts[f.pc].op });
            },
        }
    }
}

inline fn clearRegisters(comptime width: usize, regs: []V) void {
    // The last store can overlap the preceding one. It must end exactly
    // at the frame boundary since a neighboring frame may still be live.
    const Vector = @Vector(width, u64);
    const fill: Vector = @splat(V.undef.bits);
    const last = regs.len - width;
    var i: usize = 0;
    while (i < last) : (i += width) @as(*align(@alignOf(V)) Vector, @ptrCast(regs[i..].ptr)).* = fill;
    @as(*align(@alignOf(V)) Vector, @ptrCast(regs[last..].ptr)).* = fill;
}

inline fn clearBlock(ptr: [*]V) void {
    const Block = @Vector(8, u64);
    @as(*align(@alignOf(V)) Block, @ptrCast(ptr)).* = @splat(V.undef.bits);
}

inline fn initRegisters(regs: []V, receiver: V, target: V) void {
    std.debug.assert(regs.len >= 3);
    if (regs.len -% 8 <= 16) {
        @branchHint(.likely);
        // Cover frames of 8 through 24 slots with three stores. The
        // middle block begins no more than eight slots from either end.
        const last = regs.len - 8;
        clearBlock(regs.ptr);
        clearBlock(regs.ptr + (last >> 1));
        clearBlock(regs.ptr + last);
    } else {
        clearOtherRegisters(regs);
    }
    regs[1] = receiver;
    regs[2] = target;
}

noinline fn clearOtherRegisters(regs: []V) void {
    if (regs.len >= 8) {
        clearRegisters(8, regs);
    } else if (regs.len >= 4) {
        clearRegisters(4, regs);
    } else {
        regs[0] = V.undef;
    }
}

test "register initialization traces only fresh values and keeps both neighbors intact" {
    var data: [4 + 261 + 6]V = undefined;
    for (1..5) |base| {
        for (3..262) |size| {
            const sentinel = V.num(-0.0);
            @memset(&data, sentinel);
            const receiver = V.int(base);
            const target = V.int(size);
            initRegisters(data[base..][0..size], receiver, target);
            for (data, 0..) |value, i| {
                const expected = if (i < base or i >= base + size)
                    sentinel
                else switch (i - base) {
                    1 => receiver,
                    2 => target,
                    else => V.undef,
                };
                try std.testing.expectEqual(expected.bits, value.bits);
            }
        }
    }
}

pub fn runCode(vm: *VM, code: *bc.Code, callee: V, receiver: V, args: []const V, target: V) Error!V {
    return runInRealm(vm, code, callee, receiver, args, target, vm.realm, null);
}

fn runInRealm(vm: *VM, code: *bc.Code, callee: V, receiver: V, args: []const V, target: V, caller: *rt.Realm, tail: ?*rt.TailCall) Error!V {
    // A stable stack keeps pointers held by native frames valid across
    // recursive calls. Oversized frames use a separate allocation.
    try code.prepare(vm);
    if (vm.register_stack.len == 0) vm.register_stack = try vm.a.alloc(V, 4096);
    const base = vm.register_top;
    const end = base + code.regs;
    const stacked = end <= vm.register_stack.len;
    const regs = if (stacked) vm.register_stack[base..end] else try vm.a.alloc(V, code.regs);
    if (stacked) vm.register_top = end;
    defer if (stacked) {
        vm.register_top = base;
    } else vm.a.free(regs);
    initRegisters(regs, receiver, target);
    var frame = Frame{ .vm = vm, .parent = vm.frame, .code = code, .callee = callee, .registers = regs.ptr, .args = args };
    frame.tail = tail;
    if (code.kind == .constructor or (code.kind == .derived and code.default_ctor)) {
        // Super calls and field initializers execute in the constructor's
        // dynamic extent, before the parameter list and body. Keep its
        // receiver, target and arguments visible to GC and stack inspection.
        vm.frame = &frame;
        defer vm.frame = frame.parent;
        if (code.kind == .derived) regs[1] = try constructSuper(vm, callee, Object.from(callee).proto, args, target);
        try initializeFields(vm, callee, regs[1]);
        if (code.kind == .derived) return regs[1];
    }
    if (try runFrame(&frame) == .tail) return V.undef;
    if (code.eval_mode) {
        if (frame.parent) |parent| if (parent.registers[1].is(V.empty) and !regs[1].is(V.empty) and !target.is(V.undef)) {
            parent.registers[1] = regs[1];
        };
        return regs[0];
    }
    if (!target.is(V.undef) and code.kind != .arrow) {
        if (code.kind != .derived and (!regs[0].isObject() or regs[0].is(receiver)))
            @import("jit_field.zig").constructed(vm, code, receiver);
        _ = vm.enterRealm(caller);
        if (regs[0].isObject()) return regs[0];
        if (code.kind == .derived and !regs[0].is(V.undef)) return vm.typeError("Derived constructors may only return object or undefined");
        if (regs[1].is(V.empty)) return vm.referenceError(uninitialized_this);
        return regs[1];
    }
    return regs[0];
}

// An invalid superclass can itself be a proxy or define observable
// getters. Format the exception using internal metadata only.
fn superclassText(vm: *VM, parent: V, comptime name_only: bool) Error!Name {
    if (!parent.isObject()) return if (parent.tag() == .symbol) ops.symbolString(vm, parent) else ops.toString(vm, parent);
    const obj = Object.from(parent);
    if (obj.data == .native or obj.data == .function) {
        const id = if (obj.data == .native) obj.data.native.name else obj.data.function.code.name;
        if (name_only) return if (id.len != 0) id else "null";
        if (obj.data == .function and !obj.data.function.code.opaque_source) return text.fromUtf8(vm.temp(), obj.data.function.code.source);
        return std.fmt.allocPrint(vm.temp(), "function {s}() {{ [native code] }}", .{id});
    }
    switch (obj.data) {
        .array => return "[object Array]",
        .date => return "[object Date]",
        .regexp => return "[object RegExp]",
        .error_object => return "[object Error]",
        .arguments => return "[object Arguments]",
        .proxy => return "#<Object>",
        else => {},
    }
    if (obj.proto.is(V.nil) or obj.props.get("toString") != null) return "[object Object]";
    return std.fmt.allocPrint(vm.temp(), "#<{s}>", .{objects.diagnosticClass(parent)});
}

fn constructSuper(vm: *VM, owner: V, parent: V, args: []const V, target: V) Error!V {
    if (ops.constructor(parent)) return vm.construct(parent, args, target);
    const code = Object.from(owner).data.function.code;
    const id = if (code.name.len == 0) "anonymous class" else code.name;
    const superclass = try superclassText(vm, parent, true);
    return vm.typeError(try std.fmt.allocPrint(vm.temp(), "Super constructor {s} of {s} is not a constructor", .{ superclass, id }));
}

fn superOwner(f: *Frame) V {
    if (f.code.kind == .derived) return f.callee;
    if (f.callee.isObject()) return Object.from(f.callee).data.function.context.super_owner;
    return V.undef;
}

fn makeClosure(f: *Frame, child: *bc.Code) Error!V {
    const vm = f.vm;
    const arrow = child.kind == .arrow;
    const parent: rt.Proto = if (child.generator) (if (child.async_fn) .async_generator_function else .generator_function) else if (child.async_fn) .async_function else .function;
    const fn_value = try vm.heap.function(vm.proto(parent), .{
        .code = child,
        .captures = &.{},
        .lexical_this = if (arrow) (if (f.this_cell.is(V.undef)) f.registers[1] else f.this_cell) else V.undef,
        .super_owner = if (arrow) superOwner(f) else V.undef,
        .lexical_target = if (arrow) f.registers[2] else V.undef,
        .home = if (arrow and f.callee.isObject()) Object.from(f.callee).data.function.context.home else V.undef,
    }, child.captures.len);
    const obj = Object.from(fn_value);
    const captures = obj.data.function.context.captures;
    for (child.captures, 0..) |cap, i| {
        captures[i] = if (cap.local) f.registers[cap.index] else Object.from(f.callee).data.function.context.captures[cap.index];
        std.debug.assert(captures[i].tag() == .cell);
    }
    const name = if (child.name.len == 0) V.ref(.string, &empty_name) else try vm.str(child.name);
    var proto = V.undef;
    if (child.kind == .function and !child.async_fn and !child.generator and vm.heap.budget == null) {
        // Ordinary closures used as callbacks often never expose a prototype.
        // Install its non-configurable property in the correct order now.
        // The first descriptor read creates the object in the closure's realm.
        proto = V.empty;
    } else if (ops.constructor(fn_value) or child.generator) {
        proto = try vm.object(if (child.generator) (if (child.async_fn) .async_generator else .generator) else .object, .ordinary);
        if (!child.generator) try Object.from(proto).initConstructor(vm.a, fn_value);
    }
    obj.initFunctionProperties(name, proto, !vm.options.dialect.d8);
    return fn_value;
}

pub fn setFunctionName(vm: *VM, fn_value: V, key: V, kind: bc.PropertyKind) Error!void {
    const obj = Object.from(fn_value);
    var desc = obj.props.get("name") orelse return;
    if (desc.accessor or desc.writable or !desc.configurable) return;
    const name = if (objects.private(key.bytes())) ops.symbolDescription(key) orelse "" else if (key.tag() == .symbol) (if (ops.symbolDescription(key)) |d| try std.mem.concat(vm.temp(), u8, &.{ "[", d, "]" }) else "") else key.bytes();
    const prefix: Name = switch (kind) {
        .getter => "get ",
        .setter => "set ",
        else => "",
    };
    obj.remember();
    desc.value = try vm.str(if (prefix.len == 0) name else try std.mem.concat(vm.temp(), u8, &.{ prefix, name }));
    _ = obj.props.replace("name", desc);
}

/// The superclass can return a proxy or other exotic object. Trap lookup
/// and value conversion may call JS before the new field is reachable.
pub fn defineField(vm: *VM, receiver: V, key: V, value: V) Error!void {
    vm.gc_block += 1;
    defer vm.gc_block -= 1;
    _ = try objects.define(vm, receiver, key.bytes(), .{ .value = value, .symbol = objects.keySymbol(key) }, true);
}

pub fn installField(vm: *VM, receiver: V, key: V, initializer: V, flags: u8) Error!void {
    if (flags == 8) return @import("decorators.zig").initialize(vm, receiver, key, initializer);
    if (flags == 16) return @import("decorators.zig").extras(vm, receiver, initializer);
    const kind: bc.PropertyKind = @fromBackingInt(flags & 3);
    const value = if (kind == .normal) try vm.call(initializer, receiver, if (flags == bc.field_name_arg) &.{key} else &.{}) else initializer;
    if ((flags & 4) != 0) try setFunctionName(vm, value, key, .normal);
    if (!objects.private(key.bytes())) return defineField(vm, receiver, key, value);
    const obj = Object.from(receiver);
    if (!obj.flags.extensible or obj.data == .namespace) return vm.typeError("Cannot install private element on a non-extensible object");
    try obj.materializeFields(vm);
    var desc = mem.Descriptor{ .symbol = key, .enumerable = false, .writable = kind == .normal, .configurable = false };
    if (kind == .getter or kind == .setter) {
        desc = obj.props.get(key.bytes()) orelse desc;
        if (!(if (kind == .getter) desc.get else desc.set).is(V.undef)) return vm.typeError("Private accessor already initialized");
        desc.accessor = true;
        if (kind == .getter) desc.get = value else desc.set = value;
    } else {
        if (obj.props.contains(key.bytes())) return vm.typeError("Private field already initialized");
        desc.value = value;
    }
    try obj.put(vm.a, key.bytes(), desc);
}

pub fn initializeFields(vm: *VM, fn_value: V, receiver: V) Error!void {
    const fields = Object.from(fn_value).itemSlice();
    var i: usize = 0;
    while (i + 2 < fields.len) : (i += 3) {
        const kind: u8 = @intFromFloat(fields[i + 2].asNum());
        try installField(vm, receiver, fields[i], fields[i + 1], kind);
    }
}

// Registers and arguments are frame roots. Their owner also holds the
// result promise and must survive a collection inside a default parameter,
// the initial async call, and each subsequent resume.
fn runSuspension(task: V, frame: *Frame) Error!bc.Status {
    const vm = frame.vm;
    const old = vm.async_hooks.await_parent;
    if (vm.options.expose_async_hooks) {
        const promise = Object.from(task).data.generator.promise;
        vm.async_hooks.await_parent = if (promises.isPromise(promise)) Object.from(promise).data.promise.context.id else 0;
    }
    defer vm.async_hooks.await_parent = old;
    if (vm.gc_block != 0) return runFrame(frame);
    var roots = rt.NativeRoots{ .values = &.{task} };
    roots.link(vm);
    defer roots.unlink(vm);
    return runFrame(frame);
}

fn createGenerator(vm: *VM, callee: V, receiver: V, args: []const V, target: V) Error!V {
    const code = Object.from(callee).data.function.code;
    try code.prepare(vm);
    const regs = try vm.heap.payloadAllocator().alloc(V, code.regs);
    initRegisters(regs, receiver, target);
    const argv = vm.heap.payloadAllocator().dupe(V, args) catch |err| {
        vm.heap.payloadAllocator().free(regs);
        return err;
    };
    const task = vm.heap.object(V.nil, .{ .generator = .{
        .callee = callee,
        .async_fn = code.async_fn,
        .args = argv,
        .registers = regs,
    } }) catch |err| {
        vm.heap.payloadAllocator().free(regs);
        vm.heap.payloadAllocator().free(argv);
        return err;
    };
    if (code.generator or code.kind == .module) {
        // Parameter binding is eager, including default initializers. The
        // function body begins on the first .next() call.
        var frame = Frame{
            .vm = vm,
            .parent = vm.frame,
            .code = code,
            .callee = callee,
            .registers = regs.ptr,
            .args = argv,
        };
        _ = try runSuspension(task, &frame);
        Object.from(task).data.generator.pc = frame.pc;
        if (code.generator) {
            const proto = try vm.get(callee, "prototype");
            Object.from(task).replacePrototype(if (proto.isObject()) proto else vm.proto(if (code.async_fn) .async_generator else .generator));
        }
        return task;
    }
    const promise = try promises.pending(vm);
    Object.from(task).data.generator.promise = promise;
    _ = try resumeAsync(vm, task, V.undef, false);
    return promise;
}

pub fn startRepl(vm: *VM, code: *bc.Code) Error!V {
    try validateGlobalDeclarations(vm, code);
    const callee = try vm.object(.function, .{ .function = .{ .code = code, .captures = &.{} } });
    return createGenerator(vm, callee, vm.realm.global, &.{}, V.undef);
}

pub fn startModule(vm: *VM, code: *bc.Code) Error!V {
    const callee = try vm.object(.function, .{ .function = .{ .code = code, .captures = &.{} } });
    return createGenerator(vm, callee, V.undef, &.{}, V.undef);
}

pub fn evaluateModule(vm: *VM, task: V, async_fn: bool) Error!V {
    if (!async_fn) return resumeTask(vm, task, "next", V.undef);
    const result = try promises.pending(vm);
    Object.from(task).data.generator.promise = result;
    _ = try resumeAsync(vm, task, V.undef, false);
    return result;
}

fn resumeTask(vm: *VM, task: V, method: Name, input: V) Error!V {
    const g = Object.from(task).data.generator;
    if (g.state == .running) return vm.typeError("Generator is already executing");
    if (g.state == .done) {
        if (text.eq(method, "throw")) {
            vm.exception = input;
            return error.Exception;
        }
        return iterator.result(vm, .{ .value = if (text.eq(method, "return")) input else V.undef });
    }
    const code = Object.from(g.callee).data.function.code;
    if (code.coverage != null) @import("coverage.zig").resumeTask(vm, code);
    // Release arguments, registers and yielded objects on completion.
    // The developer shell can still retrieve the original generator
    // function, including after the last call returned done.
    defer if (g.state == .done) {
        g.releaseFrame(vm.heap.payloadAllocator());
        if (!vm.options.dialect.native_syntax or !code.generator) g.callee = V.undef;
    };
    if (g.state == .suspended and code.insts[g.pc - 1].op == .yield and code.insts[g.pc - 1].d != 0) {
        const reg = code.insts[g.pc - 1].d;
        g.registers[reg] = if (text.eq(method, "throw")) V.no else if (text.eq(method, "return")) V.yes else V.undef;
        g.registers[g.resume_reg] = input;
    } else if (text.eq(method, "return")) {
        if (g.state != .suspended or code.insts[g.pc - 1].c == 0) {
            g.state = .done;
            return iterator.result(vm, .{ .value = input });
        }
        g.registers[code.insts[g.pc - 1].c] = V.yes;
        g.registers[g.resume_reg] = input;
    } else if (text.eq(method, "throw")) {
        const handler = if (g.state == .suspended) code.insts[g.pc - 1].handler else none;
        vm.exception = input;
        if (handler == none) {
            g.state = .done;
            return error.Exception;
        }
        g.pc = handler;
    } else if (g.state == .suspended) g.registers[g.resume_reg] = input;
    g.state = .running;
    errdefer g.state = .done;
    var frame: Frame = undefined;
    frame.initCall(.{
        .vm = vm,
        .parent = vm.frame,
        .code = code,
        .callee = g.callee,
        .registers = g.registers.ptr,
        .args = g.args,
        .pc = g.pc,
    });
    // The active resume job already owns this suspension. An ordinary
    // async function has no derived-constructor this cell or eval state.
    // Retain normal tier selection, heat and exception handling.
    const status = if (vm.frame == null and vm.active_job and vm.gc_block == 0 and
        vm.jobs.front().?.callback.is(task) and !vm.options.expose_async_hooks and
        vm.call_depth < managed_start and code.kind == .function and !code.eval_mode and
        vm.options.interrupt == null and vm.options.fuel == 0)
    blk: {
        frame.captures = Object.from(g.callee).data.function.context.captures.ptr;
        frame.inline_allowed = vm.call_depth < vm.options.max_call_depth;
        vm.frame = &frame;
        defer vm.frame = null;
        break :blk try driveFrame(&frame);
    } else try runSuspension(task, &frame);
    if (status == .suspended) {
        g.state = .suspended;
        g.pc = frame.pc;
        g.resume_reg = frame.resume_reg;
        const pause = &code.insts[g.pc - 1];
        // Keep the operand rooted until the yield result or promise
        // reaction has taken ownership. The unused suffix may contain
        // stale references from much larger, already completed expressions.
        const keep = pause.suspensionPrefix();
        defer if (keep != 0 and g.state == .suspended and g.pc == frame.pc) {
            @memset(g.registers[keep..], V.undef);
        };
        if (pause.op == .await_value) {
            try promises.resumeLater(vm, task, frame.pending_value, frame.await_immediate);
            return V.empty;
        }
        if (pause.e & 1 != 0) return frame.pending_value;
        return iterator.result(vm, .{ .done = false, .value = frame.pending_value });
    }
    g.state = .done;
    if (code.repl) {
        // Resolving the completion value directly would assimilate a
        // thenable returned as the last expression of this REPL input.
        const result = try vm.heap.object(V.nil, .ordinary);
        try vm.put(result, ".repl_result", g.registers[0]);
        return result;
    }
    if (!code.generator) return g.registers[0];
    return iterator.result(vm, .{ .value = g.registers[0] });
}

fn runAsyncTask(vm: *VM, task: V, method: Name, input: V) Error!V {
    const g = Object.from(task).data.generator;
    var command = method;
    var value = input;
    while (true) {
        const promise = g.promise;
        var reject = false;
        if (text.eq(command, "return")) {
            vm.gc_block += 1;
            defer vm.gc_block -= 1;
            const input_promise = promises.wrap(vm, value, false) catch |err| {
                if (err != error.Exception) return err;
                command = "throw";
                value = promises.takeException(vm);
                continue;
            };
            const on_value = try builtins.native(vm, .async_resume, "returnFulfilled", 1, task);
            const on_error = try builtins.native(vm, .async_resume, "reject", 1, task);
            try promises.then(vm, input_promise, on_value, on_error, V.undef);
            return V.undef;
        }
        const result = resumeTask(vm, task, if (text.eq(command, "returnFulfilled")) "return" else command, value) catch |err| blk: {
            if (err != error.Exception) return err;
            reject = true;
            break :blk promises.takeException(vm);
        };
        if (result.is(V.empty)) return V.undef;
        // Reading a returned thenable's "then" may re-enter JS. The
        // completed frame has released its registers by this point.
        vm.gc_block += 1;
        defer vm.gc_block -= 1;
        try promises.resolve(vm, promise, result, reject);
        g.promise = V.undef;
        const queue = Object.from(task).itemList();
        if (queue.items.len == 0) return V.undef;
        command = queue.items[0].bytes();
        value = queue.items[1];
        g.promise = queue.items[2];
        std.mem.copyForwards(V, queue.items[0 .. queue.items.len - 3], queue.items[3..]);
        queue.shrinkRetainingCapacity(queue.items.len - 3);
    }
}

pub fn resumeAsync(vm: *VM, task: V, input: V, rejected: bool) Error!V {
    return runAsyncTask(vm, task, if (rejected) "throw" else "next", input);
}

pub fn resumeReturn(vm: *VM, task: V, value: V) Error!V {
    return runAsyncTask(vm, task, "returnFulfilled", value);
}

pub fn resumeGenerator(vm: *VM, generator: V, method: Name, input: V, async_kind: bool) Error!V {
    if (!generator.isObject() or Object.from(generator).data != .generator or Object.from(generator).data.generator.async_fn != async_kind) {
        const err = vm.typeError("Invalid generator receiver");
        if (async_kind and err == error.Exception) return promises.wrap(vm, promises.takeException(vm), true);
        return err;
    }
    const g = Object.from(generator).data.generator;
    if (!g.async_fn) return resumeTask(vm, generator, method, input);
    const result = try promises.pending(vm);
    if (!g.promise.is(V.undef)) {
        try Object.from(generator).itemList().appendSlice(vm.heap.payloadAllocator(), &.{ try vm.str(method), input, result });
        return result;
    }
    g.promise = result;
    _ = try runAsyncTask(vm, generator, method, input);
    return result;
}

pub fn invoke(vm: *VM, callee: V, receiver: V, args: []const V, target: V) Error!V {
    var next = rt.TailCall{};
    defer next.args.deinit(vm.a);
    var result = try invokeOne(vm, callee, receiver, args, target, &next);
    while (next.active) {
        next.active = false;
        vm.stats.tail_calls += 1;
        result = try invokeOne(vm, next.callee, next.receiver, next.args.items(), V.undef, &next);
    }
    return result;
}

fn invokeOne(vm: *VM, callee: V, receiver: V, args: []const V, target: V, tail: *rt.TailCall) Error!V {
    try vm.tick();
    if (vm.callLimitReached()) return vm.rangeError("Maximum call stack size exceeded");
    vm.call_depth += 1;
    defer vm.call_depth -= 1;
    const construct = !target.is(V.undef);
    if (construct and !ops.constructor(callee)) return vm.typeError("Value is not a constructor");
    if (!callee.isObject()) {
        const kind: []const u8 = if (vm.options.dialect.d8) "" else if (callee.isNumber()) "number " else if (callee.isBool()) "boolean " else "";
        return vm.typeError(try std.mem.concat(vm.temp(), u8, &.{ kind, try vm.describe(callee), " is not a function" }));
    }
    const obj = Object.from(callee);
    const caller = vm.realm;
    if ((obj.data == .native or obj.data == .function) and obj.realm != caller) _ = vm.enterRealm(obj.realm.?);
    defer if (vm.realm != caller) {
        _ = vm.enterRealm(caller);
    };
    switch (obj.data) {
        .native => |n| {
            // These two adapters transfer all live inputs to a traced
            // suspension before running JavaScript.
            if (n.family == .async_resume or n.family == .generator)
                return builtins.invoke(vm, n.*, callee, receiver, args, target);
            vm.gc_block += 1;
            defer vm.gc_block -= 1;
            // An imported builtin sits above its Wasm caller on the stack.
            const slot = if (vm.wasm_run != null and vm.wasm_run.?.caller == vm.frame)
                &vm.wasm_run.?.callback
            else if (vm.frame) |f| &f.callback else null;
            const saved = if (slot) |p| p.* else null;
            const callback = rt.NativeFrame{
                .native = n,
                .construct = construct,
                .console = if (saved != null and saved.?.native.family == .console) saved else null,
                .callee = callee,
                .receiver = receiver,
            };
            if (slot) |p| switch (n.family) {
                .array, .typed_array, .collection, .json, .promise => p.* = &callback,
                .shadow => if (vm.options.dialect.d8 and (text.eq(n.name, "evaluate") or text.eq(n.name, "importValue"))) {
                    p.* = &callback;
                },
                .global => if (text.eq(n.name, "eval")) {
                    p.* = &callback;
                },
                .host => if (vm.options.dialect.d8 and vm.options.experimental_stack_trace_frames) {
                    p.* = &callback;
                },
                .console => if (vm.options.dialect.d8 and (vm.options.experimental_stack_trace_frames or !@import("console.zig").hostOutput(n.name))) {
                    p.* = &callback;
                },
                .number_static => if (vm.options.dialect.d8 and (text.eq(n.name, "parseInt") or text.eq(n.name, "parseFloat"))) {
                    p.* = &callback;
                },
                .iterator, .iterator_helper, .resource, .date_static, .bigint_static, .symbol_static => if (vm.options.builtins_in_stack_traces) {
                    p.* = &callback;
                },
                .array_static, .reflect, .math, .string_static, .object_static, .number, .data_view, .constructor, .typed_ctor, .buffer_ctor => if (vm.options.dialect.d8) {
                    p.* = &callback;
                },
                else => {},
            };
            defer if (slot) |p| {
                p.* = saved;
            };
            const result = try builtins.invoke(vm, n.*, callee, receiver, args, target);
            // Pay for what it allocated now rather than at the next call.
            if (vm.options.fuel != 0) try vm.work(0);
            return result;
        },
        .bound => |b| {
            vm.gc_block += 1;
            defer vm.gc_block -= 1;
            // Both slices stay live for this invocation. Only a prefix
            // followed by more arguments needs a contiguous copy.
            const prefix = obj.itemSlice();
            const all = if (prefix.len == 0) args else if (args.len == 0) prefix else try std.mem.concat(vm.temp(), V, &.{ prefix, args });
            // The bound function owns its immutable prefix. A combined
            // list is in the caller's scratch arena, saved by callRooted.
            if (!construct and vm.canRootCall(callee, receiver, args, b.target))
                return vm.callRooted(callee, b.target, b.receiver, all, V.undef);
            return invoke(vm, b.target, b.receiver, all, if (target.is(callee)) b.target else target);
        },
        .proxy => |p| {
            vm.gc_block += 1;
            defer vm.gc_block -= 1;
            if (!construct and !ops.callable(p.target)) return vm.typeError("Proxy is not callable");
            const proxy = @import("proxy.zig");
            const method = (if (construct) try proxy.method(vm, p, "construct") else try proxy.method(vm, p, "apply")) orelse
                return invoke(vm, p.target, receiver, args, target);
            const list = try vm.array(args);
            if (!construct) return vm.call(method, p.handler, &.{ p.target, receiver, list });
            const result = try vm.call(method, p.handler, &.{ p.target, list, target });
            if (!result.isObject()) return vm.typeError("Proxy constructor returned a primitive");
            return result;
        },
        .function => |closure| {
            const code = closure.code;
            var this = receiver;
            if (!construct and (code.kind == .constructor or code.kind == .derived)) return vm.typeError("Class constructor requires new");
            if (code.kind == .arrow) {
                this = closure.context.lexical_this;
            } else if (construct) {
                this = if (code.kind == .derived) V.empty else try vm.heap.object(try vm.prototypeFrom(target, .object), .ordinary);
            } else if (!code.strict) {
                this = if (this.nullish()) vm.realm.global else try objects.box(vm, this);
            }
            if (code.generator or code.async_fn) {
                return createGenerator(vm, callee, this, args, if (code.kind == .arrow) closure.context.lexical_target else target);
            }
            if (code.kind == .arrow) return runInRealm(vm, code, callee, this, args, closure.context.lexical_target, caller, tail);
            return runInRealm(vm, code, callee, this, args, target, caller, if (construct) null else tail);
        },
        else => return vm.typeError("Value is not a function"),
    }
}

pub fn validateGlobalDeclarations(vm: *VM, code: *bc.Code) Error!void {
    for (code.insts) |ins| {
        if (ins.op != .declare_global) continue;
        const key = code.keys[ins.a];
        const kind: bc.Binding = @fromBackingInt(@as(u8, @intCast(ins.b)));
        if (ins.c != 0) continue;
        if (vm.realm.lexical.get(key)) |prior| {
            if (code.repl and prior.repl and (kind == .lexical or kind == .constant) and prior.immutable == (kind == .constant)) continue;
            if (code.repl) return vm.fail(.syntax_error, try std.fmt.allocPrint(vm.temp(), "Identifier '{s}' has already been declared", .{key}));
            return vm.fail(.syntax_error, "Identifier already declared");
        }
        const prior = try objects.own(vm, vm.realm.bindings(), key);
        if (kind == .lexical or kind == .constant) {
            if (prior != null and !prior.?.configurable) return vm.fail(.syntax_error, "Identifier already declared");
        } else if (prior) |desc| {
            if (kind == .function and !desc.configurable and (desc.accessor or !desc.writable or !desc.enumerable))
                return vm.typeError("Cannot define global function");
        } else if (!try objects.extensible(vm, vm.realm.bindings())) return vm.typeError("Cannot create global binding");
    }
}

pub fn performEval(vm: *VM, input: V, caller: ?*Frame, direct: ?*bc.EvalScope) Error!V {
    return evalSource(vm, input, caller, direct, false);
}

pub fn shadowEval(vm: *VM, input: V) Error!V {
    return evalSource(vm, input, null, null, true);
}

fn evalSource(vm: *VM, input: V, caller: ?*Frame, direct: ?*bc.EvalScope, shadow: bool) Error!V {
    if (!input.isString()) return input;
    try vm.requireEval();
    try vm.tick();
    if (vm.callLimitReached()) return vm.rangeError("Maximum eval depth exceeded");
    vm.call_depth += 1;
    defer vm.call_depth -= 1;
    var global_scope = bc.EvalScope{};
    const site = direct orelse &global_scope;
    var arena = std.heap.ArenaAllocator.init(vm.heap.payloadAllocator());
    defer arena.deinit();
    const a = arena.allocator();
    const source = try text.wtf8(vm.temp(), input.bytes());
    const filename = if (vm.frame) |f| f.code.filename else "<eval>";
    const strict = site.strict;
    const code = if (site.cached != null and text.eq(site.cached.?.source, source) and @import("coverage.zig").compatible(vm, site.cached.?)) site.cached.? else blk: {
        vm.freshDiagnostic();
        const buffer = try vm.dynamicSource(a, source, true);
        // Direct eval retains its enclosing program. An indirect eval
        // can outlive the frame whose filename it inherited.
        const file = if (caller != null and caller == vm.frame and caller.?.code.owner != null) filename else try a.dupe(u8, filename);
        const c = @import("compiler.zig").compileEval(vm.syntax.allocator(), a, buffer, file, &vm.diagnostic, strict, site, vm.options.dialect, .v3) catch |err| {
            try vm.keepDiagnostic();
            if (!shadow and err == error.SyntaxError) return vm.fail(.syntax_error, vm.diagnostic.message);
            return err;
        };
        try vm.adopt(&arena, c, if (caller) |f| f.code.owner else null);
        c.owner.?.eval_site = direct;
        // Parse-node identity is visible through a tagged template.
        if (!c.has_templates) site.cached = c;
        break :blk c;
    };
    defer vm.releaseCode(code);
    try validateGlobalDeclarations(vm, code);
    const captures = try vm.heap.payloadAllocator().alloc(V, site.bindings.len);
    for (site.bindings, 0..) |binding, i| {
        const f = caller.?;
        const ref = binding.from;
        captures[i] = if (ref.local) f.registers[ref.index] else Object.from(f.callee).data.function.context.captures[ref.index];
    }
    const outer = if (caller) |f| f.callee else V.undef;
    const home = if (outer.isObject()) Object.from(outer).data.function.context.home else V.undef;
    const closure = vm.object(.function, .{ .function = .{ .code = code, .captures = captures, .home = home, .lexical_this = if (caller) |f| f.this_cell else V.undef, .super_owner = if (caller) |f| superOwner(f) else V.undef } }) catch |err| {
        vm.heap.payloadAllocator().free(captures);
        return err;
    };
    if (outer.isObject()) Object.from(closure).replacePrototype(Object.from(outer).proto);
    const receiver = if (caller) |f| f.registers[1] else vm.realm.global;
    const target = if (caller) |f| f.registers[2] else V.undef;
    return runCode(vm, code, closure, receiver, &.{}, target);
}

fn globals(f: *Frame, ins: bc.Inst) Error!void {
    const vm = f.vm;
    const regs = f.registers;
    const index = switch (ins.op) {
        .resolve_global, .read_global, .typeof_global, .delete_global => ins.b,
        else => ins.a,
    };
    const key = f.code.keys[index];
    const realm = vm.realm;
    const binding = realm.lexical.getPtr(key);
    if (ins.op == .read_global or ins.op == .typeof_global or ins.op == .resolve_global or (ins.op == .write_global and ins.d == 0)) {
        const global = Object.from(realm.bindings());
        const own = if (binding == null) global.props.descriptorPtr(key) else null;
        const slot = if (binding) |b| &b.value else if (own != null and !own.?.accessor) &own.?.value else null;
        if (slot) |value| if (!value.is(V.empty)) {
            const writable = if (binding) |b| !b.immutable else own.?.writable;
            const watched = realm.binding_watches != null and (binding != null or value.isObject()) and @import("jit_global.zig").watched(realm, key, binding != null);
            if (index < f.code.globals.len) f.code.globals[index] = .{
                .realm = @intFromPtr(realm),
                .epoch = realm.global_epoch,
                .address = @intFromPtr(value),
                .write_epoch = if (writable and !watched) realm.global_epoch else 0,
            };
            if (ins.op != .write_global) {
                regs[ins.a] = if (ins.op == .resolve_global) V.yes else value.*;
                return;
            }
            if (writable and (ins.c == 0 or !regs[ins.c].is(V.no))) {
                // Profile only plain assignments to an existing slot.
                // The optimizing tier may compare instead of storing,
                // after checking the realm, epoch and write permission.
                if (ins.feedback != .generic) {
                    f.code.insts[f.pc].feedback = if (value.is(regs[ins.b])) .unchanged_write else .generic;
                }
                if (!value.is(regs[ins.b])) {
                    if (binding) |cell| cell.changed = true;
                    if (watched) @import("jit_global.zig").replaced(realm, key, binding != null);
                }
                value.* = regs[ins.b];
                return;
            }
        };
    }
    switch (ins.op) {
        .declare_global => {
            const kind: bc.Binding = @fromBackingInt(@as(u8, @intCast(ins.b)));
            const prior = try objects.own(vm, vm.realm.bindings(), key);
            if (ins.c != 0 and binding != null) return;
            if (prior == null and kind != .lexical and kind != .constant and !try objects.extensible(vm, vm.realm.bindings())) {
                if (ins.c != 0 and !vm.options.dialect.d8) return;
                return vm.typeError("Cannot declare a new global on a non-extensible object");
            }
            if (binding) |bound| {
                if (f.code.repl and bound.repl and (kind == .lexical or kind == .constant) and bound.immutable == (kind == .constant)) return;
                return vm.fail(.syntax_error, "Identifier already declared");
            }
            if (kind == .lexical or kind == .constant) {
                if (prior != null and !prior.?.configurable) return vm.fail(.syntax_error, "Identifier already declared");
                if (realm.binding_watches != null) @import("jit_global.zig").replaced(realm, key, false);
                realm.advanceGlobals();
                if (vm.options.dialect.native_syntax) try realm.lexical_order.ensureUnusedCapacity(vm.heap.payloadAllocator(), 1);
                const stored = try realm.addLexical(vm.heap.payloadAllocator(), key, .{ .immutable = kind == .constant, .repl = f.code.repl });
                if (vm.options.dialect.native_syntax) realm.lexical_order.appendAssumeCapacity(stored);
            } else if (prior == null or (kind == .function and prior.?.configurable)) {
                try Object.from(vm.realm.bindings()).put(vm.a, key, .{ .configurable = f.code.eval_mode });
            }
        },
        .resolve_global => regs[ins.a] = V.boolean(binding != null or try objects.has(vm, vm.realm.bindings(), key)),
        .read_global, .typeof_global => {
            const value = if (binding) |b| b.value else if (try objects.has(vm, vm.realm.bindings(), key)) try objects.get(vm, vm.realm.bindings(), key, vm.realm.global) else if (ins.op == .typeof_global) V.undef else return vm.referenceError(try std.fmt.allocPrint(vm.temp(), "{s} is not defined", .{key}));
            if (value.is(V.empty)) return uninitializedBinding(vm, key);
            regs[ins.a] = value;
        },
        .init_global, .write_global => {
            if (ins.d == 1 and binding != null) return;
            if (ins.c != 0 and regs[ins.c].is(V.no)) return vm.referenceError("Assignment to undeclared variable");
            if (binding) |b| {
                if (ins.op != .init_global) {
                    if (b.value.is(V.empty)) return uninitializedBinding(vm, key);
                    if (b.immutable) return vm.typeError("Assignment to constant variable");
                }
                if (!b.value.is(regs[ins.b])) {
                    if (!b.value.is(V.empty)) b.changed = true;
                    if (realm.binding_watches != null) @import("jit_global.zig").replaced(realm, key, true);
                }
                b.value = regs[ins.b];
            } else {
                if (ins.flags.strict and !try objects.has(vm, vm.realm.bindings(), key)) return vm.referenceError("Assignment to undeclared variable");
                _ = try objects.set(vm, vm.realm.bindings(), key, regs[ins.b], vm.realm.bindings(), ins.flags.strict, V.undef);
            }
        },
        .delete_global => regs[ins.a] = V.boolean(binding == null and try objects.remove(vm, vm.realm.bindings(), key, false)),
        else => unreachable,
    }
}

fn uninitializedBinding(vm: *VM, name: Name) Error {
    if (name.len == 0) return vm.referenceError("Cannot access binding before initialization");
    const message = std.fmt.allocPrint(vm.temp(), "Cannot access '{s}' before initialization", .{name}) catch return error.OutOfMemory;
    return vm.referenceError(message);
}

fn local(f: *Frame, index: Index) *V {
    const slot = &f.registers[index];
    return if (f.code.isBoxed(index)) &slot.ptr(Cell).value else slot;
}

fn upvalue(f: *Frame, index: Index) *V {
    return &Object.from(f.callee).data.function.context.captures[index].ptr(Cell).value;
}

fn define(f: *Frame, ins: bc.Inst) Error!void {
    const vm = f.vm;
    const regs = f.registers;
    const obj = regs[ins.a];
    const key = regs[ins.b];
    const value = regs[ins.c];
    const kind: bc.PropertyKind = @fromBackingInt(@as(u8, @intCast(ins.d)));
    if (kind != .normal) Object.from(value).setHome(obj);
    var desc = mem.Descriptor{ .value = value, .enumerable = ins.e == 0 and !objects.privateSymbol(key.bytes()), .symbol = objects.keySymbol(key) };
    if (kind == .getter or kind == .setter) {
        desc.accessor = true;
        desc.value = V.undef;
        desc.writable = false;
        if (try objects.own(vm, obj, key.bytes())) |old| {
            desc.get = old.get;
            desc.set = old.set;
        }
        if (kind == .getter) desc.get = value else desc.set = value;
    }
    _ = try objects.define(vm, obj, key.bytes(), desc, true);
}

fn setupClass(f: *Frame, ins: bc.Inst) Error!void {
    const vm = f.vm;
    const regs = f.registers;
    const ctor = regs[ins.a];
    const proto = try vm.get(ctor, "prototype");
    Object.from(ctor).setHome(proto);
    if (ins.b != none) {
        const parent = regs[ins.b];
        if (parent.is(V.nil)) {
            Object.from(proto).replacePrototype(V.nil);
        } else {
            if (!ops.constructor(parent)) {
                const value = try superclassText(vm, parent, false);
                return vm.typeError(try std.fmt.allocPrint(vm.temp(), "Class extends value {s} is not a constructor or null", .{value}));
            }
            const parent_proto = try vm.get(parent, "prototype");
            if (!parent_proto.isObject() and !parent_proto.is(V.nil)) {
                if (!vm.options.dialect.d8) return vm.typeError("Invalid superclass prototype");
                const diag = @import("diagnostics.zig");
                return diag.typeError(vm, &.{ "Class extends value does not have valid prototype property ", try diag.valueText(vm, parent_proto) });
            }
            Object.from(proto).replacePrototype(parent_proto);
            Object.from(ctor).replacePrototype(parent);
        }
    }
    regs[ins.c] = proto;
}

// A sloppy direct eval can add bindings at run time. Only a with
// environment supplies a receiver for a bare identifier call.
fn callReceiver(f: *Frame, index: bc.Index) V {
    if (index == none) return V.undef;
    return resolveReceiver(f.registers[index]);
}

pub inline fn resolveReceiver(value: V) V {
    return if (value.isObject() and Object.from(value).data == .eval_env) V.undef else value;
}

// Exact numeric inputs cannot invoke user code. Keep the entry charge
// and depth check of invokeOne, including when fuel is shared by workers.
inline fn numericMath(vm: *VM, n: *const mem.Native, args: []const V) Error!?V {
    if (args.len == 0 or args.len > 2 or !args[0].isNumber() or
        (args.len == 2 and !args[1].isNumber()) or vm.callLimitReached()) return null;
    const op = @import("math_ops.zig").Operation.lookup(n.name) orelse return null;
    if (args.len != op.arity()) return null;
    try vm.tick();
    const result = V.num(if (op == .pow) vm.power_cache.get(args[0].asNum(), if (args.len == 2) args[1].asNum() else 0) else op.compute(args[0].asNum(), if (args.len == 2) args[1].asNum() else 0));
    if (vm.options.fuel != 0) try vm.work(0);
    return result;
}

/// These fast paths can neither execute user code nor change realm. The
/// call instruction has already checked the GC safepoint. Charge the call
/// exactly once, even if a guard sends it through the ordinary dispatcher.
fn intrinsic(vm: *VM, callee: V, receiver: V, args: []const V) Error!?V {
    if (!callee.isObject() or vm.call_depth >= vm.options.max_call_depth) return null;
    const obj = Object.from(callee);
    if (obj.data != .native or obj.realm != vm.realm) return null;
    const n = obj.data.native;
    switch (n.family) {
        .math => return numericMath(vm, n, args),
        .collection => return @import("collections.zig").direct(vm, n, receiver, args),
        .array => {
            const arrays = @import("arrays.zig");
            if (receiver.isObject() and text.eq(n.name, "push") and arrays.canPush(vm, Object.from(receiver), args.len)) {
                try vm.tick();
                return try arrays.push(vm, Object.from(receiver), args);
            }
        },
        else => {},
    }
    return null;
}

/// The implicit local starts as undefined. A missing index, inherited
/// getter or key coercion can expose the receiver and mutate it. Store the
/// object before such a lookup and consult it on every subsequent read.
fn argumentGet(f: *Frame, slot: Index, key: V) Error!V {
    const local_slot = &f.registers[slot];
    if (local_slot.is(V.undef)) {
        if (property.numericIndex(key)) {
            const idx: u32 = @intFromFloat(key.asNum());
            if (idx < f.args.len) return f.args[idx];
            // The missing own property cannot reach an inherited getter
            // while all indexed prototype lookups are still protected.
            if (f.vm.protectors.no_elements) return V.undef;
        } else if (key.isString() and text.eq(key.bytes(), "length")) return V.int(f.args.len);
        local_slot.* = try makeArguments(f);
    }
    const obj = local_slot.*;
    return property.get(f, obj, try property.indexKey(f.vm, obj, key), obj, null);
}

fn makeArguments(f: *Frame) Error!V {
    const vm = f.vm;
    const code = f.code;
    const regs = f.registers;
    const args = try vm.object(.object, .arguments);
    Object.from(args).data.arguments = @intCast(f.args.len);
    if (try vm.argumentNames(f.args.len)) |names| {
        const n = f.args.len;
        const fields = Object.from(args).initRecord(vm.a, names) catch |err| return vm.allocationError(err);
        for (f.args, fields[0..n]) |v, *field| field.* = .{ .value = v };
        fields[n] = .{ .value = V.int(n), .enumerable = false };
        fields[n + 1] = if (code.tables().mapped_args != null) .{ .value = f.callee, .enumerable = false } else .{
            .accessor = true,
            .enumerable = false,
            .writable = false,
            .configurable = false,
            .get = vm.realm.thrower,
            .set = vm.realm.thrower,
        };
        fields[n + 2] = .{ .value = vm.realm.array_values, .enumerable = false, .symbol = vm.sym(.iterator) };
        Object.from(args).array_flags.sparse_indices = n != 0;
        if (code.tables().mapped_args) |indices| {
            const count = @min(indices.len, n);
            const items = Object.from(args).itemList();
            items.ensureTotalCapacityPrecise(vm.heap.payloadAllocator(), count) catch |err| return vm.allocationError(err);
            for (indices[0..count]) |idx| items.appendAssumeCapacity(if (idx == none) V.undef else regs[idx]);
        }
        return args;
    }
    for (f.args, 0..) |v, i| try vm.put(args, try objects.indexString(vm, i), v);
    try vm.builtin(args, "length", V.int(f.args.len));
    if (code.tables().mapped_args) |indices| {
        try vm.builtin(args, "callee", f.callee);
        for (indices[0..@min(indices.len, f.args.len)]) |idx| {
            try Object.from(args).itemList().append(vm.heap.payloadAllocator(), if (idx == none) V.undef else regs[idx]);
        }
    } else {
        const thrower = vm.realm.thrower;
        try Object.from(args).put(vm.a, "callee", .{
            .accessor = true,
            .enumerable = false,
            .writable = false,
            .configurable = false,
            .get = thrower,
            .set = thrower,
        });
    }
    try vm.builtin(args, vm.sym(.iterator).bytes(), vm.realm.array_values);
    return args;
}

/// Return null when the caller must make the arguments object observable.
/// The omitted native frame still consumes the same depth and fuel.
fn forwardArguments(f: *Frame, ins: bc.Inst) Error!?V {
    const vm = f.vm;
    const regs = f.registers;
    const callee = regs[ins.b];
    if (!f.optimized or !f.inline_allowed or !callee.isObject() or f.args.len > 16 * 1024 * 1024) return null;
    const obj = Object.from(callee);
    if (obj.realm != vm.realm or obj.data != .native) return null;
    const native = obj.data.native;
    const fn_apply = native.family == .function and ins.e == 2 and text.eq(native.name, "apply");
    const reflect_apply = native.family == .reflect and ins.e == 3 and text.eq(native.name, "apply");
    const construct = native.family == .reflect and ins.e == 2 and text.eq(native.name, "construct");
    if (!fn_apply and !reflect_apply and !construct) return null;
    const target = if (fn_apply) callReceiver(f, ins.c) else regs[ins.d];
    if (if (construct) !ops.constructor(target) else !ops.callable(target)) return null;
    try vm.tick();
    vm.call_depth += 1;
    defer vm.call_depth -= 1;
    vm.stats.forwarded_arguments += 1;
    if (construct) return try vm.construct(target, f.args, target);
    return try vm.call(target, regs[ins.d + @as(u32, @intFromBool(reflect_apply))], f.args);
}

// Retain up to four JavaScript targets per call site. The program owns
// the additional entries, so monomorphic sites cost no extra allocation.
noinline fn forwardingCandidate(site: bc.Inst) bool {
    return @import("jit_character.zig").Wrapper.analyze(site) != null or @import("jit_accessor.zig").Plan.analyze(site) != null or
        @import("jit_keyed.zig").analyze(site) != null or @import("jit_math_forward.zig").candidate(site) != null or
        @import("jit_array_wrapper.zig").analyze(site) != null;
}

pub noinline fn inlineCandidate(site: bc.Inst) bool {
    if (site.op == .construct and @import("jit_construct.zig").composed(site, null)) return true;
    return @import("jit_loop.zig").Plan.function(site) != null or @import("jit_decision.zig").Plan.analyze(site) != null or forwardingCandidate(site);
}

// Skip observation for an already recorded callee or a full set.
// Both checks mirror the insertion path in rememberTarget.
inline fn observedTarget(f: *Frame, ins: *const bc.Inst, code: *bc.Code) bool {
    if (ins.extra_targets == 0) return false;
    const owner = f.code.owner orelse return false;
    const set = &owner.extra.items[ins.extra_targets - 1];
    if (set.count == set.targets.len) return true;
    if (set.count > 0 and set.targets[0] == code) return true;
    return set.count > 1 and set.targets[1] == code;
}

noinline fn observeExtra(f: *Frame, code: *bc.Code) void {
    const site = &f.code.insts[f.pc];
    if (site.op != .call or site.callTarget() == null or site.callTarget() == code) return;
    const unit = f.code.owner orelse return;
    // Feedback describes the body of the function about to run.
    code.prepare(f.vm) catch return;
    const count = unit.rememberTarget(f.vm, site, code) orelse return;
    if (f.optimized) {
        var candidate = site.*;
        candidate.record(.target, code);
        if (!code.activated) code.activate(f.vm) catch return;
        if ((count == 1 and jit.CallSite.accepts(site.*) and jit.CallSite.eligible(code)) or inlineCandidate(candidate)) f.code.tiering.invalidated = true;
    }
}

fn observeCall(f: *Frame, ins: bc.Inst) void {
    if (!f.optimized) f.code.insts[f.pc].flags.samples +|= 1;
    if (ins.slot == .empty) f.code.insts[f.pc].record(.observed, 0);
    if (f.inline_allowed and (ins.slot == .empty or ins.slot == .observed) and
        @import("jit_new_array.zig").observe(f, &f.code.insts[f.pc])) return;
    if (ins.builtinCall().intrinsic == .function_call and f.inline_allowed)
        @import("jit_builtin.zig").observeForward(f, &f.code.insts[f.pc]);
    if (ins.builtinCall().intrinsic == .math and ins.feedback != .generic)
        @import("jit_builtin.zig").observeMath(f, &f.code.insts[f.pc]);
    if (!f.optimized and ins.feedback == .number and ins.builtinCall().intrinsic == .push)
        @import("jit_builtin.zig").observePush(f, &f.code.insts[f.pc]);
    if (!f.optimized and f.inline_allowed and ins.callTarget() != null) {
        if (ins.feedback.callFlag()) @import("jit_decision.zig").observe(&f.code.insts[f.pc], f.registers);
        const value = f.registers[ins.b];
        if (value.isObject()) if (Object.from(value).functionCode()) |target| if (target != ins.callTarget()) observeExtra(f, target);
    }
    if (ins.callTarget() != null or ins.builtinCall().revision != 0 or ins.evalScope() != null or ins.e == none or !f.inline_allowed) return;
    const callee = f.registers[ins.b];
    if (!callee.isObject()) return;
    const site = &f.code.insts[f.pc];
    const target = Object.from(callee).functionCode() orelse return @import("jit_builtin.zig").observe(f, site, Object.from(callee));
    target.prepare(f.vm) catch return;
    site.record(.target, target);
    @import("jit_decision.zig").observe(site, f.registers);
    // A forced optimized caller may consider inlining before the callee
    // has ever entered its frame. It needs the callee's stable cache slots.
    if (f.optimized and !target.activated) target.activate(f.vm) catch return;
    if (ins.op == .construct and target.forward_pc != none and
        @import("jit_construct.zig").observe(f.vm, f.code.owner, site, Object.from(callee)))
    {
        if (f.optimized) f.code.tiering.invalidated = true;
        return;
    }
    // Include tail calls. An inlined body can neither observe the
    // caller nor execute a call, and failed guards still transfer.
    // A known-call stub alone does not justify retiring the whole caller.
    // Lower it when feedback is available on the next natural compilation.
    if (f.optimized and inlineCandidate(site.*)) f.code.tiering.invalidated = true;
}

inline fn recordTail(f: *Frame, callee: V, receiver: Index, args: []const V) Error!bc.Status {
    const transfer = f.tail.?;
    try transfer.args.copy(f.vm.a, args);
    transfer.callee = callee;
    transfer.receiver = callReceiver(f, receiver);
    transfer.active = true;
    return .tail;
}

// Metered frames cannot use uncharged inlined calls. A fixed-arity
// numeric builtin can still run directly after the live target check.
// A pending collection or a conversion needs the normal dispatcher.
fn meteredCallStub(ptr: *anyopaque, pc: Index) callconv(.c) bc.Status {
    const f: *Frame = @ptrCast(@alignCast(ptr));
    const vm = f.vm;
    const ins = &f.code.insts[pc];
    if (!f.fuel_limited) return fastCallStub(ptr, pc);
    if (ins.e == 0 or ins.e > 2 or ins.d == none or pc == f.code.forward_pc or f.managed or
        f.deopt_requested or vm.needsSafepoint() or vm.realm.profiler.recording != null)
        return dispatch(ptr, pc, .call);
    const callee = f.registers[ins.b];
    if (!callee.isObject()) return dispatch(ptr, pc, .call);
    const obj = Object.from(callee);
    if (obj.data != .native or obj.realm != vm.realm or obj.data.native.family != .math)
        return dispatch(ptr, pc, .call);
    f.pc = pc;
    const result = numericMath(vm, obj.data.native, f.registers[ins.d..][0..ins.e]) catch |err| {
        f.failure = err;
        return .failed;
    };
    return finishFastCall(f, ins.a, result orelse return dispatch(ptr, pc, .call));
}

/// Native call sites arrive here after all arguments have been
/// evaluated. The complete dispatcher handles initial feedback, native
/// functions, direct eval, proxies, and any pending safepoint.
fn fastCallStub(ptr: *anyopaque, pc: Index) callconv(.c) bc.Status {
    const f: *Frame = @ptrCast(@alignCast(ptr));
    const ins = &f.code.insts[pc];
    const vm = f.vm;
    if (f.inline_allowed and ins.callTarget() != null and !vm.needsSafepoint()) {
        if (ins.tail) {
            // A trained site has fixed arguments. Record a proper tail
            // transfer only for a live JavaScript target. The caller
            // dispatches it after this frame has been unlinked.
            const callee = f.registers[ins.b];
            if (f.tail == null or pc == f.code.forward_pc or vm.realm.profiler.recording != null or
                !callee.isObject() or Object.from(callee).functionCode() != ins.callTarget())
                return dispatch(ptr, pc, .call);
            std.debug.assert(ins.d != none and ins.e != none and ins.evalScope() == null);
            f.pc = pc;
            f.needs_poll = true;
            return recordTail(f, callee, ins.c, f.registers[ins.d..][0..ins.e]) catch |err| {
                f.failure = err;
                return .failed;
            };
        }
        f.pc = pc;
        f.needs_poll = true;
        const result = @call(.always_inline, directCall, .{ f, ins }) catch |err| {
            f.failure = err;
            return .failed;
        };
        if (result) |v| return finishFastCall(f, ins.a, v);
    }
    return dispatch(ptr, pc, .call);
}

/// A JavaScript call can borrow the next segment of the
/// stable register stack. The closure, receiver and captured cells always
/// come from the current values, even for closures sharing one code body.
fn directCall(f: *Frame, ins: *const bc.Inst) Error!?V {
    const callee = f.registers[ins.b];
    // Both entry points check for a recorded target. The recorder
    // excludes spread and direct eval sites, including tail calls.
    std.debug.assert(f.inline_allowed and ins.callTarget() != null and ins.e != none and ins.evalScope() == null);
    if (!callee.isObject()) return null;
    const obj = Object.from(callee);
    // Multiple closures and method overrides may share the site. Use
    // the actual function's code on every non-inlined call.
    const code = obj.functionCode() orelse return null;
    if (code != ins.callTarget()) {
        @branchHint(.unlikely);
        observeExtra(f, code);
    }
    return enterClosure(f, callee, code, ins.c, f.registers[ins.d..][0..ins.e]);
}

inline fn enterClosure(f: *Frame, callee: V, code: *bc.Code, receiver_index: Index, args: []const V) Error!?V {
    return enterEvaluated(f, callee, code, callReceiver(f, receiver_index), args);
}

pub fn transferTail(f: *Frame, callee: V, receiver: V, args: []const V) Error!V {
    if (Object.from(callee).functionCode()) |code| {
        if (try enterEvaluated(f, callee, code, receiver, args)) |result| return result;
    }
    return f.vm.call(callee, receiver, args);
}

inline fn enterEvaluated(f: *Frame, callee: V, code: *bc.Code, this: V, args: []const V) Error!?V {
    var next: rt.TailCall = undefined;
    const tail = if (code.has_tail_calls) blk: {
        next = .{};
        break :blk &next;
    } else null;
    defer if (tail) |t| t.args.deinit(f.vm.a);
    const value = try enterEvaluatedOnce(f.vm, f, callee, code, this, args, tail) orelse return null;
    if (tail == null or !next.active) return value;
    return try resumeTail(f, &next);
}

// A transfer that could not reuse the child runs after it is unlinked.
fn resumeTail(f: *Frame, next: *rt.TailCall) Error!V {
    std.debug.assert(next.active);
    f.vm.stats.tail_calls += 1;
    return f.vm.call(next.callee, next.receiver, next.args.items());
}

const DirectReceiver = struct { receiver: V, target: V };
inline fn directReceiver(vm: *VM, code: *const bc.Code, obj: *const Object, this: V) ?DirectReceiver {
    const closure = obj.data.function;
    var receiver: V = undefined;
    var target = V.undef;
    switch (code.kind) {
        .method, .function => {
            receiver = this;
            if (!code.strict and !receiver.isObject()) {
                if (!receiver.nullish()) return null;
                receiver = vm.realm.global;
            }
        },
        .arrow => {
            receiver = closure.context.lexical_this;
            if (receiver.tag() == .cell) return null;
            target = closure.context.lexical_target;
        },
        else => return null,
    }

    return .{ .receiver = receiver, .target = target };
}

inline fn enterEvaluatedOnce(vm: *VM, f: ?*Frame, callee: V, code: *bc.Code, this: V, args: []const V, tail: ?*rt.TailCall) Error!?V {
    const obj = Object.from(callee);
    if (obj.realm != vm.realm or code.generator or code.async_fn or code.eval_mode) return null;
    try code.prepare(vm);
    const range = directRegisters(vm, code) orelse return null;
    const input = directReceiver(vm, code, obj, this) orelse return null;
    if (vm.options.fuel != 0 or vm.options.interrupt != null) return null;
    const img = takeOptimized(vm, code);
    const regs = range.slots;
    initRegisters(regs, input.receiver, input.target);
    const status = try enterDirect(vm, f, code, callee, obj.data.function.context.captures.ptr, args, range, tail, img);
    std.debug.assert((status == .tail) == (tail != null and tail.?.active));
    return if (status == .tail) V.undef else regs[0];
}

/// Ordinary functions used with new can enter directly even when the
/// constructor body is too complex to inline. The callee can differ from
/// the current global value after an effectful argument evaluation. Read
/// the live prototype and pass the original closure as new.target.
// An SSA construction at a root site can fall through only before
// committing. A failed allocation is terminal even on this cold path.
pub fn resumeConstruction(ptr: *anyopaque, pc: Index) callconv(.c) bc.Status {
    const f: *Frame = @ptrCast(@alignCast(ptr));
    if (f.failure != null) {
        f.pc = pc;
        return .failed;
    }
    return dispatch(ptr, pc, .construct);
}

pub fn constructStub(ptr: *anyopaque, pc: Index) callconv(.c) bc.Status {
    const f: *Frame = @ptrCast(@alignCast(ptr));
    const vm = f.vm;
    const ins = &f.code.insts[pc];
    const callee = f.registers[ins.b];
    const code = ins.callTarget().?;
    if (code.deferred() != null) return dispatch(ptr, pc, .construct);
    const range = directRegisters(vm, code) orelse return dispatch(ptr, pc, .construct);
    if (!f.inline_allowed or vm.callLimitReached() or vm.needsSafepoint() or
        vm.options.fuel != 0 or vm.options.interrupt != null or !callee.isObject())
        return dispatch(ptr, pc, .construct);
    const obj = Object.from(callee);
    if (obj.functionCode() != code or obj.realm != vm.realm or obj.itemSlice().len != 0) return dispatch(ptr, pc, .construct);
    const prop = obj.props.valuePtr("prototype", false) orelse return dispatch(ptr, pc, .construct);
    const proto = if (prop.isObject()) prop.* else vm.proto(.object);
    f.pc = pc;
    f.needs_poll = true;
    const receiver = vm.heap.plainRecord(proto) catch |err| {
        f.failure = err;
        return .failed;
    };
    const regs = range.slots;
    initRegisters(regs, receiver, callee);
    const args = f.registers[ins.d..][0..ins.e];
    const status = enterDirect(vm, f, code, callee, obj.data.function.context.captures.ptr, args, range, null, null) catch |err| {
        f.failure = err;
        return .failed;
    };
    std.debug.assert(status == .done);
    if (!regs[0].isObject() or regs[0].is(receiver))
        @import("jit_field.zig").constructed(vm, code, receiver);
    vm.stats.direct_constructions += 1;
    return finishFastCall(f, ins.a, if (regs[0].isObject()) regs[0] else receiver);
}

/// An ordinary reaction can also be the outermost JS entry. The active
/// queue entry keeps its arguments alive. Keep the generic entry for
/// profiling, interrupts, foreign realms and calls from a nested drain.
pub fn jobCallback(vm: *VM, callee: V, args: []const V) Error!V {
    if (vm.frame == null and vm.call_depth == 0 and vm.gc_block == 0 and vm.options.jit != .off and
        vm.options.parent_interrupt == null and vm.canSkipBuiltin() and callee.isObject())
    {
        if (Object.from(callee).functionCode()) |code| {
            var next = rt.TailCall{};
            defer next.args.deinit(vm.a);
            if (try enterEvaluatedOnce(vm, null, callee, code, V.undef, args, if (code.has_tail_calls) &next else null)) |value| {
                if (!next.active) return value;
                vm.stats.tail_calls += 1;
                return vm.call(next.callee, next.receiver, next.args.items());
            }
        }
    }
    return vm.call(callee, V.undef, args);
}

// Private to one synchronous native sort. A caller holds a traced scope
// or a collection block for callee and both inputs. Heap state, compiled
// images and call limits can change while a comparator runs JavaScript.
pub const Comparator = struct {
    parent: *Frame,
    callee: V,
    code: *bc.Code,
    range: DirectRegisters,
    // A pair comparator can use a fully published frame throughout one
    // synchronous sort. The compiler verified a wrapper made up of two
    // parameter loads, closure reads and a side-effect-free inline region.
    // A guard miss cancels reuse before normal JavaScript can resume.
    child: Frame = undefined,
    entry: Index = bc.none,
    argument: Index = undefined,

    // In a reusable frame the wrapper cannot switch realms, write a
    // binding or enter a field loop. Its closure roots the cells until
    // a side exit cancels reuse. Cache their values in unused scratch.
    noinline fn checkComparison(self: *Comparator, vm: *VM, checks: []const @import("jit_resume.zig").ComparisonCheck) bool {
        const regs = self.range.slots;
        const saved = &self.child.scratch.field_slots.captures;
        var n: usize = 0;
        for (checks) |check| {
            const value = if (check.input < regs.len) regs[check.input] else saved[check.input - regs.len];
            if (!value.isObject()) return false;
            const fn_obj = Object.from(value);
            if (check.target) |expected| {
                if (fn_obj.realm != vm.realm or fn_obj.functionCode() != expected) return false;
            } else {
                const cells = fn_obj.data.function.context.captures;
                if (check.cell >= cells.len) return false;
                const v = cells[check.cell].ptr(Cell).value;
                if (v.is(V.empty)) return false;
                saved[n] = v;
                n += 1;
            }
        }
        return true;
    }

    noinline fn prepareWrapper(self: *Comparator, vm: *VM, obj: *Object, receiver: DirectReceiver) void {
        const code = self.code;
        if (vm.options.gc_interval != 0 or self.parent.deopt_requested or !vm.canSkipBuiltin() or
            vm.heap.budget != null or vm.needsSafepoint() or vm.options.dialect.coverage != .off or
            vm.options.dialect.native_syntax or vm.options.jit != .auto or vm.options.trace_jit or
            vm.call_depth + 1 >= managed_start or vm.call_depth + 1 >= vm.options.max_call_depth or
            !code.tiering.stable() or !hot(vm, code)) return;
        const img = code.optimized orelse return;
        const data = img.inline_data orelse return;
        const pc = data.comparator_call;
        if (pc == bc.none) return;
        const call = code.insts[pc];

        const slots = self.range.slots;
        initRegisters(slots, receiver.receiver, receiver.target);
        const cells = obj.data.function.context.captures;
        for (code.insts[pc - 1 - call.e .. pc]) |op| {
            if (op.op == .read_up) {
                const value = cells[op.b].ptr(Cell).value;
                if (value.is(V.empty)) return;
                slots[op.a] = value;
            }
        }
        if (data.comparison_checks.len != 0 and !self.checkComparison(vm, data.comparison_checks)) return;
        self.argument = call.d;
        self.entry = pc;
        self.child.initCall(.{
            .vm = vm,
            .parent = self.parent,
            .code = code,
            .callee = self.callee,
            .registers = slots.ptr,
            .captures = cells.ptr,
            // Both parameters are unboxed. The wrapper only reads
            // them, and every call operand and result is disjoint.
            .args = slots[3..5],
            .optimized = true,
            .inline_allowed = true,
            .reusable_comparator = true,
            .pc = pc,
        });
    }

    inline fn wrapper(self: *Comparator, x: V, y: V) Error!V {
        const f = &self.child;
        const vm = f.vm;
        const code = self.code;
        const slots = self.range.slots;
        const img = code.optimized.?;
        std.debug.assert(vm.frame == f and vm.register_top == self.range.base + slots.len and code.tiering.stable());
        std.debug.assert(slots.ptr == vm.register_stack.ptr + self.range.base and slots.len == code.regs);
        slots[3] = x;
        slots[4] = y;
        slots[self.argument] = x;
        slots[self.argument + 1] = y;
        code.heat +|= 1;
        vm.stats.direct_calls += 1;
        vm.stats.native_entries += 1;
        vm.stats.optimized_entries += 1;
        const status = img.enter(f, self.entry);
        if (status != .done) {
            @branchHint(.unlikely);
            leaveOptimized(vm, code);
            defer self.unlink();
            f.reusable_comparator = false;
            std.debug.assert(status != .tail and status != .call_child and status != .suspended);
            const resumed = try resumeFrame(f, status);
            std.debug.assert(resumed == .done);
            return slots[0];
        }
        // Converting a non-number can run arbitrary user code between
        // comparisons, including replacing one of the captured values.
        if (!f.reusable_comparator or !slots[0].isNumber()) {
            @branchHint(.unlikely);
            self.finish();
        }
        return slots[0];
    }

    pub fn finish(self: *Comparator) void {
        if (self.entry == bc.none) return;
        leaveOptimized(self.child.vm, self.code);
        self.unlink();
    }

    inline fn unlink(self: *Comparator) void {
        const vm = self.child.vm;
        std.debug.assert(vm.frame == &self.child);
        self.entry = bc.none;
        vm.frame = self.parent;
        vm.register_top = self.range.base;
        vm.call_depth -= 1;
    }

    pub fn prepare(self: *Comparator, vm: *VM, callee: V) ?*Comparator {
        const f = vm.frame orelse return null;
        if (!callee.isObject() or !f.inline_allowed or vm.call_depth >= managed_start or vm.options.parent_interrupt != null) return null;
        const obj = Object.from(callee);
        const code = obj.functionCode() orelse return null;
        if (obj.realm != vm.realm or code.deferred() != null or !jit.CallSite.eligible(code)) return null;
        self.range = directRegisters(vm, code) orelse return null;
        const receiver = directReceiver(vm, code, obj, V.undef) orelse return null;
        self.parent = f;
        self.code = code;
        self.callee = callee;
        self.entry = bc.none;
        self.prepareWrapper(vm, obj, receiver);
        if (self.entry != bc.none) {
            // Between two successful numeric comparisons, sorting only
            // moves rooted values. Keep the verified child linked until
            // the first exit or the end of the synchronous sort.
            vm.call_depth += 1;
            vm.register_top += self.range.slots.len;
            vm.frame = &self.child;
            code.optimized_depth += 1;
        }
        return self;
    }

    pub inline fn invoke(self: *Comparator, x: V, y: V) Error!V {
        const parent = self.parent;
        const vm = parent.vm;
        if (self.entry != bc.none and !vm.needsSafepoint() and self.code.tiering.stable() and self.code.optimized != null) return self.wrapper(x, y);
        self.finish();
        return self.ordinaryInvoke(x, y);
    }

    noinline fn ordinaryInvoke(self: *Comparator, x: V, y: V) Error!V {
        const parent = self.parent;
        const vm = parent.vm;
        const code = self.code;
        const base = self.range.base;
        const slots = self.range.slots;
        const obj = Object.from(self.callee);
        if (vm.needsSafepoint() or vm.frame != parent or !parent.inline_allowed or vm.register_top != base or
            vm.register_stack.ptr + base != slots.ptr or code.regs != slots.len or
            vm.call_depth >= vm.options.max_call_depth or vm.call_depth >= managed_start or obj.realm != vm.realm or
            !code.tiering.stable() or code.optimized == null or (vm.options.jit != .auto and vm.options.jit != .optimized) or
            vm.metered() or vm.options.profile or vm.options.parent_interrupt != null or vm.realm.profiler.recording != null)
        {
            @branchHint(.unlikely);
            return nativeCallback(vm, self.callee, &.{ x, y });
        }
        const input = directReceiver(vm, code, obj, V.undef) orelse return nativeCallback(vm, self.callee, &.{ x, y });
        initRegisters(slots, input.receiver, input.target);
        const status = try enterDirect(vm, parent, code, self.callee, obj.data.function.context.captures.ptr, &.{ x, y }, self.range, null, code.optimized);
        std.debug.assert(status == .done);
        return slots[0];
    }
};

/// Native array and replacement callers hold a block or have traced
/// every input. An adapter with a live CallbackScope can collect here,
/// including between many small comparator calls with no JS backedges.
pub fn nativeCallback(vm: *VM, callee: V, args: []const V) Error!V {
    return invokeCallback(vm, callee, V.undef, args);
}

pub fn invokeCallback(vm: *VM, callee: V, receiver: V, args: []const V) Error!V {
    if (vm.needsSafepoint()) try vm.safepoint();
    if (vm.call_depth < managed_start and vm.options.jit != .off and vm.options.parent_interrupt == null and callee.isObject()) {
        if (vm.frame) |f| {
            if (f.inline_allowed) if (Object.from(callee).functionCode()) |code| {
                if (try enterEvaluated(f, callee, code, receiver, args)) |v| return v;
            };
        }
    }
    return vm.call(callee, receiver, args);
}

// The target and every argument of Function.prototype.call are already in
// the caller's traced register range. No native invocation or temporary
// argument storage is needed. Account for the elided builtin's stack depth.
pub fn forwardCallStub(ptr: *anyopaque, pc: Index) callconv(.c) bc.Status {
    const f: *Frame = @ptrCast(@alignCast(ptr));
    const vm = f.vm;
    const ins = &f.code.insts[pc];
    const regs = f.registers;
    const builtin = regs[ins.b];
    const target = regs[ins.c];
    if (!f.inline_allowed or !target.isObject() or !builtin.isObject() or
        Object.from(builtin).header.revision != ins.builtinCall().revision or
        Object.from(builtin).realm != vm.realm or vm.needsSafepoint()) return callFallback(ptr, pc);
    const obj = Object.from(target);
    const code = obj.functionCode() orelse return callFallback(ptr, pc);
    const receiver = if (ins.e == 0) none else ins.d;
    const args = if (ins.e == 0) &.{} else regs[ins.d + 1 ..][0 .. ins.e - 1];
    f.pc = pc;
    f.needs_poll = true;
    const result = blk: {
        vm.call_depth += 1;
        defer vm.call_depth -= 1;
        break :blk enterClosure(f, target, code, receiver, args) catch |err| {
            f.failure = err;
            return .failed;
        };
    };
    if (result) |v| {
        vm.stats.forwarded_calls += 1;
        return finishFastCall(f, ins.a, v);
    }
    return callFallback(ptr, pc);
}

pub inline fn finishFastCall(f: *Frame, result: Index, value: V) bc.Status {
    return finishFastCallWith(f.vm, f, result, value);
}

inline fn finishFastCallWith(vm: *VM, f: *Frame, result: Index, value: V) bc.Status {
    f.registers[result] = value;
    vm.stats.fast_calls += 1;
    if (vm.gc_requested and vm.gc_block == 0) vm.completeCollection() catch |err| {
        @branchHint(.unlikely);
        f.failure = err;
        return .failed;
    };
    return if (f.deopt_requested) deoptAfter(f) else .done;
}

// Keep the monomorphic path independent of the closure load. Sites
// that actually observe another callee get the dynamic checks on recompile.
fn knownCallStub(ptr: *anyopaque, bits: u64, expected: *bc.Code, actual: u64, this: u64, args: [*]const V) callconv(.c) bc.Status {
    return enterKnown(.ordinary, ptr, bits, expected, actual, this, args);
}

fn arrowCallStub(ptr: *anyopaque, bits: u64, expected: *bc.Code, actual: u64, this: u64, args: [*]const V) callconv(.c) bc.Status {
    return enterKnown(.arrow, ptr, bits, expected, actual, this, args);
}

fn polymorphicCallStub(ptr: *anyopaque, bits: u64, expected: *bc.Code, actual: u64, this: u64, args: [*]const V) callconv(.c) bc.Status {
    return enterKnown(.polymorphic, ptr, bits, expected, actual, this, args);
}

fn transferCallStub(ptr: *anyopaque, bits: u64, expected: *bc.Code, actual: u64, this: u64, args: [*]const V) callconv(.c) bc.Status {
    return enterKnown(.transferring, ptr, bits, expected, actual, this, args);
}

const KnownKind = enum { ordinary, arrow, polymorphic, transferring };

inline fn enterKnown(comptime kind: KnownKind, ptr: *anyopaque, bits: u64, expected: *bc.Code, actual: u64, this: u64, args: [*]const V) bc.Status {
    const f: *Frame = @ptrCast(@alignCast(ptr));
    const polymorphic = kind == .polymorphic;
    const site: jit.CallSite = @bitCast(bits);
    const callee = V{ .bits = actual };
    const vm = f.vm;
    if (!f.inline_allowed or !callee.isObject() or vm.needsSafepoint()) {
        @branchHint(.unlikely);
        return fastCallStub(ptr, site.pc);
    }
    const obj = Object.from(callee);
    const code = if (polymorphic) obj.functionCode() orelse return fastCallStub(ptr, site.pc) else expected;
    // A pending request uses the ordinary call path, which honors the
    // request even when an older optimized image is still executing.
    // A stable tier with an installed image already meets atThreshold.
    // Check the live mode as the embedder can disable optimization.
    if ((!polymorphic and obj.functionCode() != expected) or obj.realm != vm.realm or !code.tiering.stable() or
        (vm.options.jit != .auto and vm.options.jit != .optimized) or vm.options.profile or vm.options.fuel != 0 or vm.options.interrupt != null)
    {
        @branchHint(.unlikely);
        return fastCallStub(ptr, site.pc);
    }
    // A polymorphic stub can reuse the callee and receiver checks
    // even for an interpreted target. An earlier entry has already
    // materialized it. Other targets still need ordinary call dispatch.
    const img = code.optimized;
    if (img == null and (!polymorphic or !code.interpreted_feedback or code.has_tail_calls)) {
        @branchHint(.unlikely);
        return fastCallStub(ptr, site.pc);
    }
    const range = directRegisters(vm, code) orelse {
        @branchHint(.unlikely);
        return fastCallStub(ptr, site.pc);
    };
    var receiver = V{ .bits = this };
    var target = V.undef;
    if (kind == .arrow or ((polymorphic or kind == .transferring) and code.kind == .arrow)) {
        // A different closure can share this code at the next invocation.
        // An arrow belonging to a derived constructor follows a mutable
        // this cell. The general entry handles that cell and its TDZ.
        receiver = obj.data.function.context.lexical_this;
        if (receiver.tag() == .cell) {
            @branchHint(.unlikely);
            return fastCallStub(ptr, site.pc);
        }
        target = obj.data.function.context.lexical_target;
    } else if (receiver.isObject()) {
        if (Object.from(receiver).data == .eval_env) {
            @branchHint(.unlikely);
            return fastCallStub(ptr, site.pc);
        }
    } else if (!code.strict) {
        if (!receiver.nullish()) {
            @branchHint(.unlikely);
            return fastCallStub(ptr, site.pc);
        }
        receiver = vm.realm.global;
    }
    f.pc = site.pc;
    if (polymorphic and code != expected) {
        if (!jit.CallSite.eligible(code)) {
            @branchHint(.unlikely);
            return fastCallStub(ptr, site.pc);
        }
        if (!observedTarget(f, &f.code.insts[site.pc], code)) observeExtra(f, code);
    }
    f.needs_poll = true;
    const regs = range.slots;
    if (polymorphic and img == null) {
        @branchHint(.unlikely);
        if (callLeaf(f, code, callee, receiver, target, args[0..site.count], regs)) |value| return finishFastCallWith(vm, f, site.result, value);
    }
    initRegisters(regs, receiver, target);
    vm.stats.known_calls += 1;
    // A monomorphic callee may return normally on the hot branch and
    // transfer on another branch. Unlink before the general fallback.
    var transfer: rt.TailCall = .{};
    defer if (kind == .transferring) transfer.args.deinit(vm.a);
    const tail = if (kind == .transferring) &transfer else null;
    const status = enterDirect(vm, f, code, callee, obj.data.function.context.captures.ptr, args[0..site.count], range, tail, img) catch |err| {
        f.failure = err;
        return .failed;
    };
    if (kind == .transferring and status == .tail) {
        @branchHint(.unlikely);
        const result = resumeTail(f, &transfer) catch |err| {
            f.failure = err;
            return .failed;
        };
        return finishFastCallWith(vm, f, site.result, result);
    }
    std.debug.assert(status == .done);
    return finishFastCallWith(vm, f, site.result, regs[0]);
}

// No frame is published here. Check the register range once, then use
// that same base for both entering and unlinking the child.
const DirectRegisters = struct { base: usize, slots: []V };
inline fn directRegisters(vm: *VM, code: *const bc.Code) ?DirectRegisters {
    const base = vm.register_top;
    const end = base + code.regs;
    if (end > vm.register_stack.len or vm.call_depth >= vm.options.max_call_depth) return null;
    return .{ .base = base, .slots = vm.register_stack[base..end] };
}

// Keep the entire child visible to exception unwinding, collection and
// stack inspection. Callers finish all guards before publishing the frame.
inline fn enterDirect(vm: *VM, f: ?*Frame, code: *bc.Code, callee: V, captures: [*]const V, args: []const V, range: DirectRegisters, tail: ?*rt.TailCall, img: ?*const bc.Image) Error!bc.Status {
    const regs = range.slots;
    const base = range.base;
    std.debug.assert(vm.register_top == base and vm.register_stack[base..].ptr == regs.ptr);
    vm.call_depth += 1;
    vm.register_top = base + regs.len;
    var child: Frame = undefined;
    child.initCall(.{
        .vm = vm,
        .parent = f,
        .code = code,
        .callee = callee,
        .registers = regs.ptr,
        .captures = captures,
        .args = args,
        .inline_allowed = vm.call_depth < managed_start and vm.call_depth < vm.options.max_call_depth,
        .tail = tail,
    });
    vm.frame = &child;
    defer {
        vm.frame = f;
        vm.register_top = base;
        vm.call_depth -= 1;
    }
    vm.stats.direct_calls += 1;
    const status = if (img) |ready| blk: {
        @branchHint(.likely);
        code.heat +|= 1;
        if (vm.options.dialect.coverage != .off) @import("coverage.zig").previousEntry(vm, code);
        break :blk try enterOptimized(vm, code, &child, ready, 0);
    } else try driveFrame(&child);
    if (tail != null and f != null and status == .tail) return replaceChild(vm, f.?, &child, base, tail.?);
    return status;
}

// A same-realm optimized closure can replace a returning child in place.
// The original register base and direct-call depth stay reserved. All
// guards precede writes. A miss leaves the transfer intact for vm.call
// once the caller unlinks this frame.
noinline fn replaceChild(vm: *VM, parent: *Frame, child: *Frame, base: usize, next: *rt.TailCall) Error!bc.Status {
    while (true) {
        std.debug.assert(next.active and vm.frame == child and child.parent == parent);
        if (!parent.inline_allowed or vm.call_depth >= managed_start or vm.call_depth > vm.options.max_call_depth or
            vm.needsSafepoint() or vm.metered() or vm.options.parent_interrupt != null or vm.options.profile or vm.realm.profiler.recording != null or
            (vm.options.jit != .auto and vm.options.jit != .optimized) or !next.callee.isObject()) return .tail;
        const obj = Object.from(next.callee);
        const code = obj.functionCode() orelse return .tail;
        const ready = code.optimized orelse return .tail;
        if (!code.tiering.stable() or obj.realm != vm.realm or code.generator or code.async_fn or code.eval_mode) return .tail;
        const end = base + code.regs;
        if (end > vm.register_stack.len) return .tail;
        const input = directReceiver(vm, code, obj, next.receiver) orelse return .tail;
        const regs = vm.register_stack[base..end];
        initRegisters(regs, input.receiver, input.target);
        next.active = false;
        vm.register_top = end;
        child.initCall(.{
            .vm = vm,
            .parent = parent,
            .code = code,
            .callee = next.callee,
            .registers = regs.ptr,
            .captures = obj.data.function.context.captures.ptr,
            .args = next.args.items(),
            .inline_allowed = vm.call_depth < vm.options.max_call_depth,
            .tail = if (code.has_tail_calls) next else null,
        });
        vm.stats.tail_calls += 1;
        vm.stats.direct_calls += 1;
        code.heat +|= 1;
        if (vm.options.dialect.coverage != .off) @import("coverage.zig").previousEntry(vm, code);
        const status = try enterOptimized(vm, code, child, ready, 0);
        if (status != .tail) return status;
    }
}

fn invokeInstruction(f: *Frame, ins: bc.Inst) Error!void {
    const vm = f.vm;
    const regs = f.registers;
    const args = if (ins.e == none) Object.from(regs[ins.d]).itemSlice() else regs[ins.d..][0..ins.e];
    if (ins.evalScope() != null and regs[ins.b].is(vm.realm.eval_fn)) {
        regs[ins.a] = try performEval(vm, builtins.arg(args, 0), f, ins.evalScope());
    } else if (ins.op == .call_super) {
        const owner = superOwner(f);
        if (!owner.isObject()) return vm.referenceError("Invalid super context");
        const this = try constructSuper(vm, owner, regs[ins.b], args, regs[2]);
        if (!regs[1].is(V.empty)) return vm.referenceError("Super constructor may only be called once");
        if (f.this_cell.tag() == .cell) {
            vm.heap.setCell(f.this_cell, this);
            var frame: ?*Frame = f;
            while (frame) |active| : (frame = active.parent) {
                if (active.this_cell.is(f.this_cell)) active.registers[1] = this;
            }
        } else regs[1] = this;
        try initializeFields(vm, owner, this);
        regs[ins.a] = this;
    } else if (ins.op == .construct) {
        observeCall(f, ins);
        regs[ins.a] = try vm.construct(regs[ins.b], args, regs[ins.b]);
    } else {
        const receiver = callReceiver(f, ins.c);
        regs[ins.a] = (try intrinsic(vm, regs[ins.b], receiver, args)) orelse try vm.call(regs[ins.b], receiver, args);
    }
}

// Only emitted immediately before a counted for-of loop. Its hidden
// iterator cannot escape before a side exit. A marked array is a normal
// GC root. The following next can recreate the original record without
// reading either method again.
fn openDirect(ptr: *anyopaque, pc: Index) callconv(.c) bc.Status {
    const f: *Frame = @ptrCast(@alignCast(ptr));
    const vm = f.vm;
    const ins = f.code.insts[pc];
    const receiver = f.registers[ins.b];
    if (!f.inline_allowed or f.deopt_requested or f.code.tiering.invalidated or ins.callTarget() != null or
        vm.heap.budget != null or vm.options.parent_interrupt != null or vm.options.gc_interval != 0 or
        vm.options.dialect.coverage != .off or !vm.canSkipBuiltin() or !iterator.standardArray(vm, receiver))
        return dispatch(ptr, pc, .iterator);
    const step = f.code.insts[pc + 1];
    f.pc = pc;
    f.needs_poll = true;
    f.registers[ins.a] = receiver;
    f.registers[step.c] = V.int(0);
    vm.stats.array_iterators += 1;
    return .done;
}

// Read @@iterator exactly once. On a changed method, finish the current
// operation with that method before transferring to the next instruction.
// In particular, an observable getter must not be replayed on a side exit.
fn openIterator(f: *Frame, receiver: V) Error!V {
    const vm = f.vm;
    const site = &f.code.insts[f.pc];
    // Feedback selects the builtin factory. The protector covers both
    // @@iterator and ArrayIteratorPrototype.next. Keep the real record
    // for early exits, iterator closing and register-loop resumption.
    if (site.feedback == .array_values and f.optimized and f.inline_allowed and
        site.callTarget() == null and iterator.standardArray(vm, receiver) and vm.canSkipBuiltin())
    {
        f.needs_poll = true;
        vm.stats.array_iterators += 1;
        return iterator.create(vm, receiver, .values);
    }
    const method = try iterator.syncMethod(vm, receiver);
    const obj = if (method.isObject()) Object.from(method) else null;
    const actual = if (obj) |o| o.functionCode() else null;
    if (site.callTarget()) |expected| {
        if (expected != actual) {
            site.record(.empty, 0);
            site.feedback = .generic;
            if (f.optimized) {
                f.code.tiering.invalidated = true;
                f.deopt_requested = true;
            }
        } else if (f.optimized and f.inline_allowed and receiver.isObject() and obj.?.realm == vm.realm and
            (expected.strict or Object.from(receiver).data != .eval_env) and vm.call_depth < vm.options.max_call_depth)
        {
            try expected.prepare(vm);
            if (directRegisters(vm, expected)) |range| {
                const regs = range.slots;
                initRegisters(regs, receiver, V.undef);
                const status = try enterDirect(vm, f, expected, method, obj.?.data.function.context.captures.ptr, &.{}, range, null, null);
                std.debug.assert(status == .done);
                return iterator.fromResult(vm, regs[0]);
            }
        }
    } else if (actual) |code| {
        if (site.feedback != .generic and f.code.owner != null and !code.has_tail_calls and !code.generator and
            !code.async_fn and !code.eval_mode and (code.kind == .method or code.kind == .function))
            site.record(.target, code);
    } else if (site.feedback == .cold and method.is(vm.realm.array_values) and iterator.standardArray(vm, receiver)) {
        site.feedback = .array_values;
    }
    return iterator.fromMethod(vm, receiver, method);
}

// A hot first loop can cross the threshold before a large later
// call graph has ever run. Let a following loop collect its first
// observations too. The upper bound allows a long first loop to tier up.
fn deferTraining(f: *const Frame) bool {
    const code = f.code;
    if (f.backedges < 16 or code.heat >= 256 or code.call_sites < 6 or code.insts.len < 64 or code.insts.len > 1024 or
        f.pc + 8 >= code.insts.len or code.optimized != null or !code.interpreted_feedback or
        code.tiering.request != .normal or f.feedback_tries != 0) return false;
    const vm = f.vm;
    if (vm.options.jit != .auto or !vm.options.adaptive_osr or vm.options.threshold != rt.default_threshold or
        vm.options.dialect.native_syntax or vm.options.baseline_first or vm.options.profile or
        vm.options.parent_interrupt != null or vm.metered()) return false;
    var later = false;
    for (code.insts[f.pc + 1 ..]) |op| {
        if (op.op == .loop and later) return true;
        if ((op.op == .call or op.op == .construct) and op.slot == .empty and op.feedback == .cold and op.e != bc.none) later = true;
    }
    return false;
}

// A short loop near the end of a large initializer can reach the
// automatic threshold after touching only a fraction of the body.
// Compiling the whole caller also builds inline regions for untaken
// branches. Charge at least one body's worth of estimated loop work,
// with a ceiling so sustained execution always gets its optimized tier.
// Function entries, requests, existing images and retries are unchanged.
fn deferInitialOSR(f: *const Frame, head: Index) bool {
    const code = f.code;
    if (code.insts.len <= 4096 or code.heat >= 4096 or code.optimized != null) return false;
    if (code.tiering.request != .normal or f.feedback_tries != 0) return false;
    const options = &f.vm.options;
    if (options.jit != .auto or !options.adaptive_osr or options.threshold != rt.default_threshold or options.dialect.native_syntax) return false;
    const span = @as(u64, f.pc -| head) + 1;
    return span * code.heat < code.insts.len;
}

fn execute(f: *Frame, comptime hint: ?bc.Op) Error!bc.Status {
    const vm = f.vm;
    const regs = f.registers;
    const code = f.code;
    const ins = code.insts[f.pc];
    const a = ins.a;
    const b = ins.b;
    const c = ins.c;
    const op = hint orelse ins.op;
    if (op == .loop) {
        try vm.tick();
        try vm.safepoint();
        f.needs_poll = f.fuel_limited;
        code.heat +|= 1;
        if (!f.optimized and code.hasFeedback()) {
            f.backedges +|= 1;
            code.peak_backedges = @max(code.peak_backedges, f.backedges);
        }
        // New feedback may arrive in a long-running, already optimized
        // activation. Re-enter at the loop header once this is the last
        // frame that could still return into the previous native image.
        if (f.feedback_wait != 0 and !f.optimized) {
            f.feedback_wait -= 1;
            if (f.feedback_wait == 0 and !f.deopt_requested and !f.fuel_limited and
                code.optimized_depth == 0 and code.tiering.request == .normal and !code.tiering.retire_image)
                f.deoptimized = false;
        }
        const recovering = f.recovering_inline;
        if (recovering) {
            f.recovering_inline = false;
            if (!f.optimized and !f.deopt_requested and !f.fuel_limited and code.tiering.request == .normal) f.deoptimized = false;
        }
        const replace = f.optimized and code.tiering.invalidated and code.optimized_depth == 1;
        if ((!f.optimized or replace) and !f.deoptimized and !code.jit_failed and bc.supported and hot(vm, code)) {
            if (!recovering and (deferInitialOSR(f, a) or deferTraining(f))) return .done;
            f.pc = a;
            if (recovering) vm.stats.ssa_osr += 1;
            return .optimize;
        }
        return .done;
    }
    if (op == .call) {
        try vm.safepoint();
        if (f.pc == code.forward_pc or ins.e == none) {
            if (ins.slot == .empty and f.inline_allowed)
                @import("jit_math_forward.zig").observe(f, &code.insts[f.pc]);
        } else observeCall(f, ins);
        if (f.pc == code.forward_pc) {
            const index = ins.d + ins.e - 1;
            if (regs[index].is(V.undef)) {
                if (try forwardArguments(f, ins)) |v| {
                    regs[a] = v;
                    return .done;
                }
                const list = try makeArguments(f);
                regs[index] = list;
                regs[code.forward_slot] = list;
            }
        }
        if (ins.tail and f.tail != null and regs[b].isObject() and Object.from(regs[b]).data == .function) {
            const args = if (ins.e == none) Object.from(regs[ins.d]).itemSlice() else regs[ins.d..][0..ins.e];
            return recordTail(f, regs[b], c, args);
        }
        if (f.managed and canPushChild(f, regs[b])) return .call_child;
        const observed = &code.insts[f.pc];
        const result = if (f.optimized and f.inline_allowed and observed.callTarget() != null) try directCall(f, observed) else null;
        if (result) |v| regs[a] = v else try invokeInstruction(f, ins);
        // A cold target has no field or method feedback until it returns.
        // Revisit only the first observation, never ordinary guarded misses.
        if (f.optimized and !code.tiering.invalidated and ins.callTarget() == null and observed.callTarget() != null and forwardingCandidate(observed.*))
            code.tiering.invalidated = true;
        if (vm.gc_requested and vm.gc_block == 0) try vm.completeCollection();
        return .done;
    }
    // A direct construction has the target and every argument in the
    // current frame. The callee's frame holds the allocated receiver.
    // Native constructors and proxies install their own block in invokeOne.
    if ((op == .construct or op == .call_super) and ins.e != none and ins.d != none) {
        try vm.safepoint();
        try invokeInstruction(f, ins);
        if (vm.gc_requested and vm.gc_block == 0) try vm.completeCollection();
        return .done;
    }
    // Some of the remaining operations can reenter JavaScript via accessors
    // or conversion hooks. Their transient values live on the native stack.
    vm.gc_block += 1;
    defer vm.gc_block -= 1;
    switch (op) {
        .eval_binding => {
            const count = @as(usize, c) + 1;
            const captures = Object.from(f.callee).data.function.context.captures;
            @memcpy(regs[a..][0..count], captures[b..][0..count]);
        },
        .eval_env => regs[a] = try vm.heap.object(V.nil, .eval_env),
        .eval_declare => {
            const env = local(f, a).*;
            if (try objects.own(vm, env, code.keys[b]) == null) try vm.put(env, code.keys[b], V.undef);
        },
        .module_binding => regs[a] = code.module.?.bindings.items[b].cell,
        .import_meta => regs[a] = try @import("modules.zig").meta(vm, code.module.?),
        .dynamic_import => regs[a] = try @import("modules.zig").dynamic(vm, code.importBase(), regs[b], regs[c], @fromBackingInt(@as(u8, @intCast(ins.d)))),
        .number_hint => @import("intrinsics.zig").record(f, ins),
        .intrinsic => regs[a] = try @import("intrinsics.zig").invoke(f, ins),
        .coverage => @import("coverage.zig").hit(vm, code, ins.a),
        .bigint => regs[a] = (try bigint.parse(vm, code.keys[b])) orelse return vm.fail(.syntax_error, "Invalid BigInt"),
        .rest => regs[a] = try vm.array(f.args[@min(b, f.args.len)..]),
        .arguments => regs[a] = try makeArguments(f),
        .argument_get => regs[a] = try argumentGet(f, b, if (ins.e != 0) code.constants[ins.e - 1] else regs[c]),
        .type_is, .not, .constant, .move, .argument, .callee, .init_local, .read_local, .write_local, .read_up, .write_up, .declare_local => {
            if (registerOp(f, &code.insts[f.pc], null, .execute)) return .done;
            switch (op) {
                .declare_local => regs[a] = try vm.heap.cell(if (b == 1) V.undef else V.empty),
                .read_local, .read_up, .write_local, .write_up => return if (op == .read_local and b == 1)
                    vm.referenceError(uninitialized_this)
                else
                    uninitializedBinding(vm, ins.bindingName()),
                else => unreachable,
            }
        },
        .clone_local => if (code.isBoxed(a)) {
            regs[a] = try vm.heap.cell(local(f, a).*);
        },
        .with_get => {
            const key = regs[c].bytes();
            if (vm.options.dialect.d8 or try objects.has(vm, regs[b], key)) {
                regs[a] = try vm.get(regs[b], key);
            } else if (ins.flags.strict) return vm.referenceError("Binding was deleted") else regs[a] = V.undef;
        },
        .with_set => {
            const key = regs[b].bytes();
            if (!vm.options.dialect.d8 and !try objects.has(vm, regs[a], key) and ins.flags.strict) return vm.referenceError("Binding was deleted");
            _ = try objects.set(vm, regs[a], key, regs[c], regs[a], ins.flags.strict, V.undef);
        },
        .with_enter => regs[a] = try objects.box(vm, regs[b]),
        .with_lookup => if (regs[a].is(V.undef)) {
            const key = regs[c].bytes();
            const scope = regs[b];
            if (try objects.has(vm, scope, key)) {
                const hidden = try vm.get(scope, vm.sym(.unscopables).bytes());
                if (!hidden.isObject() or !ops.truthy(try vm.get(hidden, key))) regs[a] = scope;
            }
        },
        .const_error => return vm.typeError("Assignment to constant variable"),
        .declare_global, .init_global, .resolve_global, .read_global, .write_global, .typeof_global, .delete_global => try globals(f, ins),
        .closure => regs[a] = try makeClosure(f, code.children[b]),
        .array => regs[a] = try @import("jit_literal.zig").array(vm, code, ins, if (ins.e == 0 or c == 0) &.{} else regs[b..][0..c]),
        .object => regs[a] = try @import("jit_literal.zig").object(vm, code, ins, if (c == 0) &.{} else regs[b..][0..c]),
        .regexp => regs[a] = try @import("regexp.zig").literal(vm, code.tables().patterns[b], code.owner),
        .push => try Object.from(regs[a]).append(&vm.heap, regs[b]),
        .spread => if (c == 1) try iterator.appendIterator(vm, regs[a], regs[b]) else try iterator.appendAll(vm, regs[a], regs[b]),
        .copy_props => {
            if (try objects.copyWithFeedback(vm, regs[a], regs[b], &.{}, false))
                code.insts[f.pc].feedback = .record_copy;
        },
        .object_rest => {
            if (regs[b].nullish()) return vm.typeError("Cannot destructure null or undefined");
            const result = try vm.object(.object, .ordinary);
            try objects.copy(vm, result, regs[b], Object.from(regs[c]).itemSlice(), false);
            regs[a] = result;
        },
        .index_key => {
            if (regs[c].nullish()) {
                if (vm.options.dialect.d8) {
                    const use = if (f.pc + 1 < code.insts.len) code.insts[f.pc + 1].op else bc.Op.get;
                    return objects.nullAccess(vm, regs[c], regs[b], use);
                }
                return vm.typeError("Cannot access property of null or undefined");
            }
            regs[a] = try property.indexKey(vm, regs[c], regs[b]);
        },
        .template_object => {
            const unit = code.owner.?;
            const slot = try unit.templates.getOrPut(unit.arena.allocator(), .{ .site = &code.insts[f.pc], .realm = vm.realm });
            if (!slot.found_existing) {
                errdefer _ = unit.templates.remove(.{ .site = &code.insts[f.pc], .realm = vm.realm });
                const cooked = try vm.array(code.constants[b..][0..ins.d]);
                const raw = try vm.array(code.constants[c..][0..ins.d]);
                const freeze = @import("object_builtins.zig").integrity;
                _ = try freeze(vm, raw, true, false);
                try Object.from(cooked).put(vm.a, "raw", .constant(raw));
                _ = try freeze(vm, cooked, true, false);
                slot.value_ptr.* = cooked;
            }
            regs[a] = slot.value_ptr.*;
        },
        .name_function => try setFunctionName(vm, regs[a], regs[b], @fromBackingInt(@as(u8, @intCast(c)))),
        .get => {
            const site = if (ins.slot == .pending_property) try code.initProperty(vm, f.pc) else ins;
            const key = if (ins.e != 0) code.constants[ins.e - 1] else regs[c];
            if (ins.e == 0) observeIndex(f, ins, regs[b], key);
            if (ins.e != 0 and ins.d == none and ins.feedback == .cold and regs[b].isObject() and
                Object.from(regs[b]).data == .view) @import("jit_view.zig").observeAccessor(f, regs[b], key);
            const primitive = if (ins.e != 0 and !regs[b].isObject()) property.primitiveRead(f, site, regs[b], key) else null;
            regs[a] = primitive orelse try property.get(f, regs[b], key, if (ins.d == none) regs[b] else regs[ins.d], site.cache());
            if (code.insts[f.pc].indexed == .uint32) @import("jit_view.zig").observeWord(&code.insts[f.pc], regs[a]);
            refreshShapes(f, site);
        },
        .set => {
            const site = if (ins.slot == .pending_property) try code.initProperty(vm, f.pc) else ins;
            const key = if (ins.e != 0) code.constants[ins.e - 1] else regs[b];
            if (ins.e == 0) observeIndex(f, ins, regs[a], key);
            try property.set(f, regs[a], key, regs[c], if (ins.d == none) regs[a] else regs[ins.d], ins.flags.strict, site.cache());
            refreshShapes(f, site);
        },
        .define => try define(f, ins),
        .remove => {
            if (ins.d != 0) return vm.referenceError("Cannot delete a super property");
            const key = if (ins.e != 0) code.constants[ins.e - 1] else regs[c];
            regs[a] = V.boolean(try objects.remove(vm, regs[b], try property.name(vm, key), ins.flags.strict));
        },
        .set_proto => if (regs[b].isObject() or regs[b].is(V.nil)) {
            _ = try objects.setPrototype(vm, regs[a], regs[b], true);
        },
        .get_super => {
            const home = if (b == 1) superOwner(f) else Object.from(f.callee).data.function.context.home;
            if (!home.isObject()) return vm.referenceError("Invalid super reference");
            regs[a] = Object.from(home).proto;
        },
        .class => try setupClass(f, ins),
        .decorate => regs[a] = try @import("decorators.zig").apply(vm, f, ins),
        .private_key => {
            vm.symbol_counter += 1;
            const key = try std.fmt.allocPrint(vm.temp(), "\xfe{d} {s}:{s}", .{ vm.symbol_counter, code.keys[c], code.keys[b] });
            regs[a] = try vm.heap.string(key, true);
        },
        .static_block => {
            Object.from(regs[b]).setHome(regs[a]);
            _ = try vm.call(regs[b], regs[a], &.{});
        },
        .field => {
            const obj = Object.from(regs[a]);
            Object.from(regs[c]).setHome(if (ins.d != 0) regs[a] else try vm.get(regs[a], "prototype"));
            if (ins.d != 0) {
                try installField(vm, regs[a], regs[b], regs[c], @intCast(ins.e));
            } else try obj.addField(vm.a, regs[b], regs[c], ins.e);
        },
        .call_super, .construct => try invokeInstruction(f, ins),
        .require_object => if (regs[a].nullish()) return vm.typeError("Cannot destructure null or undefined"),
        .iterator => regs[a] = switch (c) {
            3 => try iterator.delegateRecord(vm, regs[b], ins.d != 0),
            2 => try iterator.fromAsync(vm, regs[b]),
            0 => try openIterator(f, regs[b]),
            else => if (try iterator.plainEnumeration(vm, regs[b])) |result| blk: {
                if (Object.from(result).data.iterator.extra.isNumber()) code.insts[f.pc].feedback = .record_keys;
                break :blk result;
            } else try iterator.from(vm, regs[b], true),
        },
        .delegate => regs[a] = try iterator.delegate(vm, regs[b], regs[c], regs[ins.d], ins.e != 0),
        .delegate_result => {
            const step = regs[b];
            if (!step.isObject()) return vm.typeError("Invalid iterator result");
            const done = ops.truthy(try vm.get(step, "done"));
            regs[c] = V.boolean(done);
            regs[a] = if (done or ins.d != 0) try vm.get(step, "value") else step;
        },
        .next_async => regs[a] = try iterator.nextAsync(vm, regs[b]),
        .unpack_step => {
            const r = try iterator.unpack(vm, Object.from(regs[ins.d]).data.iterator, regs[b], ins.e != 0);
            regs[a] = r.value;
            regs[c] = V.boolean(r.done);
        },
        .next => {
            // The first unsuccessful guard can be at entry or after any
            // prefix. Materialize before a getter, conversion or close
            // could observe the actual iterator and its updated index.
            if (regs[b].isObject() and Object.from(regs[b]).data == .array) {
                const receiver = regs[b];
                const index: usize = @intFromFloat(regs[c].asNum());
                if (index >= Object.from(receiver).indexedLength()) {
                    regs[b] = V.undef;
                    regs[a] = V.undef;
                    regs[c] = V.yes;
                    return .done;
                }
                regs[b] = try iterator.create(vm, receiver, .values);
                Object.from(regs[b]).data.iterator.index = index;
            }
            const r = try iterator.advanceFrom(.frame, vm, regs[b], ins.d != 0);
            if (ins.indexed == .dense) {
                const record = Object.from(regs[b]).data.iterator;
                if (ins.feedback != .record_keys and record.kind == .enumerate and record.extra.isNumber()) code.insts[f.pc].feedback = .record_keys;
                if (record.kind == .values and record.target.isObject()) {
                    const target = Object.from(record.target);
                    if (target.data == .view) if (bc.Indexed.from(target.data.view.kind)) |kind| {
                        code.insts[f.pc].indexed = kind;
                        if (f.optimized) code.tiering.invalidated = true;
                    };
                }
            }
            regs[a] = r.value;
            regs[c] = V.boolean(r.done);
        },
        .close => try iterator.close(vm, regs[a]),
        .close_async => regs[a] = try iterator.closeAsync(vm, regs[b]),
        .close_check => if (!regs[a].isObject()) return vm.typeError("Invalid iterator return value"),
        .resource_new => regs[a] = try @import("resources.zig").create(vm, b != 0),
        .resource_add => try @import("resources.zig").use(vm, regs[a], regs[b], c != 0),
        .resource_next => regs[a] = try @import("resources.zig").next(vm, regs[b]),
        .resource_error => try @import("resources.zig").suppress(vm, regs[a], regs[b]),
        .add, .sub, .mul, .div, .mod, .pow, .band, .bor, .bxor, .shl, .shr, .ushr, .eq, .ne, .strict_eq, .strict_ne, .lt, .le, .gt, .ge, .has, .instance => {
            const feedback = &code.insts[f.pc].feedback;
            if (feedback.* != .generic) {
                const input: bc.Feedback = if (regs[b].isNumber() and regs[c].isNumber())
                    if (feedback.* != .number and code.hasFeedback()) @import("jit_word.zig").observe(ins.op, regs[b], regs[c]) else .number
                else if (regs[b].tag() == .bigint and regs[c].tag() == .bigint and @import("jit_bigint.zig").scalar(ins.op) != null)
                    .bigint
                else if (ins.op == .add)
                    @import("jit_string_add.zig").observe(regs[b], regs[c])
                else if (ins.op == .has)
                    @import("jit_builtin.zig").Membership.observe(regs[c], regs[b])
                else
                    equality.classify(ins.op, regs[b], regs[c]) orelse .generic;
                feedback.* = equality.merge(feedback.*, input);
                if (ins.op == .band and feedback.* == .word) {
                    const exponent: u16 = @intCast(regs[b].bits >> 52);
                    if (ins.slot == .empty or (ins.slot == .mask_exponent and exponent > ins.payload.mask_exponent))
                        code.insts[f.pc].record(.mask_exponent, exponent);
                }
            }
            regs[a] = try ops.frameBinary(vm, ins.op, regs[b], regs[c]);
            if (feedback.* == .word and !@import("jit_word.zig").exact(regs[a])) feedback.* = .number;
        },
        .neg, .pos, .bnot, .typeof, .to_string, .to_key, .to_numeric, .inc, .dec => {
            if (!regs[b].isNumber()) code.insts[f.pc].feedback = .generic;
            regs[a] = try ops.frameUnary(vm, ins.op, regs[b]);
        },
        .if_true, .if_false, .if_nullish, .if_not_nullish, .if_defined => if (takeBranch(op, regs[a])) return .taken,
        .reference_error => return vm.referenceError("Invalid assignment target"),
        .throw => {
            vm.exception = regs[a];
            return error.Exception;
        },
        .catch_value => {
            code.insts[f.pc].feedback = .generic;
            regs[a] = vm.exception;
            vm.exception = V.undef;
        },
        .generator_start => {
            f.pc += 1;
            return .suspended;
        },
        .yield, .await_value => {
            f.pending_value = if (ins.op == .await_value) try promises.prepareAwait(f, regs[b]) else regs[b];
            f.resume_reg = a;
            f.pc += 1;
            return .suspended;
        },

        .jump, .loop, .ret, .call => unreachable,
    }
    return .done;
}

test "array iteration can finish without allocation and restore a live iterator on a side exit" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer vm.deinit();
    const result = try vm.eval(
        \\function sum(a) { let t=0; for(const x of a) t+=x; return t; }
        \\const a=[1,2,3,4,5,6,7,8];
        \\for(let i=0;i<80;i++)sum(a);
        \\sum(a)
    , "dense-iterator.js");
    try std.testing.expectEqual(36, result.asNum());
    try std.testing.expect(vm.stats.iterator_elisions > 0);
    const saved = try vm.eval(
        \\const proto=Object.getPrototypeOf(a.values()), log=[];
        \\let iter;
        \\proto.return=function(){iter=this;log.push(this.next().value);return {}};
        \\a[4]={valueOf(){log.push("convert");throw 73}};
        \\try{sum(a)}catch(e){log.push(e)}
        \\delete proto.return;
        \\log.join()
    , "partial-iterator.js");
    try std.testing.expectEqualStrings("convert,6,73", saved.bytes());
    try vm.collect();
    const rest = try vm.eval("[iter.next().value,sum(iter),iter.next().done].join()", "exposed-iterator.js");
    try std.testing.expectEqualStrings("7,8,true", rest.bytes());
}

test "inline array iterator factory keeps early close, next lookup and symbol getters observable" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function read(a,stop) {
        \\  let sum=0;
        \\  for(const v of a){sum+=v;if(stop)break}
        \\  return sum;
        \\}
        \\let a=[1,2,4],log=[],hits=0,total=0;
        \\for(let j=0;j<400;j++)total+=read(a,false);
        \\const proto=Object.getPrototypeOf(a.values()),next=proto.next;
        \\proto.return=function(){log.push("close",next.call(this).value);return {}};
        \\log.push(total,read(a,true));
        \\delete proto.return;
        \\Object.defineProperty(proto,"next",{configurable:true,get(){hits++;return next}});
        \\log.push(read(a,false),hits);
        \\Object.defineProperty(proto,"next",{configurable:true,value:next,writable:true});
        \\Object.defineProperty(a,Symbol.iterator,{configurable:true,get(){hits++;return function(){return [9,8].values()}}});
        \\log.push(read(a,false),hits);
        \\delete a[Symbol.iterator];
        \\log.push(read(a,false),hits);
        \\const desc=Object.getOwnPropertyDescriptor(Array.prototype,Symbol.iterator);
        \\Object.defineProperty(Array.prototype,Symbol.iterator,{configurable:true,get(){hits++;throw 41}});
        \\try{read(a,false)}catch(e){log.push(e,hits)}finally{Object.defineProperty(Array.prototype,Symbol.iterator,desc)}
        \\log.join()
    , "array-iterator-factory.js");
    try std.testing.expectEqualStrings("close,2,2800,1,7,1,17,2,7,2,41,3", result.bytes());
    try std.testing.expect(vm.stats.array_iterators > 350);
}

test "automatic OSR charges a large body's cost once and preserves forced tiering" {
    if (!bc.supported) return error.SkipZigTest;
    const a = std.testing.allocator;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(a);
    try source.appendSlice(a, "let k=0;");
    for (0..1024) |_| try source.appendSlice(a, "k=k+1;");
    const prefix = source.items.len;
    try source.appendSlice(a, "for(let i=0;i<48;i++)k+=2; k");
    for ([_]rt.Options{
        .{},
        .{ .adaptive_osr = false },
        .{ .threshold = 3 },
        .{ .jit = .optimized },
        .{},
    }, 0..) |options, i| {
        var vm = try VM.init(std.testing.allocator, options);
        defer vm.deinit();
        const repeated = i == 4;
        if (repeated) {
            source.shrinkRetainingCapacity(prefix);
            try source.appendSlice(a, "for(let i=0;i<5000;i++)k+=2; k");
        }
        const result = try vm.eval(source.items, "large-init.js");
        try std.testing.expectEqual(if (repeated) @as(f64, 11024) else 1120, result.asNum());
        try std.testing.expectEqual(i != 0, vm.stats.optimized_entries != 0);
        try std.testing.expectEqual(i != 0 and i != 3, vm.stats.loop_transfers != 0);
    }
}
