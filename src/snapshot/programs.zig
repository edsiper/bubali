//! Code is indexed by compilation unit and then breadth-first within a
//! unit. The front end is also the verifier. It rebuilds auxiliary
//! tables (scope bindings, source locations, patterns, class plans) without
//! executing any JS. An instruction must match the verified register graph
//! before it is installed. No inline cache or JIT image crosses this boundary.
const std = @import("std");
const rt = @import("../vm.zig");
const bc = @import("../bytecode.zig");
const compiler = @import("../compiler.zig");
const mem = @import("../heap.zig");
const Module = @import("../module_record.zig").Module;
const fmt = @import("format.zig");
const Reader = fmt.Reader;
const Writer = fmt.Writer;
const Error = fmt.Error;
const VM = rt.Engine;
const V = bc.Value;
const Name = []const u8;
const Programs = @This();

const Site = struct { code: u32, pc: u32 };
const Mode = enum { script, repl, dynamic, indirect_eval, direct_eval, module };
const Instruction = struct {
    op: bc.Op,
    a: bc.Index,
    b: bc.Index,
    c: bc.Index,
    d: bc.Index,
    e: bc.Index,
    handler: bc.Index,
    tail: bool,
    strict: bool,

    fn of(ins: *const bc.Inst) Instruction {
        return .{ .op = ins.op, .a = ins.a, .b = ins.b, .c = ins.c, .d = ins.d, .e = ins.e, .handler = ins.handler, .tail = ins.tail, .strict = ins.flags.strict };
    }
};

scratch: std.mem.Allocator,
lazy: bool = false,
roots: std.ArrayList(*bc.Code) = .empty,
codes: std.ArrayList(*bc.Code) = .empty,
ids: std.AutoHashMapUnmanaged(*bc.Code, u32) = .empty,
evals: std.AutoHashMapUnmanaged(*bc.EvalScope, Site) = .empty,
templates: std.AutoHashMapUnmanaged(*const bc.Inst, Site) = .empty,
literals: std.AutoHashMapUnmanaged(V, struct { code: u32, index: u32 }) = .empty,

pub fn id(p: *const Programs, code: *bc.Code) Error!u32 {
    return p.ids.get(code) orelse error.UnsupportedSnapshotState;
}

pub fn get(p: *const Programs, r: *Reader) Error!*bc.Code {
    return p.codes.items[try r.id(p.codes.items.len)];
}

pub fn putModule(p: *const Programs, w: *Writer, module: ?*Module) Error!void {
    try w.write(module != null);
    if (module) |m| try w.write(try p.id(m.code orelse return error.UnsupportedSnapshotState));
}

pub fn getModule(p: *const Programs, r: *Reader) Error!?*Module {
    if (!try r.read(bool)) return null;
    const code = try p.get(r);
    if (code.kind != .module) return error.InvalidSnapshot;
    return code.module orelse error.InvalidSnapshot;
}

fn instruction(p: *const Programs, r: *Reader) Error!struct { *bc.Code, *bc.Inst } {
    const code = try p.get(r);
    return .{ code, &code.insts[try r.id(code.insts.len)] };
}

fn modeOf(root: *bc.Code) Mode {
    if (root.kind == .module) return .module;
    if (root.repl) return .repl;
    if (root.eval_mode) return if (root.owner.?.eval_site != null) .direct_eval else .indirect_eval;
    if (root.owner.?.dynamic_params_end != null) return .dynamic;
    return .script;
}

