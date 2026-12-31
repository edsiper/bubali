//! Loading, linking and evaluation of ES modules. Top-level variables use
//! the same cells as captured variables, so closures, imports and namespace
//! properties always observe a single value, including the uninitialized state.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const mem = @import("heap.zig");
const Name = mem.Name;
const Object = mem.Object;
const val = @import("value.zig");
const V = val.Value;
const bc = @import("bytecode.zig");
const mod = @import("module_record.zig");
const wasm = @import("wasm/modules.zig");
const Module = mod.Module;
const compiler = @import("compiler.zig");
const text = @import("text.zig");
const eq = text.eq;
const objects = @import("objects.zig");
const execution = @import("execution.zig");
const promises = @import("promises.zig");
const b = @import("builtins.zig");
const path = std.fs.path;
const max_depth = 256;
const data_prefix = "data:text/javascript,";

// d8 takes the bytes after this prefix verbatim. Never normalize the
// source as a filesystem path. Even a quoted "/../" can be significant.
fn inlineSource(vm: *const VM, name: Name) bool {
    return vm.options.dialect.d8 and std.mem.startsWith(u8, name, data_prefix);
}

fn displayPath(vm: *VM, name: Name) Error!Name {
    if (inlineSource(vm, name) or path.isAbsolute(name)) return name;
    const dir = vm.options.module_dir orelse return name;
    const root = dir.realPathFileAlloc(vm.clockIo(), ".", vm.temp()) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return name;
    };
    return path.resolveAlloc(vm.temp(), &.{ root, name });
}

pub fn sourceConstructor(vm: *VM) Error!V {
    if (vm.realm.module_source_constructor.isObject()) return vm.realm.module_source_constructor;
    const proto = try vm.object(.object, .ordinary);
    const ctor = try b.native(vm, .module_handler, "AbstractModuleSource", 0, V.undef);
    Object.from(ctor).data.native.constructible = true;
    try Object.from(ctor).put(vm.a, "prototype", .constant(proto));
    try vm.builtin(proto, "constructor", ctor);
    const tag = vm.sym(.toStringTag);
    try Object.from(proto).put(vm.a, tag.bytes(), .{
        .accessor = true,
        .enumerable = false,
        .writable = false,
        .symbol = tag,
        .get = try b.native(vm, .module_handler, "get [Symbol.toStringTag]", 0, V.undef),
    });
    vm.setProto(.module_source, proto);
    vm.realm.module_source_constructor = ctor;
    return ctor;
}

pub fn registerSource(vm: *VM, name: Name, class_name: Name) Error!V {
    const a = vm.storage.allocator();
    const key = try std.fmt.allocPrint(a, "\x00source:{s}", .{name});
    if (vm.realm.modules.get(key)) |m| return m.source_cell.ptr(val.Cell).value;
    _ = try sourceConstructor(vm);
    // Host module kinds have an intermediate prototype that inherits
    // the realm's %AbstractModuleSource.prototype%.
    const proto = try vm.object(.module_source, .ordinary);
    const obj = try vm.heap.object(proto, .{ .module_source = try a.dupe(u8, class_name) });
    const m = try a.create(Module);
    m.* = .{ .filename = try a.dupe(u8, name), .source_cell = try vm.heap.cell(obj), .state = .evaluated, .linked = true };
    try vm.realm.modules.put(a, key, m);
    return obj;
}

pub fn register(vm: *VM, m: *Module, key: Name) Error!void {
    for (m.bindings.items) |*item| {
        if (m.getImport(item.name) == null) item.cell = try vm.heap.cell(if (item.variable) V.undef else V.empty);
    }
    m.namespace = try vm.heap.object(V.nil, .{ .namespace = .{ .module = m, .deferred = false } });
    m.namespace_cell = try vm.heap.cell(m.namespace);
    m.deferred_namespace = try vm.heap.object(V.nil, .{ .namespace = .{ .module = m, .deferred = true } });
    m.deferred_cell = try vm.heap.cell(m.deferred_namespace);
    try vm.realm.modules.put(vm.storage.allocator(), key, m);
}

