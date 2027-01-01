//! Bytecode lowering, shared optimization passes and executable image lifecycle.
//! Backends emit into writable scratch memory and publish a sealed RX image.
const builtin = @import("builtin");
const std = @import("std");
const bc = @import("bytecode.zig");
const equality = @import("jit_equality.zig");
const V = bc.Value;
const Index = bc.Index;
const Allocator = std.mem.Allocator;
const Op = bc.Op;
const loop = @import("jit_loop.zig");
const LoopPlan = loop.Plan;
const wide = @import("jit_bigint.zig");
const series = @import("jit_series.zig");
const captures = @import("jit_capture.zig");
const scan = @import("jit_collection.zig");
const data_view = @import("jit_data_view.zig");
const fusion = @import("jit_fusion.zig");
const checked = @import("jit_state.zig");
const span = @import("jit_span.zig");
const rows = @import("jit_rows.zig");
const StringMap = @import("jit_string_map.zig");
const cumulative = @import("jit_cumulative.zig");
const construction = @import("jit_construct.zig");

// The uncommon string, symbol and BigInt cases cannot invoke JS.
// Share one ABI leaf instead of entering a runtime dispatch stub.
pub fn truthy(bits: u64) callconv(.c) u32 {
    return @intFromBool(@import("operations.zig").truthy(.{ .bits = bits }));
}

/// Shared by both native backends for primitive values with contents.
pub fn contentsEqual(left: u64, right: u64) callconv(.c) u32 {
    return @intFromBool(@import("operations.zig").strictEqual(.{ .bits = left }, .{ .bits = right }));
}

pub fn typeValue(bits: u64) callconv(.c) u64 {
    return @import("operations.zig").typeValue(.{ .bits = bits }).bits;
}
pub fn runtimeType(bits: u64) callconv(.c) u32 {
    return @backingInt(@import("operations.zig").runtimeType(.{ .bits = bits }));
}

/// Except on a terminal return, a fused access publishes its key. Compound
/// assignments may reuse that value after arbitrary JavaScript execution.
pub const IndexInput = struct {
    source: Index,
    dest: Index,
    resume_offset: *u32,
    number: bool,
    named: bool = false,
    direct_return: bool = false,
    field_source: Index = bc.none,
    fixed: ?@import("jit_indexed.zig").Fixed = null,

    pub fn denseMiss(input: IndexInput, ins: bc.Inst, hooks: *const Hooks) ?Stub {
        if (input.direct_return) return @import("jit_indexed.zig").returnMiss;
        const vm = hooks.engine orelse return null;
        if (vm.options.profile) return null;
        if (ins.op == .get) return @import("execution.zig").denseReadMiss;
        if (ins.feedback == .missing_store) return @import("execution.zig").denseWriteMiss;
        return null;
    }
};
fn fuseIndex(code: *const bc.Code, i: usize, joins: []const bool, hooks: *const Hooks) bool {
    if (i + 1 == code.insts.len or joins[i + 1] or hooks.typed_hits == null or hooks.property_hits_offset == null or hooks.element_hits_offset == null) return false;
    const key = code.insts[i];
    const use = code.insts[i + 1];
    if (key.a == key.c or (use.op != .get and use.op != .set) or use.e != 0 or use.d != bc.none) return false;
    const cache = use.cache() orelse return false;
    if (use.indexed == .dense and cache.array_access != .dense and !(cache.runtime_key and hooks.runtime_key_hits != null)) {
        return use.op == .get and key.c == use.b and key.a == use.c and cache.specializeKey();
    }
    return switch (use.op) {
        .get => key.c == use.b and key.a == use.c,
        .set => key.c == use.a and key.a == use.b and key.a != use.c,
        else => false,
    };
}

fn integerLiteral(code: *const bc.Code, ins: bc.Inst, prev: bc.Inst) ?u32 {
    switch (ins.op) {
        .band, .bor, .bxor, .shl, .shr, .ushr => {},
        else => return null,
    }
    if (prev.op != .constant or prev.a != ins.c) return null;
    const v = code.constants[prev.b];
    return if (v.isNumber()) @import("text.zig").toUint32(v.asNum()) else null;
}

pub const Stub = *const fn (*anyopaque, Index) callconv(.c) bc.Status;
/// Fixed call-site metadata. Callee, receiver and arguments are always
/// read from the live JS registers after evaluating the argument list.
pub const CallSite = packed struct(u64) {
    pc: Index,
    result: u16,
    count: u16,

    pub const StubFn = *const fn (*anyopaque, u64, *bc.Code, u64, u64, [*]const V) callconv(.c) bc.Status;

    pub fn accepts(ins: bc.Inst) bool {
        if (ins.op != .call or ins.tail or ins.a > 65535 or ins.e > 65535 or ins.d == bc.none) return false;
        const code = ins.callTarget() orelse return false;
        // The target-specific stub can carry a tail transfer. Mixed
        // sites still need a single entry that works for every arm.
        return if (ins.extra_targets == 0) direct(code) else eligible(code);
    }

    pub fn eligible(code: *const bc.Code) bool {
        return !code.has_tail_calls and direct(code);
    }

    fn direct(code: *const bc.Code) bool {
        return !code.generator and !code.async_fn and !code.eval_mode and
            (code.kind == .method or code.kind == .function or code.kind == .arrow);
    }
};

pub const ArrayRegion = extern struct { address: usize = 0, length: usize = 0 };
pub const Hooks = struct {
    engine: ?*@import("vm.zig").Engine = null,
    copied: ?*const @import("jit_background.zig").Job = null,
    inline_counters: bool = true,
    /// Offset of the pointer to the first register in the VM frame.
    regs: u32,
    /// Explicit tier requests must reach a real callee entry even if
    /// optimized caller code was compiled before the request.
    tier_controls: bool = false,
    stubs: [std.meta.tags(Op).len]Stub,
    deopt: Stub,
    bigint: ?wide.Hook = null,
    bigint_scalar: ?*const fn (bc.Op) ?Stub = null,
    series_loop: ?series.Hook = null,
    construct: ?construction.Hook = null,
    known_call: ?CallSite.StubFn = null,
    arrow_call: ?CallSite.StubFn = null,
    transfer_call: ?CallSite.StubFn = null,
    polymorphic_call: ?CallSite.StubFn = null,
    builtin_stub: ?*const fn (bc.Intrinsic) Stub = null,
    capture_loop: ?captures.Hook = null,
    guard_loop: ?fusion.Hook = null,
    state_loop: ?checked.Hook = null,
    collection_loop: ?scan.Hook = null,
    span_loop: ?span.Hook = null,
    cumulative_loop: ?cumulative.Hook = null,
    iterator_commit: ?Stub = null,
    iterator_open: ?Stub = null,
    prepare_output: ?*const fn (*anyopaque, *const loop.Output) callconv(.c) bc.Status = null,
    commit_output: ?Stub = null,
    limited_offset: ?u32 = null,
    integer_entries: ?u32 = null,
    vector_iterations: ?u32 = null,
    sum_iterations: ?u32 = null,
    word_reductions: ?u32 = null,
    scan_iterations: ?u32 = null,
    unrolled_iterations: ?u32 = null,
    entries_offset: ?u32 = null,
    countdown_entries: ?u32 = null,
    spill_entries: ?u32 = null,
    poll_offset: ?u32 = null,
    args_offset: ?u32 = null,
    callee_offset: ?u32 = null,
    captures_offset: ?u32 = null,
    property_hits_offset: ?u32 = null,
    prototype_hits_offset: ?u32 = null,
    path_hits: ?u32 = null,
    missing_hits: ?u32 = null,
    primitive_hits_offset: ?u32 = null,
    character_hits: ?u32 = null,
    character_wrappers: ?u32 = null,
    accessor_hits: ?u32 = null,
    counters: ?struct { vm: u32, stats: u32 } = null,
    characters: ?u32 = null,
    small_strings: ?u32 = null,
    global: ?struct { realm: u32, epoch: u32, hits: u32 } = null,
    element_hits_offset: ?u32 = null,
    typed_hits: ?u32 = null,
    typed_fields: ?u32 = null,
    runtime_key_hits: ?u32 = null,
    dictionary_hits: ?u32 = null,
    keyed_calls: ?u32 = null,
    literal_element_hits: ?u32 = null,
    typed_conditions: ?u32 = null,
    binding_hits: ?u32 = null,
    inline_allowed: ?u32 = null,
    inline_hits: ?u32 = null,
    decision_hits: ?u32 = null,
    predicate_hits: ?u32 = null,
    predicate_branches: ?u32 = null,
    boolean_guards: ?u32 = null,
    interned_comparisons: ?u32 = null,
    captured_nulls: ?u32 = null,
    literal_returns: ?u32 = null,
    lexical_numbers: ?u32 = null,
    grouped_stores: ?u32 = null,
    shared_field_guards: ?u32 = null,
    tail_calls: ?u32 = null,
    field_slots: ?u32 = null,
    field_guard: ?*const fn (*anyopaque, Index, Index, u32) callconv(.c) bc.Status = null,
    region_bases: ?u32 = null,
    region_lengths: ?u32 = null,
    region_kinds: ?u32 = null,
    array_region: ?*const fn (*anyopaque, Index, u64, ?*bc.PropertyCache, u32) callconv(.c) ArrayRegion = null,
    recursive_guard: ?*const fn (*anyopaque, Index) callconv(.c) u32 = null,
    recursive_hits: ?u32 = null,
    memo_hits: ?u32 = null,
    fixed_elements: ?u32 = null,
    unchanged_writes: ?u32 = null,
    word_hits: ?u32 = null,
    word_chains: ?u32 = null,
    loop_target: ?*const fn (*anyopaque, Index, Index) callconv(.c) bc.Status = null,
};

