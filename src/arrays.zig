//! Array methods deliberately use the ordinary property machinery. This
//! preserves holes, inherited elements and callbacks that modify the array.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const mem = @import("heap.zig");
const Name = mem.Name;
const Object = mem.Object;
const V = @import("value.zig").Value;
const text = @import("text.zig");
const eq = text.eq;
const ops = @import("operations.zig");
const objects = @import("objects.zig");
const indexString = objects.indexString;
const iterator = @import("iterator.zig");
const bulk = @import("array_copy.zig");
const b = @import("builtins.zig");
const arg = b.arg;
pub const max_length: usize = if (@bitSizeOf(usize) == 64) 9007199254740991 else std.math.maxInt(usize) - 1;

pub fn install(vm: *VM) Error!void {
    const ctor = try vm.get(vm.realm.global, "Array");
    try b.methods(vm, ctor, .array_static, &.{ .{ "from", 1 }, .{ "of", 0 }, .{ "isArray", 1 }, .{ "fromAsync", 1 } });
    const species = vm.sym(.species);
    try Object.from(ctor).put(vm.a, species.bytes(), .{
        .accessor = true,
        .enumerable = false,
        .writable = false,
        .symbol = species,
        .get = try b.native(vm, .array_static, "get [Symbol.species]", 0, V.undef),
    });
    const proto = vm.proto(.array);
    try b.methods(vm, proto, .array, &.{
        .{ "values", 0 },    .{ "keys", 0 },        .{ "entries", 0 },       .{ "push", 1 },   .{ "pop", 0 },            .{ "join", 1 },       .{ "toString", 0 },
        .{ "at", 1 },        .{ "concat", 1 },      .{ "copyWithin", 2 },    .{ "every", 1 },  .{ "fill", 1 },           .{ "filter", 1 },     .{ "find", 1 },
        .{ "findIndex", 1 }, .{ "findLast", 1 },    .{ "findLastIndex", 1 }, .{ "flat", 0 },   .{ "flatMap", 1 },        .{ "forEach", 1 },    .{ "includes", 1 },
        .{ "indexOf", 1 },   .{ "lastIndexOf", 1 }, .{ "map", 1 },           .{ "reduce", 1 }, .{ "reduceRight", 1 },    .{ "reverse", 0 },    .{ "shift", 0 },
        .{ "slice", 2 },     .{ "some", 1 },        .{ "sort", 1 },          .{ "splice", 2 }, .{ "toLocaleString", 0 }, .{ "toReversed", 0 }, .{ "toSorted", 1 },
        .{ "toSpliced", 2 }, .{ "unshift", 1 },     .{ "with", 2 },
    });
    vm.realm.array_values = try vm.get(proto, "values");
    try b.symbolMethod(vm, proto, .iterator, vm.realm.array_values);
    const unscopables = try vm.heap.object(V.nil, .ordinary);
    for ([_]Name{ "at", "copyWithin", "entries", "fill", "find", "findIndex", "findLast", "findLastIndex", "flat", "flatMap", "includes", "keys", "toReversed", "toSorted", "toSpliced", "values" }) |key|
        try vm.put(unscopables, key, V.yes);
    const key = vm.sym(.unscopables);
    try Object.from(proto).put(vm.a, key.bytes(), .{ .value = unscopables, .enumerable = false, .writable = false, .symbol = key });
}

pub fn isArray(vm: *VM, v: V) Error!bool {
    var current = v;
    var depth: usize = 0;
    while (current.isObject()) : (depth += 1) {
        if (depth >= 100 * 1024) return vm.rangeError("Maximum call stack size exceeded");
        switch (Object.from(current).data) {
            .array => return true,
            .proxy => |p| {
                if (p.handler.is(V.nil)) return @import("proxy.zig").revoked(vm, "IsArray");
                current = p.target;
            },
            else => return false,
        }
    }
    return false;
}

pub fn newArray(vm: *VM, len: usize) Error!V {
    if (len > std.math.maxInt(u32)) return vm.rangeError("Invalid array length");
    const result = try vm.array(&.{});
    Object.from(result).data.array.length = @intCast(len);
    return result;
}

fn directArray(vm: *VM, input: V) bool {
    if (!input.isObject()) return false;
    const obj = Object.from(input);
    return obj.data == .array and obj.realm == vm.realm and obj.proto.is(vm.proto(.array));
}

fn create(vm: *VM, source: V, len: usize) Error!V {
    if (vm.protectors.array_species and directArray(vm, source) and vm.canSkipBuiltin()) return newArray(vm, len);
    if (try isArray(vm, source)) {
        var ctor = try vm.get(source, "constructor");
        if (ops.constructor(ctor)) {
            const origin = try vm.functionRealm(ctor);
            if (origin != vm.realm and ctor.is(origin.array_ctor)) ctor = V.undef;
        }
        if (ctor.isObject()) {
            ctor = try vm.get(ctor, vm.sym(.species).bytes());
            if (ctor.is(V.nil)) ctor = V.undef;
        }
        if (!ctor.is(V.undef)) {
            if (!ops.constructor(ctor)) return vm.typeError("Invalid array species");
            return vm.construct(ctor, &.{V.int(len)}, ctor);
        }
    }
    return newArray(vm, len);
}

