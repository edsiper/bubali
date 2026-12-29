//! ArrayBuffer storage, resizable views and endian-independent DataView
//! access. Never keep a byte pointer across value conversion or a callback.
//! User code can resize or detach a buffer during either operation.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const mem = @import("heap.zig");
const Object = mem.Object;
const Element = mem.Element;
const Name = mem.Name;
const View = mem.View;
const Buffer = mem.Buffer;
const V = @import("value.zig").Value;
const text = @import("text.zig");
const eq = text.eq;
const ops = @import("operations.zig");
const bigint = @import("bigint.zig");
const b = @import("builtins.zig");
const arg = b.arg;
const storage = @import("byte_storage.zig");
const limit = storage.limit;
const Endian = std.builtin.Endian;

pub fn getter(vm: *VM, obj: V, key: Name, family: mem.Family, name: Name, data: V) Error!void {
    try Object.from(obj).put(vm.a, key, .{
        .accessor = true,
        .enumerable = false,
        .writable = false,
        .get = try b.native(vm, family, name, 0, data),
    });
}

pub fn ctor(vm: *VM, proto: V, family: mem.Family, name: Name, length: u32, data: V) Error!V {
    const fun = try b.native(vm, family, name, length, data);
    Object.from(fun).data.native.constructible = true;
    try Object.from(fun).put(vm.a, "prototype", .constant(proto));
    try vm.builtin(proto, "constructor", fun);
    return fun;
}

pub fn species(vm: *VM, obj: V) Error!void {
    const key = vm.sym(.species);
    try Object.from(obj).put(vm.a, key.bytes(), .{
        .symbol = key,
        .accessor = true,
        .enumerable = false,
        .writable = false,
        .get = try b.native(vm, .array_static, "get [Symbol.species]", 0, V.undef),
    });
}

pub fn install(vm: *VM) Error!void {
    inline for (.{ false, true }) |shared| {
        const name = if (shared) "SharedArrayBuffer" else "ArrayBuffer";
        const proto = try vm.object(.object, .ordinary);
        vm.setProto(if (shared) .shared_buffer else .array_buffer, proto);
        const flag = V.boolean(shared);
        const fun = try ctor(vm, proto, .buffer_ctor, name, 1, flag);
        try vm.builtin(vm.realm.global, name, fun);
        try species(vm, fun);
        try b.tagObject(vm, proto, name);
        try getter(vm, proto, "byteLength", .buffer, "get byteLength", flag);
        try getter(vm, proto, "maxByteLength", .buffer, "get maxByteLength", flag);
        try vm.builtin(proto, "slice", try b.native(vm, .buffer, "slice", 2, flag));
        if (shared) {
            try getter(vm, proto, "growable", .buffer, "get growable", flag);
            try vm.builtin(proto, "grow", try b.native(vm, .buffer, "grow", 1, flag));
        } else {
            try getter(vm, proto, "resizable", .buffer, "get resizable", flag);
            if (!vm.options.dialect.d8 or vm.options.dialect.immutable_arraybuffer) {
                try getter(vm, proto, "immutable", .buffer, "get immutable", flag);
                try vm.builtin(proto, "sliceToImmutable", try b.native(vm, .buffer, "sliceToImmutable", 2, flag));
                try vm.builtin(proto, "transferToImmutable", try b.native(vm, .buffer, "transferToImmutable", 0, flag));
            }
            try getter(vm, proto, "detached", .buffer, "get detached", flag);
            try b.methods(vm, fun, .buffer_static, &.{.{ "isView", 1 }});
            try vm.builtin(proto, "resize", try b.native(vm, .buffer, "resize", 1, flag));
            try vm.builtin(proto, "transfer", try b.native(vm, .buffer, "transfer", 0, flag));
            try vm.builtin(proto, "transferToFixedLength", try b.native(vm, .buffer, "transferToFixedLength", 0, flag));
        }
    }
    const data = try vm.object(.object, .ordinary);
    vm.setProto(.data_view, data);
    try vm.builtin(vm.realm.global, "DataView", try ctor(vm, data, .buffer_ctor, "DataView", 1, V.undef));
    try b.tagObject(vm, data, "DataView");
    try getter(vm, data, "buffer", .data_view, "get buffer", V.undef);
    try getter(vm, data, "byteLength", .data_view, "get byteLength", V.undef);
    try getter(vm, data, "byteOffset", .data_view, "get byteOffset", V.undef);
    const entries = [_]struct { Name, Element }{
        .{ "Int8", .int8 },       .{ "Uint8", .uint8 },       .{ "Int16", .int16 },         .{ "Uint16", .uint16 },
        .{ "Int32", .int32 },     .{ "Uint32", .uint32 },     .{ "Float16", .float16 },     .{ "Float32", .float32 },
        .{ "Float64", .float64 }, .{ "BigInt64", .bigint64 }, .{ "BigUint64", .biguint64 },
    };
    for (entries) |entry| {
        const k = V.int(@backingInt(entry[1]));
        inline for (.{ "get", "set" }) |prefix| {
            const name = try std.mem.concat(vm.storage.allocator(), u8, &.{ prefix, entry[0] });
            try vm.builtin(data, name, try b.native(vm, .data_view, name, if (prefix[0] == 'g') 1 else 2, k));
        }
    }
}