const Assembler = if (builtin.cpu.arch == .aarch64) @import("jit_arm64.zig").Assembler else @import("jit_x64.zig").Assembler;
pub const Error = error{ OutOfMemory, CodeTooLarge, InvalidBranch, Unavailable };
extern fn __clear_cache(start: usize, end: usize) callconv(.c) void;

// A sort can reuse a frame for (x, y) => fn(x, y, ...captures).
// Only parameter and capture loads precede the call. No step may
// publish a change or invoke JS without first cancelling reuse.
fn reusableComparator(code: *const bc.Code, args: @import("jit_parameters.zig"), pc: Index, g: *const @import("jit_inline.zig").Graph) bool {
    const call = code.insts[pc];
    if (g.next_pc != bc.none or call.handler != bc.none or call.evalScope() != null or
        args.count != 2 or pc + 1 >= code.insts.len or call.op != .call or call.tail or call.c != bc.none or
        call.a < 5 or call.b < 5 or call.d != call.b + 1 or call.e < 2 or args.end + 1 + call.e != pc or
        code.insts[pc + 1].op != .ret or code.insts[pc + 1].a != call.a or
        (call.a >= call.b and call.a < call.d + call.e)) return false;
    for (code.insts[args.end..pc], 0..) |load, i| {
        if (load.a != call.b + i or load.handler != bc.none or load.evalScope() != null) return false;
        switch (i) {
            1, 2 => if (load.op != .read_local or load.b != i + 2) return false,
            else => if (load.op != .read_up) return false,
        }
    }
    for (g.steps.items) |step| {
        if (step.insertion != null or step.alternate != null) return false;
        switch (step.op) {
            .target, .field, .captured, .dense_guard, .header, .elided, .arithmetic, .compare, .edge, .element, .number, .join, .verified_call, .number_truth, .string, .strict, .exit, .back => {},
            else => return false,
        }
    }
    for (g.sources.items) |src| if (src == .input and (src.input < call.b or src.input >= call.d + call.e)) return false;
    return true;
}

fn testBranch(code: *const bc.Code, joins: []const bool, pc: usize) ?bc.Inst {
    if (pc + 2 >= code.insts.len or joins[pc + 1]) return null;
    const cmp = code.insts[pc];
    switch (cmp.op) {
        .eq, .ne, .strict_eq, .strict_ne, .lt, .gt, .le, .ge => {},
        else => return null,
    }
    const use = code.insts[pc + 1];
    if ((use.op != .if_true and use.op != .if_false) or use.c != 1 or use.a != cmp.a) return null;
    return use;
}

// Temporary graphs die after lowering. Temporary machine code, patch
// lists and facts die at publication. Lend each phase its own arena
// with an empty cache slot while the compiler is using it.
const Workspace = struct {
    const Arena = @import("arena.zig");
    const Phase = enum { emission, analysis };
    const emission_limit = 256 * 1024;
    const analysis_limit = 192 * 1024;
    arena: Arena,
    slot: ?*Arena.State = null,
    limit: usize = 0,

    fn borrow(a: Allocator, engine: ?*@import("vm.zig").Engine, phase: Phase) Workspace {
        const vm = engine orelse return .{ .arena = .init(a) };
        const slot = switch (phase) {
            .emission => &vm.emission_scratch,
            .analysis => &vm.inline_scratch,
        };
        // Keep scratch space for ordinary functions. A large outlier
        // should not set the retained size of either arena for the VM.
        const retained_bytes: usize = switch (phase) {
            .emission => emission_limit,
            .analysis => analysis_limit,
        };
        const result = Workspace{
            .arena = slot.promote(vm.heap.workingAllocator()),
            .slot = slot,
            .limit = if (vm.heap.budget) |b| b.retained(retained_bytes) else retained_bytes,
        };
        slot.* = .init;
        return result;
    }

    fn release(ws: *Workspace) void {
        const slot = ws.slot orelse return ws.arena.deinit();
        if (!ws.arena.reset(.{ .retain_with_limit = ws.limit })) return ws.arena.deinit();
        // A nested compilation may have left its own empty workspace.
        slot.promote(ws.arena.child_allocator).deinit();
        slot.* = ws.arena.state;
    }
};

