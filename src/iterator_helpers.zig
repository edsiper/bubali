//! Iterator records cache next at construction, while return is looked up
//! only when closing. A failed step and a failed callback have different
//! closing semantics. Keep those paths separate throughout the helpers.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const mem = @import("heap.zig");
const Name = mem.Name;
const Object = mem.Object;
const Helper = mem.Helper;
const V = @import("value.zig").Value;
const objects = @import("objects.zig");
const ops = @import("operations.zig");
const iter = @import("iterator.zig");
const Step = iter.Result;
const text = @import("text.zig");
const eq = text.eq;
const b = @import("builtins.zig");
const arg = b.arg;

pub fn install(vm: *VM) Error!void {
    const proto = vm.proto(.iterator);
    const ctor = try b.native(vm, .iterator_helper, "Iterator", 0, V.undef);
    Object.from(ctor).data.native.constructible = true;
    try vm.builtin(vm.realm.global, "Iterator", ctor);
    try Object.from(ctor).put(vm.a, "prototype", .constant(proto));
    try b.methods(vm, ctor, .iterator_helper, &.{ .{ "from", 1 }, .{ "concat", 0 }, .{ "zip", 1 }, .{ "zipKeyed", 1 } });
    try b.methods(vm, proto, .iterator_helper, &.{
        .{ "map", 1 },   .{ "filter", 1 }, .{ "flatMap", 1 }, .{ "drop", 1 },    .{ "take", 1 }, .{ "toArray", 0 },  .{ "reduce", 1 },
        .{ "every", 1 }, .{ "some", 1 },   .{ "find", 1 },    .{ "forEach", 1 }, .{ "join", 1 }, .{ "includes", 1 },
    });
    if (!vm.options.dialect.d8) try b.methods(vm, proto, .iterator_helper, &.{ .{ "chunks", 1 }, .{ "windows", 1 } });
    try b.symbolMethod(vm, proto, .dispose, try b.native(vm, .iterator_helper, "[Symbol.dispose]", 0, V.undef));
    const tag = vm.sym(.toStringTag);
    try Object.from(proto).put(vm.a, tag.bytes(), .{
        .accessor = true,
        .symbol = tag,
        .enumerable = false,
        .writable = false,
        .get = try b.native(vm, .iterator_helper, "get [Symbol.toStringTag]", 0, try vm.str("Iterator")),
        .set = try b.native(vm, .iterator_helper, "set [Symbol.toStringTag]", 1, tag),
    });
    try Object.from(proto).put(vm.a, "constructor", .{
        .accessor = true,
        .enumerable = false,
        .writable = false,
        .get = try b.native(vm, .iterator_helper, "get constructor", 0, ctor),
        .set = try b.native(vm, .iterator_helper, "set constructor", 1, try vm.str("constructor")),
    });
    inline for (.{ rt.Proto.iterator_wrapper, rt.Proto.iterator_helper }) |id| {
        const object = try vm.object(.iterator, .ordinary);
        vm.setProto(id, object);
        if (id == .iterator_helper) try b.tagObject(vm, object, "Iterator Helper");
        try vm.builtin(object, "next", try b.native(vm, .iterator_helper, "next", 0, V.boolean(id == .iterator_wrapper)));
        try vm.builtin(object, "return", try b.native(vm, .iterator_helper, "return", 0, V.boolean(id == .iterator_wrapper)));
    }
}

pub fn direct(vm: *VM, value: V) Error!V {
    if (!value.isObject()) return vm.typeError("Iterator must be an object");
    const wrapped = try iter.create(vm, value, .custom);
    Object.from(wrapped).data.iterator.next_method = try vm.get(value, "next");
    return wrapped;
}

fn flattenable(vm: *VM, value: V, allow_string: bool) Error!V {
    if (!value.isObject() and !(allow_string and value.isString())) return vm.typeError("Expected an iterable object");
    const method = try vm.get(value, vm.sym(.iterator).bytes());
    return direct(vm, if (method.nullish()) value else try vm.call(method, value, &.{}));
}