pub fn index(vm: *VM, value: V) Error!usize {
    return checkedIndex(vm, value, "Invalid index");
}

fn checkedIndex(vm: *VM, value: V, message: []const u8) Error!usize {
    const n = ops.integer(try vm.number(value));
    if (n < 0 or n > 9007199254740991.0 or n >= @as(f64, @floatFromInt(std.math.maxInt(usize)))) return vm.rangeError(message);
    return @intFromFloat(n);
}

pub fn isBuffer(value: V) bool {
    return value.isObject() and Object.from(value).data == .buffer;
}

pub fn isView(value: V) bool {
    return value.isObject() and Object.from(value).data == .view;
}

pub fn sharedObject(vm: *VM, block: *@import("shared.zig").Block) Error!V {
    if (!vm.options.permissions.shared_memory) return vm.typeError("Shared memory denied by the host");
    return vm.object(.shared_buffer, .{ .buffer = .{
        .bytes = block.bytes,
        .shared = true,
        .block = block,
        .maximum = block.bytes.len,
        .resizable = block.growable,
    } });
}

pub fn alloc(vm: *VM, size: usize, maximum: ?usize, shared: bool) Error!V {
    if (size > limit or (maximum != null and (size > maximum.? or maximum.? > limit))) return vm.rangeError("Invalid array buffer length");
    if (shared) {
        try vm.heap.checkGrowth(maximum orelse size);
        // Mapping, clearing and releasing pages.
        try vm.work(4096 + (maximum orelse size) / 2);
        const block = try @import("shared.zig").Block.create(vm.sharedAllocator(), size, maximum);
        errdefer block.release();
        return sharedObject(vm, block);
    }
    return try privateBuffer(vm, size, maximum) orelse vm.rangeError("Cannot allocate ArrayBuffer");
}

/// A failed reservation has not published any object. Inlined callers
/// can resume the original operation before building a JS exception.
pub fn privateBuffer(vm: *VM, size: usize, maximum: ?usize) error{OutOfMemory}!?V {
    std.debug.assert(size <= limit and (maximum == null or (size <= maximum.? and maximum.? <= limit)));
    try vm.heap.checkGrowth(size);
    const mapped = storage.supported and (maximum orelse size) >= storage.threshold;
    const bytes = storage.resize(vm.a, &.{}, size, mapped) orelse return null;
    errdefer storage.release(vm.a, bytes, mapped);
    return try vm.heap.object(vm.proto(.array_buffer), .{ .buffer = .{
        .bytes = bytes,
        .mapped = mapped,
        .maximum = maximum orelse size,
        .resizable = maximum != null,
        .shared = false,
    } });
}