pub fn compile(a: Allocator, code: *const bc.Code, tier: bc.Tier, hooks: *const Hooks) Error!bc.Image {
    if (comptime !bc.supported) return error.Unavailable;
    if (code.insts.len == 0 or code.insts.len > 1_000_000 or code.regs > 1_000_000) return error.CodeTooLarge;
    var emission = Workspace.borrow(a, hooks.engine, .emission);
    defer emission.release();
    const temp = emission.arena.allocator();
    const offsets = try a.alloc(u32, code.insts.len);
    errdefer a.free(offsets);
    const known = try temp.alloc(bool, code.regs);
    @memset(known, false);
    const joins = try temp.alloc(bool, code.insts.len);
    @memset(joins, false);
    // A store in the same function would invalidate an embedded lexical
    // number on the very next call, even before a loop gets a second trip.
    const track_writes = tier == .optimized and hooks.engine != null and hooks.engine.?.realm.lexical.count() != 0;
    const assigned = try temp.alloc(bool, if (track_writes) code.globals.len else 0);
    @memset(assigned, false);
    for (code.insts) |ins| {
        if ((ins.op == .write_global or ins.op == .init_global) and ins.a < assigned.len) assigned[ins.a] = true;
        const target = switch (ins.op) {
            .jump, .loop => ins.a,
            .if_defined, .if_nullish, .if_not_nullish, .if_true, .if_false => ins.b,
            else => ins.handler,
        };
        if (target != bc.none) {
            if (target >= joins.len) return error.InvalidBranch;
            joins[target] = true;
        }
    }
    const locals: @import("jit_locals.zig") = if (tier == .optimized) try @import("jit_locals.zig").analyze(temp, code) else .{};
    var as = Assembler{ .allocator = temp, .hooks = hooks };
    try as.begin();
    const Condition = @import("jit_condition.zig").Plan;
    var conditions: std.AutoHashMapUnmanaged(Index, *Condition) = .empty;
    if (tier == .optimized and hooks.typed_hits != null and hooks.typed_conditions != null) {
        for (code.insts, 0..) |ins, i| {
            if (ins.op != .if_true and ins.op != .if_false) continue;
            if (Condition.analyze(code, @intCast(i))) |plan| {
                const ptr = try temp.create(Condition);
                ptr.* = plan;
                try conditions.put(temp, ins.d - 1, ptr);
            }
        }
    }
    var plans: std.AutoHashMapUnmanaged(Index, *LoopPlan) = .empty;
    var match_plans: std.AutoHashMapUnmanaged(Index, *captures.Plan) = .empty;
    var scan_plans: std.AutoHashMapUnmanaged(Index, scan.Program) = .empty;
    var dependencies: std.ArrayList(u32) = .empty;
    var global_call_sites = false;
    var field_shapes: std.AutoArrayHashMapUnmanaged(u32, void) = .empty;
    var lexical_reads: ?*@import("jit_global.zig").Binding = null;
    errdefer if (lexical_reads) |w| w.destroy(a);
    var global_writes: std.AutoArrayHashMapUnmanaged(Index, void) = .empty;
    var view_sites: u32 = 0;
    var dense_sites: u32 = 0;
    var fusion_plans: std.AutoHashMapUnmanaged(Index, *fusion.Plan) = .empty;
    var state_plans: std.AutoHashMapUnmanaged(Index, *checked.Plan) = .empty;
    var span_plans: std.AutoHashMapUnmanaged(Index, span.Program) = .empty;
    const enable_inline = hooks.inline_allowed != null and hooks.inline_hits != null;
    const enable_ssa = hooks.counters != null and hooks.engine != null and
        hooks.known_call != null and hooks.global != null and hooks.element_hits_offset != null and
        !hooks.engine.?.options.profile and hooks.engine.?.options.dialect.coverage == .off;
    var inline_sites: u32 = 0;
    var inline_data: ?*@import("jit_resume.zig").Storage = null;
    errdefer if (inline_data) |storage| storage.destroy(a);
    const owner = if (enable_ssa and tier == .optimized) hooks.engine else null;
    var analysis = Workspace.borrow(a, owner, .analysis);
    defer analysis.release();
    const inline_arena = &analysis.arena;
    var constructor_count: usize = 0;
    var output_count: usize = 0;
    var bigint_count: usize = 0;
    var series_count: usize = 0;
    if (tier == .optimized and hooks.limited_offset != null and hooks.entries_offset != null) {
        for (code.insts, 0..) |ins, i| {
            if (ins.op == .loop) {
                if (hooks.span_loop != null and !hooks.tier_controls and hooks.engine != null) {
                    if (StringMap.analyze(code, ins.a, @intCast(i))) |map| {
                        const storage = try @import("jit_resume.zig").Storage.ensure(a, &inline_data);
                        const plan = try storage.owned().create(StringMap);
                        plan.* = map;
                        try span_plans.put(temp, ins.a, .{ .tail = @intCast(i), .op = .{ .string_map = plan } });
                        continue;
                    }
                    if (rows.Plan.analyze(code, ins.a, @intCast(i))) |row| {
                        const storage = try @import("jit_resume.zig").Storage.ensure(a, &inline_data);
                        const r = try storage.owned().create(rows.Program);
                        r.* = .{ .plan = row };
                        try span_plans.put(temp, ins.a, .{ .tail = @intCast(i), .op = .{ .rows = r } });
                        continue;
                    }
                }
                if (hooks.span_loop != null) if (span.Program.analyze(code, @intCast(i), &conditions)) |program| {
                    try span_plans.put(temp, ins.a, program);
                    // A mixed addition site can receive an all-numeric
                    // reduction on the next call. Keep its register loop.
                    if (program.op != .join or program.op.join.callback) continue;
                };
                if (hooks.capture_loop != null) if (captures.Plan.analyze(code, @intCast(i))) |plan| {
                    const ptr = try temp.create(captures.Plan);
                    ptr.* = plan;
                    try match_plans.put(temp, plan.body.head, ptr);
                    continue;
                };
                // A failed array scan can still enter the general numeric
                // loop, including after a change to a typed array.
                if (hooks.collection_loop != null) if (scan.Program.analyzeMatch(code, @intCast(i))) |program| {
                    try scan_plans.put(temp, ins.a, program);
                };
                if (LoopPlan.analyze(code, @intCast(i))) |plan| {
                    const supports_big = plan.countdown == bc.none and hooks.bigint != null and wide.Program.analyze(&plan, code) != null;
                    if (plan.bigint_only and !supports_big) continue;
                    if (plan.num_calls != 0 and (!enable_inline or hooks.loop_target == null)) continue;
                    if ((plan.num_fields != 0 or plan.has_members) and (hooks.field_guard == null or hooks.field_slots == null or hooks.property_hits_offset == null)) continue;
                    if (plan.num_regions != 0 and (hooks.array_region == null or hooks.element_hits_offset == null)) continue;
                    if (plan.iterator_index != 0 and hooks.iterator_commit == null) continue;
                    if (plan.num_regions > 3 and hooks.region_bases == null) continue;
                    if (plan.num_regions != 0 and hooks.region_lengths == null) continue;
                    if (plan.output != null) {
                        if (hooks.prepare_output == null or hooks.commit_output == null) continue;
                        output_count += 1;
                        if (hooks.guard_loop != null) if (fusion.Plan.analyze(code, &plan)) |fused| {
                            const candidate = try temp.create(fusion.Plan);
                            candidate.* = fused;
                            candidate.body.series_path = hooks.series_loop != null and series.Program.analyze(&candidate.body, code) != null;
                            if (candidate.body.series_path) series_count += 1;
                            try fusion_plans.put(temp, candidate.body.head, candidate);
                        };
                    }
                    const ptr = try temp.create(LoopPlan);
                    ptr.* = plan;
                    ptr.bigint_path = supports_big;
                    ptr.series_path = plan.countdown == bc.none and hooks.series_loop != null and series.Program.analyze(&plan, code) != null;
                    if (ptr.series_path) series_count += 1;
                    if (supports_big) bigint_count += 1;
                    try plans.put(temp, plan.head, ptr);
                    for (plan.calls[0..plan.num_calls]) |c| if (code.insts[c.load].op == .get) {
                        inline_sites += 1;
                    };
                } else {
                    if (hooks.collection_loop != null) if (scan.Program.analyze(code, @intCast(i))) |program| {
                        try scan_plans.put(temp, ins.a, program);
                        continue;
                    };
                    if (hooks.state_loop != null) if (checked.Plan.analyze(code, @intCast(i))) |plan| {
                        const ptr = try temp.create(checked.Plan);
                        ptr.* = plan;
                        try state_plans.put(temp, ins.a, ptr);
                    };
                }
            }
        }
    }
    if (tier == .optimized and enable_inline and hooks.construct != null) {
        for (code.insts) |ins| if (ins.op == .construct and ins.callTarget() != null) {
            constructor_count += 1;
        };
    }
    var data_count: usize = 0;
    if (tier == .optimized and enable_inline and hooks.builtin_stub != null) {
        for (code.insts) |ins| if (ins.feedback != .generic and data_view.matches(ins)) {
            data_count += 1;
        };
    }
    const data_views = try a.alloc(data_view.Program, data_count);
    errdefer a.free(data_views);
    var data_written: usize = 0;
    const constructors = try a.alloc(construction.Program, constructor_count);
    errdefer a.free(constructors);
    var constructors_written: usize = 0;
    const outputs = try a.alloc(loop.Output, output_count);
    errdefer a.free(outputs);
    const reductions = try a.alloc(series.Program, series_count);
    errdefer a.free(reductions);
    var series_written: usize = 0;
    const bigints = try a.alloc(wide.Program, bigint_count);
    errdefer a.free(bigints);
    var big_written: usize = 0;
    const guards = try a.alloc(fusion.Guard, fusion_plans.count());
    errdefer a.free(guards);
    var fusion_count: usize = 0;
    const states = try a.alloc(checked.Program, state_plans.count());
    errdefer a.free(states);
    var state_count: usize = 0;
    const spans = try a.alloc(span.Program, span_plans.count());
    errdefer a.free(spans);
    var span_count: usize = 0;
    const scans = try a.alloc(scan.Program, scan_plans.count());
    errdefer a.free(scans);
    var scan_count: usize = 0;
    const match_programs = try a.alloc(captures.Program, match_plans.count());
    errdefer a.free(match_programs);
    var match_written: usize = 0;
    var written: usize = 0;
    var recursive_sites: u32 = 0;
    const recursive = if (tier == .optimized and hooks.recursive_guard != null and hooks.args_offset != null and hooks.recursive_hits != null)
        if (code.has_tail_calls)
            if (enable_ssa and !hooks.tier_controls) try @import("jit_function.zig").Plan.analyzeTail(temp, code, a, &inline_data) else null
        else
            try @import("jit_function.zig").Plan.analyze(temp, code, null)
    else
        null;
    const memo = if (recursive != null and recursive.?.tail_guard == null and recursive.?.params == 1 and recursive.?.calls > 1)
        try a.create(@import("jit_function.zig").Memo)
    else
        null;
    errdefer if (memo) |table| a.destroy(table);
    if (memo) |table| table.* = .{ .binding = recursive.?.binding };
    const Params = @import("jit_parameters.zig");
    const Callback = @import("jit_array_reuse.zig").Callback;
    const parameters = if (hooks.engine != null and hooks.args_offset != null) Params.analyze(code, joins) else null;
    // A verified prologue and its only closure may share one weak
    // cache. The later call still has to pass Callback.allowed before
    // anything can be returned to this slot.
    const Captured = struct { end: Index, slot: *Callback };
    const captured: ?Captured = blk: {
        if (parameters != null or tier != .optimized or !enable_ssa or hooks.args_offset == null or
            hooks.tier_controls or hooks.engine.?.metered() or hooks.engine.?.options.parent_interrupt != null or
            hooks.engine.?.heap.budget != null) break :blk null;
        const plan = Params.captured(code, joins) orelse break :blk null;
        const pc = Callback.capture(code, plan.end) orelse break :blk null;
        const storage = try @import("jit_resume.zig").Storage.ensure(a, &inline_data);
        const slot = try storage.owned().create(Callback);
        slot.* = .{ .pc = pc, .make = hooks.stubs[@backingInt(bc.Op.closure)] };
        break :blk .{ .end = plan.end, .slot = slot };
    };
    const Expression = @import("jit_expression.zig");
    var fused_closure: Index = bc.none;
    var chain_end: Index = 0;
    var expression_live: ?[]const u64 = null;
    const use_expressions = tier == .optimized and enable_ssa and hooks.captures_offset != null and
        !hooks.tier_controls and !hooks.engine.?.metered() and hooks.engine.?.options.parent_interrupt == null and
        hooks.engine.?.realm.profiler.recording == null and Expression.eligible(code);
    var word_end: Index = 0;
    var skip_end: Index = 0;
    var skip_offset: u32 = 0;
    var specialized: u32 = 0;
    var shape_sites: u32 = 0;
    var input: ?IndexInput = null;
    var typed_store_pc: Index = bc.none;
    var branches: std.ArrayList(Index) = .empty;
    for (code.insts, 0..) |ins, i| {
        const pc: Index = @intCast(i);
        offsets[i] = as.position();
        if (pc < skip_end) {
            offsets[i] = skip_offset;
            continue;
        }
        if ((ins.op == .object or ins.op == .array) and tier == .optimized and hooks.engine != null and
            hooks.engine.?.options.fuel == 0 and hooks.engine.?.options.interrupt == null and !hooks.engine.?.options.profile)
        {
            if (@import("jit_projection.zig").Plan.analyze(code, joins, pc)) |plan| {
                try plan.emit(&as);
                skip_end = plan.end;
                skip_offset = offsets[i];
                @memset(known, false);
                specialized += 1;
                continue;
            }
        }
        if (ins.op == .catch_value and tier == .optimized and hooks.engine != null) {
            const cold = @import("jit_cold.zig");
            skip_end = cold.handlerEnd(code, joins, pc);
            if (skip_end > pc) {
                skip_offset = offsets[i];
                @memset(known, false);
                try as.guardedBuiltin(cold.handler, pc);
                continue;
            }
        }
        if (branches.items.len != 0 and branches.items[branches.items.len - 1] == i) continue;
        if (i == 0) if (recursive) |*plan| {
            try plan.emit(&as, memo);
            recursive_sites = plan.calls;
        };
        if (parameters) |plan| if (pc < plan.end) {
            if (pc == 0) try plan.emit(&as);
            continue;
        };
        if (captured) |plan| if (pc < plan.end) {
            if (pc == 0) try as.programCall(plan.slot, &Callback.enter);
            continue;
        };
        if (joins[i]) @memset(known, false);
        if (fusion_plans.get(pc)) |candidate| {
            guards[fusion_count] = candidate.guard;
            const miss = try as.guardLoop(&guards[fusion_count], hooks.guard_loop.?);
            fusion_count += 1;
            const body = &candidate.body;
            if (body.series_path) {
                const program = &reductions[series_written];
                program.* = series.Program.analyze(body, code).?;
                try program.emit(body, &as, hooks.series_loop.?);
                series_written += 1;
            }
            try as.numericPlan(body, null, pc, null, null);
            as.recursivePatch(miss, as.position());
        }
        if (state_plans.get(pc)) |plan| {
            try plan.emit(&states[state_count], &as, hooks.state_loop.?);
            state_count += 1;
        }
        if (span_plans.get(pc)) |program| {
            spans[span_count] = program;
            const skip = try as.loopStub(&spans[span_count], hooks.span_loop.?, program.tail + 1);
            if (program.op == .rows) {
                const row = program.op.rows;
                row.header = offsets[i];
                try row.emit(&as);
                // Retry the scalar header directly on a backedge. A
                // miss (such as a late hole in a long array) must not
                // rescan the rectangle on every remaining row.
                offsets[i] = as.position();
            }
            as.recursivePatch(skip, as.position());
            span_count += 1;
        }
        if (scan_plans.get(pc)) |program| {
            scans[scan_count] = program;
            const skip = try as.loopStub(&scans[scan_count], hooks.collection_loop.?, program.tail + 1);
            as.recursivePatch(skip, as.position());
            scan_count += 1;
        }
        if (match_plans.get(pc)) |plan| {
            try plan.emit(&match_programs[match_written], &as, hooks.capture_loop.?);
            match_written += 1;
        }
        if (plans.get(pc)) |plan| {
            if (plan.output) |descriptor| {
                outputs[written] = descriptor;
                plan.descriptor = &outputs[written];
                written += 1;
            }
            if (plan.series_path) {
                const program = &reductions[series_written];
                program.* = series.Program.analyze(plan, code).?;
                try program.emit(plan, &as, hooks.series_loop.?);
                series_written += 1;
            }
            if (!plan.bigint_only) {
                if (hooks.cumulative_loop) |hook| {
                    if (cumulative.Program.analyze(plan)) |program| {
                        const skip = try as.loopStub(@as(u64, @bitCast(program)), hook, plan.tail + 1);
                        as.recursivePatch(skip, as.position());
                    }
                }
                if (plan.countdown != bc.none) {
                    const cmp = plan.nodes[plan.comparison];
                    try as.move(plan.nodes[cmp.right].reg, plan.countdown);
                    try as.constant(V.zero);
                    try as.store(plan.nodes[cmp.left].reg);
                } else if (hooks.integer_entries != null) if (@import("jit_integer.zig").Plan.analyze(plan)) |*int| try int.emit(&as);
                try as.numericPlan(plan, null, pc, null, null);
            }
            if (plan.bigint_path) {
                const program = &bigints[big_written];
                program.* = wide.Program.analyze(plan, code).?;
                try program.emit(plan, &as, hooks.bigint.?);
                big_written += 1;
            }
        }
        if (conditions.get(pc)) |condition| {
            try condition.emit(&as);
            specialized += 1;
        }
        if (tier == .optimized and pc != code.forward_pc and hooks.engine != null and @import("jit_cold.zig").unobserved(code, ins, known)) {
            // Directly use the ordinary native helper for a previously
            // untaken call. The helper observes the target and requests
            // new code only when the new feedback supports specialization.
            const vm = hooks.engine.?;
            if (ins.op == .call and code.interpreted_feedback and code.tiering.stable() and
                vm.options.jit == .auto and vm.options.threshold == @import("vm.zig").default_threshold and
                vm.options.adaptive_osr and !vm.options.baseline_first and
                !vm.options.profile and !hooks.tier_controls and !vm.metered() and
                vm.options.parent_interrupt == null and vm.options.dialect.coverage == .off)
            {
                try as.slow(ins.op, pc);
            } else try as.guardedBuiltin(@import("jit_cold.zig").collect, pc);
            @memset(known, false);
            continue;
        }
        if (use_expressions and pc >= word_end and input == null and ins.feedback != .generic and
            (ins.op == .read_local or ins.op == .read_up))
        {
            if (try Expression.emit(&as, code, pc, offsets, joins, locals, &expression_live)) |end| {
                specialized += 1;
                skip_end = end;
                skip_offset = offsets[i];
                @memset(known, false);
                continue;
            }
        }
        const previous: ?bc.Inst = if (tier == .optimized and i > 0 and !joins[i]) code.insts[i - 1] else null;
        if (tier == .optimized and enable_ssa and !hooks.tier_controls and ins.op == .closure and
            ins.handler == bc.none and !code.generator and !code.async_fn and !code.eval_mode and !code.has_tail_calls and
            code.regs <= 64 and pc + 2 < code.insts.len and hooks.engine.?.heap.budget == null and
            hooks.engine.?.canSkipBuiltin() and hooks.engine.?.options.parent_interrupt == null)
        {
            const child = code.children[ins.b];
            const call = code.insts[pc + 1];
            if (child.kind == .function and !child.async_fn and !child.generator and call.op == .call and !call.tail and
                call.extra_targets == 0 and call.callTarget() != null and call.d != bc.none and call.a != ins.a and call.b != ins.a and call.c != ins.a and
                call.handler == bc.none and ins.a >= call.d and ins.a - call.d < call.e)
            attempt: {
                if (expression_live == null) expression_live = try @import("jit_inline_live.zig").expressions(temp, code);
                if (expression_live.?[pc + 2] & (@as(u64, 1) << @intCast(ins.a)) != 0) break :attempt;
                _ = inline_arena.reset(.retain_capacity);
                const graph = try @import("jit_inline.zig").Graph.analyzeWithLocals(inline_arena.allocator(), code, pc + 1, call, hooks.engine.?, locals) orelse break :attempt;
                if (!Callback.allowed(&graph, ins.a)) break :attempt;
                const storage = try @import("jit_resume.zig").Storage.ensure(a, &inline_data);
                const slot = if (captured) |plan| plan.slot else try storage.owned().create(Callback);
                if (captured != null) std.debug.assert(slot.pc == pc);
                slot.* = .{ .pc = pc, .make = hooks.stubs[@backingInt(bc.Op.closure)] };
                try as.programCall(slot, &Callback.acquire);
                var complete: std.ArrayList(u32) = .empty;
                try @import("jit_inline_lower.zig").lower(&as, &graph, call.a, storage, &complete, false, null);
                // A missed entry can use the real closure at the original
                // call instruction. Recovery after effects exits the JIT.
                try as.jumpTo(pc + 1);
                std.debug.assert(complete.items.len == 1);
                for (complete.items) |done| as.resolveCall(done);
                try as.ssaLoad(.{ .input = ins.a });
                try as.ssaReturnPrivate(&slot.spare);
                try as.jumpTo(pc + 2);
                joins[pc + 1] = true;
                joins[pc + 2] = true;
                fused_closure = pc + 1;
                inline_sites += graph.calls;
                specialized += 1;
                @memset(known, false);
                continue;
            }
        }
        if (enable_ssa and tier == .optimized and ins.op == .regexp) {
            const Replace = @import("regexp.zig").LiteralReplace;
            if (Replace.plan(code, pc, joins)) |replacement| {
                const end = pc + 3;
                joins[end] = true;
                const miss = try as.loopStub(@as(u64, @bitCast(replacement)), &Replace.run, end);
                as.recursivePatch(miss, as.position());
                specialized += 1;
            }
        }
        if (builtin.cpu.arch == .x86_64 and tier == .optimized and enable_ssa and ins.op == .next and ins.d == 0 and ins.feedback == .record_keys) {
            try as.recordKeys(ins, pc);
            @memset(known, false);
            specialized += 1;
            continue;
        }
        if (tier == .optimized and (ins.op == .object or ins.op == .array) and try @import("jit_literal.zig").emit(&as, code, ins, pc)) {
            known[ins.a] = false;
            specialized += 1;
            continue;
        }
        // The next instruction owns the only route out of this factory.
        // Array builders need the full record before checking aliases.
        if (ins.op == .iterator and ins.c == 0 and ins.feedback == .array_values and hooks.iterator_open != null) {
            if (plans.get(pc + 1)) |plan| {
                if (plan.iterator_index != 0 and plan.output == null and plan.regions[0].kind == .dense and code.insts[pc + 1].b == ins.a) {
                    try as.guardedBuiltin(hooks.iterator_open.?, pc);
                    @memset(known, false);
                    continue;
                }
            }
        }
        switch (ins.op) {
            .constant => {
                if (tier == .optimized and ins.c == 0) {
                    if (@import("jit_switch.zig").analyze(code, joins, pc)) |selection| {
                        try selection.emit(a, &inline_data, code, &as);
                        skip_end = selection.end;
                        skip_offset = offsets[i];
                        @memset(known, false);
                        specialized += 1;
                        continue;
                    }
                }
                if (ins.c == 1) {
                    known[ins.a] = false;
                    continue;
                }
                const val = code.constants[ins.b];
                try as.constant(val);
                try as.store(ins.a);
                known[ins.a] = val.isNumber();
            },
            .move => {
                try as.move(ins.a, ins.b);
                known[ins.a] = known[ins.b];
            },
            .declare_local, .init_local, .read_local, .write_local, .clone_local => {
                const local = if (ins.op == .read_local) ins.b else ins.a;
                if (code.isBoxed(local)) {
                    if (ins.op == .declare_local or ins.op == .clone_local) try as.slow(ins.op, pc) else try as.cell(ins, pc);
                    known[ins.a] = false;
                } else switch (ins.op) {
                    .declare_local => {
                        try as.constant(if (ins.b == 1) V.undef else V.empty);
                        try as.store(ins.a);
                        known[ins.a] = false;
                    },
                    .clone_local => {},
                    else => {
                        if (ins.op == .init_local or known[local] or locals.ready(i, local)) {
                            try as.move(ins.a, ins.b);
                        } else try as.checkLocal(ins, pc, local);
                        known[ins.a] = known[ins.b];
                    },
                }
            },
            .read_global, .typeof_global, .write_global, .resolve_global => {
                const key = if (ins.op == .write_global) ins.a else ins.b;
                if (tier == .optimized and hooks.global != null and key < code.globals.len and (ins.op != .write_global or ins.d == 0)) {
                    const slot = &code.globals[key];
                    const store = ins.op == .write_global;
                    if (key < assigned.len and !assigned[key]) {
                        if (try @import("jit_global.zig").numeric(a, hooks.engine.?, code, ins, &lexical_reads)) |p| {
                            try as.lexicalNumber(ins, pc, p);
                            known[ins.a] = true;
                            specialized += 1;
                            continue;
                        }
                    }
                    // A refreshed read-only entry cannot accept a direct
                    // store. Leave assignment semantics to the runtime.
                    const readonly = store and slot.write_epoch == 0 and hooks.engine != null and
                        slot.realm == @intFromPtr(hooks.engine.?.realm) and slot.epoch == hooks.engine.?.realm.global_epoch;
                    if (readonly) {
                        try as.slow(ins.op, pc);
                    } else {
                        if (store) try global_writes.put(temp, key, {});
                        try as.global(ins, pc, slot);
                        specialized += 1;
                    }
                } else try as.slow(ins.op, pc);
                if (ins.op != .write_global) known[ins.a] = false;
            },
            .read_up, .write_up => {
                if (hooks.captures_offset != null) try as.cell(ins, pc) else try as.slow(ins.op, pc);
                if (ins.op == .read_up) known[ins.a] = false;
            },
            .get_super => {
                // A property reference uses the actual callee's home object.
                // A constructor call can inherit a different super owner.
                if (ins.b == 0 and hooks.callee_offset != null)
                    try as.superBase(ins.a, pc, hooks.callee_offset.?)
                else
                    try as.slow(ins.op, pc);
                known[ins.a] = false;
            },
            .callee => {
                // Closures with different captures can share the same image.
                if (hooks.callee_offset) |offset| try as.callee(ins.a, offset) else try as.slow(ins.op, pc);
                known[ins.a] = false;
            },
            // Object destructuring accepts primitives except null and
            // undefined. Fail before the first computed key is evaluated.
            .require_object => if (!known[ins.a]) try as.requireObject(ins, pc),
            .argument => {
                if (hooks.args_offset != null) try as.argument(ins) else try as.slow(ins.op, pc);
                known[ins.a] = false;
            },
            .argument_get => {
                // The compiler only uses this opcode for unmapped reads.
                // A previous miss may have exposed the arguments object.
                const length = ins.argumentsLength(code);
                if (tier == .optimized and hooks.args_offset != null and (length or ins.e == 0)) {
                    try as.argumentGet(ins, pc, length);
                    specialized += 1;
                } else try as.slow(ins.op, pc);
                known[ins.a] = false;
            },
            .call, .construct => {
                const arrays = @import("jit_new_array.zig");
                if (tier == .optimized and enable_inline and hooks.engine != null and !hooks.engine.?.options.profile and
                    hooks.engine.?.options.fuel == 0 and hooks.engine.?.options.interrupt == null and @import("jit_bound.zig").match(code, pc))
                {
                    // Keep normal entry points after this return. A resumed
                    // frame can already hold a materialized bound function.
                    try as.guardedBuiltin(@import("jit_bound.zig").run, pc);
                    try as.returnValue(.{ .op = .ret, .a = 0 });
                    inline_sites += 1;
                } else if (tier == .optimized and enable_inline and hooks.engine != null and arrays.matches(ins)) {
                    try as.guardedBuiltin(if (ins.feedback == .short_array) arrays.stub(true) else arrays.stub(false), pc);
                    inline_sites += 1;
                } else if (tier == .optimized and enable_inline and hooks.builtin_stub != null and ins.builtinCall().revision != 0) {
                    if (ins.builtinCall().intrinsic.globalConversion()) global_call_sites = true;
                    if (enable_ssa and hooks.field_slots != null and hooks.property_hits_offset != null and
                        ins.builtinCall().intrinsic == .function_call and ins.extra_targets != 0)
                    {
                        var success: std.ArrayList(u32) = .empty;
                        for (code.owner.?.extra.items[ins.extra_targets - 1].items()) |target| {
                            _ = inline_arena.reset(.retain_capacity);
                            const graph = try @import("jit_inline.zig").Graph.analyzeForward(inline_arena.allocator(), code, pc, target, hooks.engine.?) orelse continue;
                            const storage = try @import("jit_resume.zig").Storage.ensure(a, &inline_data);
                            try @import("jit_inline_lower.zig").lower(&as, &graph, ins.a, storage, &success, false, null);
                            inline_sites += graph.calls;
                        }
                        try as.guardedBuiltin(hooks.builtin_stub.?(.function_call), pc);
                        for (success.items) |at| as.resolveCall(at);
                    } else if (data_view.matches(ins)) {
                        if (ins.feedback == .generic) {
                            try as.slow(.call, pc);
                        } else {
                            const guard = if (hooks.engine) |vm| try @import("jit_view.zig").dataView(vm, code, pc, temp, &dependencies) else null;
                            try data_views[data_written].emit(&as, pc, ins, guard);
                            data_written += 1;
                            if (guard != null) view_sites += 1;
                        }
                    } else if (enable_ssa and !hooks.tier_controls and @import("jit_builtin.zig").canInlineArray(ins)) {
                        try @import("jit_builtin.zig").arrayCall(&as, ins, pc, hooks.builtin_stub.?(ins.builtinCall().intrinsic));
                    } else if (ins.builtinCall().intrinsic == .push and ins.feedback == .number) {
                        try @import("jit_builtin.zig").numericPush(&as, ins, pc, known, hooks.builtin_stub.?(.push));
                    } else if (ins.feedback == .generic and (ins.builtinCall().intrinsic == .math_call or ins.builtinCall().intrinsic == .math_bound or ins.builtinCall().intrinsic.arrayMath() or ins.builtinCall().intrinsic == .array_sort or ins.builtinCall().intrinsic == .array_for_each or ins.builtinCall().intrinsic.arraySearch() or ins.builtinCall().intrinsic.stringSearch())) {
                        try as.slow(.call, pc);
                    } else if (ins.builtinCall().intrinsic == .math and ins.feedback != .generic) {
                        const plan = LoopPlan.mathCall(ins).?;
                        try as.numericPlan(&plan, ins, pc, null, null);
                    } else if (ins.builtinCall().intrinsic.readsCharacter() and hooks.character_hits != null and hooks.characters != null and hooks.small_strings != null) {
                        try as.characterRead(ins, hooks.builtin_stub.?(ins.builtinCall().intrinsic), pc, null);
                    } else if (enable_ssa and ins.builtinCall().intrinsic == .regexp_exec) {
                        const index = @import("jit_regexp_index.zig");
                        if (try index.Program.analyze(temp, code, joins, pc, locals)) |plan| {
                            joins[plan.next()] = true;
                            try as.branchBuiltin(@bitCast(plan), &index.run, plan.next());
                        } else try as.guardedBuiltin(hooks.builtin_stub.?(.regexp_exec), pc);
                    } else try as.guardedBuiltin(hooks.builtin_stub.?(ins.builtinCall().intrinsic), pc);
                    inline_sites += 1;
                } else if (tier == .optimized and enable_inline and hooks.field_slots != null and hooks.property_hits_offset != null and ins.callTarget() != null and
                    (ins.op == .call or hooks.construct != null))
                {
                    if (hooks.engine != null and hooks.known_call != null) {
                        const wrapper = @import("jit_array_wrapper.zig");
                        if (wrapper.analyze(ins)) |plan| {
                            const loaded = try as.cold.forward(&as, code, pc, ins.b, offsets);
                            var done: std.ArrayList(u32) = .empty;
                            if (enable_ssa and pc != fused_closure and pc >= chain_end and !hooks.tier_controls and plan.field and plan.object == 15) {
                                _ = inline_arena.reset(.retain_capacity);
                                if (try @import("jit_inline.zig").Graph.analyzeWithLocals(inline_arena.allocator(), code, pc, ins, hooks.engine.?, locals)) |*graph| choose: {
                                    if (graph.next_pc != bc.none) break :choose;
                                    for (graph.steps.items) |step| {
                                        if (step.op == .resize) break;
                                    } else break :choose;
                                    const storage = try @import("jit_resume.zig").Storage.ensure(a, &inline_data);
                                    try @import("jit_inline_lower.zig").lower(&as, graph, ins.a, storage, &done, loaded, null);
                                }
                            }
                            try as.knownCall(wrapper.stub(plan), ins, .{ .pc = pc, .result = @intCast(ins.a), .count = @bitCast(plan) }, loaded and done.items.len == 0);
                            for (done.items) |adr| as.resolveCall(adr);
                            inline_sites += 1;
                            @memset(known, false);
                            continue;
                        }
                    }
                    const forwarded = if (hooks.engine != null) @import("jit_math_forward.zig").candidate(ins) else null;
                    if (forwarded != null and (!enable_ssa or ins.tail or forwarded.?.protocol() == null)) {
                        try as.guardedBuiltin(@import("jit_math_forward.zig").run, pc);
                        inline_sites += 2;
                        @memset(known, false);
                        continue;
                    }
                    if (hooks.accessor_hits != null and hooks.global != null and hooks.element_hits_offset != null and ins.extra_targets == 0) {
                        if (@import("jit_accessor.zig").Plan.analyze(ins)) |*getter| {
                            try as.accessor(ins, pc, getter);
                            inline_sites += getter.frames;
                            @memset(known, false);
                            continue;
                        }
                    }
                    if (hooks.character_wrappers != null and hooks.global != null and hooks.character_hits != null and
                        hooks.characters != null and hooks.small_strings != null)
                    {
                        if (@import("jit_character.zig").Wrapper.analyze(ins)) |*wrapper| {
                            try as.characterRead(wrapper.read, null, pc, wrapper);
                            inline_sites += 1;
                            @memset(known, false);
                            continue;
                        }
                    }
                    var success: std.ArrayList(u32) = .empty;
                    const extra: []const *bc.Code = if (ins.extra_targets == 0) &.{} else code.owner.?.extra.items[ins.extra_targets - 1].items();
                    const delegate = ins.op == .construct and extra.len != 0;
                    var composed = false;
                    var chained = false;
                    for (0..if (delegate) 1 else 1 + extra.len) |k| {
                        var candidate = ins;
                        if (k > 0) candidate.record(.target, extra[k - 1]);
                        if (enable_ssa and hooks.series_loop != null and ins.op == .call and
                            try series.Inline.lower(candidate, &as, &success, a, &inline_data))
                        {
                            inline_sites += 1;
                            continue;
                        }
                        if (hooks.keyed_calls != null and hooks.global != null and hooks.runtime_key_hits != null) {
                            if (@import("jit_keyed.zig").analyze(candidate)) |lookup| {
                                try lookup.lower(&as, candidate, &success);
                                inline_sites += 1;
                                continue;
                            }
                        }
                        var plan = (if (delegate) LoopPlan.initializer(candidate, extra[0]) else LoopPlan.function(candidate)) orelse {
                            const decision = @import("jit_decision.zig").Plan.analyze(candidate);
                            // A decision tree stops at the first backedge. Prefer
                            // a complete SSA loop to a shortcut for zero trips.
                            const backedge = decision != null and (for (candidate.callTarget().?.insts) |op| {
                                if (op.op == .loop) break true;
                            } else false);
                            const nested = ins.op == .construct and
                                (construction.composed(candidate, if (delegate) extra[0] else null) or construction.resumable(candidate));
                            const partial = if (decision) |*tree| !backedge and tree.partial(candidate.callTarget().?) else false;
                            if ((decision == null or backedge or partial) and (ins.op == .call or nested) and enable_ssa and pc != fused_closure and pc >= chain_end) {
                                _ = inline_arena.reset(.retain_capacity);
                                // A missed outer target falls through to the
                                // next candidate before executing any effects.
                                if (!nested) candidate.extra_targets = 0;
                                if (try @import("jit_inline.zig").Graph.analyzeWithLocals(inline_arena.allocator(), code, pc, candidate, hooks.engine.?, locals)) |*graph| choose: {
                                    if (partial and !decision.?.extendsCoverage(graph)) break :choose;
                                    const storage = try @import("jit_resume.zig").Storage.ensure(a, &inline_data);
                                    const loaded = success.items.len == 0 and try as.cold.forward(&as, code, pc, ins.b, offsets);
                                    chained = graph.next_pc != bc.none;
                                    if (chained) {
                                        joins[graph.next_pc] = true;
                                        if (graph.next_pc - pc > 18) chain_end = graph.next_pc;
                                    }
                                    const dest = if (chained) code.insts[graph.next_pc - 1].a else ins.a;
                                    if (!loaded and !chained and !hooks.tier_controls and success.items.len == 0 and parameters != null and offsets[pc] == as.position() and
                                        reusableComparator(code, parameters.?, pc, graph)) storage.comparator_call = pc;
                                    try @import("jit_inline_lower.zig").lower(&as, graph, dest, storage, &success, loaded, if (storage.comparator_call == pc and success.items.len == 0) code else null);
                                    composed = nested;
                                    inline_sites += graph.calls;
                                    continue;
                                }
                            }
                            if (decision) |*tree| {
                                try tree.lower(&as, candidate, pc, known, &success);
                                inline_sites += 1;
                            }
                            continue;
                        };
                        if (plan.num_regions != 0 and (hooks.array_region == null or hooks.region_lengths == null or hooks.region_bases == null or hooks.element_hits_offset == null)) continue;
                        const branching = @import("jit_decision.zig");
                        if (ins.op == .call and branching.preferTagged(&plan)) {
                            if (branching.Plan.analyze(candidate)) |*decision| {
                                const before = success.items.len;
                                try decision.lower(&as, candidate, pc, known, &success);
                                if (success.items.len > before) {
                                    inline_sites += 1;
                                    continue;
                                }
                            }
                        }
                        if (ins.op == .construct) {
                            plan.constructor = &constructors[constructors_written];
                            plan.constructor.?.* = construction.Program.init(pc, &plan);
                            if (delegate) plan.constructor.?.forwarded = .{ .key = construction.member(ins.callTarget().?).?, .code = extra[0] };
                            constructors_written += 1;
                        }
                        try as.numericPlan(&plan, candidate, pc, &success, @import("jit_predicate.zig").Consumer.after(code, pc));
                        inline_sites += 1;
                    }

                    const target_stub = if (extra.len != 0)
                        hooks.polymorphic_call
                    else if (ins.callTarget().?.has_tail_calls)
                        hooks.transfer_call
                    else if (ins.callTarget().?.kind == .arrow)
                        hooks.arrow_call
                    else
                        hooks.known_call;
                    if (forwarded != null) {
                        // Root projection guards have no callee effects. A
                        // miss can recheck descriptors or take the ordinary
                        // baseline call with all arguments still in place.
                        try as.guardedBuiltin(@import("jit_math_forward.zig").run, pc);
                        if (success.items.len == 0) inline_sites += 2;
                    } else if (composed) {
                        try as.guardedBuiltin(@import("execution.zig").resumeConstruction, pc);
                        specialized += 1;
                    } else if (target_stub != null and CallSite.accepts(ins)) {
                        // A partial inline miss still knows the candidate
                        // code. Its guards can clobber the result register,
                        // so reload the original callee from the frame.
                        const loaded = !chained and success.items.len == 0 and try as.cold.forward(&as, code, pc, ins.b, offsets);
                        try as.knownCall(target_stub.?, ins, .{ .pc = pc, .result = @intCast(ins.a), .count = @intCast(ins.e) }, loaded);
                        specialized += 1;
                    } else if (hooks.engine != null and @import("jit_global.zig").direct(ins)) {
                        try as.guardedBuiltin(@import("execution.zig").constructStub, pc);
                        global_call_sites = true;
                        specialized += 1;
                    } else try as.slow(ins.op, pc);
                    for (success.items) |at| as.resolveCall(at);
                } else try as.slow(ins.op, pc);
                @memset(known, false);
            },
            .index_key => {
                if (tier == .optimized and fuseIndex(code, i, joins, hooks)) {
                    const use = code.insts[i + 1];
                    input = .{
                        .source = ins.b,
                        .dest = ins.a,
                        .resume_offset = &offsets[i + 1],
                        .number = known[ins.b],
                        .named = use.indexed == .dense and use.cache().?.array_access != .dense,
                    };
                } else if (tier == .optimized) try as.indexKey(ins, pc) else try as.slow(ins.op, pc);
                known[ins.a] = false;
            },
            .get, .set => {
                if (tier == .optimized and ins.cache() != null and hooks.property_hits_offset != null and hooks.element_hits_offset != null) {
                    const cache = ins.cache().?;
                    var shape_count: u8 = 0;
                    const path = @import("access_path.zig");
                    var paths: []const path.Path = &.{};
                    const keyed = input != null and input.?.named;
                    if (keyed and cache.runtime_key and hooks.runtime_key_hits != null) {
                        try as.runtimeKey(ins, pc, input.?, ins.op == .set and known[ins.c]);
                        if (ins.op == .get) known[ins.a] = false;
                        input = null;
                        shape_sites += 1;
                        continue;
                    }
                    if (ins.e != 0 or keyed) {
                        const key = if (keyed) cache.key.computed else code.constants[ins.e - 1];
                        if (!keyed and ins.op == .get and hooks.path_hits != null and hooks.global != null) paths = path.Cache.reads(cache, key);
                        for (cache.entries) |entry| {
                            if (entry.shape == 0 or entry.key != key.bits) break;
                            shape_count += 1;
                        }
                    }
                    if (shape_count != 0) {
                        if (hooks.engine) |vm| try @import("jit_field.zig").prepare(vm, cache, cache.loadedEntries(shape_count), temp, &field_shapes);
                    }
                    const primitive = if (ins.e != 0 and ins.op == .get and cache.readPrimitive().kind != .unseen and
                        hooks.global != null and hooks.primitive_hits_offset != null)
                        try as.primitiveRead(ins, cache.readPrimitive())
                    else
                        null;
                    cache.compiled_shapes = shape_count;
                    cache.compiled_paths = @as(u8, @intCast(paths.len)) + @as(u8, @intFromBool(cache.readPrototype().revision != 0));
                    if (ins.indexed != .dense and hooks.typed_hits != null) {
                        const guard = if (hooks.engine != null and input != null) try @import("jit_view.zig").observe(hooks.engine.?, code, pc, temp, &dependencies) else null;
                        if (input != null and hooks.typed_fields != null and @import("jit_view.zig").feedsField(code, pc, joins)) {
                            input.?.field_source = pc;
                            typed_store_pc = pc + 1;
                        }
                        try as.typedElement(ins, pc, input, guard);
                        if (guard != null) view_sites += 1;
                        input = null;
                    } else if (input != null and !keyed) {
                        if (ins.op == .get and @import("jit_indexed.zig").numericStorage(ins.feedback) != null and
                            hooks.literal_element_hits != null and pc >= 2 and !joins[pc - 1] and hooks.engine != null and !hooks.engine.?.options.profile)
                        {
                            if (@import("jit_indexed.zig").immediate(code, pc)) |index| {
                                try as.literalElement(ins, pc, input.?, index);
                                dense_sites += 1;
                                known[ins.a] = false;
                                input = null;
                                continue;
                            }
                        }
                        input.?.direct_return = ins.op == .get and ins.feedback == .present_element and hooks.engine != null and
                            !hooks.engine.?.options.profile and i + 1 < code.insts.len and code.insts[i + 1].op == .ret and code.insts[i + 1].a == ins.a;
                        if (input.?.direct_return and i >= 3 and !joins[i - 1] and !joins[i - 2]) {
                            input.?.fixed = @import("jit_indexed.zig").fixed(hooks.engine.?, code, pc);
                        }
                        try as.denseElement(ins, pc, input.?, ins.op == .set and known[ins.c]);
                        dense_sites += 1;
                        input = null;
                    } else if ((ins.e != 0 or keyed) and (shape_count != 0 or cache.compiled_paths != 0)) {
                        const entries = cache.entries[0..shape_count];
                        const loaded = !keyed and ins.op == .get and try as.cold.forward(&as, code, pc, ins.b, offsets);
                        const forwarded = typed_store_pc == pc and offsets[i] == as.position();
                        const own_read = !forwarded and !keyed and ins.op == .get and primitive == null and
                            cache.compiled_paths == 0 and hooks.engine != null;
                        // A saturated literal read can learn further layouts in
                        // place. Keep computed, inherited and instrumented reads
                        // on their existing guards.
                        const table = if (own_read and !hooks.tier_controls and shape_count == bc.PropertyCache.ways)
                            cache.fixedTable(hooks.engine.?.a)
                        else
                            null;
                        const group = if (own_read and !loaded and shape_count == 1)
                            @import("jit_field_reads.zig").analyze(code, offsets, joins, pc, !hooks.tier_controls)
                        else
                            null;
                        const repeat = if (own_read and group == null)
                            @import("jit_repeat_read.zig").Plan.analyze(code, offsets, joins, locals, pc)
                        else
                            null;
                        const keep_slots = group != null or (repeat != null and repeat.?.sibling != null);
                        try as.fixedProperty(ins, pc, entries, table, paths, loaded, input, ins.op == .set and known[ins.c], if (forwarded) &offsets[i] else null, keep_slots);
                        input = null;
                        if (group) |batch| {
                            try as.cold.groupReads(&as, batch, known);
                            skip_end = batch.last + 1;
                            skip_offset = offsets[i];
                            shape_sites += batch.count - 1;
                            specialized += 1;
                        } else if (repeat) |reuse| {
                            try as.cold.repeat(&as, reuse, known);
                            skip_end = reuse.last + 1;
                            skip_offset = offsets[i];
                            specialized += 1;
                        } else if (ins.op == .get and primitive == null) as.cold.keep(ins.a, entries);
                        shape_sites += 1;
                    } else if (ins.d == bc.none and (ins.e != 0 or input == null) and ins.hasTransition() and
                        hooks.engine != null and !hooks.engine.?.options.profile)
                    {
                        const transition = @import("jit_transition.zig");
                        const sites = cache.paths.?;
                        const computed = ins.e == 0;
                        const key = if (computed) bc.Value.empty else code.constants[ins.e - 1];
                        var field_branches: transition.Branches = .{};
                        if (transition.Plan.accepts(sites, key) and
                            (!computed or ins.indexed != .dense or (cache.array_access == .mixed and
                                (cache.observed.mixed_keys or cache.key.computed.is(bc.Value.undef)))))
                        {
                            try field_branches.emit(&as, sites, .full, .{ .input = ins.a }, .{ .input = ins.c }, if (computed) .{ .input = ins.b } else null);
                        }
                        const execution = @import("execution.zig");
                        try as.guardedBuiltin(if (computed) execution.computedTransitionStub else execution.transitionStub, pc);
                        field_branches.finish(&as);
                        specialized += 1;
                    } else if (@import("jit_view.zig").accessor(ins.feedback)) |accessor| {
                        std.debug.assert(ins.op == .get and ins.e != 0 and ins.d == bc.none);
                        try as.guardedBuiltin(accessor, pc);
                        specialized += 1;
                    } else try as.property(ins, pc);
                    if (primitive) |at| as.resolveCall(at);
                } else try as.slow(ins.op, pc);
                if (ins.op == .get) known[ins.a] = false;
            },
            .jump => try as.jumpTo(ins.a),
            .loop => try as.backedge(tier, ins, pc),
            .if_true, .if_false => {
                const boolean = if (previous) |prev| prev.a == ins.a and switch (prev.op) {
                    .lt, .gt, .le, .ge, .eq, .ne, .strict_eq, .strict_ne, .not, .type_is, .has, .instance => true,
                    else => false,
                } else false;
                if (boolean) try as.booleanBranch(ins) else if (tier == .optimized) try as.truthTest(ins, known[ins.a]) else try as.condition(ins, pc);
            },
            .typeof, .type_is => {
                try as.typeOperation(ins);
                known[ins.a] = false;
                if (ins.op == .type_is) specialized += 1;
            },
            .not => {
                if (tier == .optimized) try as.truthTest(ins, known[ins.b]) else try as.slow(.not, pc);
                known[ins.a] = false;
            },
            .if_defined, .if_nullish, .if_not_nullish => try as.condition(ins, pc),
            .ret => {
                if (tier == .optimized and ins.a != 0 and try as.cold.forward(&as, code, pc, ins.a, offsets)) {
                    // A fast property read already left the tagged value
                    // in the result register. Misses and resumed frames
                    // materialize that same value via the reload entry.
                    try as.store(0);
                    try as.returnValue(.{ .op = .ret, .a = 0 });
                } else try as.returnValue(ins);
            },
            .add, .sub, .mul, .div, .mod, .pow, .lt, .le, .gt, .ge, .eq, .ne, .strict_eq, .strict_ne, .neg, .pos, .to_numeric, .inc, .dec, .band, .bor, .bxor, .bnot, .shl, .shr, .ushr => {
                const missing = tier == .optimized and hooks.engine != null and @import("jit_indexed.zig").mayHaveHole(code, pc, ins);
                if (!missing and tier == .optimized and hooks.word_hits != null and (ins.feedback == .word or ins.feedback == .wide_offset) and pc >= word_end and i + 1 < code.insts.len) {
                    if (@import("jit_word.zig").Plan.analyze(code, joins, pc)) |*words| {
                        try words.emit(&as);
                        word_end = words.end;
                        known[ins.a] = true;
                        specialized += 1;
                        continue;
                    }
                }
                if (tier == .optimized and ins.op == .add and (ins.feedback == .string_add or ins.feedback == .integer_join) and hooks.engine != null) {
                    const strings = @import("jit_string_add.zig");
                    if (ins.feedback == .string_add and enable_ssa) {
                        if (strings.pairEnd(code, pc, joins)) |end| {
                            joins[end] = true;
                            const vm = hooks.engine.?;
                            const chain = if (vm.options.fuel == 0 and vm.options.interrupt == null and vm.heap.budget == null)
                                strings.privateChain(code, pc, end, joins)
                            else
                                null;
                            const miss = if (chain) |next|
                                try as.loopStub(@as(u64, pc) | (@as(u64, next) << 32), &strings.growPair, end)
                            else
                                try as.loopStub(@as(u64, pc), &strings.pair, end);
                            as.recursivePatch(miss, as.position());
                        }
                    }
                    if (ins.feedback == .integer_join and !hooks.engine.?.options.profile) {
                        const projection = @import("jit_join_read.zig");
                        if (projection.Program.analyze(code, joins, pc)) |plan| {
                            joins[plan.next()] = true;
                            const miss = try as.loopStub(@as(u64, @bitCast(plan)), &projection.run, plan.next());
                            as.recursivePatch(miss, as.position());
                        }
                    }
                    const engine = hooks.engine.?;
                    const append = enable_ssa and ins.feedback == .string_add and engine.options.fuel == 0 and
                        engine.options.interrupt == null and engine.heap.budget == null and strings.canAppend(code, joins, pc);
                    try as.guardedBuiltin(if (ins.feedback == .integer_join) strings.joinInteger else if (append) strings.append else strings.run, pc);
                    known[ins.a] = false;
                    specialized += 1;
                    continue;
                }
                if (tier == .optimized and ins.feedback == .bigint and hooks.bigint_scalar != null) {
                    if (hooks.bigint_scalar.?(ins.op)) |handler| {
                        try as.guardedBuiltin(handler, pc);
                        known[ins.a] = false;
                        specialized += 1;
                        continue;
                    }
                }
                const branch = if (tier == .optimized) testBranch(code, joins, i) else null;
                const strict_cmp = equality.strict(ins.op);
                if (tier == .optimized and (strict_cmp or ins.op == .eq or ins.op == .ne)) {
                    if (equality.literalOperand(code, joins, i, ins)) |pair| {
                        if (pair.value.nullish() or (strict_cmp and pair.value.isBool())) {
                            try as.singletonEqual(ins, pair.other, pair.value, strict_cmp, branch);
                            if (branch != null) try branches.append(temp, pc + 1);
                            known[ins.a] = false;
                            specialized += 1;
                            continue;
                        }
                        if (strict_cmp) if (equality.ShortString.init(pair.value)) |text| {
                            try as.shortStringEqual(ins, pair.other, text, branch);
                            if (branch != null) try branches.append(temp, pc + 1);
                            known[ins.a] = false;
                            specialized += 1;
                            continue;
                        };
                    }
                    if (previous != null and hooks.engine != null) {
                        if (equality.nullCapture(hooks.engine.?, code, pc, ins, previous.?)) |slot| {
                            try as.capturedNull(ins, pc, slot, branch);
                            if (branch != null) try branches.append(temp, pc + 1);
                            known[ins.a] = false;
                            specialized += 1;
                            continue;
                        }
                    }
                    if (ins.feedback == .interned_strings and !strict_cmp) {
                        try as.internedEqual(ins, pc, branch);
                        if (branch != null) try branches.append(temp, pc + 1);
                        known[ins.a] = false;
                        specialized += 1;
                        continue;
                    }
                    if (equality.identity(ins)) |tag| {
                        var operands = ins;
                        if (strict_cmp and (known[ins.b] or equality.guardRight(code, i, ins.c))) std.mem.swap(Index, &operands.b, &operands.c);
                        try as.identityEqual(operands, pc, tag, branch);
                        if (branch != null) try branches.append(temp, pc + 1);
                        known[ins.a] = false;
                        specialized += 1;
                        continue;
                    }
                    if (equality.stub(ins.feedback)) |stub| {
                        try as.guardedBuiltin(stub, pc);
                        known[ins.a] = false;
                        specialized += 1;
                        continue;
                    }
                }
                if (strict_cmp and tier == .baseline and hooks.engine != null and hooks.engine.?.options.jit == .auto) {
                    try as.guardedBuiltin(equality.observe, pc);
                    known[ins.a] = false;
                } else if (strict_cmp and (tier != .optimized or (!known[ins.b] and !known[ins.c]))) {
                    try as.strictEqual(ins, branch);
                    if (branch != null) try branches.append(temp, pc + 1);
                    known[ins.a] = false;
                    specialized += 1;
                } else if (tier == .optimized and (strict_cmp or (ins.feedback != .generic and ins.feedback != .bigint))) {
                    const immediate = if (previous) |prev| integerLiteral(code, ins, prev) else null;
                    try as.numeric(ins, pc, known, immediate, branch, missing);
                    if (branch != null) try branches.append(temp, pc + 1);
                    specialized += 1;
                } else {
                    try as.slow(ins.op, pc);
                    known[ins.a] = false;
                }
            },
            else => {
                try as.slow(ins.op, pc);
                @memset(known, false);
            },
        }
    }
    // A regular entry reaches the fused branch with the flags still
    // live. Retain a separate address for a resume with a boxed Boolean.
    if (branches.items.len != 0) {
        try as.jumpTo(bc.none);
        for (branches.items) |pc| {
            offsets[pc] = as.position();
            try as.booleanBranch(code.insts[pc]);
            try as.jumpTo(pc + 1);
        }
    }
    try as.finish(offsets);
    const watched = try a.dupe(u32, dependencies.items);
    errdefer a.free(watched);
    const field_ids = try a.dupe(u32, field_shapes.keys());
    errdefer a.free(field_ids);
    const writers = try a.dupe(Index, global_writes.keys());
    errdefer a.free(writers);
    const memory = try publish(as.bytes.items);
    std.debug.assert(big_written == bigint_count);
    for (spans[0..span_count]) |*s| if (s.op == .rows) {
        // The local jumps are now resolved. Entries from other
        // tiers should still start at the checked header.
        offsets[code.insts[s.tail].a] = s.op.rows.header;
        s.op.rows.link(memory.ptr);
    };
    for (reductions[0..series_written]) |*p| p.link(memory.ptr);
    if (inline_data) |storage| for (storage.series.items) |p| p.link(memory.ptr);
    for (bigints[0..big_written]) |*p| p.link(memory.ptr);
    for (states[0..state_count]) |*p| p.link(memory.ptr);
    for (match_programs) |*p| p.link(memory.ptr);
    return .{ .memory = memory, .offsets = offsets, .outputs = outputs, .bigints = bigints, .series = reductions, .capture_loops = match_programs, .collection_loops = scans, .spans = spans, .states = states, .fusions = guards, .watched_buffers = watched, .field_shapes = field_ids, .global_writes = writers, .binding_guard = lexical_reads, .global_call_sites = global_call_sites, .data_views = data_views, .view_sites = view_sites, .dense_sites = dense_sites, .constructors = constructors, .specializations = specialized, .shape_sites = shape_sites, .forwarded_reads = as.cold.forwarded, .reused_reads = as.cold.reused, .grouped_reads = as.cold.grouped, .branch_sites = @intCast(branches.items.len), .register_loops = @intCast(plans.count() + match_plans.count() + scan_count + span_count + state_count + fusion_count), .inline_sites = inline_sites, .inline_data = inline_data, .recursive_sites = recursive_sites, .memo = memo };
}