pub fn save(p: *Programs, vm: *VM, w: *Writer) Error!void {
    // A full collection can reorder programs. Emit an eval's parent
    // first so its lexical environment is already available on load.
    var pending: std.AutoHashMapUnmanaged(*bc.Program, *bc.Code) = .empty;
    for (vm.programs.items) |root| {
        // The image covers functions that never ran.
        try vm.materializeAll(root);
        try pending.put(p.scratch, root.owner.?, root);
    }
    var path: std.ArrayList(*bc.Code) = .empty;
    for (vm.programs.items) |root| {
        var next = root.owner;
        while (next) |unit| : (next = unit.parent) {
            const entry = pending.fetchRemove(unit) orelse break;
            try path.append(p.scratch, entry.value);
        }
        while (path.pop()) |entry| try p.roots.append(p.scratch, entry);
    }
    try w.count(p.roots.items.len);
    // Deferral changes the order of captures, so the loader repeats it.
    try w.write(vm.options.dialect.lazy);
    for (p.roots.items) |root| {
        const unit = root.owner.?;
        const mode = modeOf(root);
        try w.write(mode);
        try w.write(root.register_layout);
        try w.bytes(root.filename);
        try w.bytes(root.source);
        try w.write(unit.pinned);
        try w.write(unit.script.origin);
        try w.write(unit.script.referrer);
        if (mode == .direct_eval) try w.write(p.evals.get(unit.eval_site.?) orelse return error.UnsupportedSnapshotState);
        if (mode == .dynamic) try w.count(unit.dynamic_params_end.?);

        var index = p.codes.items.len;
        try p.codes.append(p.scratch, root);
        while (index < p.codes.items.len) : (index += 1) {
            if (index >= fmt.max_records) return error.SnapshotTooLarge;
            const code = p.codes.items[index];
            try p.ids.put(p.scratch, code, @intCast(index));
            try p.codes.appendSlice(p.scratch, code.children);
            try w.write(code.kind);
            try w.write(code.regs);
            try w.write(code.strict);
            try w.count(code.captures.len);
            for (code.captures) |c| try w.write(c);
            try w.count(code.constants.len);
            for (code.constants, 0..) |v, k| {
                if (v.isString()) {
                    try p.literals.put(p.scratch, v, .{ .code = @intCast(index), .index = @intCast(k) });
                    try w.bytes(v.bytes());
                } else if (v.isNumber() or v.tag() == .primitive)
                    try w.int(u64, v.bits)
                else
                    return error.UnsupportedSnapshotState;
            }
            try w.count(code.keys.len);
            for (code.keys) |name| try w.bytes(name);
            try w.count(code.insts.len);
            for (code.insts, 0..) |*ins, pc| {
                const site = Site{ .code = @intCast(index), .pc = @intCast(pc) };
                if (ins.evalScope()) |scope| try p.evals.put(p.scratch, scope, site);
                if (ins.op == .template_object) try p.templates.put(p.scratch, ins, site);
                try w.write(Instruction.of(ins));
            }
        }
    }
}

fn verify(r: *Reader, code: *bc.Code) Error!void {
    if (try r.read(bc.Kind) != code.kind or try r.read(bc.Index) != code.regs or try r.read(bool) != code.strict) return error.InvalidSnapshot;
    if (try r.int(u32) != code.captures.len) return error.InvalidSnapshot;
    for (code.captures) |c| if (!std.meta.eql(c, try r.read(bc.Capture))) return error.InvalidSnapshot;
    if (try r.int(u32) != code.constants.len) return error.InvalidSnapshot;
    for (code.constants) |v| {
        if (v.isString()) {
            if (!std.mem.eql(u8, try r.bytes(), v.bytes())) return error.InvalidSnapshot;
        } else if (try r.int(u64) != v.bits) return error.InvalidSnapshot;
    }
    if (try r.int(u32) != code.keys.len) return error.InvalidSnapshot;
    for (code.keys) |name| if (!std.mem.eql(u8, try r.bytes(), name)) return error.InvalidSnapshot;
    if (try r.int(u32) != code.insts.len) return error.InvalidSnapshot;
    for (code.insts) |*ins| {
        const wire = try r.read(Instruction);
        if (!std.meta.eql(wire, Instruction.of(ins))) return error.InvalidSnapshot;
        ins.* = .{
            .op = wire.op,
            .a = wire.a,
            .b = wire.b,
            .c = wire.c,
            .d = wire.d,
            .e = wire.e,
            .handler = wire.handler,
            .tail = wire.tail,
            .flags = .{ .strict = wire.strict },
            .feedback = ins.feedback,
            .slot = ins.slot,
            .payload = ins.payload,
        };
    }
}