pub fn setDetachKey(vm: *VM, value: V, key: V) Error!void {
    if (!isBuffer(value)) return vm.typeError("Expected ArrayBuffer");
    const obj = Object.from(value);
    const buf = obj.data.buffer;
    if (buf.shared) return vm.typeError("Expected ArrayBuffer");
    // WebAssembly owns the backing store and controls its lifetime.
    if (buf.wasm_memory.isObject()) return;
    obj.remember();
    buf.detach_key = key;
}

pub fn detach(vm: *VM, value: V) Error!void {
    return detachWithKey(vm, value, V.undef);
}

pub fn detachWithKey(vm: *VM, value: V, key: V) Error!void {
    if (!isBuffer(value)) return vm.typeError("Expected ArrayBuffer");
    const buf = Object.from(value).data.buffer;
    if (!ops.strictEqual(buf.detach_key, key)) return vm.typeError("Provided key doesn't match [[ArrayBufferDetachKey]]");
    if (buf.detached) return;
    if (buf.shared or buf.immutable or buf.wasm_memory.isObject()) return vm.typeError("Cannot detach this buffer");
    vm.heap.resized(buf.bytes.len, 0);
    storage.release(vm.a, buf.bytes, buf.mapped);
    buf.bytes = &.{};
    buf.detached = true;
    @import("jit_view.zig").detached(vm, buf);
}

pub fn fromBuffer(vm: *VM, kind: Element, buffer: V, offset_arg: V, count_arg: V) Error!View {
    if (!isBuffer(buffer)) return vm.typeError(if (vm.options.dialect.d8 and kind == .data) "First argument to DataView constructor must be an ArrayBuffer" else "Expected an ArrayBuffer");
    const buf = Object.from(buffer).data.buffer;
    const offset = try index(vm, offset_arg);
    const width = kind.size();
    const typed = @import("typed_arrays.zig");
    if (offset % width != 0) return vm.rangeError(try std.fmt.allocPrint(vm.temp(), "start offset of {s} should be a multiple of {d}", .{ typed.typeName(kind), width }));
    // DataView validates the buffer before converting byteLength.
    // Typed arrays do the length conversion first, after alignment.
    if (kind == .data) {
        if (buf.detached) return vm.typeError("Detached ArrayBuffer");
        if (offset > buf.length()) return vm.rangeError("Invalid byte offset");
    }
    const requested = if (count_arg.is(V.undef)) null else if (kind == .data) try index(vm, count_arg) else try typed.lengthIndex(vm, count_arg);
    if (buf.detached) return vm.typeError(if (vm.options.dialect.d8) "Cannot perform Construct on a detached ArrayBuffer" else "Detached ArrayBuffer");
    if (offset > buf.length()) return vm.rangeError(try std.fmt.allocPrint(vm.temp(), "Start offset {d} is outside the bounds of the buffer", .{offset}));
    var length: ?usize = null;
    if (requested) |count| {
        if (count > (buf.length() - offset) / width) {
            if (kind != .data) return typed.invalidLength(vm, count_arg);
            if (vm.options.dialect.d8) return vm.rangeError(try std.fmt.allocPrint(vm.temp(), "Invalid DataView length {d}", .{count}));
            return vm.rangeError("Invalid view length");
        }
        length = count * width;
    } else if (!buf.resizable) {
        if (buf.length() % width != 0) return vm.rangeError(try std.fmt.allocPrint(vm.temp(), "byte length of {s} should be a multiple of {d}", .{ typed.typeName(kind), width }));
        length = buf.length() - offset;
    }
    return .{ .kind = kind, .buffer = buffer, .offset = offset, .fixed = length };
}