/// An array builtin can substitute a prevalidated loop for a long sequence
/// of individual callback invocations. Exit 0 preserves the empty failure
/// sentinel, exit 1 returns the numeric accumulator (zero for a map).
pub fn compileCallback(a: Allocator, code: *const bc.Code, reduce: bool, hooks: *const Hooks) Error!?bc.Image {
    if (comptime !bc.supported) return null;
    const plan = LoopPlan.callback(code, reduce) orelse return null;
    var arena = @import("arena.zig").init(a);
    defer arena.deinit();
    const offsets = try a.alloc(u32, 2);
    errdefer a.free(offsets);
    var as = Assembler{ .allocator = arena.allocator(), .hooks = hooks };
    try as.begin();
    offsets[0] = as.position();
    try as.numericPlan(&plan, null, 0, null, null);
    try as.returnValue(.{ .op = .ret, .a = 0 });
    offsets[1] = as.position();
    try as.returnValue(.{ .op = .ret, .a = 7 });
    try as.finish(offsets);
    return .{ .memory = try publish(as.bytes.items), .offsets = offsets, .specializations = 1, .register_loops = 1, .inline_sites = 1, .recursive_sites = 0, .boolean_result = plan.boolean_result };
}

pub fn publish(bytes: []const u8) Error![]align(std.heap.page_size_min) u8 {
    // W^X: generate into ordinary memory, copy to RW pages, then seal RX.
    const memory = std.posix.mmap(null, bytes.len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0) catch return error.Unavailable;
    errdefer std.posix.munmap(memory);
    @memcpy(memory, bytes);
    if (comptime builtin.cpu.arch == .aarch64) __clear_cache(@intFromPtr(memory.ptr), @intFromPtr(memory.ptr) + memory.len);
    if (std.os.linux.mprotect(memory.ptr, memory.len, .{ .READ = true, .EXEC = true }) != 0) return error.Unavailable;
    return memory;
}

