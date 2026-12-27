# Initial release validation

The first release was tested with Zig 0.17.1 on Linux x86-64. AArch64 results are from QEMU user-mode emulation, with separate machine code generated for that target. See [reproduction instructions](testing.md) and the [WebAssembly guide](wasm.md).

## ECMAScript

The reference is [Test262 at 2d7b22a](https://github.com/tc39/test262/tree/2d7b22ad527737bf5017469aacffb5fa7ba19c60). The test selection contains 54,110 JavaScript files, excluding fixtures. Scripts can contribute both default and strict variants. It includes Intl, staging, modules, async tests and agents. There are no status overrides or feature exclusions. An independent YAML check matched the 103,968 variant names and strictness modes in the optimized run with no duplicates or omissions.

The engine ran on eight shards with `--fuel=0`. Each JS JIT run used `--require-native`. In the table, native entries count transfers into emitted JS code and include the harness. They do not count helpers written in Zig as separately compiled functions. An optimized guard failure can transfer to baseline code. The interpreter column counts JS function entries, including harness execution, and excludes the separate Wasm dispatcher.

| Build | Execution | Passed | Native entries | Interpreter entries | Transfers at loop headers | Deoptimizations |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Safe | Auto | 103,968 / 103,968 | 125,184,640 | 0 | 9,948 | 1,534 |
| Safe | Baseline | 103,968 / 103,968 | 156,560,022 | 0 | 0 | 0 |
| Safe | Optimized | 103,968 / 103,968 | 125,818,978 | 0 | 14,411 | 43,022 |
| Safe | Optimized with `--gc-interval=64` | 103,968 / 103,968 | 108,827,907 | 0 | 14,411 | 43,022 |
| Safe | Interpreter | 103,968 / 103,968 | 0 | 156,004,257 | 0 | 0 |
| Fast | Auto | 103,968 / 103,968 | 124,500,585 | 0 | 9,948 | 1,534 |
| Fast | Optimized | 103,968 / 103,968 | 126,012,107 | 0 | 14,411 | 43,022 |

The counters can vary as the suites include time-dependent code. The interpreter and native counters confirm that both execution paths were exercised. For raw counts see [the runner summaries](validation.txt).

## Other checks

| Check | Results |
| --- | --- |
| Zig tests | 171 engine tests on each architecture and five tool tests on x86-64 |
| Shell differential | 192 / 192 comparisons to V8 d8 across 48 scripts, 170,059 lines of reference output. Another 192 / 192 with `--gc-interval=64`. |
| Compatibility table | 1,058 / 1,058 in both timer configurations |
| TC39 parser tests | 5,350 / 5,363 historical expectations. All 3,966 positive cases passed. d8 accepted the same 13 historical negatives. Of 1,983 normalized tree pairs, 1,946 matched and Acorn also distinguished all 37 other pairs. |
| V8 mjsunit selections | 630 / 634 and 296 / 301 |
| V8 Intl | 312 / 319 |
| Unicode break tests | 766 / 766 grapheme, 1,944 / 1,944 word, 512 / 512 sentence, 19,338 / 19,338 line |
| Default collation | 208,070 / 208,070 non-ignorable, 229,860 / 229,860 shifted |
| WebAssembly 2.0 core | 52,915 / 52,915 binary module and action checks on each architecture. Excluded 1,091 text-only modules. |
| WebAssembly 3.0 core | 63,970 / 63,970 binary module and action checks on each architecture. Excluded 1,229 text-only modules. |
| WebAssembly 3.0 JS API | 1,192 / 1,200 assertions across 48 files, zero harness errors |

## Compatibility differences

These results describe the tested revisions. Tests can miss cases, and the raw V8 and WebAssembly suites include expectations that differ from other specifications or proposal versions. All differences below count as failures in the reported denominators.

* The first mjsunit selection differs on legacy sloppy block functions, Proxy lookup counts inside `with`, the inclusion of iterator chunking methods, and an ignore-case test for builds without internationalization. See the TC39 tests for [sloppy block functions](https://github.com/tc39/test262/blob/2d7b22ad527737bf5017469aacffb5fa7ba19c60/test/annexB/language/function-code/block-decl-nested-blocks-with-fun-decl.js) and [Proxy environment lookups](https://github.com/tc39/test262/blob/2d7b22ad527737bf5017469aacffb5fa7ba19c60/test/language/statements/with/get-binding-value-idref-with-proxy-env.js).
* The extended selection differs on trailing Base64 input, source text for long functions, inferred class names during static initialization, the `WebAssembly.Module` prototype chain and experimental string reference diagnostics.
* Intl differences cover the GMT, Zulu and America/Nuuk names, Arabic date rendering before the Islamic era and two cases expecting implementation-specific exceptions. See [time zone identifiers](https://github.com/tc39/test262/blob/2d7b22ad527737bf5017469aacffb5fa7ba19c60/test/intl402/DateTimeFormat/timezone-case-insensitive.js), [era formatting](https://github.com/tc39/test262/blob/2d7b22ad527737bf5017469aacffb5fa7ba19c60/test/intl402/DateTimeFormat/prototype/formatToParts/era.js) and [locale data](locale-data.md).
* The WebAssembly API tests expect `WebAssembly.Exception.length` to be 1. Bubali reports 2. Three cases expect a single-memory limit. Four more expect oversized tables to pass validation and fail later at instantiation. Bubali supports multiple memories and rejects the oversized initial table during compilation. See the [3.0 interface source](https://github.com/WebAssembly/spec/blob/9d36019973201a19f9c9ebb0f10828b2fe2374aa/document/js-api/index.bs).
* In strict scripts Bubali captures the left-hand reference before evaluating the right-hand expression. A previously unresolved assignment such as `u = (globalThis.u = 2)` still throws. A writable inherited property can instead produce an own global property. These cases differ from d8 16.2.68. See [assignment evaluation](https://tc39.es/ecma262/multipage/ecmascript-language-expressions.html#sec-assignment-operators-runtime-semantics-evaluation) and [PutValue](https://tc39.es/ecma262/multipage/ecmascript-data-types-and-values.html#sec-putvalue).