pub fn compile(vm: *VM, src: Name, filename: Name) Error!*bc.Code {
    const a = vm.storage.allocator();
    const key = if (inlineSource(vm, filename)) try a.dupe(u8, filename) else try path.resolveAlloc(a, &.{filename});
    if (vm.realm.modules.get(key)) |existing| {
        if (existing.code) |code| if (eq(src, code.source)) return code;
        return vm.typeError("Module already registered with different source");
    }
    vm.filename = key;
    vm.freshDiagnostic();
    const m = try a.create(Module);
    m.* = .{ .filename = key };
    var arena = std.heap.ArenaAllocator.init(vm.heap.programAllocator());
    defer arena.deinit();
    const unit = arena.allocator();
    const code = compiler.compileModule(vm.syntax.allocator(), unit, try unit.dupe(u8, src), m, &vm.diagnostic, vm.options.dialect, .v3) catch |err| {
        try vm.keepDiagnostic();
        return err;
    };
    try vm.adopt(&arena, code, null);
    // A partial registration has no module-table entry to own this unit.
    errdefer code.owner.?.pinned = false;
    try register(vm, m, key);
    return code;
}

fn dataModule(vm: *VM, filename: Name, key: Name, typ: Name, source: Name) Error!*Module {
    const a = vm.storage.allocator();
    const m = try a.create(Module);
    m.* = .{ .filename = try a.dupe(u8, filename) };
    const value = if (eq(typ, "bytes")) blk: {
        const typed = @import("typed_arrays.zig");
        const result = try typed.allocate(vm, .uint8, source.len, vm.realm.typed_protos[@backingInt(mem.Element.uint8)]);
        const buf = Object.from(result).data.view.backing();
        @memcpy(buf.bytes, source);
        buf.immutable = true;
        break :blk result;
    } else blk: {
        const str = try vm.str(try text.fromUtf8(vm.temp(), source));
        break :blk if (eq(typ, "json")) try @import("json.zig").invoke(vm, "parse", &.{str}) else str;
    };
    try m.bindings.append(a, .{ .name = "default", .variable = false });
    try m.exports.append(a, .{ .name = "default", .local = "default" });
    try register(vm, m, try a.dupe(u8, key));
    vm.heap.setCell(m.bindings.items[0].cell, value);
    return m;
}

fn fetch(vm: *VM, base: Name, r: mod.Request) Error!*Module {
    if (r.phase == .source) {
        const host_key = try std.fmt.allocPrint(vm.temp(), "\x00source:{s}", .{r.path});
        if (vm.realm.modules.get(host_key)) |m| return m;
    }
    if (r.type) |typ| if (!eq(typ, "json") and !eq(typ, "text") and !eq(typ, "bytes")) {
        if (vm.options.dialect.d8) return vm.fail(.err, "Invalid module type was asserted");
        return vm.typeError("Unknown module type");
    };
    const spec = try text.utf8(vm.temp(), r.path);
    if (spec.len == 0 or std.mem.findScalar(u8, spec, 0) != null) return vm.typeError("Invalid module path");
    if (vm.options.dialect.d8 and (std.mem.startsWith(u8, spec, "https://") or std.mem.startsWith(u8, spec, "http://")))
        return vm.fail(.err, try std.fmt.allocPrint(vm.temp(), "d8: Reading module from {s} is not supported.", .{r.path}));
    const embedded = inlineSource(vm, spec);
    const parent = if (inlineSource(vm, base)) "." else path.dirname(base) orelse ".";
    const file = if (embedded) spec else try path.resolveAlloc(vm.temp(), &.{ parent, spec });
    const key = if (r.type) |typ| try std.fmt.allocPrint(vm.temp(), "{s}\x00{s}", .{ file, typ }) else file;
    if (vm.realm.modules.get(key)) |m| return m;
    const src = if (embedded) file[data_prefix.len..] else blk: {
        const dir = vm.options.module_dir orelse return vm.typeError("Module not registered");
        break :blk dir.readFileAlloc(vm.clockIo(), file, vm.temp(), .limited(64 * 1024 * 1024)) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (vm.options.dialect.d8) {
                const name = try text.fromUtf8(vm.temp(), try displayPath(vm, file));
                return vm.fail(.err, try std.fmt.allocPrint(vm.temp(), "d8: Error reading module from {s}", .{name}));
            }
            return vm.typeError(try std.fmt.allocPrint(vm.temp(), "Cannot load module '{s}'", .{file}));
        };
    };
    if (r.type) |typ| return dataModule(vm, file, key, typ, src);
    if (!embedded and (std.mem.endsWith(u8, file, ".wasm") or std.mem.startsWith(u8, src, "\x00asm"))) return wasm.compile(vm, src, file);
    const code = compile(vm, src, file) catch |err| {
        if (err == error.SyntaxError) return vm.fail(.syntax_error, vm.diagnostic.message);
        return err;
    };
    return code.module.?;
}

