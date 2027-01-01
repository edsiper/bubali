const std = @import("std");
const bubali = @import("bubali");
const Io = std.Io;
const usage =
    \\Usage: bubali [options] [file.js | -] ... [-- arguments...]
    \\       bubali [options] -e 'code'
    \\
    \\Scripts share a realm. With no script, read stdin or open an interactive terminal.
    \\  -i, --interactive     Start a REPL after running any scripts
    \\  -e, --eval CODE       Run a script
    \\  -p, --print CODE      Run a script and print its completion value
    \\  --jit=MODE            auto (default), off, baseline, optimized
    \\  --no-jit              Run in the bytecode interpreter
    \\  --jit-threshold=N     Optimize after N calls or loop backedges
    \\  --baseline-first      Start all scripts in the baseline JIT in auto mode
    \\  --trace-jit           Log compilation and tier transitions to stderr
    \\  --profile             Show per-function times and runtime helper counts
    \\  --jit-background      Compile optimized code on helper threads (Linux)
    \\  --jit-stats           Print native code and GC statistics to stderr
    \\  --dump-bytecode       Print compiled instructions to stderr
    \\  --module              Treat the next input as a module (automatic for .mjs)
    \\  --d8                  Use d8-compatible shell and language behavior
    \\  --allow-natives-syntax  Accept supported d8 diagnostic intrinsics
    \\  --js-immutable-arraybuffer  Enable immutable ArrayBuffer methods in --d8 mode
    \\  --js-source-phase-imports  Enable the source module prototype chain in --d8 mode
    \\  --js-defer-import-eval  Accept deferred imports (enabled by default)
    \\  --expose-async-hooks    Enable d8 promise observers
    \\  --expose-fast-api       Enable d8.test.FastCAPI and LeafInterfaceType
    \\  --turbo-fast-api-calls  Specialize FastCAPI calls in optimized code
    \\  --wasm-test-streaming   Enable d8 streaming compilation from byte sources
    \\  --enable-experimental-regexp-engine  Enable linear RegExp flag l
    \\  --experimental-regexp-engine-capture-group-opt  Allow l lookaround captures
    \\  --allow-write         Expose writeFile() to trusted scripts
    \\  --expose-gc           Make gc() available to scripts
    \\  --ignore-unhandled-promises  Suppress the final rejection report
    \\  --no-async-stack-traces  Omit asynchronous callers from error stacks
    \\  --experimental-stack-trace-frames  Include host callbacks in d8 stacks
    \\  --builtins-in-stack-traces  Include additional built-in frames
    \\  --[no-]efficiency-mode       Override priority-based tiering
    \\  --[no-]battery-saver-mode    Override the battery-saving tier policy
    \\  --locale=TAG          Default locale (from LC_ALL, LC_MESSAGES or LANG)
    \\  --icu-datetime-compat-lang=LANG  Use ASCII spaces in dates (* for all, empty for none)
    \\  --harmony-intl-best-fit-matcher   Enable CLDR distance matching in --d8 mode
    \\  --use-icu4x-normalizer  Replace unpaired surrogates during normalization
    \\  --strict              Enable strict mode
    \\  --no-lazy             Compile every function when its script is loaded
    \\  --check               Parse and compile without running
    \\  --gc-stats            Report minor and major collection times to stderr
    \\  --gc-interval=N       Request collection every N heap allocations (0 is adaptive)
    \\  --max-heap-bytes=N    Limit live heap storage in bytes (0 is unlimited)
    \\  --fuel=N              Limit calls, loop backedges and native work (0 is unlimited)
    \\  --max-workers=N       Limit workers started in total (0 is unlimited)
    \\  --snapshot-in=FILE    Restore a saved realm before running scripts
    \\  --snapshot-out=FILE   Save an idle realm after running scripts
    \\  --snapshot-key-file=FILE  Use a separate 32-byte key for snapshots
    \\  -h, --help            Show this message
    \\
;

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn invalid(arg: []const u8) u8 {
    std.debug.print("bubali: invalid or incomplete argument '{s}'\n{s}", .{ arg, usage });
    return 2;
}

fn report(vm: *bubali.Engine, shell: *bubali.Shell, a: std.mem.Allocator, err: bubali.Error) u8 {
    if (shell.exit_code) |code| return code;
    const loc = vm.diagnostic.loc;
    const message = if (err == error.Exception) vm.valueText(a, if (vm.errorStack().isString()) vm.errorStack() else vm.exception) catch "Uncaught exception" else @errorName(err);
    std.debug.print("{s}:{d}:{d}: {s}\n", .{ vm.filename, loc.line, loc.column, message });
    return 1;
}

const Input = struct {
    filename: []const u8,
    source: ?[]const u8 = null,
    print: bool = false,
    module: bool = false,
};