fn has(vm: *VM, obj: V, i: usize) Error!bool {
    if (obj.isObject()) {
        const arr = Object.from(obj);
        if (arr.data == .array and i < arr.itemSlice().len and !arr.itemSlice()[i].is(V.empty)) return true;
    }
    return objects.has(vm, obj, try indexString(vm, i));
}

pub fn put(vm: *VM, obj: V, i: usize, value: V) Error!void {
    if (obj.isObject()) {
        const arr = Object.from(obj);
        if (arr.data == .array and arr.flags.extensible and arr.array_flags.length_writable and !arr.array_flags.sparse_indices and
            i == arr.itemSlice().len and i <= arr.indexedLength() and i < std.math.maxInt(u32))
        {
            try arr.append(&vm.heap, value);
            if (vm.options.dialect.native_syntax) arr.observeElement(value);
            return;
        }
    }
    _ = try objects.define(vm, obj, try indexString(vm, i), .{ .value = value }, true);
}

fn set(vm: *VM, obj: V, i: usize, value: V) Error!void {
    try vm.set(obj, try indexString(vm, i), value);
}

fn erase(vm: *VM, obj: V, i: usize) Error!void {
    _ = try objects.remove(vm, obj, try indexString(vm, i), true);
}

fn copyIndex(vm: *VM, obj: V, srcIndex: usize, to: usize) Error!void {
    if (try has(vm, obj, srcIndex)) try set(vm, obj, to, try vm.getIndex(obj, srcIndex)) else try erase(vm, obj, to);
}

pub fn relative(vm: *VM, v: V, len: usize, fallback: usize) Error!usize {
    return if (v.is(V.undef)) fallback else ops.relative(try vm.number(v), len);
}

pub fn absolute(vm: *VM, v: V, len: usize) Error!?usize {
    var i = ops.integer(try vm.number(v));
    const size: f64 = @floatFromInt(len);
    if (i < 0) i += size;
    if (i < 0 or i >= size) return null;
    return @intFromFloat(i);
}

fn from(vm: *VM, this: V, args: []const V) Error!V {
    const input = arg(args, 0);
    const callback = arg(args, 1);
    const receiver = arg(args, 2);
    const map = !callback.is(V.undef);
    if (map and !ops.callable(callback)) return vm.typeError("Expected a mapping function");
    if (!map) if (try bulk.from(vm, this, input)) |dst| return dst;
    const method = try iterator.syncMethod(vm, input);
    if (!method.nullish()) {
        if (!ops.callable(method)) return vm.typeError("Iterator method must be callable");
        const dst = if (ops.constructor(this)) try vm.construct(this, &.{}, this) else try newArray(vm, 0);
        const iter = try iterator.fromMethod(vm, input, method);
        errdefer iterator.closeAbrupt(vm, iter);
        var i: usize = 0;
        while (true) : (i += 1) {
            try vm.tick();
            const step = try iterator.next(vm, iter);
            if (step.done) break;
            if (i >= max_length) return vm.typeError("Array too large");
            const value = step.value;
            const item = if (map) try vm.call(callback, receiver, &.{ value, V.int(i) }) else value;
            try put(vm, dst, i, item);
        }
        try vm.set(dst, "length", V.int(i));
        return dst;
    }
    const obj = try objects.box(vm, input);
    const len = try ops.length(vm, try vm.get(obj, "length"));
    const dst = if (ops.constructor(this)) try vm.construct(this, &.{V.int(len)}, this) else try newArray(vm, len);
    for (0..len) |i| {
        try vm.tick();
        const value = try vm.getIndex(obj, i);
        const item = if (map) try vm.call(callback, receiver, &.{ value, V.int(i) }) else value;
        try put(vm, dst, i, item);
    }
    try vm.set(dst, "length", V.int(len));
    return dst;
}

pub fn static(vm: *VM, name: Name, this: V, args: []const V) Error!V {
    if (eq(name, "get [Symbol.species]")) return this;
    if (eq(name, "isArray")) return V.boolean(try isArray(vm, arg(args, 0)));
    if (eq(name, "from")) return from(vm, this, args);
    if (eq(name, "fromAsync")) return @import("array_async.zig").from(vm, this, args);
    const dst = if (ops.constructor(this)) try vm.construct(this, &.{V.int(args.len)}, this) else try newArray(vm, args.len);
    for (args, 0..) |v, i| try put(vm, dst, i, v);
    try vm.set(dst, "length", V.int(args.len));
    return dst;
}

// An array-like object can use integer keys up to 2**53 - 2. For
// actual arrays, length never requires considering keys above 2**32 - 2.
fn indexBelow(key: Name, limit: usize) ?usize {
    if (key.len == 0 or key.len > 16 or (key.len > 1 and key[0] == '0')) return null;
    var value: u64 = 0;
    for (key) |c| {
        if (!std.ascii.isDigit(c)) return null;
        value = 10 * value + (c - '0');
    }
    return if (value < limit) @intCast(value) else null;
}

const Traversal = union(enum) {
    join,
    concat: V,
    gather: *std.ArrayList(usize),
    erase_own,
};

const IndexList = struct {
    keys: []const usize,
    // Gathering stops at the first potential getter. A later call will
    // observe any changes that getter made to the rest of the chain.
    end: usize,
};

