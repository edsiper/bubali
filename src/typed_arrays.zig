//! Integer-indexed exotic objects. Access goes through View, never through
//! an allocator-owned raw pointer held across calls to JavaScript.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const mem = @import("heap.zig");
const Name = mem.Name;
const Object = mem.Object;
const View = mem.View;
const Element = mem.Element;
const V = @import("value.zig").Value;
const text = @import("text.zig");
const eq = text.eq;
const ops = @import("operations.zig");
const objects = @import("objects.zig");
const iterator = @import("iterator.zig");
const b = @import("builtins.zig");
const arg = b.arg;
const buffers = @import("buffers.zig");
const shared = @import("shared.zig");
const arrays = @import("arrays.zig");
const order = @import("builtin").cpu.arch.endian();
const types = [_]Name{ "Int8Array", "Uint8Array", "Uint8ClampedArray", "Int16Array", "Uint16Array", "Int32Array", "Uint32Array", "Float16Array", "Float32Array", "Float64Array", "BigInt64Array", "BigUint64Array" };

pub fn typeName(kind: Element) Name {
    return types[@backingInt(kind)];
}

pub fn invalidLength(vm: *VM, value: V) Error {
    const description = vm.describe(value) catch |err| return err;
    const message = std.mem.concat(vm.temp(), u8, &.{ "Invalid typed array length: ", description }) catch return error.OutOfMemory;
    return vm.rangeError(message);
}

pub fn lengthIndex(vm: *VM, value: V) Error!usize {
    const n = ops.integer(try vm.number(value));
    if (n < 0 or n > 9007199254740991.0 or n >= @as(f64, @floatFromInt(std.math.maxInt(usize)))) return invalidLength(vm, value);
    return @intFromFloat(n);
}

fn incompatibleReceiver(vm: *VM, name: Name, receiver: V) Error {
    const getter = std.mem.startsWith(u8, name, "get ");
    if (!getter and !eq(name, "at") and !eq(name, "join") and !eq(name, "slice") and !eq(name, "sort") and
        !eq(name, "subarray") and !eq(name, "toReversed") and !eq(name, "toSorted") and !eq(name, "toLocaleString"))
        return vm.typeError("this is not a typed array.");
    const prefix = if (getter)
        (if (eq(name, "get buffer")) "Method get %TypedArray%.prototype." else "Method get TypedArray.prototype.")
    else
        "Method %TypedArray%.prototype.";
    const preview = vm.describe(receiver) catch |err| return err;
    const message = std.mem.concat(vm.temp(), u8, &.{ prefix, if (getter) name[4..] else name, " called on incompatible receiver ", preview }) catch return error.OutOfMemory;
    return vm.typeError(message);
}

