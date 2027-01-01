const std = @import("std");
const bc = @import("bytecode.zig");
const compiler = @import("compiler.zig");
const lex = @import("lexer.zig");
const memory = @import("heap.zig");
const Budget = @import("heap_budget.zig");
const limits = @import("limits.zig");
const text = @import("text.zig");
const objects = @import("objects.zig");
const ops = @import("operations.zig");
const execution = @import("execution.zig");
const builtins = @import("builtins.zig");
const Allocator = std.mem.Allocator;
const V = bc.Value;
const Name = memory.Name;
const Object = memory.Object;
pub const Protectors = @import("protectors.zig").State;

pub const Error = error{ OutOfMemory, MemoryLimit, Exception, SyntaxError, WriteFailed, ExecutionLimit, Terminated, JitUnavailable };
pub const HostFunction = *const fn (*Engine, V, []const V) Error!V;
pub const default_threshold = 32;

pub const Options = struct {
    dialect: lex.Dialect = .{},
    gc_interval: usize = 0,
    jit: bc.Mode = .auto,
    threshold: u32 = default_threshold,
    /// Allow automatic tiering to defer the initial loop transfer.
    adaptive_osr: bool = true,
    /// Start all scripts in baseline code even with adaptive tiering.
    baseline_first: bool = false,
    /// Explicit settings override dynamic priority and battery hints.
    efficiency_mode: ?bool = null,
    battery_saver_mode: ?bool = null,
    trace_jit: bool = false,
    /// Compile optimized code on helper threads. The engine allocator must
    /// then be thread safe. Limits, profiling and workers use the ordinary
    /// compiler. `check` compiles on the calling thread, both directly and
    /// from a copy, and compares the machine code.
    jit_background: enum { off, on, check } = .off,
    /// Emit instrumentation in machine code for per-operation hit counts.
    /// Compilation, GC, entry and side-exit counts are always collected.
    inline_counters: bool = true,
    profile: bool = false,
    gc_stats: bool = false,
    dump_bytecode: bool = false,
    strict: bool = false,
    /// Zero means unlimited. Charged at function entries, loop backedges and
    /// in proportion to the work done by parsing and native operations.
    fuel: u64 = 0,
    /// Live heap storage, including the initial realm, plus the temporary
    /// storage of the parser, compilers and native operations. Zero is
    /// unlimited. Stacks, machine code and GC metadata are not included.
    max_heap_bytes: usize = 0,
    permissions: limits.Permissions = .{},
    /// Workers started over the lifetime of the first engine, including
    /// workers started by workers. Zero is unlimited.
    max_workers: u32 = 0,
    /// Set for workers. Fuel, heap and worker limits come from here.
    group: ?*limits.Group = null,
    /// Authenticate snapshots across processes. If omitted, only engines
    /// in this process can share snapshots. Never stored in the image.
    snapshot_key: ?[32]u8 = null,
    /// Ordinary JS calls use heap frames at depth. Re-entrant host calls
    /// have a separate native stack limit.
    max_call_depth: usize = 12 * 1024,
    /// Bound the combined size of explicit call frames and register files.
    max_managed_stack_bytes: usize = 32 * 1024 * 1024,
    can_block: bool = true,
    interrupt: ?*const std.atomic.Value(bool) = null,
    /// Set for workers, whose own flag is only for terminate().
    parent_interrupt: ?*const std.atomic.Value(bool) = null,
    host_data: ?*anyopaque = null,
    /// Keep rejected promises until a handler is attached or the host
    /// takes their reasons at the end of an event loop.
    track_rejections: bool = false,
    async_stack_traces: bool = true,
    expose_async_hooks: bool = false,
    expose_fast_api: bool = false,
    turbo_fast_api_calls: bool = false,
    wasm_test_streaming: bool = false,
    experimental_stack_trace_frames: bool = false,
    builtins_in_stack_traces: bool = false,
    output: ?*std.Io.Writer = null,
    error_output: ?*std.Io.Writer = null,
    io: ?std.Io = null,
    time_zone: ?Name = null,
    locale: Name = "en-US",
    date_compat: Name = "*",
    normalize_wellformed: bool = false,
    intl_best_fit: bool = false,
    /// Allow trusted scripts to read module files relative to a directory.
    /// If unset, only modules registered by compileModule are visible.
    module_dir: ?std.Io.Dir = null,

    /// Every permission denied and every limit finite, without machine code.
    /// The host grants what it needs by changing fields. These are checks in
    /// the engine. Run scripts from people you do not trust in the process
    /// sandbox as well (see SECURITY.md).
    pub const untrusted: Options = .{
        .jit = .off,
        .fuel = 10_000_000,
        .max_heap_bytes = 64 * 1024 * 1024,
        .max_call_depth = 4096,
        .max_managed_stack_bytes = 8 * 1024 * 1024,
        .max_workers = 4,
        .can_block = false,
        .permissions = .none,
    };
};

pub const Stats = struct {
    baseline_compilations: u64 = 0,
    optimized_compilations: u64 = 0,
    native_entries: u64 = 0,
    wasm_compilations: u64 = 0,
    wasm_entries: u64 = 0,
    wasm_simd_instructions: u64 = 0,
    wasm_inline_sites: u64 = 0,
    wasm_register_values: u64 = 0,
    wasm_recursive_entries: u64 = 0,
    wasm_recursive_exits: u64 = 0,
    wasm_register_loops: u64 = 0,
    wasm_memory_loops: u64 = 0,
    wasm_import_entries: u64 = 0,
    wasm_integer_imports: u64 = 0,
    wasm_bounded_loops: u64 = 0,
    wasm_import_sites: u64 = 0,
    wasm_folded: u64 = 0,
    wasm_interpreter_steps: u64 = 0,
    wasm_interpreted: u64 = 0,
    wasm_tail_calls: u64 = 0,
    wasm_suspensions: u64 = 0,
    wasm_resumptions: u64 = 0,
    wasm_collections: u64 = 0,
    regexp_cache_hits: u64 = 0,
    regexp_rejections: u64 = 0,
    regexp_compilations: u64 = 0,
    regexp_entries: u64 = 0,
    regexp_unicode_entries: u64 = 0,
    regexp_exits: u64 = 0,
    regexp_loops: u64 = 0,
    regexp_matches: u64 = 0,
    regexp_fast_exec: u64 = 0,
    regexp_index_reads: u64 = 0,
    regexp_prototype_hits: u64 = 0,
    promise_resolves: u64 = 0,
    promise_thens: u64 = 0,
    immediate_awaits: u64 = 0,
    view_accessors: u64 = 0,
    dictionary_writes: u64 = 0,
    indexed_insertions: u64 = 0,
    indexed_store_exits: u64 = 0,
    field_widenings: u64 = 0,
    field_invalidations: u64 = 0,
    field_migrations: u64 = 0,
    regexp_fast_replace: u64 = 0,
    regexp_table_hits: u64 = 0,
    regexp_literal_replacements: u64 = 0,
    optimized_entries: u64 = 0,
    direct_calls: u64 = 0,
    fast_calls: u64 = 0,
    known_calls: u64 = 0,
    leaf_calls: u64 = 0,
    forwarded_calls: u64 = 0,
    heap_calls: u64 = 0,
    reused_frames: u64 = 0,
    forwarded_arguments: u64 = 0,
    element_recompiles: u64 = 0,
    interpreted_entries: u64 = 0,
    loop_transfers: u64 = 0,
    deoptimizations: u64 = 0,
    inline_bailouts: u64 = 0,
    reconstructed_frames: u64 = 0,
    ssa: @import("jit_resume.zig").Statistics = .{},
    ssa_hits: u64 = 0,
    ssa_method_hits: u64 = 0,
    ssa_retrains: u64 = 0,
    ssa_disabled: u64 = 0,
    ssa_osr: u64 = 0,
    ssa_array_calls: u64 = 0,
    ssa_spare_pushes: u64 = 0,
    ssa_constructors: u64 = 0,
    ssa_virtual_constructors: u64 = 0,
    ssa_discarded: u64 = 0,
    ssa_reused_arrays: u64 = 0,
    ssa_reused_closures: u64 = 0,
    ssa_literals: u64 = 0,
    ssa_enumerations: u64 = 0,
    ssa_transitions: u64 = 0,
    expression_runs: u64 = 0,
    expression_exits: u64 = 0,
    specializations: u64 = 0,
    shape_sites: u64 = 0,
    forwarded_reads: u64 = 0,
    reused_reads: u64 = 0,
    grouped_reads: u64 = 0,
    branch_sites: u64 = 0,
    property_hits: u64 = 0,
    prototype_hits: u64 = 0,
    primitive_hits: u64 = 0,
    character_hits: u64 = 0,
    character_wrappers: u64 = 0,
    accessor_hits: u64 = 0,
    global_hits: u64 = 0,
    unchanged_writes: u64 = 0,
    global_invalidations: u64 = 0,
    element_hits: u64 = 0,
    typed_hits: u64 = 0,
    typed_fields: u64 = 0,
    runtime_key_hits: u64 = 0,
    dictionary_hits: u64 = 0,
    keyed_calls: u64 = 0,
    literal_element_hits: u64 = 0,
    literal_element_exits: u64 = 0,
    typed_conditions: u64 = 0,
    typed_spans: u64 = 0,
    row_cells: u64 = 0,
    typed_copies: u64 = 0,
    data_view_hits: u64 = 0,
    view_sites: u64 = 0,
    dense_sites: u64 = 0,
    fixed_elements: u64 = 0,
    element_return_exits: u64 = 0,
    undefined_arithmetic: u64 = 0,
    indexed_guards: u64 = 0,
    indexed_guard_hits: u64 = 0,
    string_adds: u64 = 0,
    string_pairs: u64 = 0,
    string_appends: u64 = 0,
    string_runs: u64 = 0,
    string_maps: u64 = 0,
    mapped_units: u64 = 0,
    integer_joins: u64 = 0,
    integer_projections: u64 = 0,
    bigint_conversions: u64 = 0,
    bound_calls: u64 = 0,
    bound_exits: u64 = 0,
    unboxed_strings: u64 = 0,
    view_invalidations: u64 = 0,
    fused_arrays: u64 = 0,
    virtual_objects: u64 = 0,
    state_loops: u64 = 0,
    state_iterations: u64 = 0,
    state_shortcuts: u64 = 0,
    state_exits: u64 = 0,
    typed_pairs: u64 = 0,
    cumulative_loops: u64 = 0,
    cumulative_elements: u64 = 0,
    binding_hits: u64 = 0,
    inline_hits: u64 = 0,
    decision_hits: u64 = 0,
    predicate_hits: u64 = 0,
    predicate_branches: u64 = 0,
    boolean_guards: u64 = 0,
    interned_comparisons: u64 = 0,
    captured_nulls: u64 = 0,
    literal_returns: u64 = 0,
    lexical_numbers: u64 = 0,
    grouped_stores: u64 = 0,
    shared_field_guards: u64 = 0,
    constructor_hits: u64 = 0,
    forwarded_constructors: u64 = 0,
    path_hits: u64 = 0,
    missing_hits: u64 = 0,
    transition_hits: u64 = 0,
    array_builds: u64 = 0,
    array_appends: u64 = 0,
    collection_writes: u64 = 0,
    collection_key_writes: u64 = 0,
    collection_scans: u64 = 0,
    collection_probes: u64 = 0,
    search_loops: u64 = 0,
    search_skipped: u64 = 0,
    json_template_hits: u64 = 0,
    callback_loops: u64 = 0,
    callback_items: u64 = 0,
    cold_exits: u64 = 0,
    handler_exits: u64 = 0,
    packed_sorts: u64 = 0,
    numeric_sorts: u64 = 0,
    math_callbacks: u64 = 0,
    math_items: u64 = 0,
    math_invocations: u64 = 0,
    math_forwards: u64 = 0,
    array_wrappers: u64 = 0,
    packed_iterations: u64 = 0,
    array_iterators: u64 = 0,
    iterator_elisions: u64 = 0,
    dense_sums: u64 = 0,
    inlined_sums: u64 = 0,
    iteration_resumes: u64 = 0,
    direct_constructions: u64 = 0,
    array_allocations: u64 = 0,
    record_copies: u64 = 0,
    array_sums: u64 = 0,
    view_sums: u64 = 0,
    collection_sums: u64 = 0,
    array_copies: u64 = 0,
    array_moves: u64 = 0,
    array_size_exits: u64 = 0,
    recursive_hits: u64 = 0,
    memo_hits: u64 = 0,
    word_hits: u64 = 0,
    word_exits: u64 = 0,
    word_chains: u64 = 0,
    // JS tail calls completed without growing the stack, including inlined calls.
    tail_calls: u64 = 0,
    inline_sites: u64 = 0,
    recursive_sites: u64 = 0,
    register_loops: u64 = 0,
    register_loop_entries: u64 = 0,
    countdown_entries: u64 = 0,
    spill_loop_entries: u64 = 0,
    integer_loop_entries: u64 = 0,
    vector_iterations: u64 = 0,
    sum_iterations: u64 = 0,
    word_reductions: u64 = 0,
    scan_iterations: u64 = 0,
    unrolled_iterations: u64 = 0,
    series_loops: u64 = 0,
    series_pairs: u64 = 0,
    series_iterations: u64 = 0,
    bigint_scalars: u64 = 0,
    bigint_loop_entries: u64 = 0,
    bigint_iterations: u64 = 0,
    bigint_exits: u64 = 0,
    code_bytes: u64 = 0,
    programs_freed: u64 = 0,
    functions_materialized: u64 = 0,
    program_bytes: usize = 0,
    fallbacks: u64 = 0,
};