fn saveFile(io: Io, path: []const u8, shell: *bubali.Shell, vm: *bubali.Engine) !void {
    const image = try shell.saveSnapshot(vm, vm.a);
    defer vm.a.free(image);
    const P = Io.File.Permissions;
    var file = try Io.Dir.cwd().createFileAtomic(io, path, .{
        .permissions = if (@hasDecl(P, "fromMode")) P.fromMode(0o600) else .default_file,
        .replace = true,
    });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, image);
    try file.replace(io);
}

fn loadFile(a: std.mem.Allocator, io: Io, path: []const u8, shell: *bubali.Shell, options: bubali.Options) !bubali.Engine {
    const image = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(bubali.snapshot_max_bytes + 1));
    defer a.free(image);
    return shell.loadSnapshot(a, options, image);
}

fn snapshotError(path: []const u8, err: anyerror) u8 {
    std.debug.print("bubali: {s}: {t}\n", .{ path, err });
    return 1;
}

pub fn main(init: std.process.Init) !u8 {
    var stdin_buffer: [8192]u8 = undefined;
    var stdin_reader = Io.File.stdin().readerStreaming(init.io, &stdin_buffer);
    var shell = bubali.Shell{ .started = Io.Clock.awake.now(init.io), .file_dir = Io.Dir.cwd(), .input = &stdin_reader.interface };
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var outbuf: [8192]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(init.io, &outbuf);
    var errbuf: [2048]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(init.io, &errbuf);
    defer stderr.interface.flush() catch {};
    const out = &stdout.interface;
    defer out.flush() catch {};
    var options = bubali.Options{ .output = out, .error_output = &stderr.interface, .track_rejections = true, .io = init.io, .module_dir = Io.Dir.cwd(), .time_zone = init.environ_map.get("TZ") };
    for ([_][]const u8{ "LC_ALL", "LC_MESSAGES", "LANG" }) |key| if (init.environ_map.get(key)) |raw| {
        if (raw.len != 0) {
            options.locale = try bubali.systemLocale(arena, raw);
            break;
        }
    };
    var inputs: std.ArrayList(Input) = .empty;
    var arg_start = args.len;
    var stats = false;
    var check = false;
    var interactive = false;
    var module = false;
    var snapshot_in: ?[]const u8 = null;
    var snapshot_out: ?[]const u8 = null;
    var snapshot_key: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "-h") or eq(arg, "--help")) {
            try out.writeAll(usage);
            return 0;
        } else if (eq(arg, "-i") or eq(arg, "--interactive")) {
            interactive = true;
        } else if (eq(arg, "--version")) {
            try out.print("Bubali 0.0.1 ({s})\n", .{if (bubali.jit_supported) (if (@import("builtin").cpu.arch == .aarch64) "AArch64 JIT" else "x86-64 JIT") else "interpreter"});
            return 0;
        } else if (eq(arg, "-e") or eq(arg, "--eval") or eq(arg, "-p") or eq(arg, "--print")) {
            if (i + 1 == args.len) return invalid(arg);
            i += 1;
            try inputs.append(arena, .{ .filename = "<eval>", .source = args[i], .module = module, .print = eq(arg, "-p") or eq(arg, "--print") });
            module = false;
        } else if (eq(arg, "--")) {
            arg_start = i + 1;
            break;
        } else if (eq(arg, "--d8")) {
            options.dialect.d8 = true;
        } else if (eq(arg, "--harmony-shadow-realm")) {
            // ShadowRealm is already available in the default realm.
        } else if (eq(arg, "--js-immutable-arraybuffer")) {
            options.dialect.immutable_arraybuffer = true;
        } else if (eq(arg, "--js-source-phase-imports")) {
            options.dialect.source_phase_imports = true;
        } else if (eq(arg, "--js-defer-import-eval")) {
            // The deferred import grammar and host hooks are always on.
        } else if (eq(arg, "--allow-natives-syntax")) {
            options.dialect.native_syntax = true;
        } else if (eq(arg, "--expose-fast-api") or eq(arg, "--no-expose-fast-api")) {
            options.expose_fast_api = eq(arg, "--expose-fast-api");
        } else if (eq(arg, "--turbo-fast-api-calls") or eq(arg, "--no-turbo-fast-api-calls")) {
            options.turbo_fast_api_calls = eq(arg, "--turbo-fast-api-calls");
        } else if (eq(arg, "--no-turbolev")) {
            // The Zig optimizer has a single bytecode front end.
        } else if (eq(arg, "--expose-async-hooks") or eq(arg, "--no-expose-async-hooks")) {
            options.expose_async_hooks = eq(arg, "--expose-async-hooks");
        } else if (eq(arg, "--wasm-test-streaming") or eq(arg, "--no-wasm-test-streaming")) {
            options.wasm_test_streaming = eq(arg, "--wasm-test-streaming");
        } else if (eq(arg, "--enable-experimental-regexp-engine")) {
            options.dialect.linear_regexp = true;
        } else if (eq(arg, "--experimental-regexp-engine-capture-group-opt")) {
            options.dialect.linear_captures = true;
        } else if (eq(arg, "--efficiency-mode") or eq(arg, "--no-efficiency-mode")) {
            options.efficiency_mode = eq(arg, "--efficiency-mode");
        } else if (eq(arg, "--battery-saver-mode") or eq(arg, "--no-battery-saver-mode")) {
            options.battery_saver_mode = eq(arg, "--battery-saver-mode");
        } else if (eq(arg, "--experimental-stack-trace-frames") or eq(arg, "--no-experimental-stack-trace-frames")) {
            options.experimental_stack_trace_frames = eq(arg, "--experimental-stack-trace-frames");
        } else if (eq(arg, "--builtins-in-stack-traces") or eq(arg, "--no-builtins-in-stack-traces")) {
            options.builtins_in_stack_traces = eq(arg, "--builtins-in-stack-traces");
        } else if (eq(arg, "--async-stack-traces")) {
            options.async_stack_traces = true;
        } else if (eq(arg, "--no-async-stack-traces") or eq(arg, "--noasync-stack-traces")) {
            options.async_stack_traces = false;
        } else if (eq(arg, "--ignore-unhandled-promises")) {
            options.track_rejections = false;
        } else if (std.mem.startsWith(u8, arg, "--locale=") or std.mem.startsWith(u8, arg, "--icu-locale=")) {
            options.locale = try bubali.systemLocale(arena, arg[std.mem.findScalar(u8, arg, '=').? + 1 ..]);
        } else if (std.mem.startsWith(u8, arg, "--icu-datetime-compat-lang=")) {
            options.date_compat = std.mem.trim(u8, arg["--icu-datetime-compat-lang=".len..], "\"");
        } else if (eq(arg, "--harmony-intl-best-fit-matcher") or eq(arg, "--harmony_intl_best_fit_matcher")) {
            options.intl_best_fit = true;
        } else if (eq(arg, "--use-icu4x-normalizer")) {
            options.normalize_wellformed = true;
        } else if (eq(arg, "--no-jit")) {
            options.jit = .off;
        } else if (std.mem.startsWith(u8, arg, "--jit=")) {
            const mode = arg[6..];
            options.jit = if (eq(mode, "off")) .off else if (eq(mode, "auto")) .auto else if (eq(mode, "baseline")) .baseline else if (eq(mode, "optimized")) .optimized else return invalid(arg);
        } else if (eq(arg, "--jit-background")) {
            options.jit_background = .on;
        } else if (eq(arg, "--jit-background=check")) {
            options.jit_background = .check;
        } else if (eq(arg, "--baseline-first")) {
            options.baseline_first = true;
        } else if (std.mem.startsWith(u8, arg, "--jit-threshold=")) {
            options.threshold = std.fmt.parseInt(u32, arg[16..], 10) catch return invalid(arg);
            options.adaptive_osr = false;
        } else if (std.mem.startsWith(u8, arg, "--gc-interval=")) {
            options.gc_interval = std.fmt.parseInt(usize, arg[14..], 10) catch return invalid(arg);
        } else if (std.mem.startsWith(u8, arg, "--max-heap-bytes=")) {
            options.max_heap_bytes = std.fmt.parseInt(usize, arg["--max-heap-bytes=".len..], 10) catch return invalid(arg);
        } else if (std.mem.startsWith(u8, arg, "--snapshot-in=")) {
            snapshot_in = arg["--snapshot-in=".len..];
        } else if (std.mem.startsWith(u8, arg, "--snapshot-out=")) {
            snapshot_out = arg["--snapshot-out=".len..];
        } else if (std.mem.startsWith(u8, arg, "--snapshot-key-file=")) {
            snapshot_key = arg["--snapshot-key-file=".len..];
        } else if (std.mem.startsWith(u8, arg, "--max-workers=")) {
            options.max_workers = std.fmt.parseInt(u32, arg["--max-workers=".len..], 10) catch return invalid(arg);
        } else if (std.mem.startsWith(u8, arg, "--fuel=")) {
            options.fuel = std.fmt.parseInt(u64, arg[7..], 10) catch return invalid(arg);
        } else if (eq(arg, "--profile")) {
            options.profile = true;
            options.gc_stats = true;
        } else if (eq(arg, "--gc-stats")) {
            options.gc_stats = true;
        } else if (eq(arg, "--trace-jit")) {
            options.trace_jit = true;
        } else if (eq(arg, "--jit-stats")) {
            stats = true;
        } else if (eq(arg, "--dump-bytecode")) {
            options.dump_bytecode = true;
        } else if (eq(arg, "--module")) {
            module = true;
        } else if (eq(arg, "--allow-write")) {
            shell.allow_write = true;
        } else if (eq(arg, "--expose-gc")) {
            shell.expose_gc = true;
        } else if (eq(arg, "--no-lazy")) {
            options.dialect.lazy = false;
        } else if (eq(arg, "--strict")) {
            options.strict = true;
        } else if (eq(arg, "--check")) {
            check = true;
        } else if (arg.len > 1 and arg[0] == '-') {
            return invalid(arg);
        } else {
            try inputs.append(arena, .{ .filename = arg, .module = module or std.mem.endsWith(u8, arg, ".mjs") });
            module = false;
        }
    }
    if (snapshot_in != null or snapshot_out != null) {
        const path = snapshot_key orelse {
            std.debug.print("bubali: --snapshot-key-file=FILE is required for snapshot files\n", .{});
            return 2;
        };
        if (path.len == 0) return invalid("--snapshot-key-file");
        if (snapshot_in) |input| if (input.len == 0) return invalid("--snapshot-in");
        if (snapshot_out) |output| {
            if (output.len == 0 or eq(try std.fs.path.resolveAlloc(arena, &.{output}), try std.fs.path.resolveAlloc(arena, &.{path})))
                return invalid("--snapshot-out");
        }
        const key = Io.Dir.cwd().readFileAlloc(init.io, path, arena, .limited(33)) catch |err| return snapshotError(path, err);
        if (key.len != 32) {
            std.debug.print("bubali: snapshot key must be exactly 32 bytes\n", .{});
            return 2;
        }
        options.snapshot_key = key[0..32].*;
    }
    const tty = Io.File.stdin().isTty(init.io) catch false;
    if (inputs.items.len == 0) {
        if (tty and !module and !check) interactive = true;
        if (!interactive or check or module) try inputs.append(arena, .{ .filename = "-", .module = module });
    } else if (module) return invalid("--module");
    options.inline_counters = stats or options.profile or options.trace_jit;
    var cache = @import("cli_allocator.zig").init();
    defer cache.deinit();
    const allocator = cache.allocator();
    var vm = if (snapshot_in) |path|
        loadFile(allocator, init.io, path, &shell, options) catch |err| return snapshotError(path, err)
    else
        bubali.Engine.init(allocator, options) catch |err| {
            std.debug.print("bubali: {t}\n", .{err});
            return 1;
        };
    vm.heap.pages.huge = true;
    vm.heap.pages.host = .{ .context = &cache, .release = @TypeOf(cache).release };
    defer vm.deinit();
    defer shell.deinit(&vm);
    if (snapshot_in == null or arg_start < args.len) {
        const values = try arena.alloc(bubali.Value, args.len - arg_start);
        for (values, args[arg_start..]) |*v, arg| v.* = vm.utf8String(arg) catch |err| return report(&vm, &shell, arena, err);
        const list = vm.array(values) catch |err| return report(&vm, &shell, arena, err);
        vm.builtin(vm.globalObject(), "arguments", list) catch |err| return report(&vm, &shell, arena, err);
    }
    if (snapshot_in == null) {
        shell.install(&vm) catch |err| return report(&vm, &shell, arena, err);
    } else if (!check) vm.drainJobs() catch |err| return report(&vm, &shell, arena, err);
    defer if (options.gc_stats) vm.gc_profile.writeReport(&stderr.interface) catch {};
    defer if (options.profile) vm.writeProfile(&stderr.interface) catch {};
    defer if (stats) {
        const s = vm.stats;
        if (vm.liveHeapBytes()) |n| std.debug.print("[heap] live_bytes={d} max_bytes={d}\n", .{ n, vm.options.max_heap_bytes });
        if (vm.background) |b| {
            const n = b.stats;
            std.debug.print("[background] jobs={d} installed={d} repeated={d} stale={d} failed={d} canceled={d} busy={d} copied_bytes={d} copy_us={d} compile_us={d} install_us={d} wait_us={d}\n", .{ n.jobs, n.installed, n.repeated, n.stale, n.failed, n.canceled, n.busy, n.copied_bytes, n.copy_ns / 1000, n.compile_ns / 1000, n.install_ns / 1000, n.wait_ns / 1000 });
        }
        if (vm.background_check) |c| std.debug.print("[background] same={d} different={d} stale={d} leaks={d}\n", .{ c.counts.same, c.counts.different, c.counts.stale, c.counts.leaks });
        std.debug.print("[jit] baseline={d} optimized={d} native_entries={d} optimized_entries={d} interpreter_entries={d} osr={d} deopts={d} specializations={d} register_loops={d} register_loop_entries={d} spill_loop_entries={d} integer_loop_entries={d} property_hits={d} element_hits={d} inline_sites={d} inline_hits={d}", .{
            s.baseline_compilations, s.optimized_compilations, s.native_entries,     s.optimized_entries,
            s.interpreted_entries,   s.loop_transfers,         s.deoptimizations,    s.specializations,
            s.register_loops,        s.register_loop_entries,  s.spill_loop_entries, s.integer_loop_entries,
            s.property_hits,         s.element_hits,           s.inline_sites,       s.inline_hits,
        });
        std.debug.print(" inline_bailouts={d} reconstructed_frames={d}", .{ s.inline_bailouts, s.reconstructed_frames });
        std.debug.print(" expression_runs={d} expression_exits={d}", .{ s.expression_runs, s.expression_exits });
        std.debug.print(" ssa_retrains={d} ssa_disabled={d} ssa_osr={d} ssa_array_calls={d} ssa_spare_pushes={d} ssa_constructors={d} ssa_virtual_constructors={d} ssa_discarded={d} ssa_reused_arrays={d} ssa_reused_closures={d} ssa_literals={d} ssa_enumerations={d} ssa_transitions={d}", .{ s.ssa_retrains, s.ssa_disabled, s.ssa_osr, s.ssa_array_calls, s.ssa_spare_pushes, s.ssa_constructors, s.ssa_virtual_constructors, s.ssa_discarded, s.ssa_reused_arrays, s.ssa_reused_closures, s.ssa_literals, s.ssa_enumerations, s.ssa_transitions });
        std.debug.print(" ssa_sites={d} ssa_calls={d} ssa_hits={d} ssa_depth={d} ssa_loads_removed={d} ssa_guards_removed={d} ssa_bounds_removed={d} ssa_branches_fused={d} ssa_branches_threaded={d} ssa_word_tests={d} ssa_expressions_removed={d} ssa_hoisted={d} ssa_carried={d} ssa_path_tables={d} ssa_method_hits={d}", .{ s.ssa.sites, s.ssa.calls, s.ssa_hits, s.ssa.depth, s.ssa.loads_removed, s.ssa.guards_removed, s.ssa.bounds_removed, s.ssa.branches_fused, s.ssa.branches_threaded, s.ssa.word_tests, s.ssa.expressions_removed, s.ssa.hoisted, s.ssa.carried, s.ssa.path_tables, s.ssa_method_hits });
        std.debug.print(" global_invalidations={d}", .{s.global_invalidations});
        std.debug.print(" unchanged_writes={d}", .{s.unchanged_writes});
        std.debug.print(" global_hits={d} prototype_hits={d} constructor_hits={d} direct_calls={d} element_recompiles={d}", .{ s.global_hits, s.prototype_hits, s.constructor_hits, s.direct_calls, s.element_recompiles });
        std.debug.print(" path_hits={d} transition_hits={d}", .{ s.path_hits, s.transition_hits });
        std.debug.print(" shape_sites={d} forwarded_reads={d} reused_reads={d} grouped_reads={d} json_template_hits={d}", .{ s.shape_sites, s.forwarded_reads, s.reused_reads, s.grouped_reads, s.json_template_hits });
        std.debug.print(" missing_hits={d} branch_sites={d} heap_calls={d} reused_frames={d} countdown_entries={d}", .{ s.missing_hits, s.branch_sites, s.heap_calls, s.reused_frames, s.countdown_entries });
        std.debug.print(" fast_calls={d} known_calls={d} leaf_calls={d} forwarded_calls={d} decision_hits={d}", .{ s.fast_calls, s.known_calls, s.leaf_calls, s.forwarded_calls, s.decision_hits });
        std.debug.print(" predicate_hits={d}", .{s.predicate_hits});
        std.debug.print(" predicate_branches={d}", .{s.predicate_branches});
        std.debug.print(" boolean_guards={d}", .{s.boolean_guards});
        std.debug.print(" interned_comparisons={d}", .{s.interned_comparisons});
        std.debug.print(" captured_nulls={d}", .{s.captured_nulls});
        std.debug.print(" literal_returns={d}", .{s.literal_returns});
        std.debug.print(" lexical_numbers={d}", .{s.lexical_numbers});
        std.debug.print(" grouped_stores={d}", .{s.grouped_stores});
        std.debug.print(" shared_field_guards={d}", .{s.shared_field_guards});
        std.debug.print(" data_view_hits={d}", .{s.data_view_hits});
        std.debug.print(" string_adds={d} string_pairs={d} string_appends={d} string_runs={d} unboxed_strings={d}", .{ s.string_adds, s.string_pairs, s.string_appends, s.string_runs, s.unboxed_strings });
        std.debug.print(" string_maps={d} mapped_units={d}", .{ s.string_maps, s.mapped_units });
        std.debug.print(" integer_joins={d} integer_projections={d}", .{ s.integer_joins, s.integer_projections });
        std.debug.print(" bigint_conversions={d}", .{s.bigint_conversions});
        std.debug.print(" bound_calls={d}", .{s.bound_calls});
        std.debug.print(" bound_exits={d}", .{s.bound_exits});
        std.debug.print(" fixed_elements={d}", .{s.fixed_elements});
        std.debug.print(" element_return_exits={d} undefined_arithmetic={d}", .{ s.element_return_exits, s.undefined_arithmetic });
        std.debug.print(" dense_sites={d} indexed_guards={d} indexed_guard_hits={d}", .{ s.dense_sites, s.indexed_guards, s.indexed_guard_hits });
        std.debug.print(" view_sites={d} view_invalidations={d}", .{ s.view_sites, s.view_invalidations });
        std.debug.print(" fused_arrays={d} virtual_objects={d}", .{ s.fused_arrays, s.virtual_objects });
        std.debug.print(" state_loops={d} state_iterations={d} state_shortcuts={d} state_exits={d}", .{ s.state_loops, s.state_iterations, s.state_shortcuts, s.state_exits });
        std.debug.print(" cumulative_loops={d} cumulative_elements={d}", .{ s.cumulative_loops, s.cumulative_elements });
        std.debug.print(" typed_hits={d} typed_conditions={d} typed_spans={d} typed_pairs={d} typed_copies={d} row_cells={d}", .{ s.typed_hits, s.typed_conditions, s.typed_spans, s.typed_pairs, s.typed_copies, s.row_cells });
        std.debug.print(" typed_fields={d}", .{s.typed_fields});
        std.debug.print(" runtime_key_hits={d}", .{s.runtime_key_hits});
        std.debug.print(" dictionary_hits={d}", .{s.dictionary_hits});
        std.debug.print(" keyed_calls={d}", .{s.keyed_calls});
        std.debug.print(" literal_element_hits={d}", .{s.literal_element_hits});
        std.debug.print(" literal_element_exits={d}", .{s.literal_element_exits});
        std.debug.print(" binding_hits={d}", .{s.binding_hits});
        std.debug.print(" primitive_hits={d} character_hits={d} character_wrappers={d} accessor_hits={d} forwarded_arguments={d} forwarded_constructors={d}", .{ s.primitive_hits, s.character_hits, s.character_wrappers, s.accessor_hits, s.forwarded_arguments, s.forwarded_constructors });
        std.debug.print(" regexp_unicode_entries={d}", .{s.regexp_unicode_entries});
        std.debug.print(" vector_iterations={d} sum_iterations={d}", .{ s.vector_iterations, s.sum_iterations });
        std.debug.print(" word_reductions={d}", .{s.word_reductions});
        std.debug.print(" scan_iterations={d}", .{s.scan_iterations});
        std.debug.print(" unrolled_iterations={d}", .{s.unrolled_iterations});
        std.debug.print(" series_loops={d} series_pairs={d} series_iterations={d}", .{ s.series_loops, s.series_pairs, s.series_iterations });
        std.debug.print(" bigint_scalars={d} bigint_loop_entries={d} bigint_iterations={d} bigint_exits={d}", .{ s.bigint_scalars, s.bigint_loop_entries, s.bigint_iterations, s.bigint_exits });
        std.debug.print(" regexp_literal_replacements={d}", .{s.regexp_literal_replacements});
        std.debug.print(" regexp_index_reads={d}", .{s.regexp_index_reads});
        std.debug.print(" regexp_loops={d} regexp_matches={d} regexp_fast_exec={d} regexp_fast_replace={d} regexp_table_hits={d}", .{ s.regexp_loops, s.regexp_matches, s.regexp_fast_exec, s.regexp_fast_replace, s.regexp_table_hits });
        std.debug.print(" regexp_prototype_hits={d}", .{s.regexp_prototype_hits});
        std.debug.print(" promise_resolves={d}", .{s.promise_resolves});
        std.debug.print(" promise_thens={d}", .{s.promise_thens});
        std.debug.print(" immediate_awaits={d}", .{s.immediate_awaits});
        std.debug.print(" view_accessors={d}", .{s.view_accessors});
        std.debug.print(" dictionary_writes={d}", .{s.dictionary_writes});
        std.debug.print(" indexed_insertions={d}", .{s.indexed_insertions});
        std.debug.print(" indexed_store_exits={d}", .{s.indexed_store_exits});
        std.debug.print(" field_widenings={d}", .{s.field_widenings});
        std.debug.print(" field_invalidations={d}", .{s.field_invalidations});
        std.debug.print(" field_migrations={d}", .{s.field_migrations});
        std.debug.print(" wasm_memory_loops={d}", .{s.wasm_memory_loops});
        std.debug.print(" wasm_import_sites={d} wasm_import_entries={d}", .{ s.wasm_import_sites, s.wasm_import_entries });
        std.debug.print(" wasm_integer_imports={d}", .{s.wasm_integer_imports});
        std.debug.print(" wasm_bounded_loops={d}", .{s.wasm_bounded_loops});
        std.debug.print(" wasm_recursive_entries={d} wasm_recursive_exits={d}", .{ s.wasm_recursive_entries, s.wasm_recursive_exits });
        std.debug.print(" wasm_compilations={d} wasm_entries={d} wasm_simd_instructions={d} wasm_inline_sites={d} wasm_register_values={d} wasm_register_loops={d} wasm_folded={d} wasm_interpreter_steps={d} wasm_interpreter_entries={d} wasm_tail_calls={d} wasm_suspensions={d} wasm_resumptions={d} wasm_collections={d}", .{ s.wasm_compilations, s.wasm_entries, s.wasm_simd_instructions, s.wasm_inline_sites, s.wasm_register_values, s.wasm_register_loops, s.wasm_folded, s.wasm_interpreter_steps, s.wasm_interpreted, s.wasm_tail_calls, s.wasm_suspensions, s.wasm_resumptions, s.wasm_collections });
        std.debug.print(" memo_hits={d} word_hits={d} word_exits={d} word_chains={d}", .{ s.memo_hits, s.word_hits, s.word_exits, s.word_chains });
        std.debug.print(" cold_exits={d}", .{s.cold_exits});
        std.debug.print(" handler_exits={d}", .{s.handler_exits});
        std.debug.print(" packed_sorts={d} numeric_sorts={d}", .{ s.packed_sorts, s.numeric_sorts });
        std.debug.print(" math_callbacks={d}", .{s.math_callbacks});
        std.debug.print(" math_items={d}", .{s.math_items});
        std.debug.print(" math_invocations={d}", .{s.math_invocations});
        std.debug.print(" math_forwards={d}", .{s.math_forwards});
        std.debug.print(" array_wrappers={d}", .{s.array_wrappers});
        std.debug.print(" packed_iterations={d}", .{s.packed_iterations});
        std.debug.print(" iteration_resumes={d}", .{s.iteration_resumes});
        std.debug.print(" direct_constructions={d}", .{s.direct_constructions});
        std.debug.print(" array_allocations={d}", .{s.array_allocations});
        std.debug.print(" record_copies={d}", .{s.record_copies});
        std.debug.print(" array_iterators={d} iterator_elisions={d} inlined_sums={d}", .{ s.array_iterators, s.iterator_elisions, s.inlined_sums });
        std.debug.print(" dense_sums={d}", .{s.dense_sums});
        std.debug.print(" array_sums={d} view_sums={d} collection_sums={d}", .{ s.array_sums, s.view_sums, s.collection_sums });
        std.debug.print(" array_copies={d}", .{s.array_copies});
        std.debug.print(" array_moves={d}", .{s.array_moves});
        std.debug.print(" array_size_exits={d} search_loops={d} search_skipped={d}", .{ s.array_size_exits, s.search_loops, s.search_skipped });
        std.debug.print(" minor_gc={d} promoted={d} rescanned={d}", .{ vm.heap.minor_collections, vm.heap.promoted, vm.heap.rescanned });
        std.debug.print(" array_builds={d} array_appends={d} collection_writes={d} collection_key_writes={d} collection_scans={d} collection_probes={d} regexp_rejections={d} regexp_cache_hits={d} regexp_compilations={d} regexp_entries={d} regexp_exits={d} callback_loops={d} callback_items={d} recursive_sites={d} recursive_hits={d} tail_calls={d} code_bytes={d} programs={d} programs_freed={d} program_bytes={d} fallbacks={d} gc={d} freed={d}\n", .{
            s.array_builds,   s.array_appends, s.collection_writes, s.collection_key_writes, s.collection_scans, s.collection_probes, s.regexp_rejections, s.regexp_cache_hits, s.regexp_compilations, s.regexp_entries, s.regexp_exits, s.callback_loops, s.callback_items, s.recursive_sites,
            s.recursive_hits, s.tail_calls,    s.code_bytes,        vm.programs.items.len,   s.programs_freed,   s.program_bytes,     s.fallbacks,         vm.heap.collections, vm.heap.freed,
        });
    };
    for (inputs.items) |input| {
        var files = std.heap.ArenaAllocator.init(vm.a);
        defer files.deinit();
        const a = files.allocator();
        var program = vm.programArena();
        defer program.deinit();
        const stdin = eq(input.filename, "-");
        const file = if (stdin) "<stdin>" else input.filename;
        const script = input.source orelse if (stdin) blk: {
            break :blk try stdin_reader.interface.allocRemaining(a, .limited(64 * 1024 * 1024));
        } else Io.Dir.cwd().readFileAlloc(init.io, file, if (input.module) a else program.allocator(), .limited(64 * 1024 * 1024)) catch |err| {
            std.debug.print("bubali: {s}: {t}\n", .{ file, err });
            return 1;
        };
        vm.last_result = bubali.Value.undef;
        try vm.safepoint();
        const code = (if (input.module) vm.compileModule(script, file) else if (stdin or input.source != null) vm.compile(script, file) else vm.compileIn(&program, script, file)) catch |err| {
            const loc = vm.diagnostic.loc;
            std.debug.print("{s}:{d}:{d}: {t}: {s}\n", .{ file, loc.line, loc.column, err, vm.diagnostic.message });
            return 1;
        };
        defer vm.releaseCode(code);
        if (check) continue;
        const value = vm.run(code) catch |err| {
            try out.flush();
            return report(&vm, &shell, a, err);
        };
        if (input.print) try vm.retain(value);
        defer if (input.print) vm.release(value);
        if (snapshot_out == null) shell.runEvents(&vm) catch |err| {
            try out.flush();
            return report(&vm, &shell, a, err);
        };
        if (input.module and code.module.?.state == .failed) {
            vm.exception = code.module.?.failure;
            return report(&vm, &shell, a, error.Exception);
        }
        if (snapshot_out == null and input.module and code.module.?.state == .waiting) {
            std.debug.print("{s}: Unsettled top-level await\n", .{file});
            return 1;
        }
        if (input.print) {
            const printed = if (input.module) "undefined" else vm.valueText(a, value) catch |err| return report(&vm, &shell, a, vm.allocationError(err));
            try out.print("{s}\n", .{printed});
        }
        try out.flush();
    }
    if (interactive and !check) {
        const status = try repl(&vm, &shell, out, tty, snapshot_out == null);
        if (status != 0 or snapshot_out == null) return status;
    }
    if (snapshot_out) |path| saveFile(init.io, path, &shell, &vm) catch |err| return snapshotError(path, err);
    return @intFromBool(rejections(&vm, arena));
}

