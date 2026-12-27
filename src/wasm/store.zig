//! Instances live on the JavaScript heap. Tables, globals, exception
//! payloads and aggregate references keep their referenced objects alive.
//! Only reference-typed slots hold tagged JavaScript values.
const std = @import("std");
const w = @import("types.zig");
const rt = @import("../vm.zig");
const mem = @import("../heap.zig");
const V = @import("../value.zig").Value;
const VM = rt.Engine;
const Error = rt.Error;
const Object = mem.Object;
const Raw = w.Raw;
const Type = w.Type;
pub const nil = V.nil.bits;
pub fn value(x: Raw) V {
    return .{ .bits = @truncate(x) };
}
pub fn zero(t: Type) Raw {
    return if (t.ref()) nil else 0;
}
pub fn module(v: V) *w.Module {
    return Object.from(v).data.wasm_module;
}
pub fn instance(v: V) *Instance {
    return Object.from(v).data.wasm_instance;
}
pub fn isFunction(v: V) bool {
    return v.isObject() and Object.from(v).data == .native and Object.from(v).data.native.family == .wasm_function;
}

pub const Instance = struct {
    arena: std.heap.ArenaAllocator,
    self: V = V.undef,
    owner: V,
    m: *w.Module,
    exports: V = V.undef,
    functions: []V = &.{},
    host: []V = &.{},
    tables: []V = &.{},
    memories: []V = &.{},
    globals: []V = &.{},
    tags: []V = &.{},
    data: [][]const u8 = &.{},
    elements: [][]const V = &.{},

    pub fn a(s: *Instance) std.mem.Allocator {
        return s.arena.allocator();
    }
    fn slots(s: *Instance, n: usize) ![]V {
        const result = try s.a().alloc(V, n);
        @memset(result, V.undef);
        return result;
    }
    pub fn create(vm: *VM, owner: V) Error!*Instance {
        const m = module(owner);
        const s = try vm.heap.payloadAllocator().create(Instance);
        s.* = .{ .arena = .init(vm.heap.payloadAllocator()), .owner = owner, .m = m };
        errdefer s.deinit();
        s.functions = try s.slots(m.func_types.len);
        s.host = try s.slots(m.importsOf(.function));
        s.globals = try s.slots(m.globals.len);
        s.tables = try s.slots(m.tables.len);
        s.memories = try s.slots(m.memories.len);
        s.tags = try s.slots(m.tags.len);
        s.data = try s.a().alloc([]const u8, m.data.len);
        for (s.data, m.data) |*d, src| d.* = src.bytes;
        s.elements = try s.a().alloc([]const V, m.elements.len);
        @memset(s.elements, &.{});
        s.self = try vm.object(.wasm_instance, .{ .wasm_instance = s });
        return s;
    }
    pub fn deinit(s: *Instance) void {
        const allocator = s.arena.child_allocator;
        s.arena.deinit();
        allocator.destroy(s);
    }
    pub fn mark(s: *Instance, h: *mem.Heap) !void {
        try h.mark(s.owner);
        try h.mark(s.exports);
        try h.markAll(s.functions);
        try h.markAll(s.host);
        try h.markAll(s.tables);
        try h.markAll(s.memories);
        try h.markAll(s.globals);
        try h.markAll(s.tags);
        for (s.elements) |e| try h.markAll(e);
    }
    pub fn objects(s: *Instance, k: w.Kind) []V {
        return switch (k) {
            .function => s.functions,
            .global => s.globals,
            .memory => s.memories,
            .table => s.tables,
            .tag => s.tags,
        };
    }
    pub fn global(s: *Instance, i: u32) *Global {
        return Object.from(s.globals[i]).data.wasm_global;
    }
    pub fn table(s: *Instance, i: u32) *mem.Object {
        return Object.from(s.tables[i]);
    }
    pub fn memory(s: *Instance, i: u32) *Memory {
        return Object.from(s.memories[i]).data.wasm_memory;
    }
};
pub const Global = struct {
    owner: V = V.undef,
    kind: w.GlobalType,
    lo: u64 = 0,
    hi: u64 = 0,
    // Re-exports may give a single mutable global several live ES bindings.
    bindings: std.ArrayList(V) = .empty,
    pub fn write(g: *Global, vm: *VM, x: Raw) Error!void {
        if (g.bindings.items.len != 0) {
            const v = try toJS(vm, g.kind.ty, x);
            for (g.bindings.items) |c| vm.heap.setCell(c, v);
        }
        g.set(x);
    }
    pub fn get(g: *const Global) Raw {
        return @as(Raw, g.hi) << 64 | g.lo;
    }
    pub fn set(g: *Global, x: Raw) void {
        g.lo = @truncate(x);
        g.hi = @truncate(x >> 64);
    }
    pub fn mark(g: *Global, h: *mem.Heap) !void {
        try h.markAll(g.bindings.items);
        try h.mark(g.owner);
        if (g.kind.ty.ref()) try h.mark(value(g.lo));
    }
};
pub const Table = struct {
    owner: V = V.undef,
    ty: Type,
    limits: w.Limits,
};
pub const Memory = struct {
    limits: w.Limits,
    buffer: V,
    pub fn buf(m: *const Memory) *mem.Buffer {
        return Object.from(m.buffer).data.buffer;
    }
    pub fn size(m: *const Memory) usize {
        const b = m.buf();
        return (if (b.block) |s| s.size.load(.seq_cst) else b.bytes.len) / w.page;
    }
    pub fn bytes(m: *const Memory) []u8 {
        return m.buf().bytes[0 .. m.size() * w.page];
    }
};
pub const Tag = struct {
    owner: V = V.undef,
    type_index: ?u32 = null,
    params: []const Type,
    js: bool = false,
    pub fn deinit(t: *Tag, a: std.mem.Allocator) void {
        if (t.owner.is(V.undef) and !t.js) a.free(t.params);
    }
};
pub const Exception = struct {
    tag: V,
    values: []Raw,
    wrapped: V = V.empty,
    pub fn mark(e: *const Exception, h: *mem.Heap) !void {
        try h.mark(e.tag);
        try h.mark(e.wrapped);
        const params = Object.from(e.tag).data.wasm_tag.params;
        for (params, e.values) |t, x| if (t.ref()) try h.mark(value(x));
    }
};
pub const Aggregate = struct {
    owner: V,
    index: u32,
    fields: []Raw,
    pub fn def(obj: *const Aggregate) w.Signature {
        return module(obj.owner).types[obj.index];
    }
    pub fn mark(obj: *const Aggregate, h: *mem.Heap) !void {
        try h.mark(obj.owner);
        const sig = obj.def();
        if (sig.kind == .array) {
            if (sig.fields[0].ty.ref()) for (obj.fields) |x| try h.mark(value(x));
        } else for (sig.fields, obj.fields) |f, x| {
            if (f.ty.ref()) try h.mark(value(x));
        }
    }
};
pub fn referenceType(v: V) Type {
    if (v.isObject()) {
        const o = Object.from(v);
        if (o.data == .wasm_aggregate) return if (o.data.wasm_aggregate.def().kind == .array) .arrayref else .structref;
        if (o.data == .wasm_exception) return .exnref;
        if (isFunction(v)) return .funcref;
    }
    if (v.isNumber()) {
        const x = v.asNum();
        if (x >= -1073741824 and x < 1073741824 and x == @trunc(x) and v.bits != 0x8000000000000000) return .i31ref;
    }
    return .anyref;
}
pub fn matches(owner: V, ty: Type, v: V) bool {
    if (v.is(V.nil)) return ty.nullable();
    if (ty.typeIndex() != null) {
        if (!v.isObject()) return false;
        const m = module(owner);
        if (isFunction(v)) {
            const n = Object.from(v).data.native;
            const other = instance(n.data).m;
            return m.matches(ty, other, Type.index(other.func_types[n.wasm_index]).required());
        }
        if (Object.from(v).data == .wasm_aggregate) {
            const obj = Object.from(v).data.wasm_aggregate;
            return m.matches(ty, module(obj.owner), Type.index(obj.index).required());
        }
        return false;
    }
    const t = ty.optional();
    if (t == .externref or t == .anyref) return true;
    return t.accepts(referenceType(v));
}
pub fn toRaw(vm: *VM, owner: V, t: Type, v: V) Error!Raw {
    const buffers = @import("../buffers.zig");
    return switch (t) {
        .i32 => try buffers.encode(vm, .int32, v),
        .i64 => try buffers.encode(vm, .bigint64, v),
        .f32 => try buffers.encode(vm, .float32, v),
        .f64 => try buffers.encode(vm, .float64, v),
        .v128 => vm.typeError("type incompatibility when transforming from/to JS"),
        else => if (t.optional() == .exnref or t.optional() == .nullexnref or !matches(owner, t, v))
            vm.typeError("type incompatibility when transforming from/to JS")
        else
            v.bits,
    };
}
pub fn toJS(vm: *VM, t: Type, x: Raw) Error!V {
    const buffers = @import("../buffers.zig");
    return switch (t) {
        .i32 => buffers.decode(vm, .int32, @truncate(x)),
        .i64 => buffers.decode(vm, .bigint64, @truncate(x)),
        .f32 => buffers.decode(vm, .float32, @truncate(x)),
        .f64 => buffers.decode(vm, .float64, @truncate(x)),
        .v128 => vm.typeError("type incompatibility when transforming from/to JS"),
        else => if (t.optional() == .exnref or t.optional() == .nullexnref)
            vm.typeError("type incompatibility when transforming from/to JS")
        else
            value(x),
    };
}

pub fn signature(fn_obj: V) w.Signature {
    const n = Object.from(fn_obj).data.native;
    return instance(n.data).m.signature(n.wasm_index);
}
pub fn globalValue(obj: V) ?*Global {
    if (obj.isObject() and Object.from(obj).data == .wasm_global) return Object.from(obj).data.wasm_global;
    return null;
}
pub fn isException(obj: V) bool {
    return obj.isObject() and Object.from(obj).data == .wasm_exception;
}