pub fn construct(vm: *VM, n: mem.Native, target: V, args: []const V) Error!V {
    if (target.is(V.undef)) return vm.typeError("Constructor requires new");
    const first = arg(args, 0);
    if (eq(n.name, "DataView")) {
        const view = try fromBuffer(vm, .data, first, arg(args, 1), arg(args, 2));
        const proto = try vm.prototypeFrom(target, .data_view);
        if (view.backing().detached) return vm.typeError("Detached ArrayBuffer");
        if (view.byteLength() == null) return vm.rangeError("Invalid DataView bounds");
        return vm.heap.object(if (proto.isObject()) proto else vm.proto(.data_view), .{ .view = view });
    }
    const size = try checkedIndex(vm, first, "Invalid array buffer length");
    const options = arg(args, 1);
    const max = if (options.isObject()) try vm.get(options, "maxByteLength") else V.undef;
    const max_error = if (vm.options.dialect.d8) "Invalid array buffer max length" else "Invalid buffer length";
    const maximum = if (max.is(V.undef)) null else if (vm.options.dialect.d8) try checkedIndex(vm, max, max_error) else try index(vm, max);
    if (maximum != null and maximum.? < size) return vm.rangeError(max_error);
    const proto = try vm.prototypeFrom(target, if (n.data.is(V.yes)) .shared_buffer else .array_buffer);
    const result = try alloc(vm, size, maximum, n.data.is(V.yes));
    if (proto.isObject()) Object.from(result).replacePrototype(proto);
    return result;
}

pub fn invoke(vm: *VM, n: mem.Native, this: V, args: []const V) Error!V {
    if (!isBuffer(this)) return vm.typeError("Expected an ArrayBuffer receiver");
    const buf = Object.from(this).data.buffer;
    if (buf.shared != n.data.is(V.yes)) return vm.typeError("Incompatible buffer receiver");
    const name = n.name;
    const first = arg(args, 0);
    if (eq(name, "get byteLength")) return V.int(buf.length());
    if (eq(name, "get maxByteLength")) return V.int(if (buf.detached) 0 else buf.maximum);
    if (eq(name, "get growable") or eq(name, "get resizable")) return V.boolean(buf.resizable);
    if (eq(name, "get immutable")) return V.boolean(buf.immutable);
    if (eq(name, "get detached")) return V.boolean(buf.detached);
    if (eq(name, "resize") or eq(name, "grow")) {
        if (!buf.resizable) return vm.typeError("Buffer has a fixed length");
        const size = try index(vm, first);
        if (buf.detached) return vm.typeError("Detached ArrayBuffer");
        const old = buf.length();
        if (size > buf.maximum or (buf.shared and size < old)) return vm.rangeError("Invalid buffer length");
        if (buf.wasm_memory.isObject()) {
            try @import("wasm/memory.zig").resize(vm, buf.wasm_memory, size);
            return V.undef;
        }
        if (buf.block) |block| {
            if (!block.grow(size)) return vm.rangeError("Invalid shared buffer length");
            return V.undef;
        }
        try vm.heap.checkGrowth(size -| old);
        buf.bytes = storage.resize(vm.a, buf.bytes, size, buf.mapped) orelse return vm.rangeError("Cannot resize ArrayBuffer");
        vm.heap.resized(old, size);
        return V.undef;
    }
    if (eq(name, "slice") or eq(name, "sliceToImmutable")) {
        if (buf.detached) return vm.typeError("Detached ArrayBuffer");
        const len = buf.length();
        const start = ops.relative(try vm.number(first), len);
        const end = if (arg(args, 1).is(V.undef)) len else ops.relative(try vm.number(args[1]), len);
        const size = end -| start;
        if (eq(name, "sliceToImmutable")) {
            if (buf.detached) return vm.typeError("Detached ArrayBuffer");
            if (end > buf.length()) return vm.rangeError("Buffer resized during slice");
            const result = try alloc(vm, size, null, false);
            const out = Object.from(result).data.buffer;
            out.immutable = true;
            if (size != 0) @memcpy(out.bytes, buf.bytes[start..end]);
            return result;
        }
        const cons = try vm.get(this, "constructor");
        if (!cons.isObject() and !cons.is(V.undef)) return vm.typeError("Invalid buffer constructor");
        const custom = if (cons.isObject()) try vm.get(cons, vm.sym(.species).bytes()) else V.undef;
        const result = if (custom.nullish()) try alloc(vm, size, null, buf.shared) else try vm.construct(custom, &.{V.int(size)}, custom);
        if (!isBuffer(result) or result.is(this) or buf.detached) return vm.typeError("Invalid buffer species");
        const out = Object.from(result).data.buffer;
        if (out.detached or out.immutable or out.shared != buf.shared or out.length() < size) return vm.typeError("Invalid buffer species");
        const copied = @min(size, buf.length() -| start);
        if (buf.shared) {
            if (buf.block == out.block) return vm.typeError("Shared buffer species aliases the source");
            for (0..copied) |i| @atomicStore(u8, &out.bytes[i], @atomicLoad(u8, &buf.bytes[start + i], .monotonic), .monotonic);
        } else if (copied != 0) @memcpy(out.bytes[0..copied], buf.bytes[start..][0..copied]);
        return result;
    }
    const size = if (first.is(V.undef)) buf.length() else try index(vm, first);
    if (buf.detached) return vm.typeError("Detached ArrayBuffer");
    if (buf.immutable) return vm.typeError("Immutable ArrayBuffer");
    if (buf.wasm_memory.isObject()) return vm.typeError("Cannot transfer WebAssembly memory");
    if (!buf.detach_key.is(V.undef)) return vm.typeError("Cannot transfer a keyed ArrayBuffer");
    const keep_max = eq(name, "transfer") and buf.resizable;
    const result = try alloc(vm, size, if (keep_max) buf.maximum else null, false);
    const copied = @min(size, buf.length());
    @memcpy(Object.from(result).data.buffer.bytes[0..copied], buf.bytes[0..copied]);
    Object.from(result).data.buffer.immutable = eq(name, "transferToImmutable");
    try detach(vm, this);
    return result;
}