fn from(vm: *VM, input: V) Error!V {
    const wrapped = try flattenable(vm, input, true);
    const value = Object.from(wrapped).data.iterator.target;
    var walk: objects.PrototypeWalk = .{};
    var proto = try walk.next(vm, value);
    while (proto.isObject()) : (proto = try walk.next(vm, proto)) {
        try vm.tick();
        if (proto.is(vm.proto(.iterator))) return value;
    }
    Object.from(wrapped).replacePrototype(vm.proto(.iterator_wrapper));
    return wrapped;
}

fn wrapper(vm: *VM, this: V, close: bool) Error!V {
    if (!this.isObject() or Object.from(this).data != .iterator or Object.from(this).data.iterator.kind != .custom) return vm.typeError("Expected an iterator wrapper");
    const record = Object.from(this).data.iterator;
    if (!close) return vm.call(record.next_method, record.target, &.{});
    const method = try vm.get(record.target, "return");
    return if (method.nullish()) iter.result(vm, .{}) else vm.call(method, record.target, &.{});
}

fn closeAbrupt(vm: *VM, record: V) void {
    const err = vm.exception;
    iter.close(vm, record) catch {};
    vm.exception = err;
}

fn validate(vm: *VM, name: Name, this: V, value: V, undersized: V) Error!V {
    errdefer {
        const exception = vm.exception;
        const cleanup = vm.get(this, "return") catch V.undef;
        if (ops.callable(cleanup)) _ = vm.call(cleanup, this, &.{}) catch {};
        vm.exception = exception;
    }
    if (eq(name, "drop") or eq(name, "take")) {
        const n = try vm.number(value);
        const limit = ops.integer(n);
        if (std.math.isNan(n) or limit < 0 or (limit != text.inf and limit > 9007199254740991.0)) return vm.rangeError("Invalid iterator limit");
        return V.num(limit);
    }
    if (eq(name, "chunks") or eq(name, "windows")) {
        if (!value.isNumber() or !std.math.isFinite(value.asNum()) or @trunc(value.asNum()) != value.asNum()) return vm.typeError("Expected integer size");
        if (value.asNum() < 1 or value.asNum() > 4294967295.0) return vm.rangeError("Invalid size");
        if (eq(name, "windows") and !undersized.is(V.undef) and !(undersized.isString() and (eq(undersized.bytes(), "only-full") or eq(undersized.bytes(), "allow-partial")))) return vm.typeError("Invalid window option");
        return value;
    }
    if (eq(name, "includes")) {
        if (value.is(V.undef)) return V.zero;
        if (!value.isNumber() or @trunc(value.asNum()) != value.asNum()) return vm.typeError("Expected integer skip count");
        const n = value.asNum();
        if (n < 0 or (n != text.inf and n > 9007199254740991.0)) return vm.rangeError("Invalid skip count");
        return value;
    }
    if (eq(name, "join")) return if (value.is(V.undef)) vm.str(",") else vm.str(try vm.string(value));
    if (!eq(name, "toArray") and !ops.callable(value)) return vm.typeError("Expected function");
    return value;
}

fn skip(vm: *VM, record: V) Error!bool {
    const it = Object.from(record).data.iterator;
    if (it.done) return true;
    const step = try vm.call(it.next_method, it.target, &.{});
    if (!step.isObject()) return vm.typeError("Invalid iterator result");
    it.done = ops.truthy(try vm.get(step, "done"));
    return it.done;
}

