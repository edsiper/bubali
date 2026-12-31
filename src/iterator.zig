const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("value.zig").Value;
const mem = @import("heap.zig");
const Object = mem.Object;
const shapes = @import("shapes.zig");
const ops = @import("operations.zig");
const objects = @import("objects.zig");
const text = @import("text.zig");

pub const Result = struct { value: V = V.undef, done: bool = true };
pub const Kind = @FieldType(mem.Iterator, "kind");

pub fn install(vm: *VM) Error!void {
    const b = @import("builtins.zig");
    for ([_]struct { rt.Proto, mem.Name }{ .{ .array_iterator, "Array Iterator" }, .{ .string_iterator, "String Iterator" }, .{ .map_iterator, "Map Iterator" }, .{ .set_iterator, "Set Iterator" }, .{ .regexp_iterator, "RegExp String Iterator" } }) |info| {
        const proto = try vm.object(.iterator, .ordinary);
        vm.setProto(info[0], proto);
        try b.tagObject(vm, proto, info[1]);
        try vm.builtin(proto, "next", try b.native(vm, .iterator, "next", 0, proto));
    }
}

pub fn prototypeKind(kind: Kind) rt.Proto {
    return switch (kind) {
        .values, .keys, .entries => .array_iterator,
        .string => .string_iterator,
        .map_keys, .map_values, .map_entries => .map_iterator,
        .set_values, .set_entries => .set_iterator,
        .regexp => .regexp_iterator,
        .enumerate, .custom => .iterator,
    };
}

pub fn create(vm: *VM, target: V, kind: Kind) Error!V {
    switch (kind) {
        .map_keys, .map_values, .map_entries, .set_values, .set_entries => Object.from(target).collection().pin(vm.heap.collections),
        else => {},
    }
    return vm.heap.iteratorRecord(vm.proto(prototypeKind(kind)), .{ .target = target, .kind = kind }) catch |err| vm.allocationError(err);
}

pub inline fn standardArray(vm: *const VM, value: V) bool {
    if (!value.isObject() or !vm.protectors.array_iterator) return false;
    const obj = Object.from(value);
    return obj.data == .array and obj.realm == vm.realm and obj.proto.is(vm.proto(.array));
}

pub fn syncMethod(vm: *VM, value: V) Error!V {
    if (standardArray(vm, value)) return vm.realm.array_values;
    return vm.get(value, vm.sym(.iterator).bytes());
}

/// An ordinary receiver with no enumerable inherited names can take
/// its snapshot directly in descriptor order. Keep the usual iterator
/// and holders so a deletion can expose an inherited key on a later step.
pub fn plainEnumeration(vm: *VM, value: V) Error!?V {
    if (!value.isObject()) return null;
    const obj = Object.from(value);
    if (obj.data != .ordinary or obj.realm != vm.realm or value.is(vm.realm.global)) return null;
    const names = obj.props.keys();
    if (names.len > shapes.max_fields or obj.array_flags.sparse_indices) return null;
    const proto = obj.proto;
    if (!proto.is(V.nil)) {
        if (!proto.is(vm.proto(.object))) return null;
        const parent = Object.from(proto);
        if (parent.data != .ordinary or !parent.proto.is(V.nil)) return null;
        // Verify the holder independently of the receiver's layout.
        // Adding a key or changing a descriptor retires its revision.
        if (parent.header.revision == 0 or vm.heap.enumeration_parent != parent.header.revision) {
            for (0..parent.props.count()) |i| {
                const d = parent.props.at(i);
                if (d.enumerable and d.symbol.is(V.undef)) return null;
            }
            vm.heap.enumeration_parent = vm.heap.revision(parent) orelse 0;
        }
    }
    const keys = try enumerationKeys(vm, obj, names) orelse return null;
    // Keep the receiver and the shape at the start of enumeration.
    // Only the null-prototype case needs a separate list of holders.
    std.debug.assert(obj.props.layout == null or obj.shape != shapes.dictionary);
    const compact = !proto.is(V.nil) and obj.props.layout != null;
    if (compact) if (vm.heap.enumeration_record) |record| {
        const prior = record.data.iterator;
        if (prior.done and record.realm == vm.realm) {
            // Every collection drops the reference, so the record is
            // still young and these writes need no barrier.
            std.debug.assert(!record.header.old and record.header.storage == .record_keys);
            prior.* = .{ .target = keys, .kind = .enumerate, .next_method = value, .extra = V.int(obj.shape) };
            return record.valueOf();
        }
    };
    const iter = vm.heap.iteratorRecord(vm.proto(prototypeKind(.enumerate)), .{
        .target = keys,
        .kind = .enumerate,
        .next_method = if (proto.is(V.nil)) V.undef else value,
        .extra = if (obj.props.layout != null) V.int(obj.shape) else V.undef,
    }) catch |err| return vm.allocationError(err);
    if (proto.is(V.nil)) {
        try Object.from(iter).itemList().append(vm.heap.payloadAllocator(), value);
    } else if (compact) {
        // The cursor holds a compact receiver, its shape, and a fixed
        // list of its original own keys. It cannot escape to user code.
        Object.from(iter).header.storage = .record_keys;
        vm.heap.enumeration_record = Object.from(iter);
    }
    return iter;
}