// Skip unobservable holes only. A proxy can see every HasProperty or
// deletion. An alias or a conversion in join/concat can change future
// keys and requires the full traversal.
fn sparseIndices(vm: *VM, source: V, start: usize, len: usize, purpose: Traversal) Error!?IndexList {
    if (len - start < 4096 or !source.isObject()) return null;
    if ((purpose == .gather or purpose == .erase_own) and (vm.options.fuel != 0 or vm.options.interrupt != null)) return null;
    const root = Object.from(source);
    if (purpose == .join or purpose == .concat) {
        if (root.data != .array) return null;
    }
    if (root.itemSlice().len -| start >= (len - start) / 2) return null;
    if (purpose == .concat and (!purpose.concat.isObject() or Object.from(purpose.concat).data != .array)) return null;
    var local: std.ArrayList(usize) = .empty;
    const indices = if (purpose == .gather) purpose.gather else &local;
    indices.clearRetainingCapacity();
    var end = len;
    var current = source;
    while (current.isObject()) {
        if (purpose == .concat and current.is(purpose.concat)) return null;
        const obj = Object.from(current);
        if ((obj.data != .array and obj.data != .ordinary) or objects.restricted(vm, current)) return null;
        if (obj.data == .array and start < obj.itemSlice().len) {
            for (obj.itemSlice()[start..@min(end, obj.itemSlice().len)], start..) |item, i| {
                if (item.is(V.empty)) continue;
                if (purpose == .join and item.isObject()) return null;
                try indices.append(vm.temp(), i);
            }
        }
        if (obj.array_flags.sparse_indices) for (obj.props.keys(), 0..) |name, i| {
            const key = indexBelow(name, end) orelse continue;
            if (key < start) continue;
            const prop = obj.props.at(i);
            if (purpose == .join and prop.value.isObject()) return null;
            if (prop.accessor) switch (purpose) {
                .join, .concat => return null,
                .gather => end = key + 1,
                .erase_own => {},
            };
            try indices.append(vm.temp(), key);
        };
        if (purpose == .erase_own) break;
        current = obj.proto;
    }
    std.mem.sortUnstable(usize, indices.items, {}, std.sort.asc(usize));
    var n: usize = 0;
    for (indices.items) |i| {
        if (i >= end) break;
        if (n != 0 and indices.items[n - 1] == i) continue;
        indices.items[n] = i;
        n += 1;
    }
    return .{ .keys = indices.items[0..n], .end = end };
}

const max_join_bytes = ops.max_string_bytes;
fn separators(vm: *VM, out: *text.Bytes, sep: Name, count: usize) Error!void {
    if (count == 0 or sep.len == 0) return;
    if (count > (max_join_bytes -| out.items.len) / sep.len) return vm.rangeError("Invalid string length");
    const dest = try out.addManyAsSlice(vm.temp(), sep.len * count);
    if (sep.len == 1) {
        @memset(dest, sep[0]);
    } else {
        @memcpy(dest[0..sep.len], sep);
        var i = sep.len;
        while (i < dest.len) {
            const n = @min(i, dest.len - i);
            @memcpy(dest[i..][0..n], dest[0..n]);
            i += n;
        }
    }
}

/// Validate all elements before skipping any reads. A hole, accessor or
/// conversion that could run JS needs the ordinary ordered property walk.
fn joinStrings(vm: *VM, array: *Object, len: usize, sep: Name) Error!?V {
    if (array.data != .array or len == 0 or len > array.itemSlice().len or array.array_flags.sparse_indices or
        vm.metered() or vm.options.parent_interrupt != null) return null;
    const parts = array.itemSlice()[0..len];
    const Parts = @import("string_parts.zig");
    const bytes = sep.len *| (len - 1);
    // A large separator can overflow before a later element is read.
    // Leave the order of errors and conversions to the ordinary walk.
    if (bytes > max_join_bytes) return null;
    var measured = Parts{ .bytes = bytes, .units = text.len(sep) * (len - 1) };
    var separate = sep.len != 0;
    for (parts) |part| {
        if (part.nullish()) {
            separate = true;
        } else if (!measured.add(part)) return null;
    }
    if (len == 1 and parts[0].isString()) return parts[0];
    return try vm.heap.fillString(measured.bytes, measured.units, Parts.Writer{
        .items = parts,
        .separator = if (separate) sep else null,
        .integers = measured.integers,
    });
}