fn fail(m: *Module, reason: V) void {
    m.state = .failed;
    m.failure = reason;
}
fn rethrow(vm: *VM, m: *Module) Error {
    vm.exception = m.failure;
    return error.Exception;
}

fn load(vm: *VM, m: *Module, depth: usize) Error!void {
    if (m.linked) return;
    if (m.state == .failed) return rethrow(vm, m);
    if (m.state != .parsed) return;
    if (depth > max_depth) return vm.rangeError("Module graph is too deep");
    m.state = .loading;
    errdefer fail(m, vm.exception);
    for (m.requests.items) |*req| {
        const dep = try fetch(vm, m.filename, req.*);
        req.resolved = dep;
        if (req.phase != .source) try load(vm, dep, depth + 1);
    }
    m.state = .loaded;
}

const Resolution = struct { parent: ?*const Resolution, module: *Module, name: Name };
// A missing resolution is null. Ambiguous star exports are V.empty. All
// other results are the *identity* of the exported cell, never its value.
fn resolve(vm: *VM, m: *Module, name: Name, prev: ?*const Resolution) Error!?V {
    if (m.wasm) |r| return if (r.names.get(name)) |i| m.bindings.items[i].cell else null;
    var ancestor = prev;
    var count: usize = 0;
    while (ancestor) |r| : (ancestor = r.parent) {
        if (r.module == m and eq(r.name, name)) return null;
        count += 1;
        if (count > max_depth) return vm.rangeError("Too many re-exports");
    }
    const step = Resolution{ .parent = prev, .module = m, .name = name };
    for (m.exports.items) |entry| {
        if (entry.name == null or !eq(entry.name.?, name)) continue;
        if (entry.request) |i| {
            const dep = m.requests.items[i].resolved.?;
            return if (entry.local) |local| resolve(vm, dep, local, &step) else dep.namespace_cell;
        }
        const local = entry.local.?;
        if (m.getImport(local)) |imp| {
            const req = m.requests.items[imp.request];
            const dep = req.resolved.?;
            if (req.phase == .source) return dep.source_cell;
            return if (imp.imported) |key| resolve(vm, dep, key, &step) else if (req.phase == .deferred) dep.deferred_cell else dep.namespace_cell;
        }
        return m.binding(local).?.cell;
    }
    if (eq(name, "default")) return null;
    var found: ?V = null;
    for (m.exports.items) |entry| {
        if (entry.name != null) continue;
        const dep = m.requests.items[entry.request.?].resolved.?;
        const cell = (try resolve(vm, dep, name, &step)) orelse continue;
        if (found != null and !found.?.is(cell)) return V.empty;
        found = cell;
    }
    return found;
}

pub fn require(vm: *VM, m: *Module, name: Name) Error!V {
    return requireNamed(vm, m, name, null);
}

fn requireNamed(vm: *VM, m: *Module, name: Name, specifier: ?Name) Error!V {
    const result = try resolve(vm, m, name, null);
    if (result == null and specifier != null and vm.options.dialect.d8)
        return vm.fail(.syntax_error, try std.fmt.allocPrint(vm.temp(), "The requested module '{s}' does not provide an export named '{s}'", .{ specifier.?, name }));
    if (result == null or result.?.is(V.empty)) return vm.fail(.syntax_error, try std.fmt.allocPrint(vm.temp(), "Missing or ambiguous export '{s}'", .{name}));
    return result.?;
}