inline fn enumerationKeys(vm: *VM, obj: *Object, names: []const mem.Name) Error!?V {
    const slot = &vm.heap.enumeration_keys[(obj.shape >> 1) % vm.heap.enumeration_keys.len];
    if (obj.props.layout != null and obj.shape != shapes.dictionary and slot.shape == obj.shape and Object.from(slot.keys).realm == vm.realm)
        return slot.keys;
    return slowKeys(vm, obj, names);
}

fn slowKeys(vm: *VM, obj: *Object, names: []const mem.Name) Error!?V {
    const slot = &vm.heap.enumeration_keys[(obj.shape >> 1) % vm.heap.enumeration_keys.len];
    // Numeric own names require sorting before string keys. A dictionary
    // can have symbols and non-enumerable properties interleaved with them.
    for (names) |name| if (objects.arrayIndex(name) != null) return null;
    var keys: [shapes.max_fields]V = undefined;
    var len: usize = 0;
    for (names, 0..) |name, i| {
        if (obj.props.layout == null) {
            const desc = obj.props.at(i);
            if (!desc.enumerable or !desc.symbol.is(V.undef)) continue;
        }
        keys[len] = try vm.str(name);
        len += 1;
    }
    const array = try vm.array(keys[0..len]);
    if (obj.props.layout != null) slot.* = .{ .shape = obj.shape, .keys = array };
    return array;
}

/// Reconstruct the original holder path, even if JS has changed the
/// receiver's prototype since the enumeration began.
pub fn enumerationHolders(record: *const Object, pair: *[2]V) []const V {
    const iter = record.data.iterator;
    std.debug.assert(iter.kind == .enumerate);
    if (iter.next_method.is(V.undef)) return record.itemSlice();
    pair.* = .{ iter.next_method, record.realm.?.proto(.object) };
    return pair;
}

/// An unchanged compact layout proves every pending key still names an
/// enumerable own property. On a miss retain the original index.
inline fn plainStep(record: *Object) ?Result {
    const iter = record.data.iterator;
    if (iter.kind != .enumerate or !iter.extra.isNumber()) return null;
    if (iter.done) return .{};
    const keys = Object.from(iter.target).itemSlice();
    if (iter.index == keys.len) {
        iter.done = true;
        return .{};
    }
    const holder = Object.from(if (iter.next_method.is(V.undef)) record.itemSlice()[0] else iter.next_method);
    if (!iter.extra.is(V.int(holder.shape))) return null;
    const key = keys[iter.index];
    iter.index += 1;
    return .{ .value = key, .done = false };
}