pub const Proto = enum {
    object,
    function,
    array,
    string,
    number,
    boolean,
    bigint,
    symbol,
    err,
    type_error,
    syntax_error,
    range_error,
    reference_error,
    eval_error,
    uri_error,
    aggregate_error,
    suppressed_error,
    disposable,
    async_disposable,
    async_iterator,
    async_from_sync,
    array_buffer,
    shared_buffer,
    data_view,
    typed_array,
    generator_function,
    async_generator_function,
    async_function,
    intl_locale,
    collator,
    datetime_format,
    display_names,
    duration_format,
    list_format,
    number_format,
    plural_rules,
    relative_format,
    segmenter,
    segments,
    segment_iterator,
    break_iterator,
    instant,
    plain_date,
    plain_time,
    plain_datetime,
    plain_year_month,
    plain_month_day,
    zoned_datetime,
    duration,
    wasm_module,
    wasm_instance,
    wasm_global,
    wasm_table,
    wasm_memory,
    wasm_tag,
    wasm_exception,
    wasm_suspending,
    wasm_compile_error,
    wasm_link_error,
    wasm_runtime_error,
    wasm_suspend_error,
    callsite,
    module_source,
    iterator_helper,
    iterator_wrapper,
    array_iterator,
    string_iterator,
    regexp_iterator,
    map_iterator,
    set_iterator,
    map,
    set,
    weak_map,
    weak_set,
    weak_ref,
    finalization_registry,
    shadow_realm,
    iterator,
    generator,
    async_generator,
    regexp,
    date,
    promise,
};
pub const Symbol = enum {
    iterator,
    asyncIterator,
    toPrimitive,
    toStringTag,
    hasInstance,
    species,
    isConcatSpreadable,
    match,
    matchAll,
    replace,
    search,
    split,
    metadata,
    unscopables,
    dispose,
    asyncDispose,
};

/// The invoking frame owns the transfer buffer across tail calls.
pub const TailCall = struct {
    active: bool = false,
    callee: V = V.undef,
    receiver: V = V.undef,
    args: Arguments = .{ .local = .{} },

    // Managed calls can move the transfer before reusing a frame.
    // Derive the slice from the new location, and after the first
    // large call retain its allocation for the entire chain.
    pub const Arguments = union(enum) {
        local: struct { len: u8 = 0, data: [2]V = undefined },
        list: std.ArrayList(V),

        pub fn items(args: *const Arguments) []const V {
            return switch (args.*) {
                .local => |*buf| buf.data[0..buf.len],
                .list => |*list| list.items,
            };
        }

        pub fn deinit(args: *Arguments, a: Allocator) void {
            if (args.* == .list) args.list.deinit(a);
        }

        pub fn copy(args: *Arguments, a: Allocator, inputs: []const V) Error!void {
            if (args.* == .local) {
                if (inputs.len <= args.local.data.len) {
                    @memcpy(args.local.data[0..inputs.len], inputs);
                    args.local.len = @intCast(inputs.len);
                    return;
                }
                args.* = .{ .list = .empty };
            }
            args.list.clearRetainingCapacity();
            try args.list.appendSlice(a, inputs);
        }
    };
};

pub const NativeFrame = struct {
    native: *const memory.Native,
    construct: bool,
    /// An intrinsic called directly by the console has no JS caller of
    /// its own. The outer record is valid until invokeOne restores the slot.
    console: ?*const NativeFrame = null,
    callee: V = V.undef,
    receiver: V = V.undef,
};

/// Stack-owned references needed after a call into JS. Link only stable
/// slices and unlink in reverse order before leaving the owning scope.
pub const NativeRoots = struct {
    parent: ?*const NativeRoots = null,
    values: []const V,
    args: []const V = &.{},

    pub fn link(roots: *NativeRoots, vm: *Engine) void {
        roots.parent = vm.native_roots;
        vm.native_roots = roots;
    }

    pub fn unlink(roots: *const NativeRoots, vm: *Engine) void {
        std.debug.assert(vm.native_roots == roots);
        vm.native_roots = roots.parent;
    }
};

/// Permit collection during one or more callbacks. All live values and
/// borrowed buffers must be traced for the entire scope. A JS safepoint
/// can reset the scratch arena, so keep the caller's allocations separate.
pub const CallbackScope = struct {
    roots: NativeRoots,
    saved: ?std.heap.ArenaAllocator = null,

    pub fn enter(scope: *CallbackScope, vm: *Engine) void {
        std.debug.assert(vm.gc_block == 1);
        scope.roots.link(vm);
        if (vm.scratch_used) {
            scope.saved = vm.scratch;
            vm.scratch = .init(vm.heap.workingAllocator());
            vm.scratch_used = false;
        }
        vm.gc_block = 0;
    }

    pub fn leave(scope: *CallbackScope, vm: *Engine) void {
        std.debug.assert(vm.gc_block == 0);
        vm.gc_block = 1;
        if (scope.saved) |saved| {
            vm.scratch.deinit();
            vm.scratch = saved;
            vm.scratch_used = true;
        }
        scope.roots.unlink(vm);
    }
};

pub const Frame = struct {
    tail: ?*TailCall = null,
    vm: *Engine,
    parent: ?*Frame,
    code: *bc.Code,
    registers: [*]V,
    captures: [*]const V = undefined,
    args: []const V,
    callee: V,
    // Borrow the native invocation's stack record until it returns.
    // Normal JS calls only need to initialize the empty link.
    callback: ?*const NativeFrame = null,
    this_cell: V = V.undef,
    pc: bc.Index = 0,
    failure: ?Error = null,
    // A suspended function carries its yield or await value here.
    // In non-suspending functions this roots a private string builder.
    // For chained additions resume_reg identifies its next bytecode use.
    pending_value: V = V.undef,
    await_immediate: bool = false,
    resume_reg: bc.Index = 0,
    optimized: bool = false,
    deoptimized: bool = false,
    // An inline exit resumes baseline at the exact instruction. A later
    // loop backedge is a normal OSR point once that operation completed.
    recovering_inline: bool = false,
    // Guard misses resume in baseline code. Wait for a run
    // of baseline backedges before considering the refreshed feedback.
    feedback_wait: u8 = 0,
    feedback_tries: u8 = 0,
    backedges: u8 = 0,
    deopt_requested: bool = false,
    fuel_limited: bool = false,
    inline_allowed: bool = false,
    reusable_comparator: bool = false,
    managed: bool = false,
    needs_poll: bool = true,
    // Keep temporary native state together and apart from initialized
    // fields. Ordinary calls need no field or region storage cleared.
    // The JIT writes each entry before use. Nothing here is a GC root.
    // Keep the frequently accessed call state first in the frame.
    // Lowering this field's declared alignment puts scratch after the
    // single-byte flags. Pad back to the natural boundary required by
    // native loads and check the resulting layout below.
    scratch_padding: u8 = undefined,
    scratch: Scratch align(1) = undefined,
    const Scratch = struct {
        field_slots: extern union {
            fields: [@max(@import("jit_loop.zig").max_fields, @import("jit_decision.zig").max_fields)]*V,
            captures: [8]V,
        },
        region_bases: [@import("jit_loop.zig").max_regions - 3]usize,
        region_lengths: [@import("jit_loop.zig").max_regions]usize,
        region_kinds: [@import("jit_loop.zig").max_regions]bc.Indexed,
        output: @import("jit_output.zig").State,
    };

    /// Publish only the initialized fields of a new call. The temporary
    /// block is larger than the live state and may never be used.
    pub inline fn initCall(frame: *Frame, initial: Frame) void {
        inline for (@typeInfo(Frame).@"struct".field_names) |name| {
            if (comptime !std.mem.eql(u8, name, "scratch")) @field(frame, name) = @field(initial, name);
        }
    }

    comptime {
        if (@sizeOf(usize) == 8) {
            std.debug.assert(@alignOf(Frame) >= @alignOf(Scratch));
            std.debug.assert(@offsetOf(Frame, "scratch") % @alignOf(Scratch) == 0);
        }
    }

    pub fn scratchOffset(comptime name: []const u8) u32 {
        return @offsetOf(Frame, "scratch") + @offsetOf(Scratch, name);
    }

    fn mark(frame: *Frame, heap: *memory.Heap) !void {
        heap.markProgram(frame.code.owner);
        try heap.mark(frame.callee);
        try heap.mark(frame.this_cell);
        try heap.markAll(frame.regs());
        try heap.markAll(frame.args);
        try heap.mark(frame.pending_value);
    }

    // A new shape can make a replacement faster. The current image
    // is still correct after the miss runs the ordinary fallback. Give
    // related misses a chance to train one replacement together. This
    // policy never delays a required invalidation or a tier request.
    pub fn postponeShapeRefresh(frame: *const Frame) bool {
        const code = frame.code;
        const options = &frame.vm.options;
        if (!code.interpreted_feedback or !code.tiering.stable() or options.jit != .auto or
            !options.adaptive_osr or options.threshold != default_threshold or
            options.dialect.native_syntax or options.profile or options.baseline_first) return false;
        const img = code.optimized orelse return false;
        // An additional shape makes a future image more useful but
        // never invalidates the generic path. Let larger bodies gather
        // more observations before paying to lower them again.
        const cost = if (code.insts.len >= 128 and code.peak_backedges == 0) img.memory.len / 4096 else 0;
        const capacity: u8 = @intCast(@min(16, 3 + cost));
        img.refresh_pressure +|= 1;
        return img.refresh_pressure < capacity;
    }

    pub fn regs(frame: *Frame) []V {
        return frame.registers[0..frame.code.regs];
    }
};

