# Vector text, JSON and source scanning, January 2, 2027

String searches, case conversion, `trim`, JSON strings and the lexer now work on blocks of 16 or 32 bytes with Zig's portable vectors. Searches in long strings are **5 to 45 times faster**, long JSON strings take about a third of the time to parse, and loading four libraries takes **2.1% less time**. The 15 applications neither gain nor lose, and peak memory is unchanged.

"Previous" is Bubali at `ad2b5d1`. d8 is version 16.2.68 with its default settings.

## Strings and JSON

Median of five processes, each with the best of 12 rounds, in microseconds. [strings.js](strings.js) has all 38 operations.

| Operation | Previous | This change | Ratio | d8 |
| --- | ---: | ---: | ---: | ---: |
| `indexOf`, no match in 240 KB | 143.7 | 3.2 | 0.02× | 2.6 |
| `lastIndexOf`, no match in 240 KB | 129.4 | 2.8 | 0.02× | 59.9 |
| `indexOf` in Unicode text | 44.2 | 1.3 | 0.03× | 30.0 |
| `indexOf` in 1,000 strings of 24 bytes | 26.8 | 10.3 | 0.39× | 8.0 |
| `split(", ")`, 240 KB | 342.9 | 105.5 | 0.31× | 43.0 |
| `replaceAll` of a word, 240 KB | 418.2 | 128.3 | 0.31× | 75.7 |
| `toLowerCase`, 240 KB | 88.5 | 17.9 | 0.20× | 31.7 |
| `trim`, 6 KB of spaces | 2.6 | 0.12 | 0.05× | 2.0 |
| `trim`, 1,000 strings of 24 bytes | 49.3 | 24.6 | 0.50× | 4.6 |
| `JSON.parse`, long strings | 142.5 | 47.7 | 0.33× | 22.6 |
| `JSON.parse`, 400 records | 78.6 | 79.5 | 1.01× | 83.9 |
| `JSON.stringify`, 400 records | 56.9 | 47.3 | 0.83× | 82.1 |
| `JSON.stringify`, long strings | 260.9 | 164.4 | 0.63× | 175.3 |
| Compile a template literal of 3 KB | 13.3 | 3.3 | 0.25× | 9.9 |
| Append to 90 KB of Unicode text | 28.1 | 31.4 | 1.12× | 0.0 |

The last row is the only loss above 5%. d8 delays that work until the string is read.

## Cold loads

A new process loads the library, runs each input once and exits. Medians of 20 processes for time and 6 for memory.

| Library | Elapsed, ms | Ratio | d8 | CPU, ms | Ratio | d8 | Peak, MiB | Ratio | d8 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| TypeScript | 213.9 → 211.0 | 0.986× | 122.1 | 213.7 → 210.8 | 0.986× | 175.8 | 60.2 → 60.2 | 0.999× | 64.5 |
| Babel | 189.3 → 187.5 | 0.991× | 117.5 | 189.0 → 187.2 | 0.991× | 158.5 | 45.6 → 45.6 | 1.000× | 52.0 |
| Acorn | 68.6 → 68.7 | 1.001× | 33.2 | 68.5 → 68.5 | 1.001× | 64.2 | 19.8 → 19.7 | 0.996× | 42.3 |
| Lodash | 11.3 → 10.6 | 0.941× | 17.0 | 11.1 → 10.4 | 0.933× | 19.7 | 11.1 → 10.9 | 0.988× | 34.8 |
| Geometric mean | | **0.979×** | | | **0.977×** | | | 0.996× | |

## Applications

Geometric means over 15 applications, 24 processes each for time and 8 for memory, with 95% bootstrap intervals.

| Ratio | Elapsed | CPU | Peak memory |
| --- | ---: | ---: | ---: |
| This change / previous | 1.002 [1.001, 1.004] | 1.002 [1.001, 1.004] | 0.998 [0.998, 0.999] |
| Previous / d8 | 1.797× | 1.164× | 0.332× |
| This change / d8 | 1.801× | 1.167× | 0.331× |

These intervals cover the runs of one pair of executables. Moving the same machine code by a few bytes changes single applications by up to 3.6%. A second test therefore compared four builds of each version with 0, 40, 2,100 and 9,000 bytes of padding. **CPU time was 1.001 [0.999, 1.004]**, so there is no measurable change. TypeScript gained 1.3%. Handlebars lost 1.3% and Mustache 1.2%, less than their spread between builds of the same version.

## Changes to the first version

Measuring more cases than the first version had showed some losses, which were fixed before merging:

- A new loop for white space made `JSON.parse` of ordinary records 10 to 14% slower. The old loop is back.
- Searching for one byte took twice as long in long strings. It uses the standard library again.
- Strings of 16 to 31 bytes fell back to single bytes with 32-byte vectors. JSON and case conversion now use narrower blocks for them.
- Counting code units in short strings keeps the plain loop. A version with more block sizes cost Mustache 4.5%.

## Method

The machine has an AMD Ryzen 9 9955HX and runs Linux. All processes agreed on their results. [measure.py](measure.py) repeats the loads and string operations, and [the allocation script](../allocation/measure.py) the applications:

```sh
python3 docs/results/simd/measure.py report docs/results/simd
python3 docs/results/allocation/measure.py report docs/results/simd
python3 docs/results/simd/layouts.py docs/results/simd/layouts.jsonl
```

## Checks

| Check | Result |
| --- | --- |
| Zig tests, x86-64, safe and debug | all passed (1,268 and 1,234) |
| Zig tests, AArch64 under QEMU, safe and debug | all passed (1,267 and 1,233) |
| Test262, `auto` and `optimized` with `--require-native` | 103,968 variants each, no failures |
| Test262, `auto` with `--jit-background`, also with a tier threshold of 2 | 103,968 variants each, no failures |
| JavaScript tests, four modes against the interpreter | 1,160 of 1,160 |
| JavaScript tests against d8, five modes | 1,450 of 1,450 |
| JavaScript tests on AArch64 against d8, also with `--jit-background` and `--jit-background=check` | no failures |
| Sandbox | 379 checks and 120 seconds of fuzzing, no failures |

New tests compare the helpers with scalar versions on 6,000 random inputs, half of them malformed, and [text blocks](../../../tests/text-blocks.js) compares searches, trimming, JSON and source scanning with plain loops around the block sizes.