pub fn join(vm: *VM, obj: V, len: usize, args: []const V, locale: bool) Error!V {
    const separator = arg(args, 0);
    const sep = if (separator.is(V.undef) or locale) "," else try vm.string(separator);
    const array = Object.from(obj);
    if (array.array_flags.joining) return vm.str("");
    if (!locale) if (try joinStrings(vm, array, len, sep)) |value| return value;
    array.array_flags.joining = true;
    defer array.array_flags.joining = false;
    var s: text.Bytes = .empty;
    if (!locale) if (try sparseIndices(vm, obj, 0, len, .join)) |plan| {
        var emitted: usize = 0;
        for (plan.keys) |i| {
            try vm.tick();
            try separators(vm, &s, sep, i - emitted);
            emitted = i;
            const item = try vm.getIndex(obj, i);
            if (!item.nullish()) try s.appendSlice(vm.temp(), try vm.string(item));
            if (s.items.len > max_join_bytes) return vm.rangeError("Invalid string length");
        }
        try separators(vm, &s, sep, (len - 1) - emitted);
        return vm.str(s.items);
    };
    for (0..len) |i| {
        try vm.tick();
        if (i > 0) try s.appendSlice(vm.temp(), sep);
        const item = try vm.getIndex(obj, i);
        if (!item.nullish()) {
            const value = if (locale) blk: {
                const callee = try vm.get(item, "toLocaleString");
                if (vm.options.dialect.d8 and (callee.isNumber() or callee.isBool()))
                    return vm.typeError(try std.mem.concat(vm.temp(), u8, &.{ if (callee.isNumber()) "number " else "boolean ", try vm.describe(callee), " is not a function" }));
                break :blk try vm.call(callee, item, &.{ arg(args, 0), arg(args, 1) });
            } else item;
            try s.appendSlice(vm.temp(), try vm.string(value));
        }
        if (s.items.len > 128 * 1024 * 1024) return vm.rangeError("Invalid string length");
    }
    return vm.str(s.items);
}

/// Continue a native forEach after an observable change to the input.
/// The captured length and first unvisited index must survive the exit.
pub fn finishForEach(vm: *VM, obj: V, callback: V, start: usize, end: usize, rooted: bool) Error!void {
    for (start..end) |i| {
        try vm.tick();
        if (!try has(vm, obj, i)) continue;
        const args = [_]V{ try vm.getIndex(obj, i), V.int(i), obj };
        _ = if (rooted)
            try vm.callRooted(obj, callback, V.undef, &args, V.undef)
        else
            try vm.call(callback, V.undef, &args);
    }
}

fn callbackParent(vm: *VM, obj: V, args: []const V, dst: V) ?V {
    if (vm.gc_block != 1 or !directArray(vm, obj)) return null;
    if (!dst.is(V.undef) and (!vm.protectors.array_species or !directArray(vm, dst))) return null;
    const f = vm.frame orelse return null;
    const native = f.callback orelse return null;
    if (native.native.family != .array or native.construct or native.console != null or !native.receiver.is(obj)) return null;
    if (!vm.canRootCall(native.callee, obj, args, args[0])) return null;
    return native.callee;
}

fn callbackMethod(vm: *VM, obj: V, len: usize, name: Name, args: []const V) Error!V {
    const callback = arg(args, 0);
    const receiver = arg(args, 1);
    if (!ops.callable(callback)) return vm.typeError("Expected an array callback");
    const map = eq(name, "map");
    const filter = eq(name, "filter");
    const find = std.mem.startsWith(u8, name, "find");
    const want_index = std.mem.endsWith(u8, name, "Index");
    const reverse = std.mem.startsWith(u8, name, "findLast");
    const every = eq(name, "every");
    const some = eq(name, "some");
    const dst = if (map or filter) try create(vm, obj, if (map) len else 0) else V.undef;
    // map collects callback results before selecting the representation
    // of a standard destination. A later object may make an earlier
    // undefined an ordinary packed element.
    const inspect_map = map and vm.options.dialect.native_syntax and vm.protectors.array_species and directArray(vm, obj) and directArray(vm, dst);
    defer if (inspect_map) {
        const out = Object.from(dst);
        out.array_flags.profile = .smi;
        out.array_flags.had_holes = out.indexedLength() != out.itemSlice().len;
        out.observeLiteral(out.itemSlice());
    };
    if (filter and vm.options.dialect.native_syntax and vm.protectors.array_species and directArray(vm, obj) and
        directArray(vm, dst) and !Object.from(obj).array_flags.sparse_indices)
        Object.from(dst).inheritElements(Object.from(obj));
    if (map or filter) {
        if (try @import("execution.zig").arrayCallback(vm, obj, len, callback, if (map) .map else .filter, dst, V.undef)) |result| return result;
    }
    const parent = callbackParent(vm, obj, args, dst);
    var count: usize = 0;
    for (0..len) |k| {
        try vm.tick();
        const i = if (reverse) len - 1 - k else k;
        if (!find and !try has(vm, obj, i)) continue;
        const item = try vm.getIndex(obj, i);
        const inputs = [_]V{ item, V.int(i), obj };
        const value = if (parent) |callee|
            try vm.callRooted(callee, callback, receiver, &inputs, dst)
        else
            try vm.call(callback, receiver, &inputs);
        if (map) {
            try put(vm, dst, i, value);
        } else if (ops.truthy(value)) {
            if (some) return V.yes;
            if (find) return if (want_index) V.int(i) else item;
            if (filter) {
                try put(vm, dst, count, item);
                count += 1;
            }
        } else if (every) return V.no;
    }
    if (some or every) return V.boolean(every);
    if (find and want_index) return V.int(-1);
    return dst;
}