/// The hidden iterator is a normal traced value. On a miss the cursor
/// still identifies the first unvisited key, so recovery can run the
/// same bytecode once with the original receiver and prototype path.
pub const Enumeration = struct {
    input: @import("jit_resume.zig").Source,

    pub fn start(f: *rt.Frame, plan: *const Enumeration, spills: [*]const V) callconv(.c) u64 {
        const vm = f.vm;
        if (vm.needsCollection()) return V.empty.bits;
        const receiver = plan.input.read(f, spills);
        if (!receiver.isObject() or Object.from(receiver).props.layout == null) return V.empty.bits;
        const output = plainEnumeration(vm, receiver) catch |err| {
            f.failure = err;
            return V.empty.bits;
        } orelse return V.empty.bits;
        f.needs_poll = true;
        return output.bits;
    }

    pub fn step(f: *rt.Frame, plan: *const Enumeration, spills: [*]const V) callconv(.c) u64 {
        const value = plan.input.read(f, spills);
        if (!value.isObject() or Object.from(value).data != .iterator) return V.empty.bits;
        const output = plainStep(Object.from(value)) orelse return V.empty.bits;
        return output.value.bits;
    }
};

pub fn from(vm: *VM, value: V, enumerate: bool) Error!V {
    if (enumerate) {
        // Snapshot names and the prototype path, including proxies. The
        // descriptor is checked at visitation so deletion is observable.
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var chain: std.AutoHashMapUnmanaged(V, void) = .empty;
        var keys: std.ArrayList(V) = .empty;
        const iter = try create(vm, V.undef, .enumerate);
        const record = Object.from(iter);
        var current = value;
        while (!current.nullish()) : (current = try objects.getPrototype(vm, current)) {
            if ((try chain.getOrPut(vm.temp(), current)).found_existing) return vm.rangeError("Cyclic prototype chain");
            try record.itemList().append(vm.heap.payloadAllocator(), current);
            for (try objects.keys(vm, current, false, .strings)) |key| {
                if ((try seen.getOrPut(vm.temp(), key.bytes())).found_existing) continue;
                if (!current.isObject() or Object.from(current).data != .proxy) {
                    const own = (try objects.own(vm, current, key.bytes())) orelse continue;
                    if (!own.enumerable) continue;
                }
                try keys.append(vm.temp(), key);
            }
        }
        record.data.iterator.target = try vm.array(keys.items);
        return iter;
    }
    const method = try syncMethod(vm, value);
    return fromMethod(vm, value, method);
}

pub fn fromMethod(vm: *VM, value: V, method: V) Error!V {
    if (!ops.callable(method)) return vm.typeError("Value is not iterable");
    return fromResult(vm, try vm.call(method, value, &.{}));
}

pub fn fromResult(vm: *VM, iter: V) Error!V {
    if (!iter.isObject()) return vm.typeError("Result of the Symbol.iterator method is not an object");
    // Iterator records capture next once. Even when the method itself
    // is unchanged a replaced prototype or foreign realm needs Get.
    const obj = Object.from(iter);
    if (obj.data == .iterator and obj.realm == vm.realm) {
        const proto = prototypeKind(obj.data.iterator.kind);
        const original = switch (proto) {
            .array_iterator => vm.protectors.array_iterator,
            .map_iterator => vm.protectors.map_iterator,
            .set_iterator => vm.protectors.set_iterator,
            .string_iterator => vm.protectors.string_iterator,
            else => false,
        };
        if (original and obj.proto.is(vm.proto(proto))) return iter;
    }
    const next_method = try vm.get(iter, "next");
    if (Object.from(iter).data == .iterator and next_method.isObject() and Object.from(next_method).data == .native) {
        const n = Object.from(next_method).data.native;
        if (n.family == .iterator and text.eq(n.name, "next") and n.data.is(vm.proto(prototypeKind(Object.from(iter).data.iterator.kind)))) return iter;
    }
    const wrapped = try create(vm, iter, .custom);
    Object.from(wrapped).data.iterator.next_method = next_method;
    return wrapped;
}

