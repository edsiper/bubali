# Working on Bubali

Bubali is a standalone JavaScript engine and Zig embedding library. Work from the
repository root with **Zig 0.17.1**. The normal build is offline and uses the Zig
standard library and checked-in data. Linux x86-64 and AArch64 are the native
JIT and sandbox targets exercised by [CI](.github/workflows/tests.yml).

## Build and run

```sh
zig version
zig build
./zig-out/bin/bubali -p '[2, 3, 5].reduce((a, b) => a + b)'
zig build run -- --jit=off examples/inline.js
zig build embed
```

If needed, `tools/install_zig.sh DIRECTORY` installs the pinned compiler into a
new directory. Add that directory to `PATH`. Use `zig build --help` for build
steps and `./zig-out/bin/bubali --help` for shell options. Use `--` to pass
arguments through Zig. In the shell, arguments after `--` become JS `arguments`.

For untrusted input use `zig build sandbox` and `zig-out/bin/bubali-sandbox`.
The CLI and embedded engine run with the caller's rights. `Options.untrusted`
sets in-process limits only. Preserve the sandbox's separate safe build, host
handshake, permission checks, and resource limits. See [SECURITY.md](SECURITY.md).

## Find the relevant code

| Area | Start here |
| --- | --- |
| Public API and shell | `src/root.zig` exports the module. `src/vm.zig` owns engines and realms. `src/main.zig` parses flags and runs files. `src/shell.zig` installs host services and runs events. |
| Source to bytecode | `src/lexer.zig` → `parser.zig` → `compiler.zig` → `bytecode.zig`. `lazy.zig` analyzes captures before a body is discarded. `Engine.materialize` compiles it on demand. `modules.zig` handles linking and evaluation. |
| Execution | `src/execution.zig` shares opcode semantics between the interpreter and native helpers. Follow `driveFrame`, `resumeFrame` and `execute` for tier changes, exceptions and suspension. |
| Native code | `src/jit.zig` lowers to `jit_x64.zig` and `jit_arm64.zig`. See `jit_loop.zig` for register loops and `jit_inline.zig`, `jit_inline_lower.zig`, `jit_resume.zig` for inlining and recovery. |
| Values and objects | `src/value.zig`, `text.zig`, `operations.zig`, `objects.zig` and `builtins.zig`. Follow property feedback through `property_cache.zig`, `shapes.zig`, `access_path.zig` and `protectors.zig`. |
| Storage and limits | `src/heap.zig` traces the non-moving generational heap. `pool.zig` manages pages. `heap_budget.zig` accounts for allocations. `limits.zig` defines permissions, metering and shared worker budgets. |
| Other subsystems | `src/wasm.zig` and `src/wasm/`, `src/snapshot.zig` and `src/snapshot/`, `src/sandbox.zig` (host) and `src/sandbox_main.zig` (runner). |

Read [Inside Bubali](docs/engine.md) for the execution model and
[Inlining](docs/inlining.md) before changing speculative code.
On a supported CPU, `auto` normally starts in the baseline JIT. With default
settings it gathers initial feedback in the interpreter for scripts of 8 KiB
or more, shell worker scripts, code created by `eval` or `Function`, and new
entries while the engine holds at least 128 programs. Function entries
and loop backedges count toward the default base threshold of 32. The first
optimization of an interpreted function longer than 256 bytecode instructions
needs two to four times that heat. A native call site with changing targets
can [evaluate a small return expression](src/jit_leaf.zig) without heating
the callee. Check `leaf_calls` in `--jit-stats` when reproducing tier changes.
Use `--baseline-first` for a native start with adaptive tiering. In Test262,
add `--require-native` to assert that every entry was native.
Setting `--jit-threshold=N` also disables adaptive on-stack replacement
timing, so reproduce tier bugs with the default settings too.

## Preserve these invariants

- Keep early errors and captures identical with and without lazy compilation.
  Call `Code.prepare` before relying on a deferred function's register count or
  body. Deferred siblings can share a placeholder instruction. Keep their
  separate parse origins in `Code.Locations.pending` until materialization
  succeeds. Compare default runs with `--no-lazy`. A program
  can own literals from separate compiler invocations, each with its own
  string table.