fn reduce(vm: *VM, obj: V, len: usize, reverse: bool, args: []const V) Error!V {
    const callback = arg(args, 0);
    if (!ops.callable(callback)) return vm.typeError("Expected a reducer");
    var acc = if (args.len > 1) args[1] else V.empty;
    if (!reverse) if (try @import("execution.zig").arrayCallback(vm, obj, len, callback, .reduce, V.undef, acc)) |result| return result;
    const parent = callbackParent(vm, obj, args, V.undef);
    for (0..len) |k| {
        try vm.tick();
        const i = if (reverse) len - 1 - k else k;
        if (!try has(vm, obj, i)) continue;
        const item = try vm.getIndex(obj, i);
        const inputs = [_]V{ acc, item, V.int(i), obj };
        acc = if (acc.is(V.empty)) item else if (parent) |callee|
            try vm.callRooted(callee, callback, V.undef, &inputs, V.undef)
        else
            try vm.call(callback, V.undef, &inputs);
    }
    if (acc.is(V.empty)) return vm.typeError("Reduce of empty array with no initial value");
    return acc;
}

pub fn search(vm: *VM, obj: V, len: usize, name: Name, args: []const V) Error!V {
    const value = arg(args, 0);
    const includes = eq(name, "includes");
    const reverse = eq(name, "lastIndexOf");
    const absent = if (includes) V.no else V.int(-1);
    if (len == 0) return absent;
    const offset = if (args.len > 1) ops.integer(try vm.number(args[1])) else if (reverse) @as(f64, @floatFromInt(len - 1)) else 0;
    const size: f64 = @floatFromInt(len);
    if (reverse and offset < -size) return absent;
    const start = @min(len - 1, ops.relative(offset, len));
    const count = if (reverse) start + 1 else len - ops.relative(offset, len);
    // Capture the length once and validate storage after coercion. The
    // array or prototype can change again at every observable getter.
    const fast = @import("array_search.zig");
    const mode: fast.Mode = if (includes) .includes else if (reverse) .last_index_of else .index_of;
    var skipped: usize = 0;
    if (obj.isObject()) {
        const array = Object.from(obj);
        while (skipped < count and fast.eligible(vm, array)) {
            const cursor = if (reverse) start - skipped else start + skipped;
            switch (fast.search(array, mode, value, cursor, count - skipped)) {
                .result => |answer| return answer,
                .accessor => |i| {
                    const v = try vm.getIndex(obj, i);
                    if (includes and ops.sameValueZero(value, v)) return V.yes;
                    if (!includes and ops.strictEqual(value, v)) return V.int(i);
                    skipped = (if (reverse) start - i else i - start) + 1;
                },
            }
        }
    }
    for (skipped..count) |k| {
        try vm.tick();
        const i = if (reverse) start - k else start + k;
        if (!includes and !try has(vm, obj, i)) continue;
        const item = try vm.getIndex(obj, i);
        if (includes and ops.sameValueZero(value, item)) return V.yes;
        if (!includes and ops.strictEqual(value, item)) return V.int(i);
    }
    return absent;
}

fn concat(vm: *VM, obj: V, args: []const V) Error!V {
    if (try bulk.concat(vm, obj, args)) |dst| return dst;
    const dst = try create(vm, obj, 0);
    var count: usize = 0;
    for (0..args.len + 1) |i| {
        const v = if (i == 0) obj else args[i - 1];
        // On an untouched chain, an ordinary array inherits no spread
        // override. A proxy or changed prototype must still see Get.
        const spread = if (vm.protectors.concat_spreadable and vm.protectors.no_elements and directArray(vm, v))
            V.yes
        else if (v.isObject()) try vm.get(v, vm.sym(.isConcatSpreadable).bytes()) else V.no;
        if (if (spread.is(V.undef)) try isArray(vm, v) else ops.truthy(spread)) {
            const len = try ops.length(vm, try vm.get(v, "length"));
            if (len > max_length - count) return vm.typeError("Array too large");
            if (try sparseIndices(vm, v, 0, len, .{ .concat = dst })) |plan| {
                for (plan.keys) |k| {
                    try vm.tick();
                    try put(vm, dst, count + k, try vm.getIndex(v, k));
                }
            } else for (0..len) |k| {
                try vm.tick();
                if (try has(vm, v, k)) try put(vm, dst, count + k, try vm.getIndex(v, k));
            }
            count += len;
        } else {
            if (count == max_length) return vm.typeError("Array too large");
            try put(vm, dst, count, v);
            count += 1;
        }
    }
    try vm.set(dst, "length", V.int(count));
    return dst;
}

fn flatten(vm: *VM, dst: V, count: *usize, obj: V, len: usize, depth: f64, callback: V, receiver: V, level: u32) Error!void {
    if (level >= 256) return vm.rangeError("Array nesting too deep");
    for (0..len) |i| {
        try vm.tick();
        if (!try has(vm, obj, i)) continue;
        var item = try vm.getIndex(obj, i);
        if (!callback.is(V.undef)) item = try vm.call(callback, receiver, &.{ item, V.int(i), obj });
        if (depth > 0 and try isArray(vm, item)) {
            try flatten(vm, dst, count, item, try ops.length(vm, try vm.get(item, "length")), depth - 1, V.undef, V.undef, level + 1);
        } else {
            if (count.* >= max_length) return vm.typeError("Array too large");
            try put(vm, dst, count.*, item);
            count.* += 1;
        }
    }
}

const sorting_impl = @import("array_sort.zig");

const small_sort_size = 32;

