//! Class and element decorators. Expressions and property keys are evaluated
//! by the compiler in source order. The runtime then applies decorators in
//! reverse order, with separate queues for field and extra initializers.
const std = @import("std");
const bc = @import("bytecode.zig");
const mem = @import("heap.zig");
const rt = @import("vm.zig");
const VM = rt.Engine;
const V = bc.Value;
const Err = rt.Error;
const Object = mem.Object;
const b = @import("builtins.zig");
const ops = @import("operations.zig");
const objects = @import("objects.zig");
const eq = @import("text.zig").eq;
const exec = @import("execution.zig");
const Kind = @FieldType(bc.ClassElement, "kind");

fn list(vm: *VM, initial: []const V) Err!V {
    const value = try vm.heap.object(V.nil, .ordinary);
    try Object.from(value).items.appendSlice(vm.heap.payloadAllocator(), initial);
    return value;
}

fn items(value: V) []V {
    return Object.from(value).items.items;
}

fn append(vm: *VM, dst: V, entry: V) Err!void {
    Object.from(dst).remember();
    try Object.from(dst).items.append(vm.heap.payloadAllocator(), entry);
}

fn callable(vm: *VM, fn_value: V) Err!void {
    if (!ops.callable(fn_value)) return vm.typeError("Expected a callable decorator result");
}

pub fn invoke(vm: *VM, n: mem.Native, this: V, args: []const V) Err!V {
    const arg = b.arg(args, 0);
    if (eq(n.name, "addInitializer")) {
        const state = items(n.data);
        if (!state[0].is(V.yes)) return vm.typeError("Decorator has already returned");
        try callable(vm, arg);
        try append(vm, state[1], arg);
        return V.undef;
    }
    if (eq(n.name, "has")) {
        if (!arg.isObject()) return vm.typeError("Expected object for decorator access");
        return V.boolean(try objects.has(vm, arg, n.data.bytes()));
    }
    if (eq(n.name, "get")) return vm.get(arg, n.data.bytes());
    if (eq(n.name, "set")) {
        _ = try objects.set(vm, arg, n.data.bytes(), b.arg(args, 1), arg, true, objects.keySymbol(n.data));
        return V.undef;
    }
    if (eq(n.name, "read")) return vm.get(this, n.data.bytes());
    try vm.set(this, n.data.bytes(), arg);
    return V.undef;
}

fn accessObject(vm: *VM, key: V, kind: Kind) Err!V {
    const access = try vm.object(.object, .ordinary);
    try vm.put(access, "has", try b.native(vm, .decorator, "has", 1, key));
    if (kind != .setter) try vm.put(access, "get", try b.native(vm, .decorator, "get", 1, key));
    if (kind == .field or kind == .setter or kind == .accessor) try vm.put(access, "set", try b.native(vm, .decorator, "set", 2, key));
    return access;
}

