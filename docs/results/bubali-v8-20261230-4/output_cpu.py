#!/usr/bin/env python3
"""Replay the three warmed batches with full string comparisons instead of timed checksums."""
import argparse
from contextlib import ExitStack
from datetime import datetime, timezone
from hashlib import sha256
import json
from pathlib import Path
from statistics import geometric_mean, median
import subprocess
import sys
from zipfile import Path as ZipPath, ZipFile

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "bubali-v8-20261229"))

import activity
import batch_cpu
from compare import PHASES, digest, suite_filters
from residency import check_result, inputs, staged_binary, validate_replay
from verify import ENGINES, check_activity, read, read_batch, ratios

# Acorn checks its tree in finish(). Pako checks an inflate round trip.
STRINGS = {"babel", "handlebars", "lodash", "marked", "mustache", "prettier", "react", "typescript"}


def replace(source, old, new):
    if source.count(old) != 1:
        raise ValueError(f"Unexpected harness source at {old!r}")
    return source.replace(old, new)


def transform(libraries, measure):
    """Keep one reference and the last output per input. Check every call."""
    start = libraries.index("    function checksum(str)")
    end = libraries.index("    function rows(", start)
    checksum = libraries[start:end]
    libraries = replace(libraries, checksum, "    function checksum(str) { return str; }\n")
    measure = replace(measure, "    const expected = inputs.map(x => fn(x));", checksum.replace("function checksum", "function outputSignature") + """
    const reference = inputs.map(x => fn(x));
    const observed = reference.slice();
    const expected = reference.map(s => s.length);""")
    measure = replace(measure, "total = (total + (fn(inputs[i]) | 0)) | 0;", """const output = fn(inputs[i]);
                if (output !== reference[i]) throw Error("Output changed");
                observed[i] = output;
                total = (total + output.length) | 0;""")
    # Keep the original signature and compute it beyond the final barrier.
    measure = replace(measure, 'const signature = finish ? finish() : expected.join(":");',
                      'const signature = observed.map(outputSignature).join(":");')
    return libraries, measure


def replay(folder, data, row, env):
    if row["suite"] != "libraries" or row["name"] not in STRINGS:
        return batch_cpu.replay(folder, env, data, folder / "batch-cpu.js", row)
    suite, name = row["suite"], row["name"]
    scripts = inputs(data, suite, name)
    scripts[-1] = folder / "output/libraries.js"
    cmd = ["taskset", "-c", env["cpus"], staged_binary(folder, env, row), *scripts,
           folder / "output/measure.js", "--", suite, name, "250", "100", str(PHASES["steady"][1])]
    point = batch_cpu.measure(cmd, folder / "steady")
    check_result(point["measurement"], row)
    return {**{key: row[key] for key in batch_cpu.ORDER}, **point}


def compare_outputs(folder, data, env, samples):
    """Compare the full strings across all three shells outside the timed runs."""
    records = {}
    for name in sorted(STRINGS):
        scripts = inputs(data, "libraries", name)
        scripts[-1] = folder / "output/libraries.js"
        reference = None
        for engine in ENGINES:
            row = next(row for row in samples if row["engine"] == engine and row["name"] == name)
            cmd = ["taskset", "-c", env["cpus"], staged_binary(folder, env, row), *scripts,
                   "-e", "print(JSON.stringify(libraryWorkload.inputs.map(x => libraryWorkload.fn(x))))",
                   "--", "libraries", name]
            raw = subprocess.check_output(cmd, cwd=folder / "steady")
            result = json.loads(raw)
            if not result or not isinstance(result, list) or not all(isinstance(x, str) for x in result):
                raise ValueError(f"Unexpected output type for {name} on {engine}")
            if reference is None:
                reference = result
            elif reference != result:
                raise ValueError(f"Different output on {engine} for {name}")
            records[name, engine] = [sha256(x.encode("utf-16le", "surrogatepass")).hexdigest()
                                     for x in result]
    return {name: {engine: records[name, engine] for engine in ENGINES} for name in sorted(STRINGS)}