const Visited = std.AutoHashMapUnmanaged(*Module, void);
const Names = std.StringArrayHashMapUnmanaged(void);
fn names(vm: *VM, m: *Module, visited: *Visited, out: *Names) Error!void {
    if ((try visited.getOrPut(vm.temp(), m)).found_existing) return;
    const root = visited.count() == 1;
    for (m.exports.items) |entry| {
        if (entry.name) |name| {
            if (root or !eq(name, "default")) try out.put(vm.temp(), name, {});
        } else try names(vm, m.requests.items[entry.request.?].resolved.?, visited, out);
    }
}

fn less(_: void, a: Name, b_: Name) bool {
    return std.mem.lessThan(u8, a, b_);
}
fn initNamespace(vm: *VM, m: *Module) Error!void {
    var visited: Visited = .empty;
    var all: Names = .empty;
    try names(vm, m, &visited, &all);
    const sorted = try vm.temp().dupe(Name, all.keys());
    std.mem.sortUnstable(Name, sorted, {}, less);
    for (sorted) |name| {
        const cell = (try resolve(vm, m, name, null)) orelse continue;
        if (cell.is(V.empty)) continue;
        const desc = mem.Descriptor{ .value = cell, .configurable = false };
        try Object.from(m.namespace).put(vm.a, name, desc);
        if (!eq(name, "then")) try Object.from(m.deferred_namespace).put(vm.a, name, desc);
    }
    for ([_]V{ m.namespace, m.deferred_namespace }) |ns| {
        const obj = Object.from(ns);
        const symbol = vm.sym(.toStringTag);
        var desc = mem.Descriptor.constant(try vm.str(if (ns.is(m.namespace)) "Module" else "Deferred Module"));
        desc.symbol = symbol;
        try obj.put(vm.a, symbol.bytes(), desc);
        obj.flags.extensible = false;
    }
}

fn instantiate(vm: *VM, m: *Module, depth: usize) Error!void {
    if (m.linked) return;
    if (m.state == .failed) return rethrow(vm, m);
    if (m.state != .loaded) return;
    if (depth > max_depth) return vm.rangeError("Module graph is too deep");
    m.state = .linking;
    errdefer fail(m, vm.exception);
    for (m.requests.items) |req| {
        if (req.unsupported and !vm.options.dialect.d8) return vm.typeError("Unsupported import attribute");
        if (req.phase == .source) {
            if (req.resolved.?.source_cell.is(V.undef)) return vm.fail(.syntax_error, "Module does not provide a source phase");
        } else try instantiate(vm, req.resolved.?, depth + 1);
    }
    for (m.exports.items) |entry| {
        if (entry.request != null and entry.local != null) _ = try require(vm, m, entry.name.?);
    }
    for (m.imports.items) |imp| {
        const req = m.requests.items[imp.request];
        const dep = req.resolved.?;
        m.binding(imp.local).?.cell = if (req.phase == .source) dep.source_cell else if (imp.imported) |name| try requireNamed(vm, dep, name, req.path) else if (req.phase == .deferred) dep.deferred_cell else dep.namespace_cell;
    }
    if (m.wasm != null) try wasm.checkImports(vm, m);
    try initNamespace(vm, m);
    if (m.code) |code| m.task = try execution.startModule(vm, code);
    m.state = .linked;
    m.linked = true;
}

pub fn link(vm: *VM, m: *Module) Error!void {
    vm.gc_block += 1;
    defer vm.gc_block -= 1;
    try load(vm, m, 0);
    try instantiate(vm, m, 0);
}

