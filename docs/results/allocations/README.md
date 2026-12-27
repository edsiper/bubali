# Can the engine remove the array?

**Zig took the least time on all three temporary-array cases. V8 led when JavaScript kept the array alive.** Each result held in all seven paired trials. This is a follow-up with a newer Zig build than the [second comparison](../../comparison-rc2.md).

Median time in microseconds per 512-record operation, lower is better.

| Use of the 512 records | Bubali | Bump Rust | V8 |
| --- | ---: | ---: | ---: |
| Read once with `for…of` | **0.189** | 3.984 | 2.399 |
| Read once by index | **0.164** | 3.489 | 1.975 |
| Include fractional coordinates | **0.670** | 3.973 | 2.547 |
| Publish the array globally | 6.244 | 335.634 | **2.482** |

The [Zig optimizer](../../../src/jit_fusion.zig) can replace the temporary array and its records with numeric values. For exact integer inputs it can also reduce the summation to a formula. A fractional input exercises the loop. Keeping the array reachable after each return requires it to exist, and the [retained case](../../../benchmarks/allocations.js) verifies distinct records across calls. V8 was 2.52× as fast as Zig there. The 12.71× Zig advantage on the original case measures removal of work and cannot predict general allocation throughput.

## Reproduction

The [benchmark instructions](../../benchmarks.md#temporary-and-retained-arrays) give the command. The run used logical CPU 4 of the same Ryzen 9 7940HS system, UTC, the C locale, seven new processes per case and engine, a 250 ms warmup target, seven 100 ms samples and order seed 4367. It ran on 20 December 2026 from 12:37:20 to 12:38:48 UTC. Other work on this shared machine can affect timings. All 84 processes passed with 588 measurements. The three engines agreed on both seed checksums in every case.

Zig 0.17.1 compiled the [engine sources](zig-source.sha256) with `-Doptimize=fast`. Rust and d8 16.2.68 are the [same snapshots used for the second comparison](../rc2/README.md). The [checksums](inputs.sha256) identify all three binaries, the runner and the scripts. The source project for Rust was still changing.

Compare the [raw trials](trials.jsonl.gz) with the [medians, variability, RSS and CPU time](medians.tsv).

```sh
dir=docs/results/allocations
gzip -dc "$dir/trials.jsonl.gz" > /tmp/bubali-allocation.jsonl
zig build report -- /tmp/bubali-allocation.jsonl | diff -u "$dir/medians.tsv" -
```
