# WebAssembly

Bubali implements the [core binary format](https://webassembly.github.io/spec/core/) and the [JavaScript interface](https://webassembly.github.io/spec/js-api/) in Zig. The shell can instantiate a buffer or load a `.wasm` file from the module graph. The [example](../examples/wasm.mjs) uses both an instance import and a source phase import of the same recursive function.

```sh
zig build -Doptimize=fast
./zig-out/bin/bubali --jit=optimized --jit-stats examples/wasm.mjs
./zig-out/bin/bubali -e 'const bytes = readbuffer("benchmarks/wasm/recursion.wasm");
  WebAssembly.instantiate(bytes).then(({instance}) => print(instance.exports.run(0)))'
```

The first command with `--jit-stats` prints Fibonacci numbers 610 through 4181 and writes counters to stderr. The buffer example prints 610.

## Execution

1. The [decoder](../src/wasm/decode.zig) and [validator](../src/wasm/validate.zig) read sections, type groups, imports, exports, segments, functions and control flow. Validation determines stack heights, branch destinations and reference locations.
2. The [linker](../src/wasm/link.zig) resolves imports and creates instances. An instance owns its function references, tables, globals, memories and passive segments. [Module integration](../src/wasm/modules.zig) uses the JS loader for dependencies. It checks requested names during linking and reads JS values at instantiation.
3. The [dispatcher](../src/wasm/run.zig) represents locals and stack entries as 128-bit slots. It handles calls across modules and into JS, exceptions, stack switching, tail calls and traps. Reference maps keep live JS and Wasm objects visible to the collection machinery. The implementation also includes GC types, multiple memories, memory64, SIMD, JS string builtins and the [JS promise integration API](https://github.com/WebAssembly/js-promise-integration/blob/main/proposals/js-promise-integration/Overview.md).
4. The [native compiler](../src/wasm/jit.zig) builds executable regions with a bytecode entry map. Numeric instructions, selected loads and stores, control flow and [vector operations](../src/wasm/emit_simd.zig) run directly on x86-64 or AArch64. An exit hands the dispatcher the next instruction and its inputs. It can complete a runtime operation and re-enter the generated code. The [optimizer](../src/wasm/optimize.zig) can fuse instructions, fold constants, share values, keep loop variables in registers and inline small calls.

The optimizer assigns scalar and 128-bit values to registers across loop iterations, including parallel moves when several locals exchange values. The [SIMD emitter](../src/wasm/emit_simd.zig) uses SSE2 or AVX on x86-64 and NEON on AArch64. An integer comparison used only by the loop branch can feed that branch directly. When the loop also uses the comparison as a value, the compiler preserves the boolean result.

For eligible loops over unshared 32-bit memory, the [memory emitter](../src/wasm/loop_memory.zig) checks the full range of accesses before the first store. The compiler can skip later checks when an unsigned comparison bounds the exact address carried into the next iteration and the last possible access fits the declared minimum memory size. The initial address still needs a runtime check. An [unrelated counter or a wider access](../src/wasm/testdata/loop-conditions.wat) keeps the check on every iteration. A failed check commits the preceding iteration and retries the current one with individual bounds checks. This preserves earlier stores when a later access traps. `wasm_register_loops` and `wasm_memory_loops` count compiled loops.

The [JavaScript import optimizer](../src/wasm/js_import.zig) recognizes straight-line arithmetic over i32 parameters with one i32 result. It retains JavaScript binary64 rounding and proves the input range of every conversion before generating a truncation. Observable side effects, exceptions, captured state, suspension and unsupported conversions use the dispatcher. Each specialized entry verifies the current instance's function identities, realm and remaining call depth. Other instances can use a generic native entry in the same code image. `wasm_import_sites` counts inlined call sites and `wasm_import_entries` counts transfers to the specialized image.

When all intermediate results are exact integers within the safe binary64 range, an [integer specialization](../tests/wasm-integer-imports.js) can compute the low 32 bits directly. It tracks absolute bounds through each expression, including signed and unsigned shifts. A decrementing Wasm loop can narrow a local to the interval 1 through 4,095 if that same value minus one controls the backedge and supplies the next iteration. The entry guard selects between two native loops. A larger or wrapping count still uses the original binary64 operations. `wasm_integer_imports` counts inlined integer sites and `wasm_bounded_loops` counts loops compiled with this guard.

A [direct recursive entry](../src/wasm/recursive.zig) handles small integer functions whose only calls are to themselves. It assigns registers to locals and operands, saves live values across each call and writes the result only on success. Code with observable effects, possible traps or unbounded loops cannot use this entry. After 64 levels the entry unwinds and restarts at the ordinary Wasm entry point. Frame and slot checks preserve the VM limits. `wasm_recursive_entries` records completed outer calls and `wasm_recursive_exits` records depth exits.

With at least two self-call sites and one unmodified i32 argument, this entry reuses completed results within the outer call. A 256-byte stack table holds 16 entries. Each lookup checks the entire argument and requires at least as much remaining depth as the original call had. Collisions replace entries and an exhausted call never publishes a result. The [recursion tests](../src/wasm/testdata/memo.wat) cover collisions, i64 results, depth exhaustion and reassigned arguments.

`--jit=auto` uses the configured heat threshold for Wasm. `baseline` and `optimized` request compilation immediately. `off`, an active fuel budget or a host interrupt flag uses the Wasm interpreter. The native compiler limits each function to 32,768 decoded instructions and, on AArch64, 1,024 local and stack slots. Large functions can execute in the interpreter. Runtime memory and table sizes also have [host limits](../src/wasm/memory.zig).

The `wasm_entries` counter counts transfers to native regions. A function can have many transfers. `wasm_interpreter_entries` counts invocations entering the interpreter and `wasm_interpreter_steps` counts individual dispatched instructions, including operations between two native regions. These counters are separate from JavaScript's `native_entries` and `interpreter_entries`.

## Reproducing core tests

The runner consumes the official core test scripts converted by [wasm-tools 1.264.0](https://github.com/bytecodealliance/wasm-tools/releases/tag/v1.264.0). The converter is only needed to prepare fixtures. Each `test.json` and its binaries must be in the same directory. Run these commands from the repository root with `wasm-tools` on PATH.

```sh
set -eu
base=$(mktemp -d)
for v in 2 3; do
  git clone --depth 1 --branch "wg-$v.0" https://github.com/WebAssembly/spec.git "$base/v$v"
  (
    cd "$base/v$v/test/core"
    find . -name '*.wast' | LC_ALL=C sort | while read -r testfile; do
      folder="$base/spec$v/${testfile%.wast}"
      mkdir -p "$folder"
      wasm-tools json-from-wast --wasm-dir "$folder" -o "$folder/test.json" "$testfile"
    done
  )
done
zig build wasm-spec -Doptimize=safe -- "$base/spec2" --v2 --jit=optimized
zig build wasm-spec -Doptimize=safe -- "$base/spec3" --jit=optimized
```

The tag revisions are [2.0](https://github.com/WebAssembly/spec/tree/fffc6e12fa454e475455a7b58d3b5dc343980c10/test/core) and [3.0](https://github.com/WebAssembly/spec/tree/9d36019973201a19f9c9ebb0f10828b2fe2374aa/test/core). The [runner](../tools/wasm_spec.zig) executes the binary modules and their assertions, including binary format and validation failures. Malformed text fixtures require a WAT parser. They are excluded and counted separately. The shell accepts binary modules. The checked-in `.wat` files for the [benchmark kernels](../benchmarks/wasm) can be rebuilt using `wasm-tools parse file.wat -o file.wasm`.

## JavaScript API tests

```sh
curl -fsSL 'https://raw.githubusercontent.com/web-platform-tests/wpt/5370066e7aff6272898aa4304dd48f518bc6d53e/resources/testharness.js' -o "$base/testharness.js"
echo "7a108d7cfa98ac413ddb38f82fd509fb2037dfcc25ccf466567520cbb6bdf1fa  $base/testharness.js" | sha256sum -c -
zig build wasm-api -Doptimize=safe -- "$base/v3/test/js-api" "$base/testharness.js"
```

The [shell adapter](../tools/wasm_api.js) supplies three legacy WPT assertion names. Each file runs in a fresh process. Add `--engine=/path/to/d8` to check another shell or `--filter=memory` to select paths. The limits file requires several GiB of available memory. Use `--exclude-limits` on smaller machines and report that omission with the results. The upstream assertions include legacy expectations for the arity of `WebAssembly.Exception`, multiple memories and table limits. Failures are included in the raw count.