pub fn result(vm: *VM, r: Result) Error!V {
    // Share only the ordered layout. Every step, including a repeated
    // terminal step, needs its own mutable pair of properties.
    const fields = [_]V{ r.value, V.boolean(r.done) };
    return vm.heap.createRecord(vm.proto(.object), &vm.realm.iterator_result, &fields, .constructor, 0) catch |err| return vm.allocationError(err);
}

// A populated dense slot needs no prototype walk. Leave the cursor
// untouched on a hole, a proxy or any other potentially observable read.
// The receiver and length are live even for a repeatedly bound method.
pub fn denseStep(value: V) ?Result {
    if (!value.isObject() or Object.from(value).data != .iterator) return null;
    const it = Object.from(value).data.iterator;
    if (it.kind != .values) return null;
    if (it.done) return .{};
    if (!it.target.isObject() or Object.from(it.target).data != .array) return null;
    const array = Object.from(it.target);
    const i = it.index;
    if (i >= array.indexedLength()) {
        it.done = true;
        return .{};
    }
    const items = array.itemSlice();
    if (i >= items.len or items[i].is(V.empty)) return null;
    it.index = i + 1;
    return .{ .value = items[i], .done = false };
}

pub fn fromAsync(vm: *VM, value: V) Error!V {
    const method = try vm.get(value, vm.sym(.asyncIterator).bytes());
    if (method.nullish()) {
        const sync = try syncMethod(vm, value);
        if (!ops.callable(sync)) {
            const label = if (value.isObject() and Object.from(value).data == .ordinary and Object.from(value).props.count() == 0) "{}" else try vm.describe(value);
            return vm.typeError(try std.mem.concat(vm.temp(), u8, &.{ label, " is not async iterable" }));
        }
        return fromMethod(vm, value, sync);
    }
    const wrapped = try fromMethod(vm, value, method);
    Object.from(wrapped).data.iterator.async_iter = true;
    return wrapped;
}

fn syncContinuation(vm: *VM, record: V, step: Result, close_on_rejection: bool) Error!V {
    const promises = @import("promises.zig");
    const b = @import("builtins.zig");
    const wrapped = promises.wrap(vm, step.value, false) catch |err| {
        if (err != error.Exception) return err;
        const reason = promises.takeException(vm);
        if (!step.done and close_on_rejection) close(vm, record) catch {};
        return promises.wrap(vm, reason, true);
    };
    const output = try promises.pending(vm);
    const callback = try b.native(vm, .promise_handler, "iteratorResult", 1, V.boolean(step.done));
    const reject = if (!step.done and close_on_rejection) try b.native(vm, .promise_handler, "rejectIterator", 1, record) else V.undef;
    try promises.then(vm, wrapped, callback, reject, output);
    return output;
}

pub fn nextAsync(vm: *VM, value: V) Error!V {
    const iter = Object.from(value).data.iterator;
    if (iter.async_iter and iter.kind == .custom) return vm.call(iter.next_method, iter.target, &.{});
    if (iter.async_iter) return result(vm, try advance(vm, value, true));
    const promises = @import("promises.zig");
    const step = advance(vm, value, true) catch |err| {
        if (err != error.Exception) return err;
        return promises.wrap(vm, promises.takeException(vm), true);
    };
    return syncContinuation(vm, value, step, true);
}

// Unlike for-of, yield* forwards a single argument (even undefined) and
// must be able to pass through the delegate's exact iterator result object.
pub fn delegateRecord(vm: *VM, source: V, async_kind: bool) Error!V {
    var method = if (async_kind) try vm.get(source, vm.sym(.asyncIterator).bytes()) else V.undef;
    const async_iter = !method.nullish();
    if (!async_iter) method = try syncMethod(vm, source);
    const target = try vm.call(method, source, &.{});
    const record = try @import("iterator_helpers.zig").direct(vm, target);
    Object.from(record).data.iterator.async_iter = async_iter;
    return record;
}

