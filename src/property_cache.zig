//! Slow path and feedback for element and named property access. This is
//! also the complete interpreter implementation. A miss must preserve the
//! original receiver for super properties, proxies, and getters/setters.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const mem = @import("heap.zig");
const val = @import("value.zig");
const objects = @import("objects.zig");
const typed = @import("typed_arrays.zig");
const shapes = @import("shapes.zig");
const ops = @import("operations.zig");
const V = val.Value;
const VM = rt.Engine;
const Error = rt.Error;
const Object = mem.Object;
const paths = @import("access_path.zig");

pub fn numericIndex(key: V) bool {
    if (!key.isNumber()) return false;
    const n = key.asNum();
    return n >= 0 and n < 4294967295.0 and n == @trunc(n);
}

pub fn indexKey(vm: *VM, base: V, key: V) Error!V {
    if (numericIndex(key)) return key;
    const normalized = try ops.toKey(vm, key);
    // Both 2 and "2" name the same element. Keep noncanonical names
    // (including "-0" and "02") on the ordinary property path.
    if (base.isObject() and normalized.isString()) {
        const obj = Object.from(base);
        if (obj.data == .array or obj.data == .view) {
            if (objects.arrayIndex(normalized.bytes())) |i| return V.int(i);
        }
    }
    return normalized;
}

pub fn name(vm: *VM, key: V) Error!mem.Name {
    return if (key.isNumber()) objects.indexString(vm, @intFromFloat(key.asNum())) else key.bytes();
}

fn varyingKey(f: *rt.Frame, site: *bc.PropertyCache, key: V) bool {
    const op = f.code.insts[f.pc];
    if (op.e != 0) return false;
    if (op.op == .set) return true;
    const first = site.entries[0];
    if (first.shape == 0 or first.key == key.bits) return false;
    // Separate literal occurrences can point into different programs.
    // Both keys here are strings retained by their respective programs.
    const recorded = V{ .bits = first.key };
    return !std.mem.eql(u8, recorded.bytes(), key.bytes());
}

/// A field on a nested receiver can point back to a caller. Sample only
/// on an IC fill. This is a hint for an explicit identity check in SSA.
fn observeReceiver(f: *rt.Frame, obj: *Object, value: V) u8 {
    const ins = f.code.insts[f.pc];
    if (ins.op != .get or ins.e == 0 or f.code.regs <= 1 or
        !obj.valueOf().is(f.registers[1]) or value.is(f.vm.realm.global)) return 0;
    var parent = f.parent;
    var distance: u8 = 1;
    while (parent) |frame| : (parent = frame.parent) {
        if (distance >= @import("jit_resume.zig").max_depth) break;
        if (frame.code.regs > 1 and frame.registers[1].is(value)) return distance;
        distance += 1;
    }
    return 0;
}

/// Look up a string in a compact layout. The two weak entries hold
/// offsets only. Always use the backing array of the current receiver.
pub inline fn ownSlot(heap: *mem.Heap, obj: *Object, key: V) ?*V {
    std.debug.assert(obj.shape > shapes.array and obj.props.layout != null and key.isString());
    const primary = mem.KeySlot.index(key);
    var bucket = &heap.key_slots[primary];
    if (bucket.key != key.bits or bucket.shape != obj.shape) {
        const second = &heap.key_slots[primary + mem.KeySlot.sets];
        if (second.key == key.bits and second.shape == obj.shape) {
            bucket = second;
        } else {
            const index = obj.props.getIndex(key.bytes()) orelse return null;
            second.* = bucket.*;
            bucket.* = .{ .key = key.bits, .shape = obj.shape, .offset = @intCast(index * @sizeOf(V)) };
        }
    }
    return &obj.props.storage.slots[bucket.offset / @sizeOf(V)];
}