pub fn install(vm: *VM) Error!void {
    const proto = try vm.object(.object, .ordinary);
    vm.setProto(.typed_array, proto);
    const abstract = try buffers.ctor(vm, proto, .typed_ctor, "TypedArray", 0, V.undef);
    try buffers.species(vm, abstract);
    try b.methods(vm, abstract, .typed_static, &.{ .{ "from", 1 }, .{ "of", 0 } });
    // The shared prototype's insertion order is observable through
    // Object.getOwnPropertyNames. Keep its accessors ahead of the methods.
    inline for (.{ "buffer", "byteLength", "byteOffset", "length" }) |key|
        try buffers.getter(vm, proto, key, .typed_array, "get " ++ key, V.undef);
    try b.methods(vm, proto, .typed_array, &.{
        .{ "entries", 0 }, .{ "keys", 0 },     .{ "values", 0 },      .{ "at", 1 },        .{ "copyWithin", 2 },  .{ "every", 1 },
        .{ "fill", 1 },    .{ "filter", 1 },   .{ "find", 1 },        .{ "findIndex", 1 }, .{ "findLast", 1 },    .{ "findLastIndex", 1 },
        .{ "forEach", 1 }, .{ "includes", 1 }, .{ "indexOf", 1 },     .{ "join", 1 },      .{ "lastIndexOf", 1 }, .{ "map", 1 },
        .{ "reverse", 0 }, .{ "reduce", 1 },   .{ "reduceRight", 1 }, .{ "set", 1 },       .{ "slice", 2 },       .{ "some", 1 },
        .{ "sort", 1 },    .{ "subarray", 2 }, .{ "toReversed", 0 },  .{ "toSorted", 1 },  .{ "with", 2 },        .{ "toLocaleString", 0 },
    });
    try vm.builtin(proto, "toString", try vm.get(vm.proto(.array), "toString"));
    const tag = vm.sym(.toStringTag);
    try Object.from(proto).put(vm.a, tag.bytes(), .{
        .symbol = tag,
        .accessor = true,
        .enumerable = false,
        .writable = false,
        .get = try b.native(vm, .typed_array, "get [Symbol.toStringTag]", 0, V.undef),
    });
    try b.symbolMethod(vm, proto, .iterator, try vm.get(proto, "values"));
    for (types, 0..) |name, i| {
        const kind: Element = @fromBackingInt(@as(u8, @intCast(i)));
        const per = try vm.object(.typed_array, .ordinary);
        const ctor = try buffers.ctor(vm, per, .typed_ctor, name, 3, V.int(i));
        Object.from(ctor).replacePrototype(abstract);
        vm.realm.typed_protos[i] = per;
        vm.realm.typed_ctors[i] = ctor;
        try Object.from(ctor).put(vm.a, "BYTES_PER_ELEMENT", .constant(V.int(kind.size())));
        try Object.from(per).put(vm.a, "BYTES_PER_ELEMENT", .constant(V.int(kind.size())));
        try vm.builtin(vm.realm.global, name, ctor);
    }
    const byte_ctor = vm.realm.typed_ctors[@backingInt(Element.uint8)];
    const byte_proto = vm.realm.typed_protos[@backingInt(Element.uint8)];
    try b.methods(vm, byte_ctor, .typed_static, &.{ .{ "fromBase64", 1 }, .{ "fromHex", 1 } });
    try b.methods(vm, byte_proto, .typed_array, &.{ .{ "toBase64", 0 }, .{ "setFromBase64", 1 }, .{ "toHex", 0 }, .{ "setFromHex", 1 } });
    // Remember the accessor chain only after installing every method.
    // New descriptors, deletions and changes of prototype clear these IDs.
    vm.realm.typed_ctor_revision = vm.heap.revision(Object.from(abstract)) orelse 0;
    vm.realm.typed_shared_revision = vm.heap.revision(Object.from(proto)) orelse 0;
    for (vm.realm.typed_protos, 0..) |concrete, index| {
        if (concrete.isObject()) vm.realm.typed_revisions[index] = vm.heap.revision(Object.from(concrete)) orelse 0;
    }
    const atom = try vm.object(.object, .ordinary);
    try vm.builtin(vm.realm.global, "Atomics", atom);
    try b.tagObject(vm, atom, "Atomics");
    try b.methods(vm, atom, .atomics, &.{
        .{ "add", 3 },  .{ "and", 3 },    .{ "compareExchange", 4 }, .{ "exchange", 3 }, .{ "isLockFree", 1 },
        .{ "load", 2 }, .{ "notify", 3 }, .{ "or", 3 },              .{ "pause", 0 },    .{ "store", 3 },
        .{ "sub", 3 },  .{ "wait", 4 },   .{ "waitAsync", 4 },       .{ "xor", 3 },
    });
}

pub fn isTyped(v: V) bool {
    return buffers.isView(v) and Object.from(v).data.view.kind != .data;
}

/// null denotes an ordinary property. Invalid canonical numeric keys
/// shadow the prototype even when the view has no such element.
pub fn numericIndex(v: V, key: Name) ?usize {
    if (!isTyped(v) or key.len == 0) return null;
    const invalid = std.math.maxInt(usize);
    if (objects.arrayIndex(key)) |i| return i;
    if (eq(key, "-0")) return invalid;
    switch (key[0]) {
        '0'...'9', '-', 'I', 'N' => {},
        else => return null,
    }
    var buf: [64]u8 = undefined;
    return if (eq(key, text.number(&buf, text.parseNumber(key)))) invalid else null;
}

pub fn validate(vm: *VM, value: V) Error!View {
    return validateFor(vm, value, "");
}

fn validateFor(vm: *VM, value: V, name: Name) Error!View {
    if (!isTyped(value)) return vm.typeError("Expected a typed array");
    const view = Object.from(value).data.view.*;
    if (view.byteLength() != null) return view;
    if (!vm.options.dialect.d8 or name.len == 0) return vm.typeError("Invalid typed array bounds");
    const operation = if (eq(name, "findLastIndex")) "findIndexLast" else name;
    const message = if (eq(name, "keys") or eq(name, "reduce")) " on a detached ArrayBuffer" else " on a detached or out-of-bounds ArrayBuffer";
    return @import("diagnostics.zig").typeError(vm, &.{ "Cannot perform ", if (eq(name, "Construct")) "" else "%TypedArray%.prototype.", operation, message });
}

fn address(view: View, i: usize) []u8 {
    const width = view.kind.size();
    const start = view.offset + width * i;
    return view.backing().bytes[start..][0..width];
}