/// The implicit for-await adapter can stay hidden. A shell can expose a
/// first-class adapter, with a shared prototype and a captured next method.
pub fn asyncFromSync(vm: *VM, target: V) Error!V {
    if (!target.isObject()) return vm.typeError("Iterator must be an object");
    const method = try vm.get(target, "next");
    if (!vm.proto(.async_from_sync).isObject()) {
        const b = @import("builtins.zig");
        const proto = try vm.object(.async_iterator, .ordinary);
        try b.methods(vm, proto, .async_from_sync, &.{ .{ "next", 1 }, .{ "return", 1 }, .{ "throw", 1 } });
        try b.tagObject(vm, proto, "Async-from-Sync Iterator");
        vm.setProto(.async_from_sync, proto);
    }
    return vm.object(.async_from_sync, .{ .iterator = .{
        .target = target,
        .next_method = method,
        .kind = .custom,
        .sync_adapter = true,
    } });
}

fn adapterStep(vm: *VM, self: V, name: mem.Name, args: []const V) Error!V {
    if (!self.isObject() or Object.from(self).data != .iterator or !Object.from(self).data.iterator.sync_adapter)
        return vm.typeError("Invalid async-from-sync iterator receiver");
    const command = if (text.eq(name, "return")) V.yes else if (text.eq(name, "throw")) V.no else V.undef;
    return stepDelegate(vm, self, args[0..@min(1, args.len)], command, true);
}

pub fn invokeAdapter(vm: *VM, self: V, name: mem.Name, args: []const V) Error!V {
    return adapterStep(vm, self, name, args) catch |err| {
        if (err != error.Exception) return err;
        const promises = @import("promises.zig");
        return promises.wrap(vm, promises.takeException(vm), true);
    };
}

fn stepDelegate(vm: *VM, record: V, args: []const V, command: V, async_kind: bool) Error!V {
    const sent = if (args.len != 0) args[0] else V.undef;
    const it = Object.from(record).data.iterator;
    const target = it.target;
    const returning = command.is(V.yes);
    const throwing = command.is(V.no);
    const method = if (returning) try vm.get(target, "return") else if (throwing) try vm.get(target, "throw") else it.next_method;
    if (method.nullish() and returning) {
        if (it.sync_adapter) return @import("promises.zig").wrap(vm, try result(vm, .{ .value = sent }), false);
        if (async_kind and it.async_iter) return syncContinuation(vm, record, .{ .value = sent }, false);
        return result(vm, .{ .value = sent });
    }
    if (method.nullish() and throwing) {
        if (async_kind and it.async_iter) {
            const promises = @import("promises.zig");
            const close_result = try closeAsync(vm, record);
            if (!close_result.is(V.undef)) {
                const output = try promises.pending(vm);
                const reject = try @import("builtins.zig").native(vm, .promise_handler, "missingThrow", 1, V.undef);
                try promises.then(vm, try promises.wrap(vm, close_result, false), reject, V.undef, output);
                return output;
            }
        } else try close(vm, record);
        return vm.typeError("Delegate iterator has no throw method");
    }
    const raw = try vm.call(method, target, args);
    if (!async_kind or it.async_iter) return raw;
    const step = try unpack(vm, it, raw, true);
    return syncContinuation(vm, record, step, !returning);
}

pub fn delegate(vm: *VM, record: V, sent: V, command: V, async_kind: bool) Error!V {
    return stepDelegate(vm, record, &.{sent}, command, async_kind) catch |err| {
        if (err != error.Exception or !async_kind or Object.from(record).data.iterator.async_iter) return err;
        const promises = @import("promises.zig");
        return promises.wrap(vm, promises.takeException(vm), true);
    };
}

pub fn unpack(vm: *VM, iter: *mem.Iterator, step: V, read_done: bool) Error!Result {
    if (!step.isObject()) {
        const value = if (step.tag() == .symbol) try ops.symbolString(vm, step) else try vm.string(step);
        return vm.typeError(try std.mem.concat(vm.temp(), u8, &.{ "Iterator result ", value, " is not an object" }));
    }
    iter.done = ops.truthy(try vm.get(step, "done"));
    return .{ .value = if (!iter.done or read_done) try vm.get(step, "value") else V.undef, .done = iter.done };
}