pub const Global = struct { value: V = V.empty, immutable: bool, repl: bool = false, changed: bool = false, double_hint: bool = false };
pub const Job = struct {
    context: V = V.undef,
    callback: V,
    argument: V,
    result: V = V.undef,
    reject: bool = false,
    empty_args: bool = false,
    // The first two tags preserve the old snapshot byte for thenable.
    action: enum { invoke, thenable, resume_task, intrinsic } = .invoke,
};

/// Separate global environments and intrinsics sharing one heap and set
/// of well-known symbols. A realm lives until its owning engine is freed.
pub const Realm = struct {
    // Zero denotes an uninitialized or read-only cache entry.
    pub inline fn advanceGlobals(realm: *Realm) void {
        realm.global_epoch = @max(1, realm.global_epoch +% 1);
    }

    pub inline fn bindings(realm: *const Realm) V {
        return if (realm.detached_bindings.is(V.undef)) realm.global else realm.detached_bindings;
    }

    remembered: *memory.Remembered,
    budget: ?*Budget = null,
    next: ?*Realm = null,
    // Enable mutation barriers only after installing this realm's intrinsics.
    protectors: ?*Protectors = null,
    global: V = V.undef,
    // Navigation preserves the public global identity. A detached realm
    // retains its old bindings privately for closures that escaped it.
    detached_bindings: V = V.undef,

    binding_watches: ?*@import("jit_global.zig").Binding = null,
    revision_watches: ?*@import("jit_watch.zig").Watch = null,
    global_epoch: u64 = 1,
    allow_global_access: bool = true,
    shadow: bool = false,
    eval_fn: V = V.undef,
    thrower: V = V.undef,
    intl_fallback: V = V.undef,
    module_source_constructor: V = V.undef,
    collator_revision: u32 = 0,
    intl_legacy: [2]V = @splat(V.undef),
    intl_cache: @import("intl_options.zig").Default.Cache = .{},
    iterator_result: bc.Literal = .{ .names = &.{ "value", "done" }, .sparse_indices = false },
    json_cache: @import("json.zig").Cache = .{},
    wasm_js_tag: V = V.undef,
    wasm_globals: std.AutoHashMapUnmanaged(V, V) = .empty,
    wasm_sources: std.AutoHashMapUnmanaged(V, *@import("module_record.zig").Module) = .empty,
    regexp_ctor: V = V.undef,
    regexp_revision: u32 = 0,
    regexp_exec_index: usize = 0,
    regexp_replace_index: usize = 0,
    last_match: @import("regexp.zig").LastMatch = .{},
    array_ctor: V = V.undef,
    array_values: V = V.undef,
    promise_ctor: V = V.undef,
    extras: V = V.undef,
    error_ctor: V = V.undef,
    stack_accessors: [2]V = @splat(V.undef),
    console: @import("console.zig").State = .{},
    profiler: @import("shell_profile.zig").State = .{},
    lexical: std.StringHashMapUnmanaged(Global) = .empty,
    lexical_order: std.ArrayList(Name) = .empty,
    modules: std.StringHashMapUnmanaged(*@import("module_record.zig").Module) = .empty,
    prototypes: [std.meta.tags(Proto).len]V = @splat(V.nil),
    typed_protos: [std.meta.tags(memory.Element).len]V = @splat(V.nil),
    typed_revisions: [std.meta.tags(memory.Element).len]u32 = @splat(0),
    typed_shared_revision: u32 = 0,
    typed_ctor_revision: u32 = 0,
    typed_ctors: [std.meta.tags(memory.Element).len]V = @splat(V.nil),

    pub fn proto(realm: *const Realm, id: Proto) V {
        return realm.prototypes[@backingInt(id)];
    }

    /// The declaring source unit can be reclaimed before its binding.
    pub fn addLexical(realm: *Realm, a: Allocator, key: Name, binding: Global) !Name {
        const name = try a.dupe(u8, key);
        errdefer a.free(name);
        try realm.lexical.putNoClobber(a, name, binding);
        return name;
    }
};

/// Calls that may nest on the native stack at the same time. The deepest
/// mix of builtins and callbacks takes under 4 MiB of stack at this limit.
/// Debug frames are several times larger and would overflow 8 MiB.
pub const native_call_limit = if (@import("builtin").mode == .debug) 256 else 704;