fn bitsAt(view: View, i: usize) u64 {
    const width = view.kind.size();
    const bytes = address(view, i);
    return if (view.backing().shared) shared.read(bytes, width, false) else buffers.load(bytes, width, order);
}

pub fn get(vm: *VM, view: View, i: usize) Error!V {
    if (i >= view.length()) return V.undef;
    return buffers.decode(vm, view.kind, bitsAt(view, i));
}

fn store(view: View, i: usize, bits: u64) void {
    if (i >= view.length()) return;
    if (view.backing().shared) return shared.write(address(view, i), view.kind.size(), bits);
    buffers.store(address(view, i), view.kind.size(), order, bits);
}

pub fn set(vm: *VM, view: View, i: usize, value: V) Error!void {
    store(view, i, try buffers.encode(vm, view.kind, value));
}

pub fn allocate(vm: *VM, kind: Element, length: usize, proto: V) Error!V {
    if (length > @import("byte_storage.zig").limit / kind.size()) return invalidLength(vm, V.int(length));
    const size = length * kind.size();
    const buf = try buffers.alloc(vm, size, null, false);
    return vm.heap.object(proto, .{ .view = .{ .buffer = buf, .kind = kind, .offset = 0, .fixed = size } });
}

fn create(vm: *VM, ctor: V, args: []const V) Error!V {
    const result = try vm.construct(ctor, args, ctor);
    const view = try validate(vm, result);
    if (args.len == 1 and view.backing().immutable) return vm.typeError("Immutable result");
    if (args.len == 1 and args[0].isNumber() and @as(f64, @floatFromInt(view.length())) < args[0].asNum())
        return vm.typeError("Typed array result is too short");
    return result;
}

fn intrinsicSpecies(vm: *VM, obj: *const Object, index: usize) bool {
    // The concrete constructors inherit @@species. The shared abstract
    // constructor has its own identity and revision, independent of the
    // concrete typed-array protector.
    if (vm.protectors.typed_species and obj.realm == vm.realm and obj.proto.is(vm.realm.typed_protos[index]) and vm.canSkipBuiltin()) {
        const intrinsic = vm.realm.typed_ctors[index];
        const parent = Object.from(intrinsic).proto;
        if (vm.realm.typed_ctor_revision != 0 and parent.isObject() and Object.from(parent).header.revision == vm.realm.typed_ctor_revision)
            return true;
    }
    return false;
}

/// Allocate a real independent buffer. The default constructor has a
/// constant prototype and numeric indices cannot run conversion hooks.
/// Shared storage, custom species and resizable views use the full path.
pub fn inlineSlice(f: *rt.Frame, source: V, first: V, second: V) error{OutOfMemory}!?V {
    const vm = f.vm;
    if (!isTyped(source) or (!first.isNumber() and !first.is(V.undef)) or
        (!second.isNumber() and !second.is(V.undef)) or vm.options.max_call_depth -| vm.call_depth < 2 or
        !vm.nativeRoom(2)) return null;
    const obj = Object.from(source);
    const view = obj.data.view;
    const index = @backingInt(view.kind);
    const buf = view.backing();
    if (buf.shared or buf.resizable or buf.detached or view.fixed == null or !intrinsicSpecies(vm, obj, index)) return null;
    const width = view.kind.size();
    const len = view.fixed.? / width;
    const start = if (first.isNumber()) ops.relative(first.asNum(), len) else 0;
    const end = if (second.isNumber()) ops.relative(second.asNum(), len) else len;
    const size = (end -| start) * width;
    if (size > @import("byte_storage.zig").limit) return null;
    f.needs_poll = true;
    const dest = try buffers.privateBuffer(vm, size, null) orelse return null;
    const from = view.offset + start * width;
    @memcpy(Object.from(dest).data.buffer.bytes, buf.bytes[from..][0..size]);
    const result = try vm.heap.object(vm.realm.typed_protos[index], .{ .view = .{
        .buffer = dest,
        .kind = view.kind,
        .offset = 0,
        .fixed = size,
    } });
    if (vm.options.inline_counters) vm.stats.array_copies += 1;
    return result;
}

fn species(vm: *VM, source: V, args: []const V) Error!V {
    const obj = Object.from(source);
    const kind = obj.data.view.kind;
    const index = @backingInt(kind);
    if (intrinsicSpecies(vm, obj, index)) return create(vm, vm.realm.typed_ctors[index], args);
    const ctor = try vm.get(source, "constructor");
    if (!ctor.isObject() and !ctor.is(V.undef)) return vm.typeError("Invalid constructor");
    const custom = if (ctor.isObject()) try vm.get(ctor, vm.sym(.species).bytes()) else V.undef;
    const dst = try create(vm, if (custom.nullish()) vm.realm.typed_ctors[@backingInt(kind)] else custom, args);
    if (Object.from(dst).data.view.kind.big() != kind.big()) return vm.typeError("Incompatible typed arrays");
    return dst;
}