fn packedPrefix(array: *Object, length: usize, comptime for_read: bool) bool {
    if (array.data != .array or array.array_flags.sparse_indices or array.itemSlice().len < length or array.indexedLength() < length) return false;
    for (array.itemSlice()[0..length]) |item| {
        if (item.is(V.empty) or (for_read and item.is(V.undef))) return false;
    }
    return true;
}

pub fn canSortPacked(value: V, cmp: V) bool {
    if (!value.isObject() or !cmp.isObject() or Object.from(cmp).functionCode() == null) return false;
    const array = Object.from(value);
    if (array.data != .array) return false;
    const length = array.indexedLength();
    return length <= small_sort_size and packedPrefix(array, length, true);
}

/// The caller checked every index for an own element other than
/// undefined and blocked collection as for an ordinary array method.
pub fn sortPacked(vm: *VM, value: V, cmp: V) Error!void {
    std.debug.assert(vm.gc_block != 0);
    _ = try sortDense(vm, value, Object.from(value).indexedLength(), cmp, false, vm.canRootCallback(cmp));
}

// A pure comparison can operate on private writable storage. All other
// comparisons see a snapshot. Recheck the live prefix before committing
// because a callback can replace the buffer, shrink it or install setters.
fn sortDense(vm: *VM, value: V, length: usize, cmp: V, copy: bool, rootable: bool) Error!V {
    if (length < 2 and !copy) return value;
    const array = Object.from(value);
    const source = array.itemSlice()[0..length];
    if (copy or !array.array_flags.frozen) {
        if (try sorting_impl.Direct.inspect(vm, cmp, source)) |plan| {
            const result = if (copy) try vm.array(source) else value;
            if (!copy) try array.writableElements(&vm.heap, length);
            plan.sort(vm, Object.from(result).itemSlice()[0..length]);
            return result;
        }
    }

    var small: [small_sort_size]V = undefined;
    const items = if (length <= small.len) small[0..length] else try vm.temp().alloc(V, length);
    @memcpy(items, source);
    try sorting_impl.ordinary(vm, items, cmp, if (rootable) value else null);
    if (copy) return vm.array(items);
    if (!array.array_flags.frozen and packedPrefix(array, length, false)) {
        try array.writableElements(&vm.heap, length);
        @memcpy(array.itemSlice()[0..length], items);
    } else {
        for (items, 0..) |item, i| try set(vm, value, i, item);
    }
    return value;
}

fn sort(vm: *VM, obj: V, len: usize, args: []const V, copy: bool) Error!V {
    const cmp = arg(args, 0);
    if (!copy and len <= 1) return obj;
    if (vm.options.dialect.d8 and len > std.math.maxInt(u30)) return vm.rangeError("Invalid array length");
    if (!vm.metered() and vm.options.parent_interrupt == null and !vm.options.dialect.native_syntax and
        vm.heap.budget == null and packedPrefix(Object.from(obj), len, true))
    {
        const parent = !cmp.is(V.undef) and callbackParent(vm, obj, args, V.undef) != null;
        return sortDense(vm, obj, len, cmp, copy, parent);
    }
    const result = if (copy) try newArray(vm, len) else obj;
    var items: std.ArrayList(V) = .empty;
    var start: usize = 0;
    if (!copy) {
        var scratch: std.ArrayList(usize) = .empty;
        while (try sparseIndices(vm, obj, start, len, .{ .gather = &scratch })) |plan| {
            for (plan.keys) |i| {
                try vm.tick();
                try items.append(vm.temp(), try vm.getIndex(obj, i));
            }
            start = plan.end;
            if (start == len) break;
        }
    }
    for (start..len) |i| {
        try vm.tick();
        if (copy or try has(vm, obj, i)) try items.append(vm.temp(), try vm.getIndex(obj, i));
    }
    // Undefined values follow all defined values and precede all holes.
    // Neither kind is exposed to the user comparator.
    var count: usize = 0;
    for (items.items) |item| {
        if (item.is(V.undef)) continue;
        items.items[count] = item;
        count += 1;
    }
    @memset(items.items[count..], V.undef);
    const rootable = !cmp.is(V.undef) and callbackParent(vm, obj, args, V.undef) != null;
    try sorting_impl.ordinary(vm, items.items[0..count], cmp, if (rootable) result else null);
    for (items.items, 0..) |item, i| {
        if (copy) try put(vm, result, i, item) else try set(vm, result, i, item);
    }
    // Comparators and setters may have added or removed keys in the
    // tail. Deletion observes the live receiver and ignores its prototype.
    if (try sparseIndices(vm, obj, items.items.len, len, .erase_own)) |plan| {
        for (plan.keys) |i| try erase(vm, obj, i);
    } else {
        for (items.items.len..len) |i| {
            try vm.tick();
            try erase(vm, obj, i);
        }
    }
    return result;
}

fn reverseArray(vm: *VM, obj: V, len: usize) Error!V {
    for (0..len / 2) |i| {
        try vm.tick();
        const j = len - 1 - i;
        const lo = if (try has(vm, obj, i)) try vm.getIndex(obj, i) else V.empty;
        const hi = if (try has(vm, obj, j)) try vm.getIndex(obj, j) else V.empty;
        if (!hi.is(V.empty)) try set(vm, obj, i, hi) else if (!lo.is(V.empty)) try erase(vm, obj, i);
        if (!lo.is(V.empty)) try set(vm, obj, j, lo) else if (!hi.is(V.empty)) try erase(vm, obj, j);
    }
    return obj;
}