def run(folder, data):
    env = validate_replay(folder, data, "steady")
    if digest(folder / "batch-cpu.js") != env["batch_cpu"]["script_sha256"]:
        raise ValueError("The warmed CPU harness changed")
    libraries, measure = transform((folder / "steady/benchmarks/libraries.js").read_text(),
                                   (folder / "batch-cpu.js").read_text())
    out = folder / "output"
    out.mkdir()
    (out / "libraries.js").write_text(libraries)
    (out / "measure.js").write_text(measure)
    meta = {"start_utc": datetime.now(timezone.utc).isoformat()}
    samples = [json.loads(line) for line in (folder / "steady.jsonl").read_text().splitlines()]
    attempts = []
    if "activity" in env:
        meta["activity"] = {"limit": activity.LIMIT, "attempts": attempts}
        activity.wait_for_idle(env["cpus"])
    with (out / "samples.jsonl").open("xb") as stream:
        for suite in suite_filters("steady"):
            rows = [row for row in samples if row["suite"] + "/" == suite]
            while True:
                observer = activity.Observer(env["cpus"])
                batch = bytearray()
                for row in rows:
                    point = replay(folder, data, row, env)
                    batch.extend((json.dumps(point, separators=(",", ":")) + "\n").encode())
                    observer.sample()
                attempts.append(dict(phase="steady", suite=suite, **observer.finish()))
                if "activity" not in meta or attempts[-1]["accepted"]:
                    stream.write(batch)
                    break
                rejected = out / f"batch-attempt-{len(attempts)}.jsonl"
                rejected.write_bytes(batch)
                attempts[-1]["sha256"] = digest(rejected)
                print("Competing load, repeating", suite, flush=True)
                activity.wait_for_idle(env["cpus"])
    meta["outputs"] = compare_outputs(folder, data, env, samples)
    meta["end_utc"] = datetime.now(timezone.utc).isoformat()
    meta["sha256"] = {name: digest(out / name) for name in ("libraries.js", "measure.js", "samples.jsonl")}
    (out / "manifest.json").write_text(json.dumps(meta, indent=2) + "\n")


def verify(folder, source_root):
    env = json.loads((folder / "environment.json").read_text())
    out = folder / "output"
    info = json.loads((out / "manifest.json").read_text())
    check_activity(out, dict(env, batch_cpu=info), batch=True)
    assert set(info["outputs"]) == STRINGS
    for outputs in info["outputs"].values():
        assert set(outputs) == set(ENGINES)
        first = outputs[ENGINES[0]]
        assert len(first) == 2 and all(len(bytes.fromhex(x)) == 32 for x in first)
        assert all(value == first for value in outputs.values())
    print(sum(len(r[ENGINES[0]]) for r in info["outputs"].values()), "full output digests agree across all engines")
    for name in ("libraries.js", "measure.js", "samples.jsonl"):
        assert sha256((out / name).read_bytes()).hexdigest() == info["sha256"][name]
    if source_root:
        libraries = (source_root / "benchmarks/libraries.js").read_bytes()
        harness = (folder / "batch-cpu.js").read_bytes()
        assert sha256(libraries).hexdigest() == env["sha256"]["benchmarks/libraries.js"]
        assert sha256(harness).hexdigest() == env["batch_cpu"]["script_sha256"]
        generated = transform(libraries.decode(), harness.decode())
        assert generated == ((out / "libraries.js").read_text(), (out / "measure.js").read_text())
    steady = (folder / "steady.jsonl").read_bytes()
    assert sha256(steady).hexdigest() == env["raw_sha256"]["steady"]
    read(steady.splitlines(), "steady", {})
    groups = read_batch((out / "samples.jsonl").read_bytes().splitlines(), steady.splitlines())
    medians = {key: tuple(map(median, zip(*points))) for key, points in groups.items()}
    print(sum(map(len, groups.values())), "replays matched the steady signatures and counts")
    print("CPU and elapsed ratios against each reference")
    for other in ENGINES[1:]:
        cpu, elapsed = map(geometric_mean, zip(*ratios(medians, "steady", other)))
        print(f"all vs {other} {cpu:.6f} {elapsed:.6f}")
        for case in sorted({case for case, _ in groups}):
            values = [x / y for x, y in zip(medians[case, "zig"], medians[case, other])]
            print(case, other, *(f"{x:.6f}" for x in values))


def main():
    if not __debug__:
        raise RuntimeError("Run without -O so verification checks remain enabled")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, nargs="?", default=HERE / "runs.zip")
    parser.add_argument("--data", type=Path, help="Run a new replay in a completed comparison directory")
    parser.add_argument("--check-source", action="store_true",
                        help="Verify the replay scripts against the harness in the working tree")
    args = parser.parse_args()
    source = args.source.resolve()
    if args.data:
        run(source, args.data.resolve())
    with ExitStack() as stack:
        folder = ZipPath(stack.enter_context(ZipFile(source))) if source.is_file() else source
        verify(folder, Path.cwd() if args.check_source else None)


if __name__ == "__main__":
    main()
