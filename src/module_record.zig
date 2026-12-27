//! Environment and linkage information for a source text or data module.
//! Records live in the owning realm. The engine traces their JS values.
const std = @import("std");
const bc = @import("bytecode.zig");
const V = bc.Value;
const Name = []const u8;

pub const Phase = enum(u8) { evaluation, deferred, source };
pub const Request = struct {
    path: Name,
    phase: Phase = .evaluation,
    type: ?Name = null,
    unsupported: bool = false,
    resolved: ?*Module = null,
};
pub const Import = struct {
    request: usize,
    local: Name,
    imported: ?Name, // null denotes namespace
};
pub const Export = struct {
    name: ?Name, // null denotes export *
    local: ?Name, // null denotes the namespace of request
    request: ?usize = null,
};
pub const Binding = struct {
    name: Name,
    variable: bool,
    cell: V = V.undef,
};
pub const State = enum { parsed, loading, loaded, linking, linked, evaluating, waiting, evaluated, failed };
pub const Module = struct {
    filename: Name,
    code: ?*bc.Code = null,
    wasm: ?*@import("wasm/modules.zig").Record = null,
    requests: std.ArrayList(Request) = .empty,
    imports: std.ArrayList(Import) = .empty,
    exports: std.ArrayList(Export) = .empty,
    bindings: std.ArrayList(Binding) = .empty,
    state: State = .parsed,
    linked: bool = false,
    dfs_index: usize = 0,
    ancestor: usize = 0,
    on_stack: bool = false,
    previous: ?*Module = null,
    cycle: ?*Module = null,
    source_cell: V = V.undef,
    namespace: V = V.undef,
    deferred_namespace: V = V.undef,
    namespace_cell: V = V.undef,
    deferred_cell: V = V.undef,
    meta: V = V.undef,
    task: V = V.undef,
    completion: V = V.undef,
    failure: V = V.undef,
    waiting: usize = 0,
    pub fn binding(m: *Module, name: Name) ?*Binding {
        for (m.bindings.items) |*item| if (std.mem.eql(u8, name, item.name)) return item;
        return null;
    }
    pub fn getImport(m: *Module, local: Name) ?Import {
        for (m.imports.items) |item| if (std.mem.eql(u8, local, item.local)) return item;
        return null;
    }
    pub fn mark(m: *Module, heap: *@import("heap.zig").Heap) error{OutOfMemory}!void {
        for (m.bindings.items) |item| try heap.mark(item.cell);
        if (m.wasm) |r| try heap.mark(r.instance);
        try heap.markAll(&.{ m.source_cell, m.namespace, m.deferred_namespace, m.namespace_cell, m.deferred_cell, m.meta, m.task, m.completion, m.failure });
    }
};
