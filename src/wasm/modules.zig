//! WebAssembly modules participate in the normal module graph. Fetching
//! creates a source object. Linking checks all requested names. Evaluation
//! takes a snapshot of JS imports and installs live bindings for globals.
const std = @import("std");
const rt = @import("../vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const mod = @import("../module_record.zig");
const Module = mod.Module;
const modules = @import("../modules.zig");
const val = @import("../value.zig");
const V = val.Value;
const Object = @import("../heap.zig").Object;
const text = @import("../text.zig");
const w = @import("types.zig");
const Name = w.Name;
const link = @import("link.zig");
const store = @import("store.zig");
const strings = @import("strings.zig");

const Import = struct { request: usize, name: Name, cell: V = V.undef };
pub const Record = struct {
    instance: V = V.undef,
    imports: std.ArrayList(Import) = .empty,
    names: std.StringHashMapUnmanaged(usize) = .empty,
};
fn reserved(name: Name) bool {
    return std.mem.startsWith(u8, name, "wasm:") or std.mem.startsWith(u8, name, "wasm-js:");
}
fn record(vm: *VM, owner: V, filename: Name, key: Name) Error!*Module {
    const a = vm.storage.allocator();
    const source = store.module(owner);
    const m = try a.create(Module);
    const r = try a.create(Record);
    r.* = .{};
    m.* = .{ .filename = try a.dupe(u8, filename), .source_cell = try vm.heap.cell(owner), .wasm = r };
    var deps: std.StringHashMapUnmanaged(usize) = .empty;
    for (source.imports) |it| {
        if (strings.hidden(source, it)) continue;
        if (std.mem.startsWith(u8, it.module, "wasm-js:") or reserved(it.name)) return vm.fail(.wasm_link_error, "Reserved WebAssembly import");
        const entry = try deps.getOrPut(vm.temp(), it.module);
        if (!entry.found_existing) {
            entry.value_ptr.* = m.requests.items.len;
            try m.requests.append(a, .{ .path = try text.fromUtf8(a, it.module) });
        }
        try r.imports.append(a, .{ .request = entry.value_ptr.*, .name = try text.fromUtf8(a, it.name) });
    }
    for (source.exports, 0..) |it, i| {
        if (reserved(it.name)) return vm.fail(.wasm_link_error, "Reserved WebAssembly export");
        const name = try text.fromUtf8(a, it.name);
        try m.bindings.append(a, .{ .name = name, .variable = false });
        try m.exports.append(a, .{ .name = name, .local = name });
        try r.names.putNoClobber(a, name, i);
    }
    try modules.register(vm, m, try a.dupe(u8, key));
    try vm.realm.wasm_sources.put(a, owner, m);
    return m;
}
pub fn compile(vm: *VM, bytes: Name, filename: Name) Error!*Module {
    if (vm.realm.modules.get(filename)) |m| {
        if (m.wasm != null and std.mem.eql(u8, store.module(m.source_cell.ptr(val.Cell).value).source, bytes)) return m;
        return vm.typeError("Module already registered with different source");
    }
    const owner = try link.compileOptions(vm, bytes, .{ .js = true, .js_path = true, .constants = "wasm:js/string-constants" });
    return record(vm, owner, filename, filename);
}
pub fn fromSource(vm: *VM, owner: V, filename: Name) Error!*Module {
    if (vm.realm.wasm_sources.get(owner)) |m| return m;
    const key = try std.fmt.allocPrint(vm.temp(), "\x00wasm:{x}", .{owner.bits});
    return record(vm, owner, filename, key);
}
pub fn checkImports(vm: *VM, m: *Module) Error!void {
    for (m.wasm.?.imports.items) |*it| {
        it.cell = try modules.require(vm, m.requests.items[it.request].resolved.?, it.name);
    }
}
pub fn execute(vm: *VM, m: *Module) Error!void {
    const r = m.wasm.?;
    const a = vm.storage.allocator();
    const imports = try vm.heap.object(V.nil, .ordinary);
    const groups = try vm.temp().alloc(V, m.requests.items.len);
    for (groups, m.requests.items) |*group, req| {
        group.* = try vm.heap.object(V.nil, .ordinary);
        try vm.put(imports, req.path, group.*);
    }
    for (r.imports.items) |it| {
        // Wasm-to-Wasm imports get the original global object, including
        // v128 globals which are not representable as JS primitives.
        const v = vm.realm.wasm_globals.get(it.cell) orelse it.cell.ptr(val.Cell).value;
        if (v.is(V.empty)) {
            if (m.requests.items[it.request].resolved.?.wasm != null) return vm.fail(.wasm_link_error, "WebAssembly import cycle");
            return vm.referenceError("Uninitialized module binding");
        }
        try vm.put(groups[it.request], it.name, v);
    }
    const owner = m.source_cell.ptr(val.Cell).value;
    const inst = try link.instantiate(vm, owner, imports);
    const s = store.instance(inst);
    for (m.bindings.items, s.m.exports) |binding, it| {
        const v = s.objects(it.kind)[it.index];
        if (store.globalValue(v)) |g| {
            try vm.realm.wasm_globals.put(a, binding.cell, v);
            const ty = g.kind.ty.optional();
            if (ty == .v128 or ty == .exnref or ty == .nullexnref) continue;
            if (g.kind.mutable) try g.bindings.append(a, binding.cell);
            vm.heap.setCell(binding.cell, try store.toJS(vm, g.kind.ty, g.get()));
        } else vm.heap.setCell(binding.cell, v);
    }
    r.instance = inst;
}