fn list(vm: *VM, source: V) Error!V {
    const method = try iterator.syncMethod(vm, source);
    if (method.nullish()) return objects.box(vm, source);
    const iter = try iterator.fromMethod(vm, source, method);
    const dst = try vm.array(&.{});
    while (true) {
        const step = try iterator.next(vm, iter);
        if (step.done) return dst;
        try vm.tick();
        try Object.from(dst).append(&vm.heap, step.value);
    }
}

fn copy(vm: *VM, dst: View, offset: usize, src: View, start: usize, len: usize) Error!void {
    if (dst.kind.big() != src.kind.big()) return vm.typeError("Incompatible typed arrays");
    if (len == 0) return;
    if (dst.kind == src.kind) {
        const width = src.kind.size();
        try vm.work(if (dst.backing().shared or src.backing().shared) len * 4 else len * width / 8);
        const dest = dst.backing().bytes[dst.offset + offset * width ..][0 .. len * width];
        const from = src.backing().bytes[src.offset + start * width ..][0 .. len * width];
        if (dst.backing().shared or src.backing().shared) {
            const reverse = @intFromPtr(dest.ptr) > @intFromPtr(from.ptr);
            for (0..len) |n| {
                const i = if (reverse) len - n - 1 else n;
                store(dst, offset + i, bitsAt(src, start + i));
            }
        } else @memmove(dest, from);
        return;
    }
    // Different element widths can overlap arbitrarily on the same buffer.
    const snapshot = if (src.buffer.is(dst.buffer) or (src.backing().shared and src.backing().block == dst.backing().block)) try vm.temp().alloc(V, len) else null;
    if (snapshot) |items| for (items, 0..) |*item, i| {
        item.* = try get(vm, src, start + i);
    };
    for (0..len) |i| {
        try vm.tick();
        try set(vm, dst, offset + i, if (snapshot) |items| items[i] else try get(vm, src, start + i));
    }
}

pub fn construct(vm: *VM, n: mem.Native, target: V, args: []const V) Error!V {
    if (target.is(V.undef) or n.data.is(V.undef)) {
        if (!vm.options.dialect.d8 or n.data.is(V.undef)) return vm.typeError("Invalid TypedArray constructor");
        return @import("diagnostics.zig").typeError(vm, &.{ "Constructor ", n.name, " requires 'new'" });
    }
    const kind: Element = @fromBackingInt(@as(u8, @intFromFloat(n.data.asNum())));
    const first = arg(args, 0);
    const count = if (!first.isObject()) try lengthIndex(vm, first) else 0;
    const p = try vm.get(target, "prototype");
    const proto = if (p.isObject()) p else (try vm.functionRealm(target)).typed_protos[@backingInt(kind)];
    if (!first.isObject()) {
        if (count > @import("byte_storage.zig").limit / kind.size()) return invalidLength(vm, first);
        return allocate(vm, kind, count, proto);
    }
    if (buffers.isBuffer(first)) {
        const view = try buffers.fromBuffer(vm, kind, first, arg(args, 1), arg(args, 2));
        return vm.heap.object(proto, .{ .view = view });
    }
    if (isTyped(first)) {
        const src = try validateFor(vm, first, "Construct");
        const result = try allocate(vm, kind, src.length(), proto);
        try copy(vm, Object.from(result).data.view.*, 0, src, 0, src.length());
        return result;
    }
    const source = try list(vm, first);
    const len = try ops.length(vm, try vm.get(source, "length"));
    const result = try allocate(vm, kind, len, proto);
    const dst = Object.from(result).data.view.*;
    for (0..len) |i| {
        try vm.tick();
        try set(vm, dst, i, try vm.getIndex(source, i));
    }
    return result;
}

pub fn static(vm: *VM, name: Name, this: V, args: []const V) Error!V {
    if (eq(name, "fromHex") or eq(name, "fromBase64")) return @import("encoding.zig").invoke(vm, name, V.undef, args);
    if (!ops.constructor(this)) return vm.typeError("Expected typed array constructor");
    const of = eq(name, "of");
    const callback = if (of) V.undef else arg(args, 1);
    if (!callback.is(V.undef) and !ops.callable(callback)) return vm.typeError("Expected a mapping function");
    const input = if (of) V.undef else try list(vm, arg(args, 0));
    const len = if (of) args.len else try ops.length(vm, try vm.get(input, "length"));
    const result = try create(vm, this, &.{V.int(len)});
    const dst = Object.from(result).data.view.*;
    for (0..len) |i| {
        try vm.tick();
        const val = if (of) args[i] else try vm.getIndex(input, i);
        try set(vm, dst, i, if (callback.is(V.undef)) val else try vm.call(callback, arg(args, 2), &.{ val, V.int(i) }));
    }
    return result;
}