fn clamped(x: f64) u8 {
    if (!(x > 0)) return 0;
    if (x >= 255) return 255;
    const lower: u8 = @intFromFloat(x);
    const frac = x - @floor(x);
    return lower + @as(u8, @intFromBool(frac > 0.5 or (frac == 0.5 and lower % 2 == 1)));
}

pub fn encode(vm: *VM, kind: Element, value: V) Error!u64 {
    if (kind.big()) {
        const primitive = try ops.primitive(vm, value, .number);
        if (primitive.isNumber()) return if (vm.options.dialect.d8) @import("diagnostics.zig").bigint(vm, primitive) else vm.typeError("Cannot convert Number to BigInt");
        const integer = bigint.get(try bigint.convert(vm, primitive));
        const limbs = integer.toConst().limbs;
        const bits: u64 = if (@bitSizeOf(usize) == 64) limbs[0] else @as(u64, limbs[0]) | (if (limbs.len > 1) @as(u64, limbs[1]) << 32 else 0);
        return if (integer.isPositive()) bits else 0 -% bits;
    }
    const x = try vm.number(value);
    return switch (kind) {
        .uint8_clamped => clamped(x),
        .float16 => @as(u16, @bitCast(@as(f16, @floatCast(x)))),
        .float32 => @as(u32, @bitCast(@as(f32, @floatCast(x)))),
        .float64 => @bitCast(x),
        else => text.toUint32(x),
    };
}

