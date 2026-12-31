const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const engine_options: std.Build.Module.CreateOptions = .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    };
    const engine = b.addModule("bubali", engine_options);
    const exe = b.addExecutable(.{
        .name = "bubali",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "bubali", .module = engine }},
        }),
    });
    b.installArtifact(exe);
    // Untrusted code always runs with safety checks, whatever the rest of
    // this build uses.
    const os = target.result.os.tag;
    const cpu = target.result.cpu.arch;
    if (os == .linux and (cpu == .x86_64 or cpu == .aarch64)) {
        const mode: std.lang.OptimizeMode = .safe;
        const safe_engine = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = mode });
        var runners: [2]*std.Build.Step.Compile = undefined;
        for (&runners, [_][]const u8{ "bubali-sandbox", "bubali-sandbox-probe" }, [_]bool{ false, true }) |*exe_step, name, probe| {
            const options = b.addOptions();
            options.addOption(bool, "probes", probe);
            exe_step.* = b.addExecutable(.{
                .name = name,
                .root_module = b.createModule(.{
                    .root_source_file = b.path("src/sandbox_main.zig"),
                    .target = target,
                    .optimize = mode,
                    .imports = &.{
                        .{ .name = "bubali", .module = safe_engine },
                        .{ .name = "sandbox_options", .module = options.createModule() },
                    },
                }),
            });
        }
        const sandbox = runners[0];
        b.step("sandbox", "Build and install the isolated runner for untrusted scripts").dependOn(&b.addInstallArtifact(sandbox, .{}).step);
        const probes = b.addRunArtifact(b.addExecutable(.{
            .name = "sandbox-tests",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/sandbox_tests.zig"),
                .target = target,
                .optimize = mode,
                .imports = &.{.{ .name = "bubali", .module = safe_engine }},
            }),
        }));
        for (runners) |r| probes.addArtifactArg(r);
        probes.setCwd(b.path("."));
        probes.has_side_effects = true;
        const fuzz = b.addRunArtifact(b.addExecutable(.{
            .name = "sandbox-fuzz",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/sandbox_fuzz.zig"),
                .target = target,
                .optimize = mode,
                .imports = &.{.{ .name = "bubali", .module = safe_engine }},
            }),
        }));
        for (runners) |r| fuzz.addArtifactArg(r);
        fuzz.addPassthruArgs();
        fuzz.setCwd(b.path("."));
        fuzz.has_side_effects = true;
        b.step("fuzz-sandbox", "Look for crashes and JIT errors with random scripts (--seconds=N --seed=N)").dependOn(&fuzz.step);
        const coverage = b.step("fuzz-coverage", "Search for failures with coverage feedback (add --fuzz)");
        const fuzz_engine = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = mode, .fuzz = true });
        for ([_][]const u8{ "tools/coverage_fuzz.zig", "src/sandbox.zig" }) |path| coverage.dependOn(&b.addRunArtifact(b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(path),
                .target = target,
                .optimize = mode,
                .imports = &.{.{ .name = "bubali", .module = fuzz_engine }},
            }),
            .filters = &.{ "scripts made of tokens", "fuzzed messages" },
        })).step);
        b.step("test-sandbox", "Check the isolated runner's limits and system call filter").dependOn(&probes.step);
    }
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run Bubali").dependOn(&run.step);
    const bench = b.addRunArtifact(exe);
    bench.addPassthruArgs();
    bench.addFileArg(b.path("benchmarks/run.js"));
    b.step("bench", "Run the JavaScript microbenchmarks").dependOn(&bench.step);
    const fixtures = b.addRunArtifact(b.addExecutable(.{
        .name = "bubali-benchmark-data",
        .root_module = b.createModule(.{ .root_source_file = b.path("tools/bench_data.zig"), .target = b.graph.host, .optimize = optimize }),
    }));
    fixtures.addPassthruArgs();
    fixtures.has_side_effects = true;
    b.step("benchmark-data", "Fetch and verify optional pinned benchmark fixtures").dependOn(&fixtures.step);
    const compare = b.addExecutable(.{
        .name = "bubali-compare",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/bench.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    const compare_run = b.addRunArtifact(compare);
    compare_run.addArtifactArg(exe);
    compare_run.addPassthruArgs();
    compare_run.has_side_effects = true;
    b.step("compare", "Measure and validate paired JavaScript trials").dependOn(&compare_run.step);
    b.step("benchmark-runner", "Install the comparison runner").dependOn(&b.addInstallArtifact(compare, .{}).step);
    const report_module = b.createModule(.{ .root_source_file = b.path("tools/bench_report.zig"), .target = b.graph.host, .optimize = optimize });
    const report = b.addRunArtifact(b.addExecutable(.{ .name = "bubali-benchmark-report", .root_module = report_module }));
    report.addPassthruArgs();
    report.has_side_effects = true;
    b.step("report", "Summarize the comparison runner's JSON lines").dependOn(&report.step);
    const report_test = b.addRunArtifact(b.addTest(.{ .root_module = report_module }));
    const view_module = b.createModule(.{ .root_source_file = b.path("tools/bench_view.zig"), .target = b.graph.host, .optimize = optimize });
    const view = b.addRunArtifact(b.addExecutable(.{ .name = "bubali-benchmark-view", .root_module = view_module }));
    view.addPassthruArgs();
    view.has_side_effects = true;
    b.step("bench-view", "Build an offline interactive benchmark report").dependOn(&view.step);
    const view_test = b.addRunArtifact(b.addTest(.{ .root_module = view_module }));
    const bench_tests = b.step("test-bench", "Test benchmark aggregation and display");
    bench_tests.dependOn(&report_test.step);
    bench_tests.dependOn(&view_test.step);
    bench_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = compare.root_module })).step);
    const compat = b.addRunArtifact(exe);
    compat.addArg("--ignore-unhandled-promises");
    compat.addFileArg(b.path("tools/compat.js"));
    compat.addArg("--");
    compat.addPassthruArgs();
    b.step("compat", "Run the ECMAScript compatibility table in the JS shell").dependOn(&compat.step);
    const embed = b.addExecutable(.{
        .name = "embed",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/embed.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "bubali", .module = engine }},
        }),
    });
    b.step("embed", "Run the Zig embedding example").dependOn(&b.addRunArtifact(embed).step);
    const js_checks = b.addExecutable(.{
        .name = "check-js",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/check_js.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    for ([_]struct { []const u8, []const u8 }{
        .{ "differential", "Compare execution modes or engines on JS tests" },
        .{ "rust-fixtures", "Compare the Rust project JavaScript fixtures with d8" },
        .{ "wasm-api", "Run the WebAssembly JavaScript API tests" },
        .{ "v8-intl", "Run the portable V8 internationalization suite" },
        .{ "mjsunit", "Run the V8 JavaScript test manifest" },
        .{ "mjsunit-extra", "Run the extended V8 JS, worker, and Wasm test manifest" },
        .{ "mjsunit-compiler", "Run the V8 compiler test manifest with explicit tiering controls" },
        .{ "mjsunit-optimizer", "Run V8 optimization tests using tier controls and JavaScript assertions" },
        .{ "mjsunit-tier", "Run the additional V8 language tests with tiering and collection controls" },
        .{ "mjsunit-runtime", "Run V8 runtime, stack, worker, BigInt and Wasm tests" },
        .{ "mjsunit-lowering", "Run V8 compiler and on-stack replacement tests with JavaScript result checks" },
        .{ "mjsunit-status", "Compare optimizer state transitions with V8 assertions" },
        .{ "mjsunit-protectors", "Check invalidation of built-in assumptions with V8 tests" },
        .{ "mjsunit-es", "Run V8 ES2016 through ES2018 language feature directories" },
        .{ "mjsunit-layouts", "Check object layouts, array representations and transitions against V8 tests" },
        .{ "mjsunit-values", "Check conversions, symbols, calls and array constraints against V8 tests" },
        .{ "mjsunit-asynchronous", "Check asynchronous stacks, generators, promises and sync iterator adapters against V8 tests" },
        .{ "mjsunit-buffers", "Run V8 tests for typed arrays, buffer limits and keyed detachment" },
        .{ "mjsunit-atomics", "Exercise shared-memory waiter counts, notifications and async timeouts" },
        .{ "mjsunit-realms", "Compare ShadowRealm evaluation, wrapped functions and imports with d8" },
        .{ "mjsunit-builtins", "Run V8 precise summation and regular expression tests" },
        .{ "mjsunit-weakrefs", "Run V8 WeakRef, collection, and finalization tests" },
        .{ "mjsunit-modules", "Run V8 module graph, import and top-level await tests" },
    }) |spec| {
        const check = b.addRunArtifact(js_checks);
        check.addArg(spec[0]);
        check.addArtifactArg(exe);
        check.addPassthruArgs();
        b.step(spec[0], spec[1]).dependOn(&check.step);
    }
    const wasm_runner = b.addExecutable(.{
        .name = "bubali-wasm-spec",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/wasm_spec.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "bubali", .module = engine }},
        }),
    });
    const wasm_specs = b.addRunArtifact(wasm_runner);
    wasm_specs.addPassthruArgs();
    b.step("wasm-spec", "Run converted WebAssembly core tests").dependOn(&wasm_specs.step);
    b.step("wasm-runner", "Install the WebAssembly conformance runner").dependOn(&b.addInstallArtifact(wasm_runner, .{}).step);
    // Keep the stack trace allocator override local to debug tests on the two JIT targets.
    const arch = target.result.cpu.arch;
    const debug_tests = optimize == .debug and target.result.os.tag == .linux and (arch == .x86_64 or arch == .aarch64);
    const tests = if (debug_tests) blk: {
        const test_module = b.createModule(engine_options);
        test_module.addAnonymousImport("default_runner", .{
            .root_source_file = std.Build.LazyPath.zig_lib.path(b, "compiler/test_runner.zig"),
        });
        break :blk b.addTest(.{
            .root_module = test_module,
            .test_runner = .{ .path = b.path("tools/test_runner.zig"), .mode = .server },
        });
    } else b.addTest(.{ .root_module = engine });
    const checks = b.step("test", "Run the engine and tool tests");
    checks.dependOn(&b.addRunArtifact(tests).step);
    checks.dependOn(bench_tests);
    const cache_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/cli_allocator.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    checks.dependOn(&b.addRunArtifact(cache_tests).step);
    checks.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = js_checks.root_module })).step);
    const adapter_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tools/external262.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    }) });
    checks.dependOn(&b.addRunArtifact(adapter_tests).step);

    const parser_runner = b.addExecutable(.{
        .name = "bubali-parser-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/parser_tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "bubali", .module = engine }},
        }),
    });
    const parser_tests = b.addRunArtifact(parser_runner);
    parser_tests.addPassthruArgs();
    b.step("parser-tests", "Check the TC39 parser corpus without executing source").dependOn(&parser_tests.step);
    const runner = b.addExecutable(.{
        .name = "bubali-test262",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/test262.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "bubali", .module = engine }},
        }),
    });
    const suite = b.addRunArtifact(runner);
    suite.addPassthruArgs();
    b.step("test262", "Run an external Test262 checkout").dependOn(&suite.step);
    b.step("test262-runner", "Install the standalone Test262 runner").dependOn(&b.addInstallArtifact(runner, .{}).step);
}
