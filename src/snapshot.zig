//! Quiescent, single-realm snapshots. Loading always builds an isolated
//! engine and publishes it only after decoding, validation and a full GC.
const std = @import("std");
const rt = @import("vm.zig");
const mem = @import("heap.zig");
const V = @import("value.zig").Value;
const fmt = @import("snapshot/format.zig");
const Programs = @import("snapshot/programs.zig");
const graph = @import("snapshot/graph.zig");
const Allocator = std.mem.Allocator;
const Name = []const u8;
const VM = rt.Engine;
const Shell = @import("shell.zig").Shell;
const Writer = fmt.Writer;
const Reader = fmt.Reader;
pub const Error = fmt.Error;

fn checkIdle(vm: *const VM, shell: ?*Shell) Error!void {
    if (vm.frame != null or vm.call_depth != 0 or vm.gc_block != 0 or vm.draining_jobs or vm.active_job or
        vm.running_finalizer or vm.managed_depth != 0 or vm.register_top != 0 or vm.tail_roots != null or vm.wasm_run != null or
        vm.waiters.items.len != 0 or vm.realm.profiler.recording != null) return error.SnapshotBusy;
    if (vm.realms != vm.realm or vm.realm.next != null or vm.realm.shadow or !vm.realm.detached_bindings.is(V.undef) or
        vm.realm.console.timers.count() != 0 or !vm.realm.profiler.listener.is(V.undef)) return error.UnsupportedSnapshotState;
    if (shell) |s| {
        if (vm.options.host_data != @as(*anyopaque, s) or s.realms.items.len != 1 or s.realms.items[0].realm != vm.realm)
            return error.UnsupportedSnapshotState;
        if (s.timers.items.len != 0 or s.active_interval != null or s.workers.items.len != 0 or s.endpoint != null or s.next_realm != null)
            return error.SnapshotBusy;
        if (s.marks.count() != 0 or s.os.previous.items.len != 0 or s.os.environment != null or s.os.mask != 0o022 or s.debug_previous != null or s.exit_code != null)
            return error.UnsupportedSnapshotState;
    } else if (vm.options.host_data != null or vm.report_microtask_error != null or vm.defer_finalizers or vm.defer_wakeups)
        return error.UnsupportedSnapshotState;
}

// Configuration affecting the compiler and installed intrinsics must match.
// Host capabilities, allocators, interrupts and tier selection stay local.
const compatibility = .{ "dialect", "strict", "expose_async_hooks", "expose_fast_api", "wasm_test_streaming", "track_rejections" };
const engine_fields = .{ "priority", "battery_saver", "random_state", "allow_atomics_wait", "last_result", "exception", "stack_targets", "continuation_data" };
const realm_fields = .{
    "global",      "eval_fn",     "thrower",         "intl_fallback", "module_source_constructor", "intl_legacy",
    "wasm_js_tag", "regexp_ctor", "last_match",      "array_ctor",    "array_values",              "promise_ctor",
    "extras",      "error_ctor",  "stack_accessors", "prototypes",    "typed_protos",              "typed_ctors",
};
const console_fields = .{ "string", "parse_int", "parse_float" };
const hook_fields = .{ "current", "await_parent", "next_id", "next_hook" };
const guards = @typeInfo(@import("protectors.zig").State).@"struct";

fn saveRoots(vm: *VM, w: *Writer, programs: *const Programs) Error!void {
    const realm = vm.realm;
    inline for (engine_fields) |name| try w.write(@field(vm, name));
    inline for (realm_fields) |name| try w.write(@field(realm, name));
    inline for (console_fields) |name| try w.write(@field(realm.console, name));
    inline for (hook_fields) |name| try w.write(@field(vm.async_hooks, name));
    inline for (guards.field_names, guards.field_types) |name, T| if (T == bool) try w.write(@field(vm.protectors, name));
    try w.write(vm.symbols);
    try w.values(vm.retained.items);
    try w.values(vm.async_hooks.enabled.items);
    try w.values(vm.finalizers.items);
    inline for (.{ "kept_alive", "unhandled" }) |field| {
        const set = &@field(vm, field);
        try w.count(set.count());
        var it = set.keyIterator();
        while (it.next()) |v| try w.value(v.*);
    }
    try w.count(vm.jobs.len);
    var jobs = vm.jobs.iterator();
    while (jobs.next()) |job| try w.write(job);
    try w.count(vm.symbol_registry.count());
    var symbols = vm.symbol_registry.iterator();
    while (symbols.next()) |entry| {
        try w.bytes(entry.key_ptr.*);
        try w.value(entry.value_ptr.*);
    }
    try w.count(realm.lexical.count());
    var bindings = realm.lexical.iterator();
    while (bindings.next()) |entry| {
        try w.bytes(entry.key_ptr.*);
        try w.write(entry.value_ptr.*);
    }
    try w.count(realm.lexical_order.items.len);
    for (realm.lexical_order.items) |key| try w.bytes(key);
    try programs.saveRoots(vm, w);
}