- When compiling a `finally` block for a return, break or continue, restore
  the enclosing lexical depth, control flow and binding marks on every exit.
  A syntax or allocation error still runs the caller's scope cleanup.
  See `Compiler.finallyBody` and the "invalid finally bodies" regression in
  [compiler.zig](src/compiler.zig).
- Frame registers 0, 1 and 2 hold the completion value, `this` and `new.target`.
  The interpreter keeps a local PC between helpers. Publish it on the
  frame before any operation that can throw, suspend, poll or run JS.
  At a guard failure, resume at the correct bytecode PC with the live values and
  exception handler intact. A getter, conversion, callback or store must run
  exactly once. Check both native backends and the interpreter when changing
  an opcode, layout, calling convention or guard. Keep published code RX and
  defer retirement until active invocations have returned.
- [Word reductions](src/jit_word_reduction.zig) may combine byte groups
  only after proving the recurrence and its conversion to 32 bits. Check
  seed signedness, pinned registers, unaligned views, full groups and
  scalar tails in [word reductions](tests/word-reductions.js).
- With `--jit-background`, a compiler thread sees only the copy made by
  `Job.capture` in `src/jit_background.zig` and immutable program data.
  When the optimizer reads new engine state, copy it there. Allocate data
  that machine code refers to with `Storage.owned`, which records its type
  so that copied addresses become live ones. A new hook that retires an
  installed image also needs a test in `Job.current`. Free a program only
  after `Background.cancel`. Run the JS tests with
  `--jit-background=check --jit-stats` in a debug build. It compares the
  machine code with direct compilation. A `leaks` count that repeats
  means that some output data was not recorded.
- A sort can reuse a comparator frame only while a verified wrapper cannot
  run user code outside its guarded region. Cancel reuse before a miss
  resumes JavaScript or a comparison result needs conversion. Always finish
  the comparator on exit, including exceptions. The frame's scratch space
  holds either a native loop's field pointers or wrapper captures.
- A private callback can return to the reuse slot only on successful
  completion. Test a changed target that retains the closure. Check the
  collection count before reading a weak slot and refresh captured cells.
- In numeric constructor plans, a constant's register becomes available
  after its last read. Output fields stay live until commit. Check both
  native math helpers and the loop register allocator when changing this.
  Exercise [constructor registers](tests/constructor-registers.js) in each
  execution tier alongside the native tests.
- Use the value constructors to canonicalize NaNs. Keep holes and uninitialized
  bindings distinct from JS `undefined`. String indices count UTF-16 code units.
  Internal CESU-8 byte offsets can differ from JS indices. The x86-64 object
  guard subtracts the highest NaN tag to recover the address. Check both
  native backends and `src/snapshot/format.zig` when changing tags.
- The block helpers in `src/text.zig`, `json.zig` and `lexer.zig` may not read
  past a slice. Pass `text.offset` a slice that starts at a character. Trim
  from the right by decoding whole characters. Compare short inputs as well
  as long ones when changing a block width, and run
  [text blocks](tests/text-blocks.js).
- Prototype walks use live revisions to validate links. Always retire a
  revision before installing a new link. A shape alone cannot prove a
  prototype chain. Exercise [guarded dispatch](tests/guarded-dispatch.js)
  for descriptor changes, comparator re-entry and enumeration after a delete.
  Consecutive field additions may share a proof only when every possible
  earlier chain is covered. Keep the layout guard on the receiving object.
- Use `Engine.enterRealm` for every realm switch. An SSA region can share
  an entry guard only until the first switch. A callback can change realms
  and return to the original one before optimized code runs again.
- Keep field stores and their write barriers together across both backends.
  A direct `push` checks writability, length and capacity for the entire
  batch before the first write. Run [inline stores](tests/inline-stores.js)
  with and without `--expose-gc` to exercise setters and young references.