fn cached(f: *rt.Frame, cache: ?*bc.PropertyCache, obj: *Object, key: V) ?*V {
    const site = cache orelse return null;
    if (obj.shape <= shapes.array or !key.isString()) return null;
    if (shapes.Family.profiled(obj.shape)) {
        @import("jit_field.zig").migrate(f, site, obj);
    } else if (obj.data == .ordinary and obj.props.layout.?.wider != null) {
        // A warmed monomorphic read can keep the exact layout on which
        // its offset was learned. Encountering another shape at the same
        // site, or writing the field, still migrates to the new version.
        // An optimized accessor may be inlined without re-entering its
        // frame. For other callers allow ten entries to establish it.
        const initial = site.entries[0];
        const trained = f.vm.options.dialect.native_syntax and (f.optimized or f.code.heat > 10) and f.code.insts[f.pc].op == .get and
            site.entries[1].shape == 0 and initial.shape == obj.shape and initial.key == key.bits;
        if (!trained) obj.adoptLayout(obj.props.layout.?.current());
    }
    const slots = obj.props.storage.slots;
    // Stable literal reads can embed the offset in a fixed-name guard.
    // For a computed write or alternating keys, the weak table keeps the
    // offset indexed by the live key. Never embed a borrowed string.
    if (site.runtime_key or key.ptr(val.String).header.kind != .literal or varyingKey(f, site, key)) {
        const slot = ownSlot(&f.vm.heap, obj, key) orelse return null;
        if (!site.runtime_key) {
            site.runtime_key = true;
            if (f.optimized) f.code.tiering.invalidated = true;
        }
        return slot;
    }
    const table = if (f.code.insts[f.pc].e != 0) site.key.fixed else null;
    if (table) |t| if (t.get(obj.shape)) |i| return &slots[i];
    for (site.entries) |entry| {
        if (entry.shape == 0) break;
        if (entry.key == key.bits and entry.shape == obj.shape) {
            if (table) |t| t.put(obj.shape, entry.offset / @sizeOf(V), if (f.vm.heap.budget == null) f.vm.a else null);
            return &slots[entry.offset / @sizeOf(V)];
        }
    }
    const index = obj.props.getIndex(key.bytes()) orelse return null;
    if (table) |t| t.put(obj.shape, index, if (f.vm.heap.budget == null) f.vm.a else null);
    site.record(f, key, obj.shape, @intCast(index * @sizeOf(V)));
    if (site.receiver_distance == 0 and slots[index].isObject()) site.receiver_distance = observeReceiver(f, obj, slots[index]);
    return &slots[index];
}

// A data descriptor on the receiver has no observable lookup. Its
// location stays valid across a value-only overwrite. Structural changes
// reset the revision, and the GC clears all weak slots before sweeping.
fn dictionaryKey(f: *rt.Frame, site: *bc.PropertyCache, obj: *Object, key: V, desc: *mem.Descriptor) void {
    if (site.runtime_key and !site.dictionary_key) return;
    if (obj.data != .ordinary or obj.realm != f.vm.realm or obj.array_flags.intrinsic_prototype or
        obj.valueOf().is(f.vm.realm.global) or obj.valueOf().is(f.vm.realm.bindings()) or
        key.ptr(val.String).header.kind == .literal or f.code.insts[f.pc].e != 0) return;
    const rev = f.vm.heap.revision(obj) orelse return;
    const slot = &f.vm.heap.dictionary_slots[(key.bits >> mem.key_shift) & (mem.DictionarySlot.count - 1)];
    slot.* = .{ .key = key.bits, .address = @intFromPtr(&desc.value), .read = rev, .write = if (desc.writable) rev else 0 };
    if (!site.dictionary_key) {
        site.dictionary_key = true;
        site.runtime_key = true;
        if (f.optimized) f.code.tiering.invalidated = true;
    }
}