const Element = struct {
    key: V,
    static: bool = false,
    kind: ?Kind = null,
    value: V,
    get: V = V.undef,
    set: V = V.undef,
    backing: V = V.undef,
    transforms: V = V.undef,
    extra: V,
    inferred: bool = false,

    fn context(el: *const Element, vm: *VM, metadata: V, token: V) Err!V {
        const ctx = try vm.object(.object, .ordinary);
        const private = objects.private(el.key.bytes());
        try vm.put(ctx, "kind", try vm.str(if (el.kind) |k| @tagName(k) else "class"));
        try vm.put(ctx, "name", if (private) try vm.str(ops.symbolDescription(el.key) orelse "") else el.key);
        if (el.kind) |k| {
            try vm.put(ctx, "static", V.boolean(el.static));
            try vm.put(ctx, "private", V.boolean(private));
            try vm.put(ctx, "access", try accessObject(vm, el.key, k));
        }
        try vm.put(ctx, "metadata", metadata);
        try vm.put(ctx, "addInitializer", try b.native(vm, .decorator, "addInitializer", 1, token));
        return ctx;
    }

    fn decorate(el: *Element, vm: *VM, funcs: V, metadata: V) Err!void {
        if (funcs.is(V.undef)) return;
        const entries = items(funcs);
        var i = entries.len;
        while (i != 0) {
            i -= 2;
            const token = try list(vm, &.{ V.yes, el.extra });
            defer items(token)[0] = V.no;
            const ctx = try el.context(vm, metadata, token);
            const input = if (el.kind == .field) V.undef else if (el.kind == .accessor) blk: {
                const pair = try vm.object(.object, .ordinary);
                try vm.put(pair, "get", el.get);
                try vm.put(pair, "set", el.set);
                break :blk pair;
            } else el.value;
            const value = try vm.call(entries[i], entries[i + 1], &.{ input, ctx });
            if (value.is(V.undef)) continue;
            if (el.kind == .accessor) {
                if (!value.isObject()) return vm.typeError("Expected accessor decorator result object");
                const get = try vm.get(value, "get");
                if (!get.is(V.undef)) {
                    try callable(vm, get);
                    el.get = get;
                }
                const set = try vm.get(value, "set");
                if (!set.is(V.undef)) {
                    try callable(vm, set);
                    el.set = set;
                }
                const init = try vm.get(value, "init");
                if (!init.is(V.undef)) {
                    try callable(vm, init);
                    try append(vm, el.transforms, init);
                }
            } else {
                try callable(vm, value);
                if (el.kind == .field) try append(vm, el.transforms, value) else el.value = value;
            }
        }
    }

    fn method(el: Element, vm: *VM, ctor: V, proto: V, kind: bc.PropertyKind, value: V) Err!void {
        if (objects.private(el.key.bytes())) {
            const flags = @backingInt(kind);
            if (el.static) return exec.installField(vm, ctor, el.key, value, flags);
            return record(vm, ctor, el.key, value, flags);
        }
        const target = if (el.static) ctor else proto;
        var d = mem.Descriptor{ .value = value, .enumerable = false, .symbol = objects.keySymbol(el.key) };
        if (kind == .getter or kind == .setter) {
            d.value = V.undef;
            d.accessor = true;
            d.writable = false;
            if (try objects.own(vm, target, el.key.bytes())) |prev| {
                d.get = prev.get;
                d.set = prev.set;
            }
            if (kind == .getter) d.get = value else d.set = value;
        }
        _ = try objects.define(vm, target, el.key.bytes(), d, true);
    }
};

fn record(vm: *VM, ctor: V, key: V, value: V, flags: u8) Err!void {
    try Object.from(ctor).addField(vm.a, key, value, flags);
}

pub fn extras(vm: *VM, receiver: V, initializers: V) Err!void {
    for (items(initializers)) |callback| _ = try vm.call(callback, receiver, &.{});
}

pub fn initialize(vm: *VM, receiver: V, key: V, record_value: V) Err!void {
    const parts = items(record_value);
    var value = try vm.call(parts[0], receiver, &.{});
    if (parts[4].is(V.yes)) try exec.setFunctionName(vm, value, key, .normal);
    const transforms = items(parts[1]);
    var i = transforms.len;
    while (i > 0) {
        i -= 1;
        value = try vm.call(transforms[i], receiver, &.{value});
    }
    const dest = if (parts[3].is(V.undef)) key else parts[3];
    if (objects.private(dest.bytes())) {
        const obj = Object.from(receiver);
        if (!obj.extensible or obj.props.contains(dest.bytes())) return vm.typeError("Cannot add private field");
        try obj.put(vm.a, dest.bytes(), .{ .symbol = dest, .enumerable = false, .configurable = false, .value = value });
    } else _ = try objects.define(vm, receiver, dest.bytes(), .{ .value = value, .symbol = objects.keySymbol(dest) }, true);
    try extras(vm, receiver, parts[2]);
}

fn group(entry: bc.ClassElement) u8 {
    const field = entry.kind == .field or entry.kind == .accessor;
    return @as(u8, if (field) 2 else 0) + @as(u8, @intFromBool(!entry.static));
}