fn shellFeatures(shell: ?*Shell) u8 {
    const s = shell orelse return 0;
    return 1 | (if (s.file_dir != null) @as(u8, 2) else 0) | (if (s.allow_write) @as(u8, 4) else 0) |
        (if (s.restricted) @as(u8, 128) else 0) | (if (s.expose_gc) @as(u8, 8) else 0) | (if (s.input != null) @as(u8, 16) else 0);
}

/// An image still holds the globals that existed when it was saved.
fn deniedGlobals(options: rt.Options) u8 {
    const allowed = options.permissions;
    return (if (!allowed.wasm) @as(u8, 32) else 0) | (if (!allowed.shared_memory) @as(u8, 64) else 0);
}

pub fn save(vm: *VM, a: Allocator, shell: ?*Shell) Error![]u8 {
    try checkIdle(vm, shell);
    try vm.collect();
    var scratch: std.heap.ArenaAllocator = .init(a);
    defer scratch.deinit();
    var w = Writer{ .a = a, .scratch = scratch.allocator() };
    defer w.buf.deinit(a);
    try w.begin();
    try w.write(shellFeatures(shell) | deniedGlobals(vm.options));
    inline for (compatibility) |field| try w.write(@field(vm.options, field));
    // Workers have exited, but may have spent part of a shared allowance.
    try w.write(vm.options.max_heap_bytes);
    try w.write(vm.options.fuel);
    try w.write(vm.fuelLeft());
    try w.write(vm.symbol_counter);
    var programs = Programs{ .scratch = w.scratch };
    try programs.save(vm, &w);
    const offset = w.buf.items.len;
    try w.count(0);
    if (shell) |s| {
        try w.value(s.shared);
        try w.write(s.next_id);
    }
    try saveRoots(vm, &w, &programs);
    w.setSize(offset);
    try graph.save(vm, &w, &programs);
    return w.finish(vm.options);
}

fn loadRoots(vm: *VM, r: *Reader, programs: *const Programs) Error!void {
    const realm = vm.realm;
    const a = vm.heap.payloadAllocator();
    inline for (engine_fields) |name| @field(vm, name) = try r.read(@FieldType(VM, name));
    inline for (realm_fields) |name| @field(realm, name) = try r.read(@FieldType(rt.Realm, name));
    inline for (console_fields) |name| @field(realm.console, name) = try r.value();
    inline for (hook_fields) |name| @field(vm.async_hooks, name) = try r.read(@TypeOf(@field(vm.async_hooks, name)));
    inline for (guards.field_names, guards.field_types) |name, T| if (T == bool) {
        @field(vm.protectors, name) = try r.read(bool);
    };
    for (vm.symbols) |s| if (!(try r.value()).is(s)) return error.InvalidSnapshot;
    if (!graph.is(realm.global, .ordinary) or !graph.is(realm.wasm_js_tag, .wasm_tag)) return error.InvalidSnapshot;
    inline for (.{ "eval_fn", "thrower", "array_ctor", "promise_ctor", "regexp_ctor", "error_ctor" }) |field| {
        if (!graph.is(@field(realm, field), .native)) return error.InvalidSnapshot;
    }
    for (realm.prototypes) |proto| if (!proto.isObject() and !proto.is(V.nil)) return error.InvalidSnapshot;
    const match = realm.last_match;
    if (match.subject.isString()) {
        for (0..11) |i| {
            if (i < 10 and i >= match.count or i == 10 and match.count <= 1) continue;
            const from = match.spans[i * 2];
            const to = match.spans[i * 2 + 1];
            if (i > 0 and from == @import("pattern.zig").none and to == from) continue;
            if (to > match.subject.bytes().len or from > to) return error.InvalidSnapshot;
        }
    } else if (!match.subject.is(V.undef) and !match.subject.is(V.empty)) return error.InvalidSnapshot;
    const retained = try r.values(vm.a);
    vm.retained.deinit(vm.a);
    vm.retained = .fromOwnedSlice(retained);
    vm.async_hooks.enabled = .fromOwnedSlice(try r.values(a));
    for (vm.async_hooks.enabled.items) |v| if (!graph.is(v, .async_hook)) return error.InvalidSnapshot;
    vm.finalizers = .fromOwnedSlice(try r.values(vm.a));
    for (vm.finalizers.items) |v| if (!graph.is(v, .registry) or !mem.Object.from(v).data.registry.queued) return error.InvalidSnapshot;
    inline for (.{ "kept_alive", "unhandled" }) |field| {
        const set = &@field(vm, field);
        for (0..try r.count(8)) |_| {
            const v = try r.value();
            if (comptime std.mem.eql(u8, field, "unhandled")) {
                if (!graph.is(v, .promise)) return error.InvalidSnapshot;
            }
            if ((try set.getOrPut(a, v)).found_existing) return error.InvalidSnapshot;
        }
    }
    for (0..try r.count(35)) |_| {
        const job = try r.read(rt.Job);
        if (!graph.resultSlot(job.result)) return error.InvalidSnapshot;
        if (job.action == .intrinsic and (job.empty_args or !graph.is(job.result, .promise)))
            return error.InvalidSnapshot;
        if (job.action == .resume_task) {
            if (job.empty_args or job.reject or !job.result.is(V.undef) or !graph.is(job.callback, .generator))
                return error.InvalidSnapshot;
            const g = mem.Object.from(job.callback).data.generator;
            if (g.state != .suspended or mem.Object.from(g.callee).data.function.code.insts[g.pc - 1].op != .await_value)
                return error.InvalidSnapshot;
        }
        try vm.jobs.pushBack(a, job);
    }
    for (0..try r.count(12)) |_| {
        const key = try r.bytes();
        const v = try r.value();
        if (v.tag() != .symbol or vm.symbol_registry.contains(key)) return error.InvalidSnapshot;
        const desc = @import("operations.zig").symbolDescription(v) orelse return error.InvalidSnapshot;
        if (!std.mem.eql(u8, desc, key)) return error.InvalidSnapshot;
        try vm.symbol_registry.put(a, desc, v);
    }
    for (0..try r.count(16)) |_| {
        const key = try r.bytes();
        if (realm.lexical.contains(key)) return error.InvalidSnapshot;
        _ = try realm.addLexical(a, key, try r.read(rt.Global));
    }
    const ordered = try r.count(4);
    if (ordered > realm.lexical.count()) return error.InvalidSnapshot;
    for (0..ordered) |_| try realm.lexical_order.append(a, realm.lexical.getKey(try r.bytes()) orelse return error.InvalidSnapshot);
    try programs.loadRoots(vm, r);
    try r.done();
    realm.regexp_revision = 0;
    realm.collator_revision = 0;
    realm.typed_revisions = @splat(0);
    realm.typed_shared_revision = 0;
    realm.typed_ctor_revision = 0;
    vm.refreshTierThreshold();
}