fn splice(vm: *VM, obj: V, len: usize, args: []const V, copy: bool) Error!V {
    const start = try relative(vm, arg(args, 0), len, 0);
    const count = switch (args.len) {
        0 => 0,
        1 => len - start,
        else => @min(len - start, try ops.length(vm, args[1])),
    };
    const insert = args[@min(args.len, 2)..];
    if (insert.len > max_length - (len - count)) return vm.typeError("Array too large");
    const size = len - count + insert.len;
    if (copy) {
        const dst = try newArray(vm, size);
        for (0..size) |i| {
            try vm.tick();
            const v = if (i < start) try vm.getIndex(obj, i) else if (i < start + insert.len) insert[i - start] else try vm.getIndex(obj, i - insert.len + count);
            try put(vm, dst, i, v);
        }
        return dst;
    }
    const removed = try create(vm, obj, count);
    for (0..count) |i| {
        try vm.tick();
        if (try has(vm, obj, start + i)) try put(vm, removed, i, try vm.getIndex(obj, start + i));
    }
    try vm.set(removed, "length", V.int(count));
    if (insert.len < count) {
        for (start..len - count) |i| {
            try vm.tick();
            try copyIndex(vm, obj, i + count, i + insert.len);
        }
        for (0..len - size) |i| try erase(vm, obj, len - 1 - i);
    } else if (insert.len > count) {
        var i = len - count;
        while (i > start) {
            try vm.tick();
            i -= 1;
            try copyIndex(vm, obj, i + count, i + insert.len);
        }
    }
    for (insert, 0..) |v, i| try set(vm, obj, start + i, v);
    try vm.set(obj, "length", V.int(size));
    return removed;
}

pub fn canPush(vm: *VM, arr: *const Object, n: usize) bool {
    return pushable(arr, n) and @import("property_cache.zig").prototypesClear(vm, arr);
}

pub fn pushable(arr: *const Object, n: usize) bool {
    return arr.data == .array and arr.itemSlice().len == arr.indexedLength() and arr.flags.extensible and
        arr.array_flags.length_writable and !arr.array_flags.sparse_indices and n <= std.math.maxInt(u32) - arr.indexedLength();
}
pub inline fn push(vm: *VM, arr: *Object, args: []const V) Error!V {
    const items = arr.itemList();
    // Callers proved pushable and checked the prototype chain. A single
    // element in spare, private storage only needs the GC write barrier.
    // Keep prototype invalidation and copy-on-write in writableElements.
    if (args.len == 1 and items.items.len < items.capacity and
        !arr.array_flags.watched and !arr.array_flags.intrinsic_prototype and
        (arr.elementStorage() == .dynamic or arr.elementStorage() == .embedded))
    {
        arr.remember();
    } else try arr.writableElements(&vm.heap, items.items.len + args.len);
    items.appendSliceAssumeCapacity(args);
    if (vm.options.dialect.native_syntax) for (args) |arg_value| arr.observeElement(arg_value);
    arr.data.array.length = @intCast(items.items.len);
    return V.int(arr.indexedLength());
}

/// No change on a miss. Sparse tails, inherited values and watched
/// arrays go through the full Get/Delete/Set sequence.
pub fn popPacked(arr: *Object) ?V {
    if (arr.data != .array or !arr.array_flags.length_writable or arr.array_flags.sealed or arr.array_flags.sparse_indices or
        arr.array_flags.watched or arr.array_flags.store_barrier or arr.itemSlice().len != arr.indexedLength()) return null;
    if (arr.indexedLength() == 0) return V.undef;
    const last = arr.itemSlice()[arr.indexedLength() - 1];
    if (last.is(V.empty)) return null;
    arr.data.array.length -= 1;
    arr.itemList().items.len = arr.indexedLength();
    return last;
}