- For property instructions, `Inst.e == 0` selects the computed key in
  `PropertyCache.key`. A nonzero index selects the optional fixed-name
  table. An unexecuted fixed access may have a `.pending_property` slot.
  Keep it cold in `Graph.untrained` and publish the cache before calling a
  getter or setter. Exercise default automatic mode on sources of at least
  64 KiB to test this path. Initialize a `ShapeTable` in its final location.
  Its data pointer starts inside the table. Check the packed shape ID and
  slot index in both backends if you change `shapes.zig` or field storage.
- Root values across safepoints and re-entry. Pair host `retain` with
  `release` and script `compile` with `releaseCode`. Inside the engine,
  link stable, initialized slices with `NativeRoots` and unlink with
  `defer`. Trace new references, remember old-to-young writes and invalidate
  weak caches before recycling storage. Audit [snapshots](docs/snapshots.md)
  when changing persistent state.
- A safepoint can reset `vm.temp()`. Native calls use `gc_block` to protect
  untraced locals. Before releasing a block, establish that this adapter
  owns it and every live input and output is traced. Check the physical
  call with `canRootCall` for a builtin adapter. Use `callRooted` or
  `CallbackScope` to preserve scratch allocations across JS callbacks.
  Test with collection inside the callback, including a throw and re-entry.
- A worker's private allocator expires when its engine exits. Allocate
  messages on the process allocator and shared buffer blocks through
  `sharedAllocator`. Queued replies can outlive the worker. Test a transfer
  after the sender exits and its storage is reused.
- The active microtask stays at the queue front until it returns or
  throws. Appending can move the buffer. Keep a copy of the job and
  preserve FIFO order, context and async stack ownership through a drain.
- The shell traces pending timers in both queues in `src/shell_timers.zig`.
  Keep a popped timer's callback and arguments rooted until it finishes
  or is rescheduled. Unlink those roots before draining jobs. A microtask
  can cancel the interval and free its arguments.
- Choose `Heap.plainRecord` for ordinary JS instances with named properties.
  Internal objects with private slots need `Heap.plain` or `Heap.object`.
  Keep the allocation tag stable across shape changes. Use `inlineSlots()`
  for the physical storage and the layout's `capacity()` for growth.
  A compact literal grows on the third field and an ordinary record on
  the eighth. Short arrays and literal batches still use up to four slots.
  Both native backends can take a free slot or advance within a page for a
  record, a receiver or a short array. Keep the first and last allocation
  on the pool path. Check member capacity before taking a slot and allow no
  exit until all fields are set. `Fresh.model` in `src/jit_literal.zig`
  supplies the constant fields. Update both backends and
  `tests/native-literals.js` when a field is added to `Object`.
  Keep `Heap.literalBatch`, page metadata and the GC's release path in sync.
  The pool cursor equals the live slot count plus the free list length.
  Test mixed widths with `tests/record-widths.js`, `tests/record-growth.js`,
  `tests/record-batches.js` and `tests/constructor-registers.js`.
- Read elements via `itemSlice()` and the indexed range via `indexedLength()`.
  Only objects allocated with a list can resize an `itemList()`. Use the
  offset and flag helpers on `Object` in both native backends. Check dense
  arrays, arguments, bound functions and typed views separately.
- `src/cli_allocator.zig` serves the command-line VM. Only its owner thread
  takes blocks from the slabs. Workers may release them on another thread,
  and must finish before teardown. `release` reads all free blocks. Call it
  only where `Pages` returns memory. Embedders supply their own allocator.
- `src/arena.zig` is for one thread. Use the standard arena if several
  threads allocate from it at the same time.
- An ordinary literal can carry a deferred array. Use `objects.own` for a
  script-visible descriptor. Before directly changing an arbitrary object's
  property store, call `materializeFields`. Treat a function's deferred
  prototype similarly. Both require the original realm and a GC barrier.
- Use the appropriate payload, program or working allocator. Keep fuel and
  interrupt checks on native work as well as JS loops. Exercise limit failures
  and cleanup when changing allocation or execution paths.

## Check a change

