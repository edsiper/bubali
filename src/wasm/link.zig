//! Resolve imports in source order, allocate the instance, evaluate
//! initializers, apply active segments, then invoke the optional start.
const std = @import("std");
const w = @import("types.zig");
const store = @import("store.zig");
const run = @import("run.zig");
const memory = @import("memory.zig");
const rt = @import("../vm.zig");
const mem = @import("../heap.zig");
const strings = @import("strings.zig");
const text = @import("../text.zig");
const b = @import("../builtins.zig");
const ops = @import("../operations.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("../value.zig").Value;
const Object = mem.Object;
const Instance = store.Instance;
const Type = w.Type;

pub fn wrap(vm: *VM, m: *w.Module) Error!V {
    errdefer m.deinit();
    vm.heap.external_since_gc +|= m.arena.queryCapacity();
    return vm.object(.wasm_module, .{ .wasm_module = m });
}
pub fn compile(vm: *VM, bytes: w.Name) Error!V {
    return compileOptions(vm, bytes, .{});
}
pub fn compileOptions(vm: *VM, bytes: w.Name, options: strings.Options) Error!V {
    return compileAs(vm, bytes, options, "Module");
}
pub fn compileAs(vm: *VM, bytes: w.Name, options: strings.Options, api: w.Name) Error!V {
    if (bytes.len == 0) return vm.fail(.wasm_compile_error, try std.fmt.allocPrint(vm.temp(), "WebAssembly.{s}(): BufferSource argument is empty", .{api}));
    var d = w.Diagnostic{};
    const m = @import("decode.zig").decodeVersion(vm.heap.payloadAllocator(), bytes, &d, .v8) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidModule => {
            const a = vm.temp();
            const context = if (d.function) |id| blk: {
                const name = if (@import("names.zig").lookup(bytes, id)) |n|
                    try std.fmt.allocPrint(a, ":\"{s}\"", .{try text.fromUtf8(a, n)})
                else
                    "";
                break :blk try std.fmt.allocPrint(a, "Compiling function #{d}{s} failed: ", .{ id, name });
            } else "";
            const message = if (vm.options.dialect.d8 and std.mem.startsWith(u8, d.message, "unexpected section <StringRef>"))
                "unexpected section <StringRef> (enable with --wasm-stringref) in d8. Experimental string references are unavailable in Bubali"
            else if (vm.options.dialect.d8 and std.mem.startsWith(u8, d.message, "invalid value type 'string"))
                try std.mem.replaceOwned(u8, a, d.message, "unsupported experimental string references", "enable with --wasm-stringref in d8. Experimental string references are unavailable in Bubali")
            else
                try text.fromUtf8(a, d.message);
            return vm.fail(.wasm_compile_error, try std.fmt.allocPrint(a, "WebAssembly.{s}(): {s}{s} @+{d}", .{ api, context, message, d.offset }));
        },
    };
    const ok = strings.configure(m, options) catch |err| {
        m.deinit();
        return err;
    };
    if (!ok) {
        defer m.deinit();
        for (m.imports, 0..) |it, i| if (strings.constant(m, it)) {
            if (it.kind == .global) {
                const kind = m.globals[it.index].kind;
                if (!kind.mutable and kind.ty.optional() == .externref) continue;
            }
            return vm.fail(.wasm_compile_error, try std.fmt.allocPrint(vm.temp(), "WebAssembly.{s}(): String constant import #{d} \"{s}\" must be an immutable global subtyping externref @+{d}", .{ api, i, try text.fromUtf8(vm.temp(), it.name), it.offset }));
        };
        return vm.fail(.wasm_compile_error, "Invalid WebAssembly builtin import");
    }
    return wrap(vm, m);
}
pub fn makeGlobal(vm: *VM, owner: V, kind: w.GlobalType, x: w.Raw) Error!V {
    var g = store.Global{ .owner = owner, .kind = kind };
    g.set(x);
    return vm.object(.wasm_global, .{ .wasm_global = g });
}
fn function(vm: *VM, s: *Instance, i: u32) Error!V {
    const name = try std.fmt.allocPrint(s.a(), "{d}", .{i});
    const v = try b.native(vm, .wasm_function, name, @intCast(s.m.signature(i).params.len), s.self);
    Object.from(v).data.native.wasm_index = i;
    return v;
}
const ImportContext = struct {
    vm: *VM,
    api: w.Name,
    ordinal: usize,
    it: w.Import,
    fn fail(c: ImportContext, reason: w.Name) Error {
        const a = c.vm.temp();
        const mod = text.fromUtf8(a, c.it.module) catch return error.OutOfMemory;
        const key = text.fromUtf8(a, c.it.name) catch return error.OutOfMemory;
        const msg = std.fmt.allocPrint(a, "WebAssembly.{s}(): Import #{d} \"{s}\" \"{s}\": {s}", .{ c.api, c.ordinal, mod, key, reason }) catch return error.OutOfMemory;
        return c.vm.fail(.wasm_link_error, msg);
    }
    fn mismatch(c: ImportContext) Error {
        return c.fail(std.fmt.allocPrint(c.vm.temp(), "imported {s} does not match the expected type", .{@tagName(c.it.kind)}) catch return error.OutOfMemory);
    }
    fn address(c: ImportContext, wide: bool) Error {
        const msg = std.fmt.allocPrint(c.vm.temp(), "WebAssembly.{s}(): cannot import {s} {s} as {s}", .{ c.api, if (wide) "i64" else "i32", @tagName(c.it.kind), if (wide) "i32" else "i64" }) catch return error.OutOfMemory;
        return c.vm.fail(.wasm_link_error, msg);
    }
};
fn matches(m: *w.Module, expected: Type, owner: V, actual: Type, mutable: bool) bool {
    const other = if (owner.isObject()) store.module(owner) else m;
    return m.matches(expected, other, actual) and (!mutable or other.matches(actual, m, expected));
}
fn resolve(c: ImportContext, s: *Instance, v: V) Error!V {
    const vm = c.vm;
    const it = c.it;
    const m = s.m;
    const i = it.index;
    const obj = if (v.isObject()) Object.from(v) else null;
    switch (it.kind) {
        .function => {
            if (store.isFunction(v)) {
                if (!store.matches(s.owner, Type.index(m.func_types[i]), v)) return c.mismatch();
                return v;
            }
            if (obj == null or (!ops.callable(v) and obj.?.data != .wasm_suspending)) return c.fail("function import requires a callable");
            s.host[i] = v;
            return function(vm, s, i);
        },
        .memory => {
            if (obj == null or obj.?.data != .wasm_memory) return c.fail("memory import requires a WebAssembly.Memory");
            const other = obj.?.data.wasm_memory;
            if (m.memories[i].wide != other.limits.wide) return c.address(other.limits.wide);
            if (!m.memories[i].accepts(other.limits, other.size())) return c.mismatch();
        },
        .table => {
            if (obj == null or obj.?.data != .wasm_table) return c.fail("table import requires a WebAssembly.Table");
            const table = m.tables[i];
            const other = obj.?.data.wasm_table;
            if (table.limits.wide != other.limits.wide) return c.address(other.limits.wide);
            if (!matches(m, table.ty, other.owner, other.ty, true) or !table.limits.accepts(other.limits, obj.?.itemSlice().len)) return c.mismatch();
        },
        .global => {
            const kind = m.globals[i].kind;
            if (obj != null and obj.?.data == .wasm_global) {
                const g = obj.?.data.wasm_global;
                if (g.kind.mutable != kind.mutable or !matches(m, kind.ty, g.owner, g.kind.ty, kind.mutable)) return c.mismatch();
                return v;
            }
            if (kind.mutable or kind.ty == .v128 or kind.ty.optional() == .exnref or kind.ty.optional() == .nullexnref) return c.mismatch();
            if (kind.ty.number() and (if (kind.ty == .i64) v.tag() != .bigint else !v.isNumber())) return c.mismatch();
            if (kind.ty.ref() and !store.matches(s.owner, kind.ty, v)) return c.fail(if (store.isFunction(v)) "assigned exported function has to be a subtype of the expected type" else "JS object does not match expected wasm type");
            return makeGlobal(vm, s.owner, kind, try store.toRaw(vm, s.owner, kind.ty, v));
        },
        .tag => {
            if (obj == null or obj.?.data != .wasm_tag) return c.fail("tag import requires a WebAssembly.Tag");
            const t = obj.?.data.wasm_tag;
            const sig = m.types[m.tags[i]];
            if (t.type_index) |index| {
                if (!sig.eql(store.module(t.owner).types[index])) return c.mismatch();
                return v;
            }
            if (sig.params.len != t.params.len) return c.mismatch();
            for (sig.params, t.params) |want, actual| if (!matches(m, want, t.owner, actual, true)) return c.mismatch();
        },
    }
    return v;
}
fn apply(vm: *VM, s: *Instance) Error!void {
    for (s.m.elements, 0..) |e, i| {
        if (e.mode == .declarative) {
            s.elements[i] = &.{};
        } else if (e.mode == .active) {
            const offset = try run.constant(vm, s, e.offset);
            const items = s.table(e.table).itemSlice();
            const refs = s.elements[i];
            if (!memory.fits(items.len, offset, refs.len)) return vm.fail(.wasm_runtime_error, if (s.m.version == .v8) "element segment out of bounds" else "out of bounds table access");
            @memcpy(items[@intCast(offset)..][0..refs.len], refs);
            s.elements[i] = &.{};
        }
    }
    for (s.m.data, 0..) |d, i| {
        if (d.offset.len == 0) continue;
        const offset = try run.constant(vm, s, d.offset);
        const m = s.memory(d.memory);
        const data = m.bytes();
        if (!memory.fits(data.len, offset, d.bytes.len)) {
            if (s.m.version != .v8) return vm.fail(.wasm_runtime_error, "out of bounds memory access");
            return vm.fail(.wasm_runtime_error, try std.fmt.allocPrint(vm.temp(), "WebAssembly.Instance(): data segment {d} is out of bounds (offset {d}, length {d}, memory size {d})", .{ i, offset, d.bytes.len, data.len }));
        }
        memory.copy(data[@intCast(offset)..][0..d.bytes.len], d.bytes, m.limits.shared, false);
        s.data[i] = &.{};
    }
    if (s.m.start) |index| try run.invoke(vm, s.functions[index], &.{}, &.{});
}
pub fn instantiate(vm: *VM, owner: V, imports: V) Error!V {
    return initialize(vm, try prepare(vm, owner, imports));
}
pub fn prepare(vm: *VM, owner: V, imports: V) Error!V {
    return prepareAs(vm, owner, imports, "Instance");
}
pub fn prepareAs(vm: *VM, owner: V, imports: V, api: w.Name) Error!V {
    if (!owner.isObject() or Object.from(owner).data != .wasm_module) return vm.typeError(try std.fmt.allocPrint(vm.temp(), "WebAssembly.{s}(): Argument 0 must be a WebAssembly.Module", .{api}));
    const m = store.module(owner);
    if (!imports.isObject() and !imports.is(V.undef)) return vm.typeError("WebAssembly.Instance(): Argument 1 must be an object");
    vm.gc_block += 1;
    defer vm.gc_block -= 1;
    const s = try Instance.create(vm, owner);
    for (m.imports, 0..) |it, ordinal| {
        if (strings.hidden(m, it)) {
            if (it.kind == .global) {
                const x = try vm.utf8String(it.name);
                s.globals[it.index] = try makeGlobal(vm, owner, m.globals[it.index].kind, x.bits);
            } else s.functions[it.index] = try function(vm, s, it.index);
            continue;
        }
        if (!imports.isObject()) return vm.typeError("WebAssembly.Instance(): Imports argument must be present and must be an object");
        const namespace = try vm.get(imports, try text.fromUtf8(vm.temp(), it.module));
        if (!namespace.isObject()) return vm.typeError(try std.fmt.allocPrint(vm.temp(), "WebAssembly.{s}(): Import #{d} \"{s}\": module is not an object or function", .{ api, ordinal, try text.fromUtf8(vm.temp(), it.module) }));
        const v = try vm.get(namespace, try text.fromUtf8(vm.temp(), it.name));
        s.objects(it.kind)[it.index] = try resolve(.{ .vm = vm, .api = api, .ordinal = ordinal, .it = it }, s, v);
    }
    return s.self;
}
pub fn initialize(vm: *VM, inst: V) Error!V {
    vm.gc_block += 1;
    defer vm.gc_block -= 1;
    const s = store.instance(inst);
    const m = s.m;
    const owner = s.owner;
    for (m.importsOf(.function)..s.functions.len) |i| s.functions[i] = try function(vm, s, @intCast(i));
    for (m.importsOf(.tag)..s.tags.len) |i| {
        const sig = m.types[m.tags[i]];
        s.tags[i] = try vm.object(.wasm_tag, .{ .wasm_tag = .{ .owner = owner, .params = sig.params, .type_index = m.tags[i] } });
    }
    for (m.importsOf(.global)..s.globals.len) |i| {
        const g = m.globals[i];
        s.globals[i] = try makeGlobal(vm, owner, g.kind, try run.constant(vm, s, g.init));
    }
    for (m.importsOf(.table)..s.tables.len) |i| {
        const t = m.tables[i];
        const x = if (t.init.len == 0) V.nil else store.value(try run.constant(vm, s, t.init));
        s.tables[i] = try memory.createTable(vm, owner, t, x);
    }
    for (m.importsOf(.memory)..s.memories.len) |i| s.memories[i] = try memory.create(vm, m.memories[i]);
    for (m.elements, s.elements) |e, *out| {
        const refs = try s.a().alloc(V, e.values.len);
        for (e.values, refs) |expr, *ref| ref.* = store.value(try run.constant(vm, s, expr));
        out.* = refs;
    }
    s.exports = try vm.heap.object(V.nil, .ordinary);
    const o = Object.from(s.exports);
    for (m.exports) |it| {
        const key = try text.fromUtf8(vm.temp(), it.name);
        try o.put(vm.a, key, .{ .value = s.objects(it.kind)[it.index], .configurable = false, .writable = false });
    }
    o.flags.extensible = false;
    vm.heap.external_since_gc +|= s.arena.queryCapacity();
    try apply(vm, s);
    return s.self;
}