fn setFrom(vm: *VM, this: V, value: V, at: V) Error!V {
    const pos = ops.integer(try vm.number(at));
    if (pos < 0) return vm.rangeError(if (vm.options.dialect.d8) "offset is out of bounds" else "Invalid offset");
    const dst = try validateFor(vm, this, "set");
    const target_len = dst.length();
    const typed = isTyped(value);
    const source = try objects.box(vm, value);
    const len = if (typed) (try validateFor(vm, source, "set")).length() else try ops.length(vm, try vm.get(source, "length"));
    if (pos > @as(f64, @floatFromInt(target_len))) return vm.rangeError(if (vm.options.dialect.d8) "offset is out of bounds" else "Invalid offset");
    const offset: usize = @intFromFloat(pos);
    if (len > target_len - offset) return vm.rangeError(if (vm.options.dialect.d8) "offset is out of bounds" else "Source too large");
    if (typed) {
        try copy(vm, dst, offset, Object.from(source).data.view.*, 0, len);
    } else {
        for (0..len) |i| {
            try vm.tick();
            try set(vm, dst, i + offset, try vm.getIndex(source, i));
        }
    }
    return V.undef;
}

fn callbackMethod(vm: *VM, name: Name, this: V, src: View, args: []const V) Error!V {
    const cb = arg(args, 0);
    const receiver = arg(args, 1);
    if (!ops.callable(cb)) return vm.typeError(try std.mem.concat(vm.temp(), u8, &.{ try vm.describe(cb), " is not a function" }));
    const len = src.length();
    const map = eq(name, "map");
    const filter = eq(name, "filter");
    const reduce = eq(name, "reduce") or eq(name, "reduceRight");
    const some = eq(name, "some");
    const every = eq(name, "every");
    const backwards = std.mem.startsWith(u8, name, "findLast") or eq(name, "reduceRight");
    const find = std.mem.startsWith(u8, name, "find");
    const want_index = std.mem.endsWith(u8, name, "Index");
    const dst = if (map) try species(vm, this, &.{V.int(len)}) else V.undef;
    var kept: std.ArrayList(V) = .empty;
    var acc = if (args.len > 1) args[1] else V.empty;
    for (0..len) |k| {
        try vm.tick();
        const i = if (backwards) len - 1 - k else k;
        const input = try get(vm, src, i);
        if (reduce) {
            acc = if (acc.is(V.empty)) input else try vm.call(cb, V.undef, &.{ acc, input, V.int(i), this });
            continue;
        }
        const result = try vm.call(cb, receiver, &.{ input, V.int(i), this });
        if (map) {
            const out = Object.from(dst).data.view.*;
            const bits = try buffers.encode(vm, out.kind, result);
            // The d8 fast store for matching element representations
            // checks bounds after both callback and value conversion.
            if (vm.options.dialect.d8 and src.kind == out.kind and
                src.backing().resizable == out.backing().resizable and i >= out.length())
                return vm.typeError("Cannot perform %TypedArray%.prototype.map on a detached or out-of-bounds ArrayBuffer");
            store(out, i, bits);
        } else if (ops.truthy(result)) {
            if (some) return V.yes;
            if (find) return if (want_index) V.int(i) else input;
            if (filter) try kept.append(vm.temp(), input);
        } else if (every) return V.no;
    }
    if (reduce) return if (acc.is(V.empty)) vm.typeError("Reduce of empty array with no initial value") else acc;
    if (filter) {
        const result = try species(vm, this, &.{V.int(kept.items.len)});
        for (kept.items, 0..) |item, i| try set(vm, Object.from(result).data.view.*, i, item);
        return result;
    }
    if (some or every) return V.boolean(every);
    if (find and want_index) return V.int(-1);
    return dst;
}