test "native arithmetic, backward branches and speculative side exits" {
    if (!bc.supported) return error.SkipZigTest;
    const Frame = struct {
        pointer: [*]V,
        iterations: usize = 0,
        exit_pc: Index = 0,
        fn poll(p: *anyopaque, _: Index) callconv(.c) bc.Status {
            const f: *@This() = @ptrCast(@alignCast(p));
            f.iterations += 1;
            return .done;
        }
        fn deopt(p: *anyopaque, pc: Index) callconv(.c) bc.Status {
            const f: *@This() = @ptrCast(@alignCast(p));
            f.exit_pc = pc;
            return .deopt;
        }
    };
    const hooks = Hooks{ .regs = @offsetOf(Frame, "pointer"), .stubs = @splat(Frame.poll), .deopt = Frame.deopt };
    var program = [_]bc.Inst{
        .{ .op = .constant, .a = 2, .b = 0 },
        .{ .op = .constant, .a = 3, .b = 1 },
        .{ .op = .lt, .a = 4, .b = 2, .c = 1 },
        .{ .op = .if_false, .a = 4, .b = 6 },
        .{ .op = .add, .a = 2, .b = 2, .c = 3 },
        .{ .op = .loop, .a = 2 },
        .{ .op = .ret, .a = 2 },
    };
    const code = bc.Code{ .name = "native", .regs = 5, .insts = &program, .constants = &.{ V.zero, V.int(1) } };
    const img = try compile(std.testing.allocator, &code, .optimized, &hooks);
    defer img.deinit(std.testing.allocator);
    var regs = [_]V{ V.undef, V.int(100), V.undef, V.undef, V.undef };
    var frame = Frame{ .pointer = &regs };
    try std.testing.expectEqual(bc.Status.done, img.enter(&frame, 0));
    try std.testing.expect(regs[0].is(V.int(100)));
    try std.testing.expectEqual(100, frame.iterations);
    regs[1] = V.nil;
    try std.testing.expectEqual(bc.Status.deopt, img.enter(&frame, 0));
    try std.testing.expectEqual(2, frame.exit_pc);
}