fn consume(vm: *VM, name: Name, record: V, arg0: V, args: []const V) Error!V {
    const array = eq(name, "toArray");
    const reduce = eq(name, "reduce");
    const join = eq(name, "join");
    const some = eq(name, "some");
    const every = eq(name, "every");
    const find = eq(name, "find");
    const includes = eq(name, "includes");
    var count: f64 = if (includes) arg0.asNum() else 0;
    const result = if (array) try vm.array(&.{}) else V.undef;
    var acc = if (args.len >= 2) args[1] else V.empty;
    var out: text.Bytes = .empty;
    var i: usize = 0;
    while (true) : (i += 1) {
        try vm.tick();
        if (count > 0) {
            if (try skip(vm, record)) return V.no;
            count -= 1;
            continue;
        }
        const step = try iter.next(vm, record);
        if (step.done) break;
        const item = step.value;
        errdefer closeAbrupt(vm, record);
        if (array) {
            try Object.from(result).append(&vm.heap, item);
        } else if (reduce) {
            acc = if (acc.is(V.empty)) item else try vm.call(arg0, V.undef, &.{ acc, item, V.int(i) });
        } else if (join) {
            if (i != 0) try out.appendSlice(vm.temp(), arg0.bytes());
            if (!item.nullish()) try out.appendSlice(vm.temp(), try vm.string(item));
            if (out.items.len > 128 * 1024 * 1024) return vm.rangeError("Invalid string length");
        } else {
            const hit = if (includes) ops.sameValueZero(arg(args, 0), item) else ops.truthy(try vm.call(arg0, V.undef, &.{ item, V.int(i) }));
            if ((hit and (find or some or includes)) or (!hit and every)) {
                try iter.close(vm, record);
                return if (find) item else V.boolean(hit);
            }
        }
    }
    if (reduce) return if (acc.is(V.empty)) vm.typeError("Reduce of empty iterator") else acc;
    if (some or every or includes) return V.boolean(every);
    if (join) return vm.str(out.items);
    return result;
}

fn concat(vm: *VM, args: []const V) Error!V {
    const result = try vm.object(.iterator_helper, .{ .helper = .{ .kind = .concat } });
    for (args) |v| {
        if (!v.isObject()) return vm.typeError("Expected an iterable object");
        const method = try vm.get(v, vm.sym(.iterator).bytes());
        if (!ops.callable(method)) return vm.typeError("No iterator method");
        try Object.from(result).itemList().appendSlice(vm.heap.payloadAllocator(), &.{ v, method });
    }
    return result;
}

fn concatNext(vm: *VM, obj: *Object) Error!Step {
    const h = obj.data.helper;
    while (true) {
        try vm.tick();
        if (h.inner.is(V.undef)) {
            if (h.index >= obj.itemSlice().len) return .{};
            const value = obj.itemSlice()[h.index];
            const method = obj.itemSlice()[h.index + 1];
            h.index += 2;
            h.inner = try direct(vm, try vm.call(method, value, &.{}));
        }
        const step = try iter.next(vm, h.inner);
        if (!step.done) return step;
        h.inner = V.undef;
    }
}

fn lazyNext(vm: *VM, obj: *Object) Error!Step {
    const h = obj.data.helper;
    const source = h.source;
    switch (h.kind) {
        .concat => return concatNext(vm, obj),
        .zip, .zipKeyed => return zipNext(vm, obj),
        .drop => {
            while (h.remaining > 0) : (h.remaining -= 1) {
                try vm.tick();
                if (try skip(vm, source)) return .{};
            }
            return iter.next(vm, source);
        },
        .take => {
            if (h.remaining == 0) {
                try iter.close(vm, source);
                return .{};
            }
            h.remaining -= 1;
            return iter.next(vm, source);
        },
        .chunks, .windows => {
            const size: usize = @intFromFloat(h.remaining);
            const window = h.kind == .windows;
            if (window and obj.itemSlice().len == size) _ = obj.itemList().orderedRemove(0);
            while (obj.itemSlice().len < size) {
                try vm.tick();
                const step = try iter.next(vm, source);
                if (step.done) {
                    if (obj.itemSlice().len == 0 or (window and (!h.callback.is(V.yes) or h.index > 0))) return .{};
                    break;
                }
                try obj.itemList().append(vm.heap.payloadAllocator(), step.value);
            }
            const result = try vm.array(obj.itemSlice());
            h.index += 1;
            if (!window or obj.itemSlice().len < size) obj.itemList().clearRetainingCapacity();
            return .{ .value = result, .done = false };
        },
        .map, .filter, .flatMap => {
            while (true) {
                try vm.tick();
                if (!h.inner.is(V.undef)) {
                    errdefer closeAbrupt(vm, source);
                    const part = try iter.next(vm, h.inner);
                    if (!part.done) return part;
                    h.inner = V.undef;
                }
                const step = try iter.next(vm, source);
                if (step.done) return .{};
                errdefer closeAbrupt(vm, source);
                const result = try vm.call(h.callback, V.undef, &.{ step.value, V.int(h.index) });
                h.index += 1;
                if (h.kind == .map) return .{ .value = result, .done = false };
                if (h.kind == .flatMap) {
                    h.inner = try flattenable(vm, result, false);
                } else if (ops.truthy(result)) return step;
            }
        },
    }
}