pub fn invoke(vm: *VM, name: Name, this: V, args: []const V) Error!V {
    const first = arg(args, 0);
    const second = arg(args, 1);
    const third = arg(args, 2);
    if (eq(name, "get [Symbol.toStringTag]")) return if (isTyped(this)) vm.str(types[@backingInt(Object.from(this).data.view.kind)]) else V.undef;
    const sorting = eq(name, "sort") or eq(name, "toSorted");
    if (sorting and !first.is(V.undef) and !ops.callable(first)) return @import("arrays.zig").comparatorError(vm, first);
    if (!isTyped(this)) return incompatibleReceiver(vm, name, this);
    const view = Object.from(this).data.view.*;
    if (std.mem.endsWith(u8, name, "Hex") or std.mem.endsWith(u8, name, "Base64")) return @import("encoding.zig").invoke(vm, name, this, args);
    if (view.backing().immutable and (eq(name, "set") or eq(name, "fill") or eq(name, "reverse") or eq(name, "copyWithin") or eq(name, "sort"))) return vm.typeError("Immutable ArrayBuffer");
    if (eq(name, "get buffer")) return view.buffer;
    if (eq(name, "get byteLength")) return V.int(view.byteLength() orelse 0);
    if (eq(name, "get byteOffset")) return V.int(if (view.byteLength() != null) view.offset else 0);
    const len = view.length();
    if (eq(name, "get length")) return V.int(len);
    if (eq(name, "set")) return setFrom(vm, this, first, second);
    if (eq(name, "subarray")) {
        const start = try arrays.relative(vm, first, len, 0);
        const offset = V.int(view.offset + start * view.kind.size());
        if (view.fixed == null and second.is(V.undef)) return species(vm, this, &.{ view.buffer, offset });
        const end = try arrays.relative(vm, second, len, len);
        return species(vm, this, &.{ view.buffer, offset, V.int(end -| start) });
    }
    _ = try validateFor(vm, this, name);
    if (eq(name, "at")) return get(vm, view, (try arrays.absolute(vm, first, len)) orelse return V.undef);
    if (eq(name, "values") or eq(name, "entries") or eq(name, "keys")) return arrays.invoke(vm, name, this, args);
    if (eq(name, "includes") or eq(name, "indexOf") or eq(name, "lastIndexOf")) return arrays.search(vm, this, len, name, args);
    if (eq(name, "join") or eq(name, "toLocaleString")) return arrays.join(vm, this, len, args, eq(name, "toLocaleString"));
    if (eq(name, "slice")) {
        const start = try arrays.relative(vm, first, len, 0);
        const end = try arrays.relative(vm, second, len, len);
        const size = end -| start;
        const dst = try species(vm, this, &.{V.int(size)});
        if (size > 0) {
            _ = try validate(vm, this);
            const out = Object.from(dst).data.view.*;
            const count = @min(size, view.length() -| start);
            if (out.kind == view.kind and out.buffer.is(view.buffer)) {
                // Slice species may deliberately alias the source. The
                // specification copies each byte in ascending order here.
                const width = view.kind.size();
                const bytes = view.backing().bytes;
                for (0..count * width) |i| {
                    if (view.backing().shared) {
                        @atomicStore(u8, &bytes[out.offset + i], @atomicLoad(u8, &bytes[view.offset + start * width + i], .monotonic), .monotonic);
                    } else bytes[out.offset + i] = bytes[view.offset + start * width + i];
                }
            } else try copy(vm, out, 0, view, start, count);
        }
        return dst;
    }
    if (eq(name, "fill")) {
        const bits = try buffers.encode(vm, view.kind, first);
        const start = try arrays.relative(vm, second, len, 0);
        const end = try arrays.relative(vm, third, len, len);
        try vm.work(2 * (end -| start));
        _ = try validate(vm, this);
        for (start..@max(start, @min(end, view.length()))) |i| store(view, i, bits);
        return this;
    }
    if (eq(name, "copyWithin")) {
        const target = try arrays.relative(vm, first, len, 0);
        const start = try arrays.relative(vm, second, len, 0);
        const end = try arrays.relative(vm, third, len, len);
        if (end > start and len > target) {
            _ = try validate(vm, this);
            const count = @min(@min(end, view.length()) -| start, @min(len, view.length()) -| target);
            try copy(vm, view, target, view, start, count);
        }
        return this;
    }
    const proto = vm.realm.typed_protos[@backingInt(view.kind)];
    if (sorting) {
        const dst = if (eq(name, "sort")) this else try allocate(vm, view.kind, len, proto);
        if (first.is(V.undef) and directSort(vm, view, Object.from(dst).data.view.*, len)) return dst;
        const items = try vm.temp().alloc(V, len);
        for (items, 0..) |*item, i| {
            try vm.tick();
            item.* = try get(vm, view, i);
        }
        try @import("array_sort.zig").typed(vm, items, first);
        for (items, 0..) |item, i| try set(vm, Object.from(dst).data.view.*, i, item);
        return dst;
    }
    if (eq(name, "with")) {
        var idx = ops.integer(try vm.number(first));
        if (idx < 0) idx += @floatFromInt(len);
        const bits = try buffers.encode(vm, view.kind, second);
        if (idx < 0 or idx >= @as(f64, @floatFromInt(view.length()))) return vm.rangeError("Invalid index");
        const i: usize = @intFromFloat(idx);
        const dst = try allocate(vm, view.kind, len, proto);
        const out = Object.from(dst).data.view.*;
        try copy(vm, out, 0, view, 0, @min(len, view.length()));
        if (view.length() < len) for (view.length()..len) |j| try set(vm, out, j, V.undef);
        store(out, i, bits);
        return dst;
    }
    if (eq(name, "reverse") or eq(name, "toReversed")) {
        const in_place = eq(name, "reverse");
        const dst = if (in_place) this else try allocate(vm, view.kind, len, proto);
        const out = Object.from(dst).data.view.*;
        try vm.work(4 * len);
        for (0..if (in_place) len / 2 else len) |i| {
            const j = len - 1 - i;
            const lo = bitsAt(view, i);
            const hi = bitsAt(view, j);
            store(out, i, hi);
            if (in_place) store(out, j, lo);
        }
        return dst;
    }
    return callbackMethod(vm, name, this, view, args);
}