pub fn comparatorError(vm: *VM, fn_obj: V) Error {
    const description = vm.describe(fn_obj) catch |err| return err;
    return vm.typeError(std.mem.concat(vm.temp(), u8, &.{ "The comparison function must be either a function or undefined: ", description }) catch return error.OutOfMemory);
}
pub fn invoke(vm: *VM, name: Name, this: V, args: []const V) Error!V {
    const first = arg(args, 0);
    const second = arg(args, 1);
    const third = arg(args, 2);
    const sorting = eq(name, "sort") or eq(name, "toSorted");
    if (sorting and !first.is(V.undef) and !ops.callable(first)) return comparatorError(vm, first);
    const obj = try objects.box(vm, this);
    if (eq(name, "values")) return iterator.create(vm, obj, .values);
    if (eq(name, "keys")) return iterator.create(vm, obj, .keys);
    if (eq(name, "entries")) return iterator.create(vm, obj, .entries);
    if (eq(name, "concat")) return concat(vm, obj, args);
    if (eq(name, "toString")) {
        const fn_value = try vm.get(obj, "join");
        if (fn_value.isObject()) {
            const fun = Object.from(fn_value);
            if (fun.data == .native and fun.realm == vm.realm and fun.data.native.family == .array and eq(fun.data.native.name, "join")) {
                try vm.tick();
                return join(vm, obj, try ops.length(vm, try vm.get(obj, "length")), &.{}, false);
            }
        }
        if (ops.callable(fn_value)) return vm.call(fn_value, obj, &.{});
        return b.objectMethod(vm, "toString", obj, &.{});
    }
    const len = try ops.length(vm, try vm.get(obj, "length"));
    if (eq(name, "join") or eq(name, "toLocaleString")) return join(vm, obj, len, args, eq(name, "toLocaleString"));
    if (eq(name, "at")) return vm.getIndex(obj, (try absolute(vm, first, len)) orelse return V.undef);
    if (eq(name, "includes") or eq(name, "indexOf") or eq(name, "lastIndexOf")) return search(vm, obj, len, name, args);
    if (eq(name, "reduce") or eq(name, "reduceRight")) return reduce(vm, obj, len, eq(name, "reduceRight"), args);
    if (@import("array_move.zig").classify(name)) |kind| {
        if (try @import("array_move.zig").apply(vm, kind, obj, args)) |result| return result;
    }
    if (eq(name, "reverse")) return reverseArray(vm, obj, len);
    if (sorting) return sort(vm, obj, len, args, eq(name, "toSorted"));
    if (eq(name, "splice") or eq(name, "toSpliced")) return splice(vm, obj, len, args, eq(name, "toSpliced"));
    if (eq(name, "with") or eq(name, "toReversed")) {
        const change = eq(name, "with");
        const index = if (change) (try absolute(vm, first, len)) orelse return vm.rangeError("Invalid index") else 0;
        const dst = try newArray(vm, len);
        for (0..len) |i| {
            try vm.tick();
            try put(vm, dst, i, if (change and i == index) second else try vm.getIndex(obj, if (change) i else len - 1 - i));
        }
        if (vm.options.dialect.native_syntax and !change and len != 0) {
            Object.from(dst).array_flags.profile = .object;
            Object.from(dst).array_flags.had_holes = false;
        }
        return dst;
    }
    if (eq(name, "push") or eq(name, "unshift")) {
        const front = eq(name, "unshift");
        if (args.len > max_length - len) return vm.typeError("Array too large");
        const arr = Object.from(obj);
        if (!front and canPush(vm, arr, args.len)) return push(vm, arr, args);
        if (front and args.len > 0) {
            var i = len;
            while (i > 0) {
                try vm.tick();
                i -= 1;
                try copyIndex(vm, obj, i, i + args.len);
            }
        }
        for (args, 0..) |item, i| try set(vm, obj, if (front) i else len + i, item);
        try vm.set(obj, "length", V.int(len + args.len));
        return V.int(len + args.len);
    }
    if (eq(name, "pop") or eq(name, "shift")) {
        if (len == 0) {
            try vm.set(obj, "length", V.zero);
            return V.undef;
        }
        const front = eq(name, "shift");
        // A packed pop shortens the initialized prefix directly. Deleting
        // a slot before shrinking would also record a spurious hole.
        if (!front) if (popPacked(Object.from(obj))) |item| return item;
        const v = try vm.getIndex(obj, if (front) 0 else len - 1);
        if (front) {
            for (1..len) |i| {
                try vm.tick();
                try copyIndex(vm, obj, i, i - 1);
            }
        }
        try erase(vm, obj, len - 1);
        try vm.set(obj, "length", V.int(len - 1));
        return v;
    }
    if (eq(name, "slice")) {
        const start = try relative(vm, first, len, 0);
        const end = try relative(vm, second, len, len);
        const size = end -| start;
        if (try bulk.slice(vm, obj, start, size)) |dst| return dst;
        const dst = try create(vm, obj, size);
        for (0..size) |i| {
            try vm.tick();
            if (try has(vm, obj, i + start)) try put(vm, dst, i, try vm.getIndex(obj, i + start));
        }
        try vm.set(dst, "length", V.int(size));
        return dst;
    }
    if (eq(name, "fill")) {
        const start = try relative(vm, second, len, 0);
        const end = try relative(vm, third, len, len);
        for (start..@max(start, end)) |i| {
            try vm.tick();
            try set(vm, obj, i, first);
        }
        return obj;
    }
    if (eq(name, "copyWithin")) {
        const target = try relative(vm, first, len, 0);
        const start = try relative(vm, second, len, 0);
        const end = try relative(vm, third, len, len);
        const size = @min(end -| start, len - target);
        const reverse = start < target and target < start + size;
        for (0..size) |i| {
            try vm.tick();
            const k = if (reverse) size - 1 - i else i;
            try copyIndex(vm, obj, start + k, target + k);
        }
        return obj;
    }
    if (eq(name, "flat") or eq(name, "flatMap")) {
        const map = eq(name, "flatMap");
        if (map and !ops.callable(first)) return vm.typeError("Expected a mapping function");
        const depth = if (map or first.is(V.undef)) 1 else ops.integer(try vm.number(first));
        const dst = try create(vm, obj, 0);
        var count: usize = 0;
        try flatten(vm, dst, &count, obj, len, depth, if (map) first else V.undef, second, 0);
        return dst;
    }
    return callbackMethod(vm, obj, len, name, args);
}