test "JIT scratch retains bounded space independently for emission and analysis" {
    const rt = @import("vm.zig");
    const a = std.testing.allocator;
    var vm = try rt.Engine.init(a, .{});
    defer vm.deinit();
    {
        var outer = Workspace.borrow(a, &vm, .emission);
        defer outer.release();
        const region = try outer.arena.allocator().alloc(u8, Workspace.emission_limit + 8192);
        @memset(region, 17);
        {
            var nested = Workspace.borrow(a, &vm, .emission);
            defer nested.release();
            @memset(try nested.arena.allocator().alloc(u8, 8192), 42);
        }
        for (region) |byte| try std.testing.expectEqual(17, byte);
    }
    const capacity = vm.emission_scratch.promote(a).queryCapacity();
    try std.testing.expect(capacity != 0 and capacity <= Workspace.emission_limit);
    try std.testing.expectEqual(0, vm.inline_scratch.promote(a).queryCapacity());
    var next = Workspace.borrow(a, &vm, .emission);
    defer next.release();
    try std.testing.expectEqual(capacity, next.arena.queryCapacity());
    try std.testing.expectEqual(0, vm.emission_scratch.promote(a).queryCapacity());
    {
        var analysis = Workspace.borrow(a, &vm, .analysis);
        defer analysis.release();
        @memset(try analysis.arena.allocator().alloc(u8, Workspace.emission_limit + 8192), 23);
    }
    const retained = vm.inline_scratch.promote(a).queryCapacity();
    try std.testing.expect(retained != 0 and retained <= Workspace.analysis_limit);
    try std.testing.expectEqual(capacity, next.arena.queryCapacity());
}