pub fn meta(vm: *VM, m: *Module) Error!V {
    if (m.meta.is(V.undef)) {
        m.meta = try vm.heap.object(V.nil, .ordinary);
        const d8 = vm.options.dialect.d8;
        const filename = try text.fromUtf8(vm.temp(), if (d8) try displayPath(vm, m.filename) else m.filename);
        if (!d8) try vm.put(m.meta, "filename", try vm.str(filename));
        const url = if (!d8 and path.isAbsolute(filename)) try std.fmt.allocPrint(vm.temp(), "file://{s}", .{filename}) else filename;
        try vm.put(m.meta, "url", try vm.str(url));
    }
    return m.meta;
}

fn handler(vm: *VM, m: *Module, name: Name, data: V) Error!V {
    const fn_value = try b.native(vm, .module_handler, name, 1, data);
    Object.from(fn_value).data.native.module = m;
    return fn_value;
}

fn ensureCompletion(vm: *VM, m: *Module) Error!V {
    if (m.completion.is(V.undef)) m.completion = try promises.pending(vm);
    return m.completion;
}

fn finish(vm: *VM, m: *Module, reason: V, rejected: bool) Error!void {
    if (m.state == .failed or m.state == .evaluated) return;
    if (rejected) fail(m, reason) else m.state = .evaluated;
    m.task = V.undef;
    try promises.resolve(vm, m.completion, reason, rejected);
}

fn execute(vm: *VM, m: *Module) Error!V {
    if (m.wasm != null) try wasm.execute(vm, m);
    if (m.code) |code| {
        if (code.async_fn) {
            const completion = try ensureCompletion(vm, m);
            m.state = .waiting;
            const awaited = try execution.evaluateModule(vm, m.task, true);
            try promises.then(vm, awaited, try handler(vm, m, "complete", V.undef), try handler(vm, m, "fail", V.undef), V.undef);
            return completion;
        }
        _ = try execution.evaluateModule(vm, m.task, false);
    }
    try finish(vm, m, V.undef, false);
    return V.undef;
}

// A back edge in the active DFS may refer to a synchronously running
// ancestor. Outside a completed component, importers instead depend on
// its root, including any pending top-level await and its eventual error.
const Graph = struct {
    top: ?*Module = null,
    index: usize = 0,

    fn push(g: *Graph, m: *Module) void {
        m.previous = g.top;
        m.dfs_index = g.index;
        m.ancestor = g.index;
        m.on_stack = true;
        g.index += 1;
        g.top = m;
    }

    fn pop(g: *Graph) *Module {
        const m = g.top.?;
        g.top = m.previous;
        m.on_stack = false;
        m.previous = null;
        return m;
    }

    fn waitFor(g: *Graph, vm: *VM, m: *Module, dep: *Module, depth: usize) Error!void {
        const promise = try g.visit(vm, dep, depth + 1);
        if (dep.on_stack) m.ancestor = @min(m.ancestor, dep.ancestor);
        if (promise.is(V.undef)) return;
        m.waiting += 1;
        try promises.then(vm, promise, try handler(vm, m, "ready", V.undef), try handler(vm, m, "fail", V.undef), V.undef);
    }

    fn visit(g: *Graph, vm: *VM, module: *Module, depth: usize) Error!V {
        const m = module.cycle orelse module;
        switch (m.state) {
            .failed => return rethrow(vm, m),
            .evaluated, .evaluating => return V.undef,
            .waiting => return m.completion,
            .linked => {},
            else => return vm.typeError("Module has not been linked"),
        }
        if (depth > max_depth) return vm.rangeError("Module graph is too deep");
        m.state = .evaluating;
        g.push(m);
        var deps: std.ArrayList(*Module) = .empty;
        defer deps.deinit(vm.a);
        var seen: Visited = .empty;
        defer seen.deinit(vm.a);
        for (m.requests.items) |req| {
            switch (req.phase) {
                .deferred => try gatherAsync(vm, req.resolved.?, &seen, &deps, depth),
                .evaluation => try deps.append(vm.a, req.resolved.?),
                .source => {},
            }
        }
        for (deps.items) |dep| try g.waitFor(vm, m, dep, depth);
        const result = if (m.waiting != 0) blk: {
            m.state = .waiting;
            break :blk try ensureCompletion(vm, m);
        } else try execute(vm, m);
        if (m.ancestor == m.dfs_index) {
            while (true) {
                const member = g.pop();
                member.cycle = m;
                if (member == m) break;
            }
        }
        return result;
    }
};