// Convert all operands before accessing backing memory. Conversion may run
// JavaScript, detach an ordinary buffer, or resize a length-tracking view.
pub fn atomics(vm: *VM, name: Name, args: []const V) Error!V {
    const first = arg(args, 0);
    if (eq(name, "isLockFree")) {
        const n = ops.integer(try vm.number(first));
        return V.boolean(n == 1 or n == 2 or n == 4 or n == 8);
    }
    if (eq(name, "pause")) {
        if (!first.is(V.undef) and (!first.isNumber() or !std.math.isFinite(first.asNum()) or @trunc(first.asNum()) != first.asNum())) return vm.typeError("Expected integer pause count");
        std.atomic.spinLoopHint();
        return V.undef;
    }
    const view = try validate(vm, first);
    const kind = view.kind;
    if (view.backing().immutable and !eq(name, "load") and !eq(name, "notify")) return vm.typeError("Immutable ArrayBuffer");
    const waiting = eq(name, "wait") or eq(name, "waitAsync");
    const notify = eq(name, "notify");
    if (waiting or notify) {
        if (kind != .int32 and kind != .bigint64) return vm.typeError("Expected Int32Array or BigInt64Array");
        if (waiting and !view.backing().shared) return vm.typeError("Expected shared typed array");
    } else switch (kind) {
        .float16, .float32, .float64, .uint8_clamped, .data => return vm.typeError("Expected an integer typed array"),
        else => {},
    }
    const len = view.length();
    const i = try buffers.index(vm, arg(args, 1));
    if (i >= len) return vm.rangeError("Invalid atomic index");
    const value = arg(args, 2);
    if (notify) {
        const count = if (value.is(V.undef)) std.math.inf(f64) else ops.integer(try vm.number(value));
        const block = view.backing().block orelse return V.zero;
        const limit: usize = if (count >= 4294967295.0) std.math.maxInt(usize) else @intFromFloat(@max(0, count));
        return V.int(block.notify(view.offset + i * kind.size(), limit, vm.clockIo()));
    }
    if (eq(name, "load")) {
        if (view.byteLength() == null) return vm.typeError("Invalid typed array bounds");
        if (i >= view.length()) return vm.rangeError("Invalid atomic index");
        if (view.backing().shared) return buffers.decode(vm, kind, shared.read(address(view, i), kind.size(), true));
        return get(vm, view, i);
    }
    const input = if (kind.big()) try ops.primitive(vm, value, .number) else V.num(ops.integer(try vm.number(value)));
    const bits = try buffers.encode(vm, kind, input);
    const other = if (eq(name, "compareExchange")) try buffers.encode(vm, kind, arg(args, 3)) else 0;
    const timeout = if (waiting) try vm.number(arg(args, 3)) else 0;
    if (view.byteLength() == null) return vm.typeError("Invalid typed array bounds");
    if (i >= view.length()) return vm.rangeError("Invalid atomic index");
    const mask: u64 = @as(u64, std.math.maxInt(u64)) >> @as(u6, @intCast(64 - kind.size() * 8));
    if (waiting) return shared.wait(vm, view, i, bits & mask, timeout, eq(name, "waitAsync"));
    if (view.backing().shared) {
        const original = shared.modify(address(view, i), kind.size(), name, bits, other);
        if (eq(name, "store")) return if (kind.big()) @import("bigint.zig").convert(vm, input) else input;
        return buffers.decode(vm, kind, original);
    }
    const old = buffers.load(address(view, i), kind.size(), order);

    const next = if (eq(name, "add")) old +% bits else if (eq(name, "sub")) old -% bits else if (eq(name, "and")) old & bits else if (eq(name, "or")) old | bits else if (eq(name, "xor")) old ^ bits else if (eq(name, "compareExchange")) (if (old == bits & mask) other else old) else bits;
    store(view, i, next);
    if (eq(name, "store")) return if (kind.big()) @import("bigint.zig").convert(vm, input) else input;
    return buffers.decode(vm, kind, old);
}