fn simpleRead(f: *rt.Frame, site: *bc.PropertyCache, first: *Object, name_value: V, receiver: V) Error!?V {
    const vm = f.vm;
    const key = name_value.bytes();
    if (key.len != 0 and (std.ascii.isDigit(key[0]) or key[0] >= 0xfe)) return null;
    const literal = name_value.ptr(val.String).header.kind == .literal;
    var obj = first;
    for (0..paths.limit + 1) |depth| {
        if (objects.restricted(vm, obj.valueOf())) return null;
        switch (obj.data) {
            .array => if (std.mem.eql(u8, key, "length")) return V.int(obj.indexedLength()),
            .ordinary, .map, .set, .weak_map, .weak_set, .regexp, .date, .native, .error_object, .iterator => {},
            .function => if (std.mem.eql(u8, key, "caller") or std.mem.eql(u8, key, "arguments")) return null,
            else => return null,
        }
        const props = &obj.props;
        const names = props.keys();
        // cached() already searched a compact receiver for literal keys.
        if (names.len != 0 and !(depth == 0 and literal and obj.shape > shapes.array)) {
            const hint = site.dictionary_hint -% 1;
            const i: ?usize = if (hint < names.len and std.mem.eql(u8, key, names[hint])) hint else props.getIndex(key);
            if (i) |index| {
                if (index < std.math.maxInt(u32)) site.dictionary_hint = @intCast(index + 1);
                const slot = if (props.layout != null) &props.storage.slots[index] else if (props.callable()) |record| record.slot(index) else blk: {
                    if (obj.deferredArray()) return null;
                    const d = &props.storage.dict.?.values()[index];
                    if (d.metadata.bound_prefixes != 0) return null;
                    if (d.accessor) {
                        if (d.get.is(V.undef)) return V.undef;
                        return try objects.Access.frame.invoke(vm, first.valueOf(), d.get, receiver, &.{});
                    }
                    if (depth == 0 and !literal) dictionaryKey(f, site, first, name_value, d);
                    break :blk &d.value;
                };
                // Let objects.own initialize a deferred function prototype
                // before a property or method cache can retain its address.
                if (slot.is(V.empty)) return null;
                const cacheable = if (depth == 0) props.layout == null else depth == 1 and first.props.layout != null;
                // A fresh iterator has its own identity on every pass.
                // Reuse the descriptor index above for inherited methods.
                if (depth > 0 and literal and first.data != .iterator and
                    (!cacheable or (site.readPrototype().revision != 0 and
                        (site.readPrototype().revision != obj.header.revision or site.readPrototype().layout != @intFromPtr(first.props.layout)))))
                    paths.Cache.remember(vm, site, first, name_value, depth, slot);
                if (cacheable and literal and
                    obj.realm == vm.realm and !obj.valueOf().is(vm.realm.global))
                {
                    if (vm.heap.revision(obj)) |revision| if (site.ensureDetails(f)) |data| {
                        data.prototype = .{
                            .key = name_value.bits,
                            .layout = @intFromPtr(first.props.layout),
                            .address = @intFromPtr(slot),
                            .revision = revision,
                            .descriptor = obj.data == .ordinary and props.layout == null,
                        };
                    };
                }
                return slot.*;
            }
        }
        if (obj.proto.is(V.nil)) {
            if (literal) paths.Cache.remember(vm, site, first, name_value, depth, null);
            return V.undef;
        }
        if (!obj.proto.isObject()) return null;
        obj = Object.from(obj.proto);
    }
    return null;
}

/// Symbols use descriptor storage. A matching revision guarantees
/// both the descriptor's address and that it still owns the same symbol.
/// No generated instruction dereferences the weak key itself.
fn symbolRead(f: *rt.Frame, obj: *Object, key: V, site: *bc.PropertyCache) ?V {
    const vm = f.vm;
    if (obj.data != .ordinary or obj.realm != vm.realm or
        obj.valueOf().is(vm.realm.global) or obj.valueOf().is(vm.realm.bindings())) return null;
    const descriptor = obj.props.descriptorPtr(key.bytes()) orelse return null;
    if (descriptor.accessor or !descriptor.symbol.is(key)) return null;
    if (vm.heap.revision(obj)) |revision| if (site.ensureDetails(f)) |data| {
        data.prototype = .{
            .key = key.bits,
            .address = @intFromPtr(&descriptor.value),
            .revision = revision,
        };
    };
    return descriptor.value;
}

pub fn get(f: *rt.Frame, value: V, key: V, receiver: V, cache: ?*bc.PropertyCache) Error!V {
    const vm = f.vm;
    if (value.nullish() and vm.options.dialect.d8) return objects.nullAccess(vm, value, key, .get);
    if (key.isNumber()) {
        const index: u32 = @intFromFloat(key.asNum());
        if (receiver.is(value)) {
            if (f.optimized and value.isObject()) {
                const obj = Object.from(value);
                if (obj.data == .array) {
                    if (@import("jit_indexed.zig").read(f, obj, index)) |result| return result;
                }
            }
            return vm.getIndexFrom(.frame, value, index);
        }
    } else if (value.isObject()) {
        if (cache) |site| {
            const obj = Object.from(value);
            if (obj.data == .api_object and receiver.is(value)) {
                if (try @import("fast_api.zig").attribute(f, obj, key, null)) |result| return result;
            }
            if (obj.data == .intl and receiver.is(value) and obj.data.intl.kind == .Collator and
                !obj.data.intl.bound.is(V.undef) and obj.props.count() == 0 and obj.proto.is(vm.proto(.collator)) and
                vm.realm.collator_revision != 0 and Object.from(obj.proto).header.revision == vm.realm.collator_revision and
                key.isString() and std.mem.eql(u8, key.bytes(), "compare") and !vm.callLimitReached())
            {
                // The original getter returns the same bound function on
                // every read. Keep the getter's fuel and interrupt point.
                try vm.tick();
                return obj.data.intl.bound;
            }
            if (key.tag() == .symbol) {
                if (key.is(vm.sym(.iterator)) and @import("iterator.zig").standardArray(vm, value)) return vm.realm.array_values;
                if (symbolRead(f, obj, key, site)) |result| return result;
            }
            if (site.paths) |cache_paths| if (cache_paths.read(vm, obj, key)) |result| return result;
            if (obj.shape == shapes.array and key.isString() and @import("text.zig").eq(key.bytes(), "length")) {
                if (key.ptr(val.String).header.kind == .literal) site.record(f, key, shapes.array, 0);
                return V.int(obj.indexedLength());
            }
        }
        if (cached(f, cache, Object.from(value), key)) |slot| return slot.*;
        if (cache) |site| if (key.isString()) {
            if (try simpleRead(f, site, Object.from(value), key, receiver)) |v| return v;
        };
    } else if (value.isString() and key.isString() and std.mem.eql(u8, key.bytes(), "length")) {
        return V.int(value.ptr(val.String).length);
    }
    return objects.getFrom(.frame, vm, value, try name(vm, key), receiver);
}