fn gatherAsync(vm: *VM, m: *Module, seen: *Visited, out: *std.ArrayList(*Module), depth: usize) Error!void {
    if (depth > max_depth) return vm.rangeError("Module graph is too deep");
    if ((try seen.getOrPut(vm.a, m)).found_existing) return;
    if (m.code != null and m.code.?.async_fn) return out.append(vm.a, m);
    for (m.requests.items) |req| if (req.phase != .source) try gatherAsync(vm, req.resolved.?, seen, out, depth + 1);
}

fn evaluate(vm: *VM, m: *Module, depth: usize) Error!V {
    var graph = Graph{};
    errdefer while (graph.top != null) {
        fail(graph.pop(), vm.exception);
    };
    return graph.visit(vm, m, depth);
}

fn ready(vm: *VM, m: *Module, seen: *Visited, depth: usize) Error!bool {
    if (depth > max_depth) return vm.rangeError("Module graph is too deep");
    if ((try seen.getOrPut(vm.a, m)).found_existing) return true;
    if (m.on_stack) return false;
    if (m.state == .evaluated or m.state == .failed) return true;
    if (m.state != .linked or (m.code != null and m.code.?.async_fn)) return false;
    for (m.requests.items) |req| {
        if (req.phase != .source and !try ready(vm, req.resolved.?, seen, depth + 1)) return false;
    }
    return true;
}

pub fn run(vm: *VM, m: *Module) Error!V {
    try link(vm, m);
    const completion = try evaluate(vm, m, 0);
    if (vm.frame == null) try vm.drainJobs();
    if (m.state == .failed) return rethrow(vm, m);
    if (m.state == .waiting) return completion;
    vm.last_result = m.namespace;
    return m.namespace;
}

pub fn access(vm: *VM, ns: V, key: ?Name) Error!void {
    const data = Object.from(ns).data.namespace;
    if (!data.deferred) return;
    if (key) |name| if (eq(name, "then") or (name.len > 0 and name[0] == 0xff)) return;
    const m = data.module;
    var seen: Visited = .empty;
    defer seen.deinit(vm.a);
    if (!try ready(vm, m, &seen, 0)) return vm.typeError("Module is not ready for synchronous evaluation");
    if (!(try evaluate(vm, m, 0)).is(V.undef)) return vm.typeError("Cannot synchronously evaluate an asynchronous module");
}

pub fn handle(vm: *VM, n: mem.Native, this: V, value: V) Error!V {
    if (eq(n.name, "AbstractModuleSource")) return vm.typeError("Abstract module source");
    if (eq(n.name, "get [Symbol.toStringTag]")) {
        if (this.isObject() and Object.from(this).data == .wasm_module) return vm.str("WebAssembly.Module");
        if (this.isObject() and Object.from(this).data == .module_source) return vm.str(Object.from(this).data.module_source);
        return V.undef;
    }
    if (eq(n.name, "import")) {
        performImport(vm, Object.from(n.data).itemSlice(), value) catch |err| {
            if (err != error.Exception) return err;
            try promises.resolve(vm, value, promises.takeException(vm), true);
        };
        return V.undef;
    }
    if (eq(n.name, "resolveImport") or eq(n.name, "rejectImport")) {
        const state = Object.from(n.data).itemSlice();
        if (eq(n.name, "rejectImport")) {
            try promises.resolve(vm, state[0], value, true);
        } else {
            state[1] = V.num(state[1].asNum() - 1);
            if (state[1].asNum() == 0) try promises.resolve(vm, state[0], state[2], false);
        }
        return V.undef;
    }
    const m = n.module.?;
    if (eq(n.name, "fail")) {
        try finish(vm, m, value, true);
    } else if (eq(n.name, "complete")) {
        try finish(vm, m, V.undef, false);
    } else if (m.state == .waiting) {
        m.waiting -= 1;
        if (m.waiting == 0) {
            _ = execute(vm, m) catch |err| {
                if (err != error.Exception) return err;
                try finish(vm, m, promises.takeException(vm), true);
                return V.undef;
            };
        }
    }
    return V.undef;
}