fn loadUnit(p: *Programs, vm: *VM, r: *Reader) Error!void {
    const mode = try r.read(Mode);
    const layout: bc.Code.Layout = if (r.format == 2) .v2 else try r.read(bc.Code.Layout);
    const persistent = vm.storage.allocator();
    const filename = try persistent.dupe(u8, try r.bytes());
    var arena: std.heap.ArenaAllocator = .init(vm.heap.programAllocator());
    defer arena.deinit();
    const a = arena.allocator();
    const source = try a.dupe(u8, try r.bytes());
    const pinned = try r.read(bool);
    const origin = try r.read(?Name);
    const referrer = try r.read(?Name);
    var dialect = vm.options.dialect;
    dialect.lazy = p.lazy;
    const syntax = vm.syntax.allocator();
    vm.diagnostic = .{};
    var parent: ?*bc.Program = null;
    var global: bc.EvalScope = .{};
    var site: ?*bc.EvalScope = null;
    var params_end: ?usize = null;
    const code = switch (mode) {
        .script, .repl => try compiler.compileScript(syntax, a, source, filename, &vm.diagnostic, mode == .script and vm.options.strict, dialect, mode == .repl, layout),
        .dynamic => blk: {
            params_end = try r.int(u32);
            if (params_end.? > source.len or !std.mem.eql(u8, filename, "<Function>")) return error.InvalidSnapshot;
            break :blk try compiler.compileDynamic(syntax, a, source, params_end.?, &vm.diagnostic, dialect, layout);
        },
        .direct_eval, .indirect_eval => blk: {
            if (mode == .direct_eval) {
                const caller, const ins = try p.instruction(r);
                parent = caller.owner;
                site = ins.evalScope() orelse return error.InvalidSnapshot;
            }
            const scope = site orelse &global;
            break :blk try compiler.compileEval(syntax, a, source, filename, &vm.diagnostic, scope.strict, scope, dialect, layout);
        },
        .module => blk: {
            if (!pinned or vm.realm.modules.contains(filename)) return error.InvalidSnapshot;
            const m = try persistent.create(Module);
            m.* = .{ .filename = filename };
            try vm.realm.modules.put(persistent, filename, m);
            break :blk try compiler.compileModule(syntax, a, source, m, &vm.diagnostic, dialect, layout);
        },
    };
    try vm.adopt(&arena, code, parent);
    const unit = code.owner.?;
    unit.eval_site = site;
    unit.dynamic_params_end = params_end;
    unit.pinned = pinned;
    unit.script.origin = if (origin) |s| try unit.arena.allocator().dupe(u8, s) else null;
    unit.script.referrer = if (referrer) |s| try unit.arena.allocator().dupe(u8, s) else null;
    unit.account(vm);
    try p.roots.append(p.scratch, code);
    try vm.materializeAll(code);
    var index = p.codes.items.len;
    try p.codes.append(p.scratch, code);
    while (index < p.codes.items.len) : (index += 1) {
        if (index >= fmt.max_records) return error.SnapshotTooLarge;
        const current = p.codes.items[index];
        try verify(r, current);
        try p.codes.appendSlice(p.scratch, current.children);
    }
}

pub fn load(p: *Programs, vm: *VM, r: *Reader) Error!void {
    const n = try r.count(12);
    if (n > fmt.max_records) return error.SnapshotTooLarge;
    p.lazy = try r.read(bool);
    for (0..n) |_| p.loadUnit(vm, r) catch |err| switch (err) {
        error.SyntaxError => return error.InvalidSnapshot,
        else => return err,
    };
}