pub fn prototypesClear(vm: *VM, obj: *const Object) bool {
    const array = vm.proto(.array);
    if (!obj.proto.is(array)) return false;
    if (vm.protectors.no_elements) return true;
    const base = vm.proto(.object);
    const a = Object.from(array);
    const o = Object.from(base);
    return a.proto.is(base) and o.proto.is(V.nil) and
        a.itemSlice().len == 0 and !a.array_flags.sparse_indices and !o.array_flags.sparse_indices;
}

// Overwriting an existing writable data property does not relocate its
// dictionary slot. Keep that slot live for readers of other keys on the
// same holder. A watch may depend on the value itself, so watched objects
// must go through the normal invalidation path.
fn overwrite(f: *rt.Frame, slot_hint: *u32, obj: *Object, key: V, input: V) ?*mem.Descriptor {
    const vm = f.vm;
    if (obj.data != .ordinary or obj.props.layout != null or obj.array_flags.watched or obj.realm != vm.realm or
        !key.isString() or obj.valueOf().is(vm.realm.global) or obj.valueOf().is(vm.realm.bindings())) return null;
    const name_bytes = key.bytes();
    if (objects.private(name_bytes)) return null;
    const names = obj.props.keys();
    const hint = slot_hint.* -% 1;
    const index = if (hint < names.len and std.mem.eql(u8, names[hint], name_bytes)) hint else obj.props.getIndex(name_bytes) orelse return null;
    if (obj.deferredArray()) return null;
    const slot = &obj.props.storage.dict.?.values()[index];
    if (slot.accessor or !slot.writable or !slot.symbol.is(V.undef)) return null;
    if (index < std.math.maxInt(u32)) slot_hint.* = @intCast(index + 1);
    obj.remember();
    // Updating an unrelated method keeps the address of this dictionary
    // slot stable. Only retire assumptions specific to the name written.
    if (obj.array_flags.intrinsic_prototype) @import("protectors.zig").property(obj, name_bytes);
    obj.observeField(index, input);
    slot.value = input;
    slot.metadata.changed = true;
    vm.stats.dictionary_writes += 1;
    return slot;
}

/// An inlined named store retains a slot number, never the address of a
/// descriptor or its owner. Relookup and all writable checks precede
/// publication. On a miss the original Set handles setters and strictness.
pub const InlineWrite = struct {
    const recovery = @import("jit_resume.zig");
    base: recovery.Source,
    input: recovery.Source,
    key: V,
    hint: u32,

    pub fn commit(f: *rt.Frame, plan: *InlineWrite, spills: [*]const V) callconv(.c) u64 {
        const value = plan.base.read(f, spills);
        if (!value.isObject()) return V.empty.bits;
        const obj = Object.from(value);
        if (obj.array_flags.intrinsic_prototype) return V.empty.bits;
        const input = plan.input.read(f, spills);
        _ = overwrite(f, &plan.hint, obj, plan.key, input) orelse return V.empty.bits;
        return value.bits;
    }
};

pub fn setArray(f: *rt.Frame, value: V, index: u32, input: V, strict: bool) Error!void {
    const vm = f.vm;
    const obj = Object.from(value);
    if (!obj.array_flags.frozen) {
        if (index < obj.itemSlice().len and !obj.itemSlice()[index].is(V.empty)) {
            @import("jit_indexed.zig").observeStore(f, obj);
            try obj.writableIndex(&vm.heap, index, input);
            obj.itemSlice()[index] = input;
            if (vm.options.dialect.native_syntax) obj.observeElement(input);
            return;
        }
        if (try @import("jit_indexed.zig").insert(f, obj, index, input)) return;
    }
    _ = try objects.setFrom(.frame, vm, value, try objects.indexString(vm, index), input, value, strict, V.undef);
}