// One triplet per input, in iteration order: key, iterator record, padding.
// The helper's item storage keeps every live input reachable between calls.
fn zipClose(vm: *VM, obj: *Object) Error!void {
    var i = obj.itemSlice().len;
    var failure: ?Error = null;
    while (i > 0) {
        i -= 3;
        const record = obj.itemSlice()[i + 1];
        if (failure != null) closeAbrupt(vm, record) else iter.close(vm, record) catch |err| {
            failure = err;
        };
    }
    if (failure) |err| return err;
}

fn zipAbrupt(vm: *VM, obj: *Object) void {
    const original = vm.exception;
    zipClose(vm, obj) catch {};
    vm.exception = original;
}

fn zip(vm: *VM, args: []const V, keyed: bool) Error!V {
    const source = arg(args, 0);
    if (!source.isObject()) return vm.typeError("Expected an object of iterables");
    const options = arg(args, 1);
    var mode: @FieldType(Helper, "mode") = .shortest;
    var padding = V.undef;
    if (!options.is(V.undef)) {
        if (!options.isObject()) return vm.typeError("Invalid options");
        const option = try vm.get(options, "mode");
        if (!option.is(V.undef)) {
            if (!option.isString()) return vm.typeError("Invalid mode");
            mode = std.meta.stringToEnum(@TypeOf(mode), option.bytes()) orelse return vm.typeError("Invalid mode");
        }
        if (mode == .longest) {
            padding = try vm.get(options, "padding");
            if (!padding.is(V.undef) and !padding.isObject()) return vm.typeError("Invalid padding");
        }
    }
    const result = try vm.object(.iterator_helper, .{ .helper = .{ .kind = if (keyed) .zipKeyed else .zip, .mode = mode } });
    const obj = Object.from(result);
    var input = V.undef;
    errdefer {
        zipAbrupt(vm, obj);
        if (!input.is(V.undef)) closeAbrupt(vm, input);
    }
    if (keyed) {
        for (try objects.keys(vm, source, false, .all)) |key| {
            const desc = (try objects.own(vm, source, key.bytes())) orelse continue;
            if (!desc.enumerable) continue;
            const item = try vm.get(source, key.bytes());
            if (item.is(V.undef)) continue;
            try obj.itemList().appendSlice(vm.heap.payloadAllocator(), &.{ key, try flattenable(vm, item, false), V.undef });
        }
    } else {
        input = try iter.from(vm, source, false);
        while (true) {
            try vm.tick();
            const step = iter.next(vm, input) catch |err| {
                input = V.undef;
                return err;
            };
            if (step.done) break;
            try obj.itemList().appendSlice(vm.heap.payloadAllocator(), &.{ V.undef, try flattenable(vm, step.value, false), V.undef });
        }
    }
    if (!padding.is(V.undef)) {
        const pads = if (keyed) V.undef else try iter.from(vm, padding, false);
        var i: usize = 0;
        while (i < obj.itemSlice().len) : (i += 3) {
            obj.itemSlice()[i + 2] = if (keyed) try vm.get(padding, obj.itemSlice()[i].bytes()) else (try iter.next(vm, pads)).value;
        }
        if (!keyed) try iter.close(vm, pads);
    }
    return result;
}

fn zipNext(vm: *VM, obj: *Object) Error!Step {
    const items = obj.itemSlice();
    if (items.len == 0) return .{};
    const h = obj.data.helper;
    const keyed = h.kind == .zipKeyed;
    const result = if (keyed) try vm.heap.object(V.nil, .ordinary) else try vm.array(&.{});
    var any = false;
    var i: usize = 0;
    errdefer zipAbrupt(vm, obj);
    while (i < items.len) : (i += 3) {
        const record = items[i + 1];
        const step = iter.next(vm, record) catch |err| {
            Object.from(record).data.iterator.done = true;
            return err;
        };
        if (step.done) switch (h.mode) {
            .shortest => {
                try zipClose(vm, obj);
                return .{};
            },
            .strict => {
                if (i != 0) return vm.typeError("Iterators have different lengths");
                var j: usize = 3;
                while (j < items.len) : (j += 3) {
                    const rest = items[j + 1];
                    const done = skip(vm, rest) catch |err| {
                        Object.from(rest).data.iterator.done = true;
                        return err;
                    };
                    if (!done) return vm.typeError("Iterators have different lengths");
                }
                return .{};
            },
            .longest => {},
        } else any = true;
        const value = if (step.done) items[i + 2] else step.value;
        if (keyed) {
            const key = items[i];
            try Object.from(result).put(vm.a, key.bytes(), .{ .value = value, .symbol = objects.keySymbol(key) });
        } else try Object.from(result).append(&vm.heap, value);
    }
    return if (any) .{ .value = result, .done = false } else .{};
}