pub fn next(vm: *VM, value: V) Error!Result {
    return advance(vm, value, false);
}

// A plain snapshot filtered out non-enumerable keys when it opened.
// d8 rechecks existence for these names, including on a new prototype.
// Exotic snapshots (especially proxies) can contain unfiltered names.
fn ordinarySnapshot(holders: []const V) bool {
    for (holders) |v| if (!v.isObject() or Object.from(v).data != .ordinary) return false;
    return true;
}

// Neither fast path can call JS. A miss must leave the cursor intact
// for the descriptor lookup, indexed getter or user-supplied next method.
pub inline fn advance(vm: *VM, value: V, read_done: bool) Error!Result {
    return advanceFrom(.native, vm, value, read_done);
}

pub inline fn advanceFrom(access: objects.Access, vm: *VM, value: V, read_done: bool) Error!Result {
    if (value.isObject() and Object.from(value).data == .iterator) {
        if (plainStep(Object.from(value))) |step| return step;
        if (denseStep(value)) |step| return step;
    }
    return slowAdvance(access, vm, value, read_done);
}

// The built-in synchronous generator adapter keeps all live values in
// its suspension. Other native methods can have untraced local state.
fn rootedNext(vm: *VM, method: V, target: V) bool {
    if (vm.canRootCallback(method)) return true;
    if (vm.gc_block != 1 or vm.wasm_run != null or vm.running_finalizer or
        !method.isObject() or !target.isObject()) return false;
    const fn_obj = Object.from(method);
    const obj = Object.from(target);
    return fn_obj.realm == vm.realm and obj.realm == vm.realm and
        fn_obj.data == .native and fn_obj.data.native.family == .generator and
        !fn_obj.data.native.data.is(V.yes) and obj.data == .generator and !obj.data.generator.async_fn;
}

fn slowAdvance(access: objects.Access, vm: *VM, value: V, read_done: bool) Error!Result {
    if (!value.isObject() or Object.from(value).data != .iterator) return vm.typeError("Invalid iterator receiver");
    const iter = Object.from(value).data.iterator;
    if (iter.done) return .{};
    errdefer if (iter.kind == .custom) {
        iter.done = true;
    };
    const target = iter.target;
    const i = iter.index;
    switch (iter.kind) {
        .regexp => return @import("regexp.zig").nextMatch(vm, iter),
        .custom => {
            const step = if (access == .frame and rootedNext(vm, iter.next_method, target))
                try vm.callRooted(value, iter.next_method, target, &.{}, V.undef)
            else
                try vm.call(iter.next_method, target, &.{});
            return unpack(vm, iter, step, read_done);
        },
        .string => {
            const bytes = target.bytes();
            if (i < bytes.len) {
                _ = text.codePoint(bytes, &iter.index);
                return .{ .value = try vm.str(bytes[i..iter.index]), .done = false };
            }
        },
        .enumerate => {
            const keys = Object.from(target).itemSlice();
            while (iter.index < keys.len) {
                const key = keys[iter.index];
                iter.index += 1;
                var pair: [2]V = undefined;
                const holders = enumerationHolders(Object.from(value), &pair);
                if (vm.options.dialect.d8) {
                    // d8 checks the current prototype path for each
                    // candidate. Deleting a pending key may expose a new
                    // inherited property or trigger a deferred namespace.
                    var holder = holders[0];
                    var proxies: std.AutoHashMapUnmanaged(V, void) = .empty;
                    while (!holder.nullish()) : (holder = try objects.getPrototype(vm, holder)) {
                        if (try objects.own(vm, holder, key.bytes())) |desc| {
                            if (desc.enumerable or (holder.isObject() and Object.from(holder).data == .ordinary and ordinarySnapshot(holders)))
                                return .{ .value = key, .done = false };
                            break;
                        }
                        if (holder.isObject() and Object.from(holder).data == .proxy and
                            (try proxies.getOrPut(vm.temp(), holder)).found_existing) return vm.rangeError("Cyclic prototype chain");
                    }
                } else for (holders) |holder| {
                    const desc = (try objects.own(vm, holder, key.bytes())) orelse continue;
                    if (desc.enumerable) return .{ .value = key, .done = false };
                    break;
                }
            }
        },
        .values, .keys, .entries => {
            const typed = @import("typed_arrays.zig");

            const size = if (typed.isTyped(target)) blk: {
                const view = Object.from(target).data.view.*;
                const bytes = view.byteLength() orelse return vm.typeError("Cannot perform Array Iterator.prototype.next on a detached or out-of-bounds ArrayBuffer");
                break :blk bytes / view.kind.size();
            } else try ops.length(vm, try vm.get(target, "length"));
            if (i < size) {
                iter.index = i + 1;
                const val = switch (iter.kind) {
                    .keys => V.int(i),
                    .values => try vm.getIndexFrom(access, target, i),
                    else => try vm.array(&.{ V.int(i), try vm.getIndexFrom(access, target, i) }),
                };
                return .{ .value = val, .done = false };
            }
        },
        else => {
            const items = Object.from(target).itemSlice();
            while (iter.index + 1 < items.len) {
                const key = items[iter.index];
                const val = items[iter.index + 1];
                iter.index += 2;
                if (key.is(V.empty)) continue;
                return .{ .done = false, .value = switch (iter.kind) {
                    .map_keys, .set_values => key,
                    .map_values => val,
                    .map_entries => try vm.array(&.{ key, val }),
                    .set_entries => try vm.array(&.{ key, key }),
                    else => unreachable,
                } };
            }
        },
    }
    iter.done = true;
    return .{};
}