pub fn set(f: *rt.Frame, value: V, key: V, input: V, receiver: V, strict: bool, cache: ?*bc.PropertyCache) Error!void {
    const vm = f.vm;
    if (value.nullish() and vm.options.dialect.d8) return objects.nullAccess(vm, value, key, .set);
    if (value.isObject() and value.is(receiver)) {
        const obj = Object.from(value);
        if (obj.data == .api_object and try @import("fast_api.zig").attribute(f, obj, key, input) != null) return;
        if (key.isNumber()) {
            const index: u32 = @intFromFloat(key.asNum());
            if (obj.data == .array) return setArray(f, value, index, input, strict);
            if (typed.isTyped(value) and !obj.data.view.backing().immutable) return typed.set(vm, obj.data.view.*, index, input);
        } else if (cache) |site| {
            if (site.paths) |cache_paths| if (try cache_paths.transition(vm, obj, key, input)) return;
            if (cached(f, site, obj, key)) |slot| {
                obj.remember();
                const offset = @intFromPtr(slot) - @intFromPtr(obj.props.storage.slots);
                obj.observeField(offset / @sizeOf(V), input);
                slot.* = input;
                return;
            }
            if (obj.props.layout == null) if (overwrite(f, &site.dictionary_hint, obj, key, input)) |slot| {
                if (key.ptr(val.String).header.kind != .literal) dictionaryKey(f, site, obj, key, slot);
                return;
            };
            if (try paths.Cache.install(vm, site, obj, key, input)) return;
        }
    }
    _ = try objects.setFrom(.frame, vm, value, try name(vm, key), input, receiver, strict, objects.keySymbol(key));
}

/// Primitive reads use a realm's intrinsic prototype, even after user code
/// replaces the global constructor. Only a literal, non-index key is eligible.
pub fn primitiveRead(f: *rt.Frame, ins: bc.Inst, value: V, key: V) ?V {
    const site = ins.cache() orelse return null;
    if (!key.isString() or ins.d != bc.none) return null;
    const bytes = key.bytes();
    const P = bc.PrimitiveCache;
    const kind: P.Type = switch (value.tag()) {
        .string => if (std.mem.eql(u8, bytes, "length")) .length else .string,
        .number => .number,
        .bigint => .bigint,
        .symbol => .symbol,
        .primitive => if (value.isBool()) .boolean else return null,
        else => return null,
    };
    if (kind == .length) {
        const previous = site.readPrimitive().kind;
        if (previous != .unseen and previous != .length) return null;
        if (f.optimized and previous == .unseen) f.code.tiering.invalidated = true;
        site.observed.length = true;
        return V.int(value.ptr(val.String).length);
    }
    if (site.observed.length or (bytes.len != 0 and (std.ascii.isDigit(bytes[0]) or bytes[0] >= 0xfe))) return null;
    const cache = site.readPrimitive();
    if (cache.kind != .unseen and cache.kind != kind) return null;
    const vm = f.vm;
    const proto = Object.from(vm.proto(P.proto(kind)));
    const parent = Object.from(vm.proto(.object));
    if (cache.revision != 0 and proto.header.revision == cache.revision and
        (cache.parent_revision == 0 or parent.header.revision == cache.parent_revision))
        return if (cache.address == 0) V.undef else @as(*V, @ptrFromInt(cache.address)).*;
    var slot = proto.props.valuePtr(bytes, false);
    var parent_revision: u32 = 0;
    if (slot == null) {
        // Accessors require the unboxed receiver. Custom chains and
        // foreign prototypes go through the full internal method.
        if (proto.props.contains(bytes) or !proto.proto.is(vm.proto(.object)) or !parent.proto.is(V.nil)) return null;
        slot = parent.props.valuePtr(bytes, false);
        if (slot == null and parent.props.contains(bytes)) return null;
        parent_revision = vm.heap.revision(parent) orelse return null;
    }
    const revision = vm.heap.revision(proto) orelse return null;
    const data = site.ensureDetails(f) orelse return if (slot) |v| v.* else V.undef;
    const record = &data.primitive;
    // Native sites retain a snapshot. Bound recompilations on scripts
    // that constantly mutate the prototype dictionaries.
    if (f.optimized and record.refreshes < 3) {
        record.refreshes += 1;
        f.code.tiering.invalidated = true;
    }
    record.kind = kind;
    record.address = @intFromPtr(slot);
    record.revision = revision;
    record.parent_revision = parent_revision;
    return if (slot) |s| s.* else V.undef;
}