fn resumeHelper(vm: *VM, this: V, closing: bool) Error!V {
    if (!this.isObject() or Object.from(this).data != .helper) return vm.typeError("Expected iterator helper");
    const obj = Object.from(this);
    const h = obj.data.helper;
    if (h.done) return iter.result(vm, .{});
    if (h.running) return vm.typeError("Iterator is already executing");
    h.running = true;
    defer h.running = false;
    errdefer h.done = true;
    if (closing) {
        if (!h.started) h.done = true;
        if (h.kind == .zip or h.kind == .zipKeyed) {
            try zipClose(vm, obj);
        } else {
            if (!h.inner.is(V.undef)) {
                errdefer if (!h.source.is(V.undef)) closeAbrupt(vm, h.source);
                try iter.close(vm, h.inner);
            }
            if (!h.source.is(V.undef)) try iter.close(vm, h.source);
        }
        h.done = true;
        return iter.result(vm, .{});
    }
    h.started = true;
    const step = try lazyNext(vm, obj);
    h.done = step.done;
    return iter.result(vm, step);
}

pub fn invoke(vm: *VM, n: mem.Native, callee: V, this: V, args: []const V, target: V) Error!V {
    const name = n.name;
    if (eq(name, "Iterator")) {
        if (target.is(V.undef) or target.is(callee)) return vm.typeError("Iterator is an abstract constructor");
        return vm.heap.object(try vm.prototypeFrom(target, .iterator), .ordinary);
    }
    if (eq(name, "from")) return from(vm, arg(args, 0));
    if (eq(name, "concat")) return concat(vm, args);
    if (eq(name, "zip") or eq(name, "zipKeyed")) return zip(vm, args, eq(name, "zipKeyed"));
    if (std.mem.startsWith(u8, name, "get ")) return n.data;
    if (std.mem.startsWith(u8, name, "set ")) {
        if (!this.isObject() or this.is(vm.proto(.iterator))) return vm.typeError("Invalid receiver");
        const key = n.data;
        if (try objects.own(vm, this, key.bytes()) == null) {
            _ = try objects.define(vm, this, key.bytes(), .{ .value = arg(args, 0), .symbol = objects.keySymbol(key) }, true);
        } else try vm.set(this, key.bytes(), arg(args, 0));
        return V.undef;
    }
    if (eq(name, "[Symbol.dispose]")) {
        const method = try vm.get(this, "return");
        if (!method.nullish()) _ = try vm.call(method, this, &.{});
        return V.undef;
    }
    if (eq(name, "next") or eq(name, "return")) {
        const closing = eq(name, "return");
        return if (n.data.is(V.yes)) wrapper(vm, this, closing) else resumeHelper(vm, this, closing);
    }
    if (!this.isObject()) return vm.typeError("Iterator must be an object");
    const param = try validate(vm, name, this, arg(args, if (eq(name, "includes")) 1 else 0), arg(args, 1));
    const record = try direct(vm, this);
    if (std.meta.stringToEnum(@FieldType(Helper, "kind"), name)) |kind| {
        const callback = if (kind == .windows) V.boolean(arg(args, 1).isString() and eq(args[1].bytes(), "allow-partial")) else param;
        return vm.object(.iterator_helper, .{ .helper = .{ .kind = kind, .source = record, .callback = callback, .remaining = if (param.isNumber()) param.asNum() else 0 } });
    }
    return consume(vm, name, record, param, args);
}