// The default order of a non-shared typed array has no callbacks. The
// array has already been validated and cannot detach during this operation.
// Use unsigned keys with a sign transformation and copy only for toSorted.
fn directSort(vm: *VM, view: View, dst: View, len: usize) bool {
    if (len < 24 or len > std.math.maxInt(u32) or vm.metered() or vm.options.parent_interrupt != null or vm.heap.budget != null or view.backing().shared) return false;
    const size = len * view.kind.size();
    const from = view.backing().bytes[view.offset..][0..size];
    const to = dst.backing().bytes[dst.offset..][0..size];
    if (from.ptr != to.ptr) @memcpy(to, from);
    return switch (view.kind) {
        .int8, .uint8, .uint8_clamped => sortBytes(to, view.kind == .int8),
        .int16, .uint16, .float16 => sortBits(u16, vm, to, view.kind == .int16, view.kind == .float16),
        .int32, .uint32, .float32 => sortBits(u32, vm, to, view.kind == .int32, view.kind == .float32),
        .bigint64, .biguint64, .float64 => sortBits(u64, vm, to, view.kind == .bigint64, view.kind == .float64),
        .data => unreachable,
    };
}

fn sortBytes(bytes: []u8, signed: bool) bool {
    var count: [256]usize = @splat(0);
    for (bytes) |u| count[u] += 1;
    var index: usize = 0;
    const sign: u8 = if (signed) 128 else 0;
    for (0..256) |i| {
        const byte = @as(u8, @intCast(i)) ^ sign;
        @memset(bytes[index..][0..count[byte]], byte);
        index += count[byte];
    }
    return true;
}

fn sortBits(comptime U: type, vm: *VM, bytes: []u8, signed: bool, float: bool) bool {
    if (@intFromPtr(bytes.ptr) % @alignOf(U) != 0) return false;
    const values: []U = @alignCast(std.mem.bytesAsSlice(U, bytes));
    const Float = switch (@bitSizeOf(U)) {
        16 => f16,
        32 => f32,
        64 => f64,
        else => unreachable,
    };
    const sign: U = 1 << (@bitSizeOf(U) - 1);
    // Fail before changing any bits. The general typed path handles NaN
    // conversion and canonicalization. All other equal keys are identical.
    if (float) {
        const inf: U = @bitCast(std.math.inf(Float));
        for (values) |v| if (v & ~sign > inf) return false;
    }
    const temp = vm.temp().alloc(U, values.len) catch return false;
    // Move negative floats below the positive half and reverse their
    // magnitude bits. This places -0 immediately before +0.
    if (float) {
        for (values) |*u| u.* ^= if (u.* & sign == 0) sign else std.math.maxInt(U);
    } else if (signed) {
        for (values) |*u| u.* ^= sign;
    }
    sortDigits(U, values, temp);
    if (float) {
        for (values) |*u| u.* ^= if (u.* & sign == 0) std.math.maxInt(U) else sign;
    } else if (signed) {
        for (values) |*u| u.* ^= sign;
    }
    return true;
}

fn sortDigits(comptime U: type, items: []U, temp: []U) void {
    var from = items;
    var to = temp;
    for (0..@sizeOf(U)) |i| {
        const shift: std.math.Log2Int(U) = @intCast(8 * i);
        var next: [256]u32 = @splat(0);
        for (from) |u| next[@as(u8, @truncate(u >> shift))] += 1;
        if (next[@as(u8, @truncate(from[0] >> shift))] == from.len) continue;
        var sum: u32 = 0;
        for (&next) |*n| {
            const count = n.*;
            n.* = sum;
            sum += count;
        }
        for (from) |u| {
            const ptr = &next[@as(u8, @truncate(u >> shift))];
            to[ptr.*] = u;
            ptr.* += 1;
        }
        std.mem.swap([]U, &from, &to);
    }
    if (from.ptr != items.ptr) @memcpy(items, from);
}