// Module topology is restored only after every code unit and JS value has
// an identity. Imported cells can be shared by arbitrarily many modules.
const module_fields = .{ "state", "linked", "dfs_index", "ancestor", "source_cell", "namespace", "deferred_namespace", "namespace_cell", "deferred_cell", "meta", "task", "completion", "failure", "waiting" };

pub fn saveRoots(p: *const Programs, vm: *VM, w: *Writer) Error!void {
    var module_count: usize = 0;
    for (p.roots.items) |code| {
        const unit = code.owner.?;
        try w.value(unit.script_hash);
        try w.count(unit.templates.count());
        var templates = unit.templates.iterator();
        while (templates.next()) |entry| {
            if (entry.key_ptr.realm != @as(*const anyopaque, vm.realm)) return error.UnsupportedSnapshotState;
            try w.write(p.templates.get(entry.key_ptr.site) orelse return error.UnsupportedSnapshotState);
            try w.value(entry.value_ptr.*);
        }
        if (code.kind != .module) continue;
        const m = code.module.?;
        if (m.on_stack or m.state == .loading or m.state == .linking or m.state == .evaluating or vm.realm.modules.get(m.filename) != m)
            return error.UnsupportedSnapshotState;
        module_count += 1;
        inline for (module_fields) |name| try w.write(@field(m, name));
        try p.putModule(w, m.cycle);
        for (m.requests.items) |req| try p.putModule(w, req.resolved);
        for (m.bindings.items) |binding| try w.value(binding.cell);
    }
    if (module_count != vm.realm.modules.count()) return error.UnsupportedSnapshotState;
}

pub fn loadRoots(p: *const Programs, vm: *VM, r: *Reader) Error!void {
    for (p.roots.items) |code| {
        const unit = code.owner.?;
        unit.script_hash = try r.value();
        if (!unit.script_hash.is(V.undef) and !unit.script_hash.isString()) return error.InvalidSnapshot;
        for (0..try r.count(16)) |_| {
            const owner, const ins = try p.instruction(r);
            if (owner.owner != unit or ins.op != .template_object) return error.InvalidSnapshot;
            const entry = try unit.templates.getOrPut(unit.arena.allocator(), .{ .site = ins, .realm = vm.realm });
            if (entry.found_existing) return error.InvalidSnapshot;
            const array = try r.value();
            if (!array.isObject() or mem.Object.from(array).data != .array) return error.InvalidSnapshot;
            entry.value_ptr.* = array;
        }
        unit.account(vm);
        if (code.kind != .module) continue;
        const m = code.module.?;
        inline for (module_fields) |name| @field(m, name) = try r.read(@FieldType(Module, name));
        if (m.state == .loading or m.state == .linking or m.state == .evaluating) return error.InvalidSnapshot;
        m.cycle = try p.getModule(r);
        for (m.requests.items) |*req| {
            req.resolved = try p.getModule(r);
            if (m.linked and req.resolved == null) return error.InvalidSnapshot;
        }
        for (m.bindings.items) |*binding| {
            binding.cell = try r.value();
            if (binding.cell.tag() != .cell and (m.linked or !binding.cell.is(V.undef) or m.getImport(binding.name) == null)) return error.InvalidSnapshot;
        }
        for ([_]V{ m.namespace, m.deferred_namespace }, [_]V{ m.namespace_cell, m.deferred_cell }, 0..) |ns, cell, i| {
            if (!ns.isObject() or mem.Object.from(ns).data != .namespace or cell.tag() != .cell or !cell.ptr(@import("../value.zig").Cell).value.is(ns)) return error.InvalidSnapshot;
            const payload = mem.Object.from(ns).data.namespace;
            if (payload.module != m or payload.deferred != (i == 1)) return error.InvalidSnapshot;
        }
    }
}