/// IteratorClose with a throw completion preserves the original exception
/// even if the return getter, the call or result validation also fails.
pub fn closeAbrupt(vm: *VM, value: V) void {
    const pending = vm.exception;
    const diag = vm.diagnostic;
    const filename = vm.filename;
    close(vm, value) catch {};
    vm.exception = pending;
    vm.diagnostic = diag;
    vm.filename = filename;
}

pub fn close(vm: *VM, value: V) Error!void {
    const it = Object.from(value).data.iterator;
    // Calls on an exposed adapter are independent. A delayed rejection
    // still closes the underlying iterator after a later call reached done.
    if (it.done and !it.sync_adapter) return;
    // Only the hidden record becomes done. A built-in iterator may be
    // passed in by its owner and must still be usable after IteratorClose.
    if (it.kind == .custom) it.done = true;
    const target = if (it.kind == .custom) it.target else value;
    const method = try vm.get(target, "return");
    if (!method.nullish() and !(try vm.call(method, target, &.{})).isObject()) return vm.typeError("Invalid iterator return value");
}

pub fn closeAsync(vm: *VM, value: V) Error!V {
    const it = Object.from(value).data.iterator;
    if (it.done) return V.undef;
    if (it.kind == .custom) it.done = true;
    const target = if (it.kind == .custom) it.target else value;
    const method = try vm.get(target, "return");
    const promises = @import("promises.zig");
    if (method.nullish()) return if (it.async_iter) V.undef else promises.wrap(vm, try result(vm, .{}), false);
    const returned = try vm.call(method, target, &.{});
    if (it.async_iter) return if (returned.isObject()) returned else promises.wrap(vm, returned, false);
    const step = try unpack(vm, it, returned, true);
    const wrapped = try promises.wrap(vm, step.value, false);
    const output = try promises.pending(vm);
    const callback = try @import("builtins.zig").native(vm, .promise_handler, "iteratorResult", 1, V.boolean(step.done));
    try promises.then(vm, wrapped, callback, V.undef, output);
    return output;
}

pub fn appendAll(vm: *VM, dst: V, source: V) Error!void {
    return appendIterator(vm, dst, try from(vm, source, false));
}

pub fn appendIterator(vm: *VM, dst: V, iter: V) Error!void {
    while (true) {
        const r = try next(vm, iter);
        if (r.done) return;
        try vm.tick();
        try Object.from(dst).append(&vm.heap, r.value);
    }
}