pub fn decode(vm: *VM, kind: Element, bits: u64) Error!V {
    const lo: u32 = @truncate(bits);
    const short: u16 = @truncate(bits);
    const byte: u8 = @truncate(bits);
    return switch (kind) {
        .int8 => V.int(@as(i8, @bitCast(byte))),
        .uint8, .uint8_clamped => V.int(byte),
        .int16 => V.int(@as(i16, @bitCast(short))),
        .uint16 => V.int(short),
        .int32 => V.int(@as(i32, @bitCast(lo))),
        .uint32 => V.int(lo),
        .float16 => V.num(@as(f16, @bitCast(short))),
        .float32 => V.num(@as(f32, @bitCast(lo))),
        .float64 => V.num(@bitCast(bits)),
        .bigint64 => bigint.fromInt(vm, @as(i64, @bitCast(bits))),
        .biguint64 => bigint.fromInt(vm, bits),
        .data => unreachable,
    };
}

pub fn load(bytes: []const u8, width: usize, order: Endian) u64 {
    return switch (width) {
        1 => bytes[0],
        2 => std.mem.readInt(u16, bytes[0..2], order),
        4 => std.mem.readInt(u32, bytes[0..4], order),
        8 => std.mem.readInt(u64, bytes[0..8], order),
        else => unreachable,
    };
}

pub fn store(bytes: []u8, width: usize, order: Endian, bits: u64) void {
    switch (width) {
        1 => bytes[0] = @truncate(bits),
        2 => std.mem.writeInt(u16, bytes[0..2], @truncate(bits), order),
        4 => std.mem.writeInt(u32, bytes[0..4], @truncate(bits), order),
        8 => std.mem.writeInt(u64, bytes[0..8], bits, order),
        else => unreachable,
    }
}

pub fn dataView(vm: *VM, n: mem.Native, this: V, args: []const V) Error!V {
    if (!isView(this) or Object.from(this).data.view.kind != .data) return vm.typeError(try std.fmt.allocPrint(vm.temp(), "Method DataView.prototype.{s} called on incompatible receiver {s}", .{ n.name, try vm.describe(this) }));
    const view = Object.from(this).data.view.*;
    if (eq(n.name, "get buffer")) return view.buffer;
    if (eq(n.name, "get byteLength") or eq(n.name, "get byteOffset")) {
        const len = view.byteLength() orelse {
            if (!vm.options.dialect.d8) return V.zero;
            return vm.typeError(try std.fmt.allocPrint(vm.temp(), "Cannot perform get DataView.prototype.{s} on a detached or out-of-bounds ArrayBuffer", .{n.name[4..]}));
        };
        return V.int(if (eq(n.name, "get byteLength")) len else view.offset);
    }
    if (n.name[0] == 's' and view.backing().immutable) return vm.typeError("Immutable ArrayBuffer");
    const out_of_range = "Offset is outside the bounds of the DataView";
    const offset = try checkedIndex(vm, arg(args, 0), out_of_range);
    const kind: Element = @fromBackingInt(@as(u8, @intFromFloat(n.data.asNum())));
    const set = n.name[0] == 's';
    const bits = if (set) try encode(vm, kind, arg(args, 1)) else 0;
    const order: Endian = if (ops.truthy(arg(args, if (set) 2 else 1))) .little else .big;
    const len = view.byteLength() orelse return vm.typeError(try std.fmt.allocPrint(vm.temp(), "Cannot perform DataView.prototype.{s} on a detached or out-of-bounds ArrayBuffer", .{n.name}));
    const width = kind.size();
    if (offset > len or width > len - offset) return vm.rangeError(out_of_range);
    const bytes = view.backing().bytes[view.offset + offset ..];
    if (view.backing().shared) {
        var temp: [8]u8 = undefined;
        if (!set) {
            for (0..width) |i| temp[i] = @atomicLoad(u8, &bytes[i], .monotonic);
            return decode(vm, kind, load(&temp, width, order));
        }
        store(&temp, width, order, bits);
        for (0..width) |i| @atomicStore(u8, &bytes[i], temp[i], .monotonic);
        return V.undef;
    }
    if (!set) return decode(vm, kind, load(bytes, width, order));
    store(bytes, width, order, bits);
    return V.undef;
}