fn rejections(vm: *bubali.Engine, arena: std.mem.Allocator) bool {
    var unhandled = false;
    while (vm.takeUnhandledRejection()) |reason| {
        unhandled = true;
        vm.exception = reason;
        const message = vm.valueText(arena, if (vm.errorStack().isString()) vm.errorStack() else reason) catch "Unprintable rejection reason";
        std.debug.print("Unhandled Promise rejection: {s}\n", .{message});
    }
    return unhandled;
}

fn moreInput(vm: *bubali.Engine, lines: u32) bool {
    const diag = vm.diagnostic;
    if (diag.exhausted) return false;
    if (eq(diag.message, "Unexpected end of input") or eq(diag.message, "Unterminated block comment")) return true;
    if (diag.loc.line <= lines) return false;
    return std.mem.startsWith(u8, diag.message, "Expected ") or eq(diag.message, "Unterminated string literal");
}

/// A script is compiled only when complete. A syntax error at EOF can
/// request another line. Execution errors leave earlier bindings intact.
fn repl(vm: *bubali.Engine, shell: *bubali.Shell, out: *Io.Writer, tty: bool, run_events: bool) !u8 {
    const input = shell.input.?;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(vm.a);
    var lines: u32 = 0;
    if (tty) try out.writeAll("Bubali 0.0.1  (.help for commands)\n");
    while (true) {
        if (tty) try out.writeAll(if (lines == 0) "> " else "... ");
        try out.flush();
        const line = (try bubali.Shell.readLine(input, vm.a)) orelse {
            if (tty) try out.writeByte('\n');
            if (lines == 0) return 0;
            std.debug.print("<repl>:{d}:{d}: SyntaxError: {s}\n", .{ vm.diagnostic.loc.line, vm.diagnostic.loc.column, vm.diagnostic.message });
            return 1;
        };
        defer vm.a.free(line);
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (eq(trimmed, ".exit")) return 0;
        if (eq(trimmed, ".cancel")) {
            lines = 0;
            source.clearRetainingCapacity();
            continue;
        }
        if (lines == 0) {
            if (trimmed.len == 0) continue;
            if (eq(trimmed, ".help")) {
                try out.writeAll(".cancel   Discard incomplete input\n.gc       Collect garbage\n.exit     End this session\n");
                continue;
            }
            vm.last_result = bubali.Value.undef;
            vm.exception = bubali.Value.undef;
            vm.renewFuel();
            if (eq(trimmed, ".gc")) {
                try vm.collect();
                continue;
            }
            try vm.safepoint();
        }
        try source.appendSlice(vm.a, line);
        try source.append(vm.a, '\n');
        lines += 1;
        const code = vm.compile(source.items, "<repl>") catch |err| {
            if (err == error.MemoryLimit) {
                std.debug.print("<repl>: MemoryLimit\n", .{});
            } else {
                if (err != error.SyntaxError) return err;
                if (moreInput(vm, lines)) continue;
                std.debug.print("<repl>:{d}:{d}: SyntaxError: {s}\n", .{ vm.diagnostic.loc.line, vm.diagnostic.loc.column, vm.diagnostic.message });
            }
            lines = 0;
            source.clearRetainingCapacity();
            continue;
        };
        lines = 0;
        source.clearRetainingCapacity();
        defer vm.releaseCode(code);
        var arena = std.heap.ArenaAllocator.init(vm.a);
        defer arena.deinit();
        const a = arena.allocator();
        const value = vm.run(code) catch |err| {
            try out.flush();
            if (shell.exit_code) |status| return status;
            _ = report(vm, shell, a, err);
            continue;
        };
        try vm.retain(value);
        defer vm.release(value);
        if (run_events) shell.runEvents(vm) catch |err| {
            try out.flush();
            if (shell.exit_code) |status| return status;
            _ = report(vm, shell, a, err);
            continue;
        };
        if (!value.is(bubali.Value.undef)) {
            const printed = vm.valueText(a, value) catch |err| {
                _ = report(vm, shell, a, err);
                continue;
            };
            try out.print("{s}\n", .{printed});
        }
        _ = rejections(vm, a);
    }
}