pub fn apply(vm: *VM, frame: *rt.Frame, ins: bc.Inst) Err!V {
    const regs = frame.registers;
    const ctor = regs[ins.a];
    const proto = regs[ins.b];
    const elements = frame.code.class_plans[ins.c];
    const inherited = try vm.get(Object.from(ctor).proto, vm.sym(.metadata).bytes());
    const metadata = try vm.heap.object(if (inherited.isObject()) inherited else V.nil, .ordinary);
    const static_extra = try list(vm, &.{});
    const instance_extra = try list(vm, &.{});
    const decorated = try vm.temp().alloc(Element, elements.len);
    const fields = try vm.temp().alloc(V, elements.len);
    @memset(fields, V.undef);
    for (0..4) |pass| {
        for (elements, 0..) |entry, i| {
            if (entry.kind == .block or group(entry) != pass) continue;
            var el = Element{
                .key = regs[entry.key],
                .value = regs[entry.value],
                .kind = entry.kind,
                .static = entry.static,
                .extra = if (entry.static) static_extra else instance_extra,
                .inferred = entry.inferred,
            };
            Object.from(el.value).setHome(if (entry.static) ctor else proto);
            if (pass >= 2) {
                el.extra = try list(vm, &.{});
                el.transforms = try list(vm, &.{});
            }
            if (entry.kind == .accessor) {
                vm.symbol_counter += 1;
                el.backing = try vm.heap.string(try std.fmt.allocPrint(vm.temp(), "\xfe{d}:accessor", .{vm.symbol_counter}), true);
                el.get = try b.native(vm, .decorator, "read", 0, el.backing);
                el.set = try b.native(vm, .decorator, "write", 1, el.backing);
                try exec.setFunctionName(vm, el.get, el.key, .getter);
                try exec.setFunctionName(vm, el.set, el.key, .setter);
            }
            try el.decorate(vm, if (entry.decorators == bc.none) V.undef else regs[entry.decorators], metadata);
            decorated[i] = el;
            if (pass >= 2) fields[i] = try list(vm, &.{ el.value, el.transforms, el.extra, el.backing, V.boolean(el.inferred) });
        }
    }
    // Decoration is grouped. Property definitions still obey source order,
    // including collisions between hand-written and generated accessors.
    for (elements, 0..) |entry, i| {
        if (entry.kind == .block) continue;
        const el = decorated[i];
        switch (entry.kind) {
            .method => try el.method(vm, ctor, proto, .method, el.value),
            .getter => try el.method(vm, ctor, proto, .getter, el.value),
            .setter => try el.method(vm, ctor, proto, .setter, el.value),
            .accessor => {
                try el.method(vm, ctor, proto, .getter, el.get);
                try el.method(vm, ctor, proto, .setter, el.set);
            },
            else => {},
        }
    }
    if (items(instance_extra).len > 0) try record(vm, ctor, V.undef, instance_extra, 16);
    for (elements, fields) |entry, field| {
        if (!entry.static and !field.is(V.undef)) try record(vm, ctor, regs[entry.key], field, 8);
    }
    var class = Element{ .key = regs[ins.d], .value = ctor, .extra = try list(vm, &.{}) };
    if (ins.e != bc.none) try class.decorate(vm, regs[ins.e], metadata);
    const symbol = vm.sym(.metadata);
    _ = try objects.define(vm, class.value, symbol.bytes(), .{ .symbol = symbol, .value = metadata, .enumerable = false }, true);
    try extras(vm, ctor, static_extra);
    for (elements, fields) |entry, field| {
        if (!entry.static) continue;
        if (entry.kind == .block) {
            Object.from(regs[entry.value]).setHome(ctor);
            _ = try vm.call(regs[entry.value], ctor, &.{});
        } else if (!field.is(V.undef)) try initialize(vm, ctor, regs[entry.key], field);
    }
    try extras(vm, class.value, class.extra);
    return class.value;
}