fn performImport(vm: *VM, args: []const V, dest: V) Error!void {
    const phase: mod.Phase = @fromBackingInt(@as(u8, @intFromFloat(args[3].asNum())));
    if (args[4].is(V.yes) and !vm.options.dialect.d8) return vm.typeError("Unsupported import attribute");
    const base = try text.utf8(vm.temp(), args[0].bytes());
    const dep = if (args[1].isObject()) try wasm.fromSource(vm, args[1], base) else try fetch(vm, base, .{ .path = args[1].bytes(), .type = if (args[2].isString()) args[2].bytes() else null, .phase = phase });
    if (phase == .source) {
        if (dep.source_cell.is(V.undef)) return vm.fail(.syntax_error, "Module does not provide a source phase");
        return promises.resolve(vm, dest, dep.source_cell.ptr(val.Cell).value, false);
    }
    try link(vm, dep);
    var deps: std.ArrayList(*Module) = .empty;
    defer deps.deinit(vm.a);
    var seen: Visited = .empty;
    defer seen.deinit(vm.a);
    if (phase == .deferred) try gatherAsync(vm, dep, &seen, &deps, 0) else try deps.append(vm.a, dep);
    const result = if (phase == .deferred) dep.deferred_namespace else dep.namespace;
    var state = V.undef;
    var count: usize = 0;
    for (deps.items) |item| {
        const promise = try evaluate(vm, item, 0);
        if (promise.is(V.undef)) continue;
        if (state.is(V.undef)) state = try vm.array(&.{ dest, V.zero, result });
        count += 1;
        Object.from(state).itemSlice()[1] = V.int(count);
        const yes = try b.native(vm, .module_handler, "resolveImport", 1, state);
        const no = try b.native(vm, .module_handler, "rejectImport", 1, state);
        try promises.then(vm, promise, yes, no, V.undef);
    }
    if (count == 0) try promises.resolve(vm, dest, result, false);
}

fn importArgs(vm: *VM, filename: Name, specifier: V, options: V, phase: mod.Phase) Error!V {
    const spec = if (specifier.isObject() and Object.from(specifier).data == .wasm_module) specifier else try vm.str(try vm.string(specifier));
    var typ = V.undef;
    var unsupported = false;
    if (!options.is(V.undef)) {
        if (!options.isObject()) return vm.typeError("The second argument to import() must be an object");
        const attrs = try vm.get(options, "with");
        if (!attrs.is(V.undef)) {
            if (!attrs.isObject()) return vm.typeError("The 'with' option must be an object");
            var invalid = false;
            for (try objects.keys(vm, attrs, false, .strings)) |key| {
                const d = (try objects.own(vm, attrs, key.bytes())) orelse continue;
                if (!d.enumerable) continue;
                const attr = try vm.get(attrs, key.bytes());
                if (!attr.isString()) invalid = true;
                if (eq(key.bytes(), "type")) typ = attr else unsupported = true;
            }
            if (invalid) return vm.typeError("Import attribute value must be a string");
        }
    }
    return vm.array(&.{ try vm.str(try text.fromUtf8(vm.temp(), filename)), spec, typ, V.int(@backingInt(phase)), V.boolean(unsupported) });
}

pub fn dynamic(vm: *VM, filename: Name, specifier: V, options: V, phase: mod.Phase) Error!V {
    const result = try promises.pending(vm);
    const args = importArgs(vm, filename, specifier, options, phase) catch |err| {
        if (err != error.Exception) return err;
        try promises.resolve(vm, result, promises.takeException(vm), true);
        return result;
    };
    const job = try b.native(vm, .module_handler, "import", 0, args);
    try vm.jobs.pushBack(vm.heap.payloadAllocator(), .{ .context = vm.continuation_data, .callback = job, .argument = result });
    return result;
}