```sh
git diff --check
zig fmt --check build.zig src tools examples
zig build test --summary all
zig build test -Doptimize=safe --summary all
zig build differential -Doptimize=safe
zig build embed -Doptimize=safe
```

- Prefer `zig build test` for the full debug suite. Its Linux test runner
  bounds stack trace storage. For a focused run use a test name substring,
  e.g. `zig test -O safe src/root.zig --test-filter 'interned comparisons'`.
  Check that the output names the intended test. For a standalone module
  you can target it directly with `zig test -O safe src/pattern.zig`.
  Import new engine test files in the `test` block in `src/root.zig`. Put
  expected values and tier counter assertions in Zig tests. Gate native-only
  checks on `jit_supported`.
- For observable behavior, add a deterministic top-level `tests/*.js` script
  with nonempty `print` output. `tools/check_js.zig` compares stdout byte for
  byte across `off` (reference), `baseline`, `auto`, `--jit-background` and
  `optimized`. Warm the
  path, then change a type, target or descriptor and check side effects.
- For a V8 compatibility check across all five modes, run
  `zig build differential -Doptimize=fast -- /path/to/d8 --d8`.
  The final `--d8` changes the shell dialect and disables lazy compilation.
  Omit it to test Bubali's default dialect against d8.
  Differences in key coercion, stack formatting and error text are expected.
- For isolation or limit changes run `zig build test-sandbox` and
  `zig build fuzz-sandbox -- --seconds=120 --jobs=4` on native Linux with
  Landlock and seccomp. Keep any failing seed and reproducer.
- For shared layout or native code changes, run both backends. On a Linux
  x86-64 host with `qemu-aarch64` on `PATH`, use
  `zig build test -Dtarget=aarch64-linux -Doptimize=safe -fqemu --summary all`.
  Check that the summary includes executed tests.
- For full conformance, use the Test262 revision in [Testing](docs/testing.md#test262).
  Run `zig build test262-runner -Doptimize=safe` and then
  `zig-out/bin/bubali-test262 /path/to/test262 --jit=auto --fuel=0`.
  Repeat with `--jit=optimized --require-native --fuel=0`. Check the variant
  and file counts, skips and failures. Forced optimization should report
  zero interpreter entries and zero fallbacks.
- See [Testing](docs/testing.md) for external suites, AArch64 emulation and
  data generation. Regenerate tables under `src/unicode/` with the documented
  tools and retain the accompanying licenses. Keep historical results intact.

## Measure performance

Use a separate fast build and keep generated reports under `zig-out/`.

```sh
zig build -Doptimize=fast --prefix zig-out/perf install benchmark-runner
zig-out/perf/bin/bubali-compare zig-out/perf/bin/bubali \
  --interpreter --filter=zig/properties --trials=3 --samples=5 > zig-out/quick.jsonl
zig build report -- zig-out/quick.jsonl > zig-out/quick.tsv
```

Use `--previous=PATH` for a baseline build and `--v8=PATH` for standalone d8.
Use `--interpreter-only` in a separate JS run to turn off every JIT, including
the baseline build's. Keep the default-mode results as the main comparison.
For repeated trials with independent executable copies, `--copies=N` rotates
through `PATH`, `PATH.2` up to `PATH.N` for each engine. Prepare and verify
copies before timing. The [comparison script](docs/results/bubali-v8-20261229/compare.py)
does this for the [full protocol](docs/results/bubali-v8-20261229/method.md).
Keep inputs, flags, affinity and seeds comparable. Validate signatures and
process counts. Compare startup, first use and warmed time separately. Use
equal work for CPU time and peak RSS since adaptive batches vary call counts.
The live heap budget excludes machine code, stacks and GC metadata.

Diagnose separately with `--jit-stats`, `--gc-stats` or `--trace-jit`.
`--dump-bytecode` materializes deferred functions and `--profile` changes
the call stubs. See [Benchmarking](docs/benchmarks.md),
[CPU sampling](tools/sampling/README.md) and the
[V8 comparison](docs/results/bubali-v8-20261230-4/README.md).