pub const Engine = struct {
    a: Allocator,
    options: Options,
    priority: enum { best_effort, user_visible, user_blocking } = .user_blocking,
    battery_saver: bool = false,
    tier_threshold: u32 = default_threshold,
    zones: @import("temporal_zone.zig").Database = .{},
    locale_matches: @import("locale_match.zig").Cache = .{},
    characters: @import("value.zig").CharacterWindow = .{},
    search_hint: ?*@import("array_search.zig").SearchHint = null,
    text_regions: [@import("jit_loop.zig").max_regions]@import("value.zig").CharacterRegion = @splat(.{}),
    heap: memory.Heap,
    wasm_scratch: @import("wasm/run.zig").Scratch = .{},
    wasm_run: ?*@import("wasm/run.zig") = null,
    formatting_stack: bool = false,
    stack_targets: V = V.undef,
    storage: std.heap.ArenaAllocator,
    scratch: std.heap.ArenaAllocator,
    scratch_used: bool = false,
    emission_scratch: std.heap.ArenaAllocator.State = .init,
    inline_scratch: std.heap.ArenaAllocator.State = .init,
    syntax: @import("syntax_arena.zig"),
    programs: std.ArrayList(*bc.Code) = .empty,
    filenames: std.StringHashMapUnmanaged(void) = .empty,
    diagnostic_text: std.ArrayList(u8) = .empty,
    realm: *Realm,
    realms: *Realm,
    // Monotonic. A single-realm inline region tests this on entry.
    switched_realm: bool = false,
    protectors: *Protectors,
    symbols: [std.meta.tags(Symbol).len]V = @splat(V.undef),
    symbol_registry: std.StringHashMapUnmanaged(V) = .empty,
    symbol_counter: u64 = 0,
    jobs: std.Deque(Job) = .empty,
    // Weak handles, separate from the strong microtask queue. A shell
    // posts a task only when the current list has no task pending.
    finalizers: std.ArrayList(V) = .empty,
    defer_finalizers: bool = false,
    defer_wakeups: bool = false,
    finalizer_deadline: ?i96 = null,
    running_finalizer: bool = false,
    unhandled: std.AutoHashMapUnmanaged(V, void) = .empty,
    waiters: std.ArrayList(*@import("shared.zig").Waiter) = .empty,
    allow_atomics_wait: bool = true,
    draining_jobs: bool = false,
    report_microtask_error: ?*const fn (*Engine) Error!void = null,
    // Installed by the shell. Trace the live queue without duplicating
    // each callback and argument in the embedder's retained values.
    trace_timers: ?*const fn (*Engine) error{OutOfMemory}!void = null,
    worker_thread: bool = false,
    active_job: bool = false,
    /// Embedder data follows the registration of a microtask or reaction.
    continuation_data: V = V.undef,
    frame: ?*Frame = null,
    call_depth: usize = 0,
    managed_depth: usize = 0,
    argument_names: [9][]const Name = @splat(&.{}),
    managed_stack_bytes: usize = 0,
    managed_cache: []execution.Managed = &.{},
    proxy_depth: usize = 0,
    register_stack: []V = &.{},
    output_scratch: std.ArrayList(V) = .empty,
    // Borrowed until a numeric loop commits. No callback or collection
    // can occur inside a guarded array builder.
    output_extra: [@import("jit_loop.zig").max_regions - 1]*@import("heap.zig").Object = undefined,
    // Derived array/string lengths used between the guards and loads
    // of a single allocation-free inlined expression.
    inline_lengths: [@import("jit_loop.zig").max_fields]V = undefined,
    register_top: usize = 0,
    /// Runtime helpers may have unrooted Zig temporaries across a nested call.
    gc_block: usize = 0,
    native_roots: ?*const NativeRoots = null,
    gc_requested: bool = false,
    minor_requested: bool = false,
    exception: V = V.undef,
    last_result: V = V.undef,
    async_hooks: @import("async_hooks.zig").State = .{},
    fast_api: @import("fast_api.zig").State = .{},
    retained: std.ArrayList(V) = .empty,
    retained_next: usize = 0,
    kept_alive: std.AutoHashMapUnmanaged(V, void) = .empty,
    diagnostic: lex.Diagnostic = .{},
    filename: Name = "",
    stats: Stats = .{},
    profiles: std.ArrayList(*@import("profile.zig").Entry) = .empty,
    sample: ?*@import("profile.zig").Sample = null,
    gc_profile: @import("profile.zig").Collections = .{},
    local_zone: ?@import("timezone.zig").Zone = null,
    fuel: u64 = 0,
    /// Work charged where no error could be returned. The next tick pays.
    unpaid_work: usize = 0,
    own_group: ?*limits.Group = null,
    started: std.Io.Timestamp = .zero,
    random_state: u64 = 0x6a09e667f3bcc909,

    regexp_cache: @import("pattern_cache.zig").Cache = .{},
    regexp_subject: @import("jit_classify.zig").Subject = .{},
    power_cache: @import("math_ops.zig").Powers = .{},
    replacement_keys: @import("regexp.zig").ReplacementKeys = .{},
    // Private dense index names for Object.keys. Each call copies out its
    // own mutable array. Retain the names only while they are in use.
    index_keys: V = V.undef,
    index_keys_used: bool = false,
    // A strict tail call can remove its caller from the JS stack while
    // an inline exit still has to return through that native activation.
    tail_roots: ?*const TailRoot = null,
    /// Set only on the private engine that describes copied compiler inputs.
    copied: ?*const @import("jit_background.zig").Job = null,
    /// A background compilation with such a dependency is out of date
    /// when one of these counts has changed.
    detached_buffers: u64 = 0,
    global_changes: u64 = 0,
    copies: u32 = 0,
    background: ?*@import("jit_background.zig").Background = null,
    background_check: ?*@import("jit_background.zig").Check = null,

    pub const TailRoot = struct {
        frame: *Frame,
        next: ?*const TailRoot,
    };

    pub fn efficiencyMode(vm: *const Engine) bool {
        return vm.options.efficiency_mode orelse (vm.priority != .user_blocking);
    }

    // Delay compiling new optimized images when the embedder requests a
    // lower resource budget. Reuse code that has already been compiled.
    pub fn refreshTierThreshold(vm: *Engine) void {
        var threshold = vm.options.threshold;
        if (vm.efficiencyMode()) threshold *|= 2;
        if (vm.options.battery_saver_mode orelse vm.battery_saver) threshold *|= 2;
        vm.tier_threshold = threshold;
    }

    pub fn init(a: Allocator, options: Options) Error!Engine {
        if (!bc.supported and (options.jit == .baseline or options.jit == .optimized)) return error.JitUnavailable;
        var storage = std.heap.ArenaAllocator.init(a);
        // The engine is returned by value. Keep the shared flags at a
        // stable address alongside the first realm.
        const root = try storage.allocator().create(struct { home: Realm, protectors: Protectors, remembered: memory.Remembered, budget: Budget });
        root.* = .{
            .home = .{ .remembered = &root.remembered },
            .protectors = .{},
            .remembered = .{ .allocator = a },
            .budget = .{ .parent = a, .limit = if (options.group != null) 0 else options.max_heap_bytes, .group = options.group },
        };
        const home = &root.home;
        var vm = Engine{
            .realm = home,
            .realms = home,
            .protectors = &root.protectors,
            .a = a,
            .options = options,
            .fuel = if (options.group != null) 0 else options.fuel,
            .heap = .{ .a = a, .pages = .{ .a = a }, .realm = home },
            .storage = storage,
            .scratch = .init(a),
            .syntax = .init(a),
        };
        errdefer vm.deinit();
        if (options.max_heap_bytes != 0) {
            home.budget = &root.budget;
            vm.heap.setBudget(&root.budget);
            const working = root.budget.workingAllocator();
            vm.scratch = .init(working);
            vm.syntax = .init(working);
        }
        vm.refreshTierThreshold();
        vm.started = std.Io.Clock.awake.now(vm.clockIo());
        builtins.install(&vm) catch |err| return vm.allocationError(err);
        vm.heap.identifyBuiltins(0);
        root.protectors = .init(&vm);
        home.protectors = vm.protectors;
        vm.heap.shapes_table = @import("shapes.zig").Table.init(vm.heap.payloadAllocator()) catch |err| return vm.allocationError(err);
        vm.heap.shapes_table.?.inspect_fields = options.dialect.native_syntax;
        if (vm.heap.budget) |b| b.schedule();
        if (options.gc_interval != 0) {
            vm.heap.target_interval = options.gc_interval;
            vm.heap.scheduleCollection(0);
        }
        return vm;
    }

    /// Accounting is opt-in. Empty pool slots and GC scratch space are free.
    pub fn liveHeapBytes(vm: *const Engine) ?usize {
        return if (vm.heap.budget) |b| b.used else null;
    }

    /// Return the physical memory of empty heap pages to the system. Call this
    /// before a long wait. The engine stays usable. An explicit collect() does
    /// the same, and automatic collections give up pages that stay unused.
    pub fn releaseIdleMemory(vm: *Engine) void {
        vm.heap.pages.trim();
    }

    /// The caller owns the returned bytes. Only idle, self-contained
    /// realms can be saved. A full collection precedes serialization.
    pub fn saveSnapshot(vm: *Engine, a: Allocator) @import("snapshot.zig").Error![]u8 {
        return @import("snapshot.zig").save(vm, a, null);
    }

    /// Load an independent engine. The image can be freed after return.
    pub fn fromSnapshot(a: Allocator, options: Options, image: Name) @import("snapshot.zig").Error!Engine {
        return @import("snapshot.zig").load(a, options, image, null);
    }

    /// Success invalidates all existing values, code pointers and realm
    /// handles. Failure leaves the current engine and its handles intact.
    pub fn restoreSnapshot(vm: *Engine, image: Name) @import("snapshot.zig").Error!void {
        return @import("snapshot.zig").restore(vm, image);
    }

    // Zig allocators can only return OutOfMemory. Distinguish an explicit
    // budget refusal from a failure of the embedding allocator at the API.
    pub fn allocationError(vm: *Engine, err: Error) Error {
        if (err == error.OutOfMemory) if (vm.heap.budget) |b| {
            if (b.denied) {
                b.denied = false;
                return error.MemoryLimit;
            }
        };
        return err;
    }

    pub fn deinit(vm: *Engine) void {
        if (vm.background) |b| b.deinit(vm);
        if (vm.background_check) |check| check.deinit(vm);
        vm.regexp_subject.deinit(vm.a);
        vm.wasm_scratch.deinit(vm.a);
        @import("shared.zig").shutdown(vm);
        vm.heap.deinit();
        vm.realm.remembered.deinit();
        vm.regexp_cache.deinit();
        vm.output_scratch.deinit(vm.a);
        for (&vm.text_regions) |*region| region.data.deinit(vm.a);
        for (vm.programs.items) |program| vm.freeProgram(program);
        vm.programs.deinit(vm.a);
        if (vm.search_hint) |hint| vm.a.destroy(hint);
        vm.diagnostic_text.deinit(vm.a);
        vm.a.free(vm.register_stack);
        for (vm.managed_cache) |entry| vm.a.free(entry.storage);
        vm.a.free(vm.managed_cache);
        const payload = vm.heap.payloadAllocator();
        vm.async_hooks.enabled.deinit(payload);
        vm.retained.deinit(vm.a);
        vm.kept_alive.deinit(payload);
        var realm: ?*Realm = vm.realms;
        while (realm) |r| : (realm = r.next) {
            r.lexical_order.deinit(payload);
            var names = r.lexical.keyIterator();
            while (names.next()) |name| payload.free(name.*);
            r.lexical.deinit(payload);
            r.console.deinit(payload);
            r.profiler.deinit(vm.a);
        }
        vm.symbol_registry.deinit(payload);
        vm.jobs.deinit(payload);
        vm.finalizers.deinit(vm.a);
        vm.unhandled.deinit(payload);
        vm.syntax.deinit();
        vm.scratch.deinit();
        vm.emission_scratch.promote(vm.heap.workingAllocator()).deinit();
        vm.inline_scratch.promote(vm.heap.workingAllocator()).deinit();
        if (vm.heap.budget) |b| b.leave();
        if (vm.options.group) |g| if (g.fuel != null) g.giveFuel(vm.fuel);
        // Workers have been joined by now.
        if (vm.own_group) |g| vm.a.destroy(g);
        vm.storage.deinit();
        vm.* = undefined;
    }

    /// The host owns one reference and must release it after the handoff.
    pub fn shareBuffer(vm: *Engine, value: V) Error!*@import("shared.zig").Block {
        if (!value.isObject() or Object.from(value).data != .buffer) return vm.typeError("Expected SharedArrayBuffer");
        const block = Object.from(value).data.buffer.block orelse return vm.typeError("Expected SharedArrayBuffer");
        block.retain();
        return block;
    }

    /// Blocks can cross worker boundaries and outlive the creating VM.
    /// Worker startup storage is private to a single engine at a time.
    pub fn sharedAllocator(vm: *const Engine) Allocator {
        if (comptime @import("builtin").single_threaded) return vm.a;
        return if (vm.worker_thread) std.heap.smp_allocator else vm.a;
    }

    pub fn importSharedBuffer(vm: *Engine, block: *@import("shared.zig").Block) Error!V {
        block.retain();
        errdefer block.release();
        return @import("buffers.zig").sharedObject(vm, block) catch |err| vm.allocationError(err);
    }

    /// Finite asynchronous waits keep a standalone event loop alive.
    pub fn hasPendingTimers(vm: *Engine) bool {
        return @import("shared.zig").hasDeadline(vm);
    }

    pub fn waitForEvents(vm: *Engine, max_ms: u32) Error!void {
        try @import("shared.zig").waitForEvents(vm, max_ms);
        try vm.drainJobs();
    }

    /// The callable legacy object supplied by browser-like hosts.
    pub fn htmlDDA(vm: *Engine, callback: HostFunction) Error!V {
        const value = try vm.hostFunction("all", 0, callback);
        vm.protectors.no_html_dda = false;
        Object.from(value).flags.html_dda = true;
        return value;
    }

    pub fn globalObject(vm: *Engine) V {
        return vm.realm.global;
    }

    pub fn enterRealm(vm: *Engine, next: *Realm) *Realm {
        const previous = vm.realm;
        if (previous != next) vm.switched_realm = true;
        vm.realm = next;
        vm.heap.realm = next;
        return previous;
    }

    pub fn createRealm(vm: *Engine) Error!*Realm {
        const realm = try vm.storage.allocator().create(Realm);
        realm.* = .{ .next = vm.realms, .remembered = vm.realm.remembered, .budget = vm.heap.budget };
        vm.realms = realm;
        errdefer vm.realms = realm.next.?;
        const prev = vm.enterRealm(realm);
        defer _ = vm.enterRealm(prev);
        builtins.install(vm) catch |err| return vm.allocationError(err);
        realm.protectors = vm.protectors;
        return realm;
    }

    pub fn functionRealm(vm: *Engine, v: V) Error!*Realm {
        return vm.callbackRealm(v) orelse vm.typeError("Revoked Proxy");
    }

    pub fn callbackRealm(vm: *Engine, v: V) ?*Realm {
        var fun = v;
        while (fun.isObject()) {
            const obj = Object.from(fun);
            switch (obj.data) {
                .bound => |bound| fun = bound.target,
                .proxy => |proxy| {
                    if (proxy.handler.is(V.nil)) return null;
                    fun = proxy.target;
                },
                else => return obj.realm orelse vm.realm,
            }
        }
        return vm.realm;
    }

    pub fn prototypeFrom(vm: *Engine, target: V, fallback: Proto) Error!V {
        const p = try vm.get(target, "prototype");
        return if (p.isObject()) p else (try vm.functionRealm(target)).proto(fallback);
    }

    pub fn writeProfile(vm: *Engine, writer: *std.Io.Writer) !void {
        try @import("profile.zig").write(vm.profiles.items, writer);
    }

    /// Milliseconds are what Date can observe. Temporal gets all of it.
    pub fn wallClock(vm: *Engine) Error!i128 {
        return switch (vm.options.permissions.clock) {
            .system => std.Io.Clock.real.now(vm.clockIo()).nanoseconds,
            .fixed => |ms| @as(i128, ms) * std.time.ns_per_ms,
            .denied => vm.typeError("Clock access denied by the host"),
        };
    }

    /// Elapsed time as seen by scripts. The engine's own deadlines read the
    /// system clock directly.
    pub fn guestTimer(vm: *Engine) Error!std.Io.Timestamp {
        return switch (vm.options.permissions.clock) {
            .system => std.Io.Clock.awake.now(vm.clockIo()),
            .fixed => vm.started,
            .denied => vm.typeError("Clock access denied by the host"),
        };
    }

    pub fn requireEval(vm: *Engine) Error!void {
        if (!vm.options.permissions.eval) return vm.fail(.eval_error, "Code generation from strings denied by the host");
    }

    pub fn clockIo(vm: *Engine) std.Io {
        return vm.options.io orelse std.Io.Threaded.global_single_threaded.io();
    }

    pub fn zone(vm: *Engine) @import("timezone.zig").Zone {
        if (vm.local_zone == null and !vm.options.permissions.time_zones) vm.local_zone = .{};
        if (vm.local_zone == null) vm.local_zone = @import("timezone.zig").Zone.load(vm.storage.allocator(), vm.clockIo(), vm.options.time_zone) orelse .{};
        return vm.local_zone.?;
    }

    pub fn temp(vm: *Engine) Allocator {
        vm.scratch_used = true;
        return vm.scratch.allocator();
    }

    pub fn proto(vm: *const Engine, p: Proto) V {
        return vm.realm.prototypes[@backingInt(p)];
    }

    pub fn setProto(vm: *Engine, p: Proto, value: V) void {
        vm.realm.prototypes[@backingInt(p)] = value;
    }

    /// Property names of an arguments object, in order of creation.
    pub fn argumentNames(vm: *Engine, n: usize) Error!?[]const Name {
        if (n >= vm.argument_names.len) return null;
        const entry = &vm.argument_names[n];
        if (entry.*.len == 0) {
            const digits = [_]Name{ "0", "1", "2", "3", "4", "5", "6", "7" };
            const names = try vm.storage.allocator().alloc(Name, n + 3);
            @memcpy(names[0..n], digits[0..n]);
            names[n] = "length";
            names[n + 1] = "callee";
            names[n + 2] = vm.sym(.iterator).bytes();
            entry.* = names;
        }
        return entry.*;
    }

    pub fn sym(vm: *const Engine, s: Symbol) V {
        return vm.symbols[@backingInt(s)];
    }

    pub fn object(vm: *Engine, proto_id: Proto, data: memory.Data) Error!V {
        return vm.heap.object(vm.proto(proto_id), data) catch |err| vm.allocationError(err);
    }

    /// Allocate a fresh Array with room for a known result. The initial
    /// length counts only initialized slots, even if a later step fails.
    /// Intrinsics that preserve the input element kind set it separately.
    pub fn arrayWithCapacity(vm: *Engine, items: []const V, capacity: usize) Error!V {
        const v = vm.heap.arrayStorage(vm.proto(.array), @max(capacity, items.len)) catch |err| return vm.allocationError(err);
        Object.from(v).initElements(&vm.heap, items, capacity, null) catch |err| return vm.allocationError(err);
        return v;
    }

    pub fn array(vm: *Engine, items: []const V) Error!V {
        const v = try vm.arrayWithCapacity(items, items.len);
        if (vm.options.dialect.native_syntax) Object.from(v).observeLiteral(items);
        return v;
    }

    /// Convert ordinary UTF-8 into the engine's UTF-16 code unit encoding.
    pub fn utf8String(vm: *Engine, bytes: Name) Error!V {
        return vm.str(try text.fromUtf8(vm.temp(), bytes));
    }

    pub fn str(vm: *Engine, bytes: Name) Error!V {
        return vm.heap.string(bytes, false) catch |err| vm.allocationError(err);
    }

    pub fn symbol(vm: *Engine, desc: ?Name) Error!V {
        vm.symbol_counter += 1;
        // 0xff cannot occur in CESU-8 strings. The prefix also distinguishes
        // symbols with no description from those with an empty description.
        const key = try std.fmt.allocPrint(vm.temp(), "\xff{d}{c}{s}", .{ vm.symbol_counter, @as(u8, if (desc == null) '!' else ':'), desc orelse "" });
        return vm.heap.string(key, true) catch |err| vm.allocationError(err);
    }

    pub fn keyValue(vm: *Engine, key: Name) Error!V {
        if (key.len > 0 and (key[0] == 0xff or key[0] == 0xfe)) {
            if (vm.heap.symbols.get(key)) |s| return s;
        }
        return vm.str(key);
    }

    pub fn put(vm: *Engine, obj: V, key: Name, value: V) Error!void {
        const target = Object.from(obj);
        try target.materializeFields(vm);
        target.put(vm.a, key, .{ .value = value, .symbol = vm.heap.symbols.get(key) orelse V.undef }) catch |err| return vm.allocationError(err);
    }

    pub fn builtin(vm: *Engine, obj: V, key: Name, value: V) Error!void {
        const target = Object.from(obj);
        try target.materializeFields(vm);
        target.put(vm.a, key, .{ .value = value, .enumerable = false, .symbol = vm.heap.symbols.get(key) orelse V.undef }) catch |err| return vm.allocationError(err);
    }

    /// Create a JavaScript function backed by a Zig callback. Its first two
    /// arguments are the current engine and the JavaScript this value.
    pub fn hostFunction(vm: *Engine, name: Name, arity: u32, callback: HostFunction) Error!V {
        const stored = try vm.storage.allocator().dupe(u8, name);
        const fun = builtins.native(vm, .host, stored, arity, V.undef) catch |err| return vm.allocationError(err);
        Object.from(fun).data.native.callback = callback;
        return fun;
    }

    pub fn detachArrayBuffer(vm: *Engine, value: V) Error!void {
        return @import("buffers.zig").detach(vm, value);
    }

    pub fn get(vm: *Engine, value: V, key: Name) Error!V {
        return objects.get(vm, value, key, value) catch |err| vm.allocationError(err);
    }

    pub fn getIndex(vm: *Engine, value: V, i: usize) Error!V {
        return vm.getIndexFrom(.native, value, i);
    }

    pub fn getIndexFrom(vm: *Engine, access: objects.Access, value: V, i: usize) Error!V {
        if (value.isObject()) {
            const obj = Object.from(value);
            if (obj.data == .view and obj.data.view.kind != .data) return @import("typed_arrays.zig").get(vm, obj.data.view.*, i) catch |err| vm.allocationError(err);
            if (obj.data == .array and i < obj.itemSlice().len and !obj.itemSlice()[i].is(V.empty)) return obj.itemSlice()[i];
            if (obj.argument(i)) |v| return v;
        }
        var buf: [20]u8 = undefined;
        return objects.getFrom(access, vm, value, text.indexBytes(&buf, i), value) catch |err| vm.allocationError(err);
    }

    pub fn set(vm: *Engine, value: V, key: Name, new: V) Error!void {
        _ = objects.set(vm, value, key, new, value, true, V.undef) catch |err| return vm.allocationError(err);
    }

    pub fn string(vm: *Engine, value: V) Error!Name {
        return ops.toString(vm, value) catch |err| vm.allocationError(err);
    }

    pub inline fn number(vm: *Engine, value: V) Error!f64 {
        if (value.isNumber()) return value.asNum();
        return ops.toNumber(vm, value) catch |err| vm.allocationError(err);
    }

    pub fn call(vm: *Engine, fn_value: V, receiver: V, args: []const V) Error!V {
        return execution.invoke(vm, fn_value, receiver, args, V.undef) catch |err| vm.allocationError(err);
    }

    // This checks the target only. Each adapter must also prove that its
    // own live state is traced and that no enclosing native operation
    // depends on the collection block.
    pub fn canRootCallback(vm: *Engine, callback: V) bool {
        if (vm.gc_block != 1 or vm.wasm_run != null or vm.running_finalizer or !callback.isObject()) return false;
        const fun = Object.from(callback);
        const code = fun.functionCode() orelse return false;
        if (fun.realm != vm.realm or code.async_fn or code.generator or code.eval_mode) return false;
        return switch (code.kind) {
            .function, .arrow, .method => true,
            else => false,
        };
    }

    // Check the actual caller slots. An adapter reached via a proxy or
    // spread can have other untraced values on the native stack.
    pub fn canRootCall(vm: *Engine, callee: V, receiver: V, args: []const V, callback: V) bool {
        if (!vm.canRootCallback(callback)) return false;
        const f = vm.frame orelse return false;
        if (f.pc >= f.code.insts.len) return false;
        const ins = f.code.insts[f.pc];
        if (ins.op != .call or ins.e == bc.none or ins.e != args.len or ins.d == bc.none or
            !f.registers[ins.b].is(callee) or f.registers[ins.d..][0..args.len].ptr != args.ptr) return false;
        return if (ins.c == bc.none) receiver.is(V.undef) else f.registers[ins.c].is(receiver);
    }

    /// Requires a direct adapter with no other borrowed or untraced
    /// values across the call. The arguments must remain at a stable
    /// address until the callback and any tail calls have finished.
    pub fn callRooted(vm: *Engine, parent: V, callback: V, receiver: V, args: []const V, partial: V) Error!V {
        var scope = CallbackScope{ .roots = .{
            .values = &.{ parent, callback, receiver, partial },
            .args = args,
        } };
        scope.enter(vm);
        defer scope.leave(vm);
        return execution.invokeCallback(vm, callback, receiver, args) catch |err| vm.allocationError(err);
    }

    pub fn construct(vm: *Engine, fn_value: V, args: []const V, target: V) Error!V {
        return execution.invoke(vm, fn_value, V.undef, args, target) catch |err| vm.allocationError(err);
    }

    pub fn fail(vm: *Engine, kind: Proto, message: Name) Error {
        const err = @import("error_stack.zig").create(vm, vm.proto(kind)) catch |failure| return vm.allocationError(failure);
        const msg = vm.str(message) catch |failure| return vm.allocationError(failure);
        vm.builtin(err, "message", msg) catch |failure| return vm.allocationError(failure);
        const label: Name = switch (kind) {
            .wasm_compile_error => "CompileError",
            .wasm_link_error => "LinkError",
            .wasm_runtime_error => "RuntimeError",
            .wasm_suspend_error => "SuspendError",
            .type_error => "TypeError",
            .syntax_error => "SyntaxError",
            .range_error => "RangeError",
            .reference_error => "ReferenceError",
            .eval_error => "EvalError",
            .uri_error => "URIError",
            else => "Error",
        };
        @import("error_stack.zig").capture(vm, err, label) catch |failure| return vm.allocationError(failure);
        vm.exception = err;
        return error.Exception;
    }

    /// Diagnostic previews must not invoke valueOf, toString or proxy traps.
    pub fn describe(vm: *Engine, v: V) Error!Name {
        const preview: Name = if (v.isObject()) blk: {
            const obj = Object.from(v);
            if (obj.data == .function) break :blk try text.fromUtf8(vm.temp(), obj.data.function.code.source);
            break :blk if (obj.data == .array) "[object Array]" else "#<Object>";
        } else if (v.tag() == .symbol) try ops.symbolString(vm, v) else try vm.string(v);
        if (preview.len <= 160) return preview;
        var head: usize = 80;
        var tail: usize = preview.len - 64;
        while (preview[head] & 0xc0 == 0x80) head -= 1;
        while (preview[tail] & 0xc0 == 0x80) tail += 1;
        return std.mem.concat(vm.temp(), u8, &.{ preview[0..head], "...<omitted>...", preview[tail..] });
    }

    pub fn typeError(vm: *Engine, message: Name) Error {
        return vm.fail(.type_error, message);
    }

    pub fn rangeError(vm: *Engine, message: Name) Error {
        return vm.fail(.range_error, message);
    }

    pub fn referenceError(vm: *Engine, message: Name) Error {
        return vm.fail(.reference_error, message);
    }

    fn resetSyntax(vm: *Engine) void {
        vm.syntax.reset(if (vm.heap.budget) |b| b.retained(256 * 1024) else 256 * 1024);
    }

    /// Start a compilation that pays for its work.
    pub fn freshDiagnostic(vm: *Engine) void {
        vm.diagnostic = .{ .meter = vm.meter() };
    }

    /// Some syntax diagnostics include text allocated by the parser. Keep
    /// the diagnostic valid after returning the failed compilation's arena.
    pub fn keepDiagnostic(vm: *Engine) Error!void {
        if (vm.diagnostic.exhausted) {
            vm.resetSyntax();
            return vm.rangeError(vm.diagnostic.message);
        }
        defer vm.resetSyntax();
        const msg = vm.diagnostic.message;
        vm.diagnostic_text.clearRetainingCapacity();
        vm.diagnostic_text.appendSlice(vm.a, msg) catch {
            vm.diagnostic.message = "Syntax error";
            return;
        };
        vm.diagnostic.message = vm.diagnostic_text.items;
    }

    /// Move the successfully compiled source unit into the collector. Nested
    /// function bodies and their inline caches share the same arena.
    pub fn adopt(vm: *Engine, arena: *std.heap.ArenaAllocator, code: *bc.Code, parent: ?*bc.Program) Error!void {
        defer vm.resetSyntax();
        const a = arena.allocator();
        const unit = try a.create(bc.Program);
        unit.* = .{ .arena = undefined, .parent = parent };
        unit.script.source = code.source;
        unit.script.url = try text.fromUtf8(a, vm.diagnostic.source_url);
        unit.script.dynamic = text.eq(code.filename, "<Function>") and code.kind == .script and !code.eval_mode;
        if (code.eval_mode or unit.script.dynamic) {
            // Format in scratch space. Growing a writer in the program
            // arena can retain several intermediate buffers per function.
            const origin = try a.dupe(u8, try @import("error_stack.zig").evalOrigin(vm, vm.temp()));
            unit.script.origin = origin;
            if (vm.frame) |creator| {
                const base = creator.code.importBase();
                // The origin usually contains the referrer verbatim. A
                // sourceURL or nested eval can give them different names.
                unit.script.referrer = if (code.eval_mode and text.eq(base, code.filename))
                    code.filename
                else if (std.mem.find(u8, origin, base)) |at|
                    origin[at..][0..base.len]
                else
                    try a.dupe(u8, base);
            }
        }
        unit.attach(code);
        try vm.programs.append(vm.a, code);
        unit.arena = arena.*;
        arena.* = .init(vm.a);
        unit.account(vm);
        if (vm.options.dump_bytecode) {
            try vm.materializeAll(code);
            code.dump();
        }
    }

    /// Compile the body of a function that is about to run. The syntax was
    /// checked in full when the program was compiled.
    pub fn materialize(vm: *Engine, code: *bc.Code) error{OutOfMemory}!void {
        const unit = code.owner.?;
        defer unit.account(vm);
        defer vm.resetSyntax();
        var diag: lex.Diagnostic = .{};
        var dialect = vm.options.dialect;
        dialect.lazy = true;
        compiler.materialize(vm.syntax.allocator(), unit.arena.allocator(), code, &diag, dialect) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => std.debug.panic("deferred function {s}: {s}", .{ code.name, diag.message }),
        };
        unit.attach(code);
        // The syntax check of the entire program had this cost once already.
        if (vm.metered()) vm.unpaid_work +|= 16 * code.source.len;
        vm.stats.functions_materialized += 1;
    }

    /// Snapshots and bytecode listings cover functions that never ran.
    pub fn materializeAll(vm: *Engine, code: *bc.Code) error{OutOfMemory}!void {
        if (code.deferred() != null) try vm.materialize(code);
        for (code.children) |child| try vm.materializeAll(child);
    }

    fn freeProgram(vm: *Engine, code: *bc.Code) void {
        if (vm.background) |b| b.cancel(code.owner.?);
        vm.characters.clear();
        if (vm.search_hint) |hint| hint.clear();
        for (&vm.text_regions) |*region| region.key = null;
        const unit = code.owner.?;
        code.release(vm.a);
        vm.stats.programs_freed += 1;
        vm.stats.program_bytes -= unit.accounted_size;
        unit.references.deinit(vm.heap.programAllocator());
        unit.arena.deinit();
    }

    /// A compiled script remains usable until releaseCode or engine teardown.
    /// eval releases its host reference automatically. Module records remain
    /// registered in the realm for subsequent imports.
    pub fn compile(vm: *Engine, src: Name, filename: Name) Error!*bc.Code {
        var arena = vm.programArena();
        defer arena.deinit();
        const source = arena.allocator().dupe(u8, src) catch |err| return vm.allocationError(err);
        return vm.compileIn(&arena, source, filename);
    }

    /// Storage for a program, used to read a source file that compileIn()
    /// keeps without another copy.
    pub fn programArena(vm: *Engine) std.heap.ArenaAllocator {
        return .init(vm.heap.programAllocator());
    }

    const max_dynamic_estimate = 16 * 1024;

    fn estimateCode(code: *const bc.Code, size: *usize) bool {
        // Allow for positions, names, register metadata and alignment.
        // Short functions without auxiliary tables often fit with
        // their wrapper in a single 2 KiB arena block.
        const overhead: usize = if (code.extra_tables != null or code.source.len > 192) 160 else 104;
        size.* += @sizeOf(bc.Code) + overhead + code.insts.len * @sizeOf(bc.Inst) + code.constants.len * @sizeOf(V);
        if (size.* > max_dynamic_estimate) return false;
        for (code.children) |child| if (!estimateCode(child, size)) return false;
        return true;
    }

    /// For streams of similarly sized programs, the previous compilation
    /// predicts a useful first arena block. The hint changes capacity only.
    /// Source, bindings, code and diagnostics remain private to this unit.
    pub fn dynamicSource(vm: *Engine, a: Allocator, src: Name, eval_mode: bool) Error!Name {
        if (src.len == 0 or src.len > 4096 or vm.heap.budget != null) return a.dupe(u8, src);
        const previous = vm.programs.getLastOrNull() orelse return a.dupe(u8, src);
        const unit = previous.owner orelse return a.dupe(u8, src);
        const delta = @max(src.len, previous.source.len) - @min(src.len, previous.source.len);
        if (previous.eval_mode != eval_mode or (!eval_mode and unit.dynamic_params_end == null) or
            delta > @max(24, src.len / 4)) return a.dupe(u8, src);

        // The fixed overhead includes a short source name. Allow for
        // long referrers retained by Function and eval.
        const origin = if (unit.script.origin) |name| name.len else 0;
        var estimate = @sizeOf(bc.Program) + src.len + (origin -| 48);
        if (!estimateCode(previous, &estimate)) return a.dupe(u8, src);
        // Arena growth adds about half the first request plus a header.
        // Leave room for both inside a power-of-two allocation. Shrinking
        // the last allocation returns the spare bytes to this same arena.
        const bucket = std.math.ceilPowerOfTwoAssert(usize, @max(estimate, 2048));
        const first = (bucket / 3) * 2 - 48;
        const bytes = try a.alloc(u8, @max(src.len, first));
        @memcpy(bytes[0..src.len], src);
        if (bytes.len > src.len) _ = a.resize(bytes, src.len);
        return bytes[0..src.len];
    }

    /// Compile a source allocated from programArena(). The program takes over
    /// the arena's memory if this succeeds. The caller still calls deinit().
    pub fn compileIn(vm: *Engine, arena: *std.heap.ArenaAllocator, source: Name, filename: Name) Error!*bc.Code {
        return vm.compileScript(arena, source, filename) catch |err| vm.allocationError(err);
    }

    fn compileScript(vm: *Engine, arena: *std.heap.ArenaAllocator, source: Name, filename: Name) Error!*bc.Code {
        const a = arena.allocator();
        vm.filename = vm.filenames.getKey(filename) orelse blk: {
            const path = try vm.storage.allocator().dupe(u8, filename);
            try vm.filenames.putNoClobber(vm.storage.allocator(), path, {});
            break :blk path;
        };
        vm.freshDiagnostic();
        const code = compiler.compileIn(vm.syntax.allocator(), a, source, vm.filename, &vm.diagnostic, vm.options.strict, vm.options.dialect) catch |err| {
            try vm.keepDiagnostic();
            return err;
        };
        try vm.adopt(arena, code, null);
        return code;
    }

    /// Drop the host's ownership. Never use the raw code pointer afterwards.
    /// Live closures, values and executing frames continue to trace the unit.
    pub fn releaseCode(_: *Engine, code: *bc.Code) void {
        if (code.kind != .module) code.owner.?.pinned = false;
    }

    /// Host-provided source-phase modules have identity but no executable body.
    pub fn moduleSourceConstructor(vm: *Engine) Error!V {
        return @import("modules.zig").sourceConstructor(vm) catch |err| vm.allocationError(err);
    }
    pub fn registerModuleSource(vm: *Engine, name: Name, class_name: Name) Error!V {
        return @import("modules.zig").registerSource(vm, name, class_name) catch |err| vm.allocationError(err);
    }

    /// Register a binary module for both evaluation and source phase imports.
    pub fn registerWasmModule(vm: *Engine, bytes: Name, filename: Name) Error!V {
        const path = try std.fs.path.resolveAlloc(vm.temp(), &.{filename});
        const m = @import("wasm/modules.zig").compile(vm, bytes, path) catch |err| return vm.allocationError(err);
        return m.source_cell.ptr(@import("value.zig").Cell).value;
    }

    pub fn compileModule(vm: *Engine, src: Name, filename: Name) Error!*bc.Code {
        return @import("modules.zig").compile(vm, src, filename) catch |err| vm.allocationError(err);
    }

    pub fn linkModule(vm: *Engine, code: *bc.Code) Error!void {
        if (code.kind != .module) return vm.typeError("Expected a module");
        @import("modules.zig").link(vm, code.module.?) catch |err| return vm.allocationError(err);
    }

    pub fn evalModule(vm: *Engine, src: Name, filename: Name) Error!V {
        if (vm.frame == null) {
            vm.renewFuel();
            vm.exception = V.undef;
            vm.last_result = V.undef;
            try vm.safepoint();
        }
        return vm.run(try vm.compileModule(src, filename));
    }

    /// Evaluate a script in the active realm from a JavaScript string.
    pub fn evalScript(vm: *Engine, source: V, filename: Name) Error!V {
        const input = try text.wtf8(vm.temp(), try vm.string(source));
        const code = vm.compile(input, filename) catch |err| {
            if (err == error.SyntaxError) return vm.fail(.syntax_error, vm.diagnostic.message);
            return err;
        };
        defer vm.releaseCode(code);
        return vm.run(code);
    }

    pub fn eval(vm: *Engine, src: Name, filename: Name) Error!V {
        if (vm.frame == null) {
            vm.renewFuel();
            vm.exception = V.undef;
            vm.last_result = V.undef;
            if (vm.heap.pressure()) try vm.safepoint();
        }
        const code = try vm.compile(src, filename);
        defer vm.releaseCode(code);
        if (vm.frame == null) try vm.safepoint();
        return vm.run(code);
    }

    pub fn run(vm: *Engine, code: *bc.Code) Error!V {
        return vm.runScript(code) catch |err| vm.allocationError(err);
    }

    fn runScript(vm: *Engine, code: *bc.Code) Error!V {
        if (code.kind == .module) return @import("modules.zig").run(vm, code.module.?);
        try execution.validateGlobalDeclarations(vm, code);
        const result = try execution.runCode(vm, code, V.undef, vm.realm.global, &.{}, V.undef);
        vm.last_result = result;
        if (vm.frame == null) {
            // A callback can run another script and replace last_result.
            var roots = NativeRoots{ .values = &.{result} };
            roots.link(vm);
            defer roots.unlink(vm);
            try vm.drainJobs();
            vm.last_result = result;
        }
        return result;
    }

    /// Keep an object returned by eval alive across subsequent evaluations.
    pub fn retain(vm: *Engine, value: V) Error!void {
        try vm.retained.append(vm.a, value);
    }

    /// Remove one matching retention. Missing values have no effect.
    pub fn release(vm: *Engine, value: V) void {
        const items = vm.retained.items;
        if (items.len == 0) return;
        if (items[items.len - 1].is(value)) {
            _ = vm.retained.pop();
            return;
        }
        // After swapRemove the next value retained in insertion order
        // usually still occupies the next slot. Treat this as a hint only.
        const next = vm.retained_next;
        const i = if (next < items.len and items[next].is(value))
            next
        else
            std.mem.findScalar(u64, @ptrCast(items), value.bits) orelse return;
        vm.retained_next = i + 1;
        _ = vm.retained.swapRemove(i);
    }

    pub fn clearKeptObjects(vm: *Engine) void {
        vm.kept_alive.clearRetainingCapacity();
    }

    /// A reason may itself be undefined. As with other returned values,
    /// retain it if it will outlive the next collection.
    pub fn takeUnhandledRejection(vm: *Engine) ?V {
        var it = vm.unhandled.keyIterator();
        const promise = (it.next() orelse return null).*;
        _ = vm.unhandled.remove(promise);
        return Object.from(promise).data.promise.result;
    }

    pub fn drainJobs(vm: *Engine) Error!void {
        builtins.drainJobs(vm) catch |err| return vm.allocationError(err);
        if (vm.frame != null or vm.draining_jobs or vm.defer_finalizers or vm.running_finalizer) return;
        // An embedder without a host event loop still gets a microtask
        // checkpoint before and after each registry cleanup.
        while (vm.finalizers.items.len != 0) {
            try vm.runFinalizer();
            builtins.drainJobs(vm) catch |err| return vm.allocationError(err);
        }
    }

    fn scheduleFinalizer(vm: *Engine) void {
        if (vm.finalizers.items.len == 0) {
            vm.finalizer_deadline = null;
        } else if (vm.defer_finalizers and vm.finalizer_deadline == null) {
            vm.finalizer_deadline = std.Io.Clock.awake.now(vm.clockIo()).nanoseconds;
        }
    }

    pub fn runFinalizer(vm: *Engine) Error!void {
        if (vm.running_finalizer) return;
        const registry = vm.finalizers.getLastOrNull() orelse return;
        // Only the active registry gets a strong handle. Leave its weak
        // entry in place until the callback succeeds. A nested collection
        // cannot post it twice, and a throw leaves the remaining cells
        // eligible for a later task.
        var roots = NativeRoots{ .values = &.{registry} };
        roots.link(vm);
        defer roots.unlink(vm);
        vm.finalizer_deadline = null;
        defer vm.scheduleFinalizer();
        vm.running_finalizer = true;
        defer vm.running_finalizer = false;
        try vm.tick();
        try @import("weak.zig").cleanup(vm, registry);
        // The callback may have collected, added another registry or
        // disposed of its realm, so the original index is no longer valid.
        var i = vm.finalizers.items.len;
        while (i != 0) {
            i -= 1;
            if (vm.finalizers.items[i].is(registry)) {
                _ = vm.finalizers.swapRemove(i);
                Object.from(registry).data.registry.queued = false;
                break;
            }
        }
    }

    pub fn cancelFinalizers(vm: *Engine, realm: *Realm) void {
        var keep: usize = 0;
        for (vm.finalizers.items) |registry| {
            if (Object.from(registry).realm == realm) {
                @import("weak.zig").discardCleared(registry);
            } else {
                vm.finalizers.items[keep] = registry;
                keep += 1;
            }
        }
        vm.finalizers.items.len = keep;
        vm.scheduleFinalizer();
    }

    pub fn collect(vm: *Engine) Error!void {
        try vm.requestCollection(false);
    }

    /// Explicit minor collections keep a nursery survivor for a second
    /// pass. A pending full request always wins if callbacks nest.
    pub fn requestCollection(vm: *Engine, minor: bool) Error!void {
        vm.minor_requested = minor and (!vm.gc_requested or vm.minor_requested);
        vm.gc_requested = true;
        // Native calls can hold transient values outside the register stack.
        // Honor a request made there as soon as those values are rooted.
        if (vm.gc_block == 0) try vm.completeCollection();
    }

    pub fn completeCollection(vm: *Engine) Error!void {
        std.debug.assert(vm.gc_requested and vm.gc_block == 0);
        try vm.markAndSweep(null, 0, vm.minor_requested);
    }

    fn due(vm: *const Engine) bool {
        return vm.gc_requested or vm.heap.live >= vm.heap.threshold or vm.heap.external_since_gc >= vm.heap.byte_threshold or vm.heap.pressure();
    }

    /// Keep the embedding call's temporary arena alive across collection.
    /// Only a validated stack at a known instruction boundary can do this.
    pub fn wasmSafepoint(vm: *Engine, runner: *@import("wasm/run.zig"), head: u32) Error!void {
        if (!vm.due() or !runner.precise or vm.gc_block != 2 or vm.wasm_run != runner or runner.parent != null) return;
        try vm.markAndSweep(runner, head, vm.minor_requested);
        vm.stats.wasm_collections += 1;
    }
    fn markAndSweep(vm: *Engine, active: ?*@import("wasm/run.zig"), head: u32, minor: bool) Error!void {
        vm.characters.clear();
        if (vm.search_hint) |hint| hint.clear();
        for (&vm.text_regions) |*region| region.key = null;
        const age_survivors = vm.minor_requested;
        const explicit = vm.gc_requested;
        vm.gc_requested = false;
        vm.minor_requested = false;
        var timer = @import("profile.zig").Collections.Timer.init(vm, minor);
        const heap = &vm.heap;
        vm.regexp_subject.string = null;
        errdefer {
            heap.abortMark(vm.realm.remembered);
            for (vm.programs.items) |program| {
                const unit = program.owner.?;
                unit.marked = false;
                unit.gray_next = null;
            }
        }
        try heap.beginCollection(vm.realm.remembered, minor, age_survivors);
        // Code can retain literals and templates via an old closure.
        // Reclaim code units only when tracing the entire object graph.
        for (vm.programs.items) |program| if (minor or program.owner.?.pinned or program.owner.?.coverage_pending) heap.markProgram(program.owner);
        if (explicit or !vm.index_keys_used) vm.index_keys = V.undef;
        vm.index_keys_used = false;
        try heap.mark(vm.index_keys);
        try heap.mark(vm.continuation_data);
        try heap.mark(vm.exception);
        try heap.mark(vm.stack_targets);
        try heap.mark(vm.last_result);
        try heap.markAll(&vm.symbols);
        try heap.markAll(vm.async_hooks.enabled.items);
        try heap.markAll(vm.retained.items);
        if (vm.trace_timers) |trace| try trace(vm);
        var native = vm.native_roots;
        while (native) |roots| : (native = roots.parent) {
            try heap.markAll(roots.values);
            try heap.markAll(roots.args);
        }
        var kept = vm.kept_alive.keyIterator();
        while (kept.next()) |value| try heap.mark(value.*);
        var realm: ?*Realm = vm.realms;
        while (realm) |r| : (realm = r.next) {
            try heap.mark(r.global);
            try heap.mark(r.detached_bindings);
            try heap.mark(r.wasm_js_tag);
            try heap.mark(r.eval_fn);
            try heap.mark(r.thrower);
            try heap.mark(r.intl_fallback);
            try heap.mark(r.module_source_constructor);
            try heap.markAll(&r.intl_legacy);
            try r.intl_cache.trace(heap);
            try r.json_cache.trace(heap);
            try heap.mark(r.regexp_ctor);
            try heap.mark(r.last_match.input);
            try heap.mark(r.last_match.subject);
            try heap.mark(r.array_ctor);
            try heap.mark(r.array_values);
            try heap.mark(r.console.string);
            try heap.mark(r.console.parse_int);
            try heap.mark(r.console.parse_float);
            try heap.mark(r.promise_ctor);
            try heap.mark(r.extras);
            try heap.mark(r.profiler.listener);
            try heap.mark(r.error_ctor);
            try heap.markAll(&r.stack_accessors);
            try heap.markAll(&r.prototypes);
            try heap.markAll(&r.typed_protos);
            try heap.markAll(&r.typed_ctors);
            var modules = r.modules.valueIterator();
            while (modules.next()) |entry| try entry.*.mark(heap);
            var vars = r.lexical.valueIterator();
            while (vars.next()) |v| try heap.mark(v.value);
        }
        var symbols = vm.symbol_registry.valueIterator();
        while (symbols.next()) |s| try heap.mark(s.*);
        for (vm.waiters.items) |w| try heap.markAll(&.{ w.buffer, w.promise });
        var pending_rejections = vm.unhandled.keyIterator();
        while (pending_rejections.next()) |promise| try heap.mark(promise.*);
        var pending_jobs = vm.jobs.iterator();
        while (pending_jobs.next()) |job| {
            try heap.mark(job.context);
            try heap.mark(job.callback);
            try heap.mark(job.argument);
            try heap.mark(job.result);
        }
        var frame = vm.frame;
        while (frame) |f| : (frame = f.parent) try f.mark(heap);
        var tail = vm.tail_roots;
        while (tail) |node| : (tail = node.next) try node.frame.mark(heap);
        if (active) |runner| try runner.mark(heap, head);
        if (timer) |*t| t.finish("roots_ns");
        try heap.finishMark(&vm.finalizers);
        vm.scheduleFinalizer();
        if (timer) |*t| t.finish("trace_ns");
        heap.reclaim();
        if (!minor) vm.regexp_cache.dropIdle();
        // An explicit full collection also asks for memory back now.
        if (explicit and !minor) vm.releaseIdleMemory();
        var i: usize = 0;
        while (i < vm.programs.items.len) {
            const unit = vm.programs.items[i].owner.?;
            if (unit.marked) {
                unit.marked = false;
                i += 1;
            } else vm.freeProgram(vm.programs.swapRemove(i));
        }
        if (heap.budget) |b| b.schedule();
        if (timer) |*t| t.complete(vm);
    }

    pub inline fn needsCollection(vm: *const Engine) bool {
        return vm.gc_block == 0 and vm.due();
    }

    pub inline fn needsSafepoint(vm: *const Engine) bool {
        return vm.gc_block == 0 and (vm.scratch_used or vm.due());
    }

    pub fn safepoint(vm: *Engine) Error!void {
        if (vm.gc_block != 0) return;
        if (vm.realm.profiler.recording) |rec| if (vm.frame != null) try rec.poll(vm);
        if (vm.due()) try vm.markAndSweep(null, 0, if (vm.gc_requested) vm.minor_requested else !vm.heap.pressure() and vm.heap.canCollectYoung());
        if (vm.scratch_used) {
            _ = vm.scratch.reset(.{ .retain_with_limit = if (vm.heap.budget) |b| b.retained(64 * 1024) else 64 * 1024 });
            vm.scratch_used = false;
        }
    }

    pub fn interrupted(vm: *const Engine) bool {
        if (vm.options.interrupt) |flag| if (flag.load(.acquire)) return true;
        if (vm.options.parent_interrupt) |flag| if (flag.load(.acquire)) return true;
        return false;
    }

    /// Long native operations need a variant that stops when this is set.
    pub inline fn metered(vm: *const Engine) bool {
        return vm.options.fuel != 0 or vm.options.interrupt != null;
    }

    // Skipping a known intrinsic getter or conversion also skips the
    // embedding's ordinary call, fuel and interrupt checks.
    pub inline fn canSkipBuiltin(vm: *const Engine) bool {
        return vm.options.fuel == 0 and vm.options.interrupt == null and !vm.options.profile and
            vm.realm.profiler.recording == null and !vm.callLimitReached();
    }

    /// Whether n more calls fit on the native stack. Calls on the managed
    /// stack do not count towards this limit.
    pub inline fn nativeRoom(vm: *const Engine, n: usize) bool {
        return vm.call_depth - vm.managed_depth + n <= native_call_limit;
    }

    pub inline fn callLimitReached(vm: *const Engine) bool {
        return vm.call_depth >= vm.options.max_call_depth or !vm.nativeRoom(1);
    }

    pub fn tick(vm: *Engine) error{ExecutionLimit}!void {
        if (vm.interrupted()) return error.ExecutionLimit;
        if (vm.options.fuel == 0) return;
        var units = vm.unpaid_work;
        if (vm.heap.budget) |b| units +|= b.unpaid;
        if (units >= limits.work_per_fuel) return vm.settle(1);
        if (vm.fuel == 0) return vm.spend(1);
        vm.fuel -= 1;
    }

    fn settle(vm: *Engine, extra: u64) error{ExecutionLimit}!void {
        var units = vm.unpaid_work;
        if (vm.heap.budget) |b| {
            units +|= b.unpaid;
            b.unpaid = 0;
        }
        vm.unpaid_work = units % limits.work_per_fuel;
        return vm.spend(units / limits.work_per_fuel +| extra);
    }

    fn spend(vm: *Engine, n: u64) error{ExecutionLimit}!void {
        if (vm.fuel < n) if (vm.options.group) |g| {
            if (g.fuel != null) vm.fuel += g.takeFuel(@max(n - vm.fuel, limits.Group.fuel_batch));
        };
        if (vm.fuel < n) {
            vm.fuel = 0;
            return error.ExecutionLimit;
        }
        vm.fuel -= n;
    }

    /// Charge a native operation for work in proportion to its input. Call
    /// this at least every few milliseconds, before or after the work.
    pub fn work(vm: *Engine, units: usize) error{ExecutionLimit}!void {
        if (vm.interrupted()) return error.ExecutionLimit;
        if (vm.options.fuel == 0) return;
        vm.unpaid_work +|= units;
        const storage = if (vm.heap.budget) |b| b.unpaid else 0;
        if (vm.unpaid_work +| storage >= limits.work_per_fuel) return vm.settle(0);
    }

    fn chargeMeter(ptr: *anyopaque, units: usize) error{ExecutionLimit}!void {
        const vm: *Engine = @ptrCast(@alignCast(ptr));
        return vm.work(units);
    }

    /// Only valid while the engine stays at its present address.
    pub fn meter(vm: *Engine) ?limits.Meter {
        return if (vm.metered()) .{ .engine = vm, .charge = chargeMeter } else null;
    }

    /// Fuel left for this engine, including what its workers could use.
    pub fn fuelLeft(vm: *const Engine) u64 {
        const g = vm.options.group orelse return vm.fuel;
        return vm.fuel +| if (g.fuel) |left| left.load(.monotonic) else 0;
    }

    /// A top-level eval gets a new allowance, unless workers share it.
    pub fn renewFuel(vm: *Engine) void {
        if (vm.options.group == null) {
            vm.fuel = vm.options.fuel;
        } else if (vm.own_group) |g| {
            // Workers may be spending the rest at this moment.
            vm.fuel = 0;
            if (g.fuel) |*left| left.store(vm.options.fuel, .monotonic);
        }
    }

    /// Workers spend what is left of this engine's allowance. Called when
    /// the first one starts.
    pub fn shareLimits(vm: *Engine) Error!?*limits.Group {
        const o = &vm.options;
        if (o.group != null or (o.fuel == 0 and vm.heap.budget == null and o.max_workers == 0)) return o.group;
        const g = try vm.a.create(limits.Group);
        g.* = .{
            .fuel = if (o.fuel == 0) null else .init(vm.fuel),
            .memory = if (vm.heap.budget == null) null else .init(0),
            .workers = if (o.max_workers == 0) null else .init(o.max_workers),
            .total_fuel = o.fuel,
            .total_memory = o.max_heap_bytes,
        };
        vm.fuel = 0;
        if (vm.heap.budget) |b| {
            b.join(g);
            b.schedule();
        }
        vm.own_group = g;
        o.group = g;
        return g;
    }

    pub fn errorStack(vm: *Engine) V {
        return @import("error_stack.zig").stack(vm.exception);
    }

    pub fn valueText(vm: *Engine, a: Allocator, value: V) Error![]u8 {
        vm.gc_block += 1;
        defer vm.gc_block -= 1;
        const s = if (value.tag() == .symbol) try ops.symbolString(vm, value) else try vm.string(value);
        return a.dupe(u8, try text.utf8(vm.temp(), s));
    }
};