fn decode(vm: *VM, r: *Reader, counter: u64, shell: ?*Shell) Error!void {
    var scratch: std.heap.ArenaAllocator = .init(vm.a);
    defer scratch.deinit();
    var programs = Programs{ .scratch = scratch.allocator() };
    var fresh = try graph.Fresh.init(vm, programs.scratch, counter);
    try programs.load(vm, r);
    const roots = try r.bytes();
    const nodes = try graph.load(vm, r, &programs, &fresh);
    var root_reader = Reader{ .data = roots, .nodes = nodes };
    if (shell) |s| {
        s.shared = try root_reader.value();
        s.next_id = try root_reader.read(u32);
        if (vm.options.dialect.d8 and s.shared.tag() != .cell) return error.InvalidSnapshot;
    }
    try loadRoots(vm, &root_reader, &programs);
    try vm.collect();
}

fn stricter(a: anytype, b: @TypeOf(a)) @TypeOf(a) {
    if (a == 0 or b == 0) return @max(a, b);
    return @min(a, b);
}

pub fn load(a: Allocator, options: rt.Options, image: Name, shell: ?*Shell) Error!VM {
    var r = try fmt.open(options, image);
    if (try r.read(u8) != shellFeatures(shell) | deniedGlobals(options)) return error.SnapshotIncompatible;
    inline for (compatibility) |field| {
        if (!std.meta.eql(@field(options, field), try r.read(@FieldType(rt.Options, field)))) return error.SnapshotIncompatible;
    }
    var config = options;
    config.max_heap_bytes = stricter(options.max_heap_bytes, try r.read(usize));
    const fuel = try r.read(u64);
    const remaining = try r.read(u64);
    if (remaining > fuel) return error.InvalidSnapshot;
    config.fuel = stricter(options.fuel, fuel);
    const counter = try r.read(u64);
    var vm = try VM.init(a, config);
    errdefer vm.deinit();
    errdefer if (shell) |s| s.deinit(&vm);
    if (shell) |s| try s.install(&vm);
    if (config.group == null) {
        vm.fuel = config.fuel -| (fuel - remaining);
    } else vm.work(std.math.lossyCast(usize, (fuel - remaining) *| 64)) catch {};
    decode(&vm, &r, counter, shell) catch |err| switch (err) {
        error.OutOfMemory => return vm.allocationError(error.OutOfMemory),
        error.Exception, error.SyntaxError => return error.InvalidSnapshot,
        else => return err,
    };
    return vm;
}

pub fn restore(vm: *VM, image: Name) Error!void {
    try checkIdle(vm, null);
    const replacement = try load(vm.a, vm.options, image, null);
    vm.deinit();
    vm.* = replacement;
}
