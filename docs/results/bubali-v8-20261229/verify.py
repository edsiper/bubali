#!/usr/bin/env python3
"""Validate the full sample matrix, compare medians and count per-program wins."""
import argparse
from collections import defaultdict
from contextlib import ExitStack
import csv
from hashlib import sha256
import json
from math import isfinite
from pathlib import Path
from random import Random
from statistics import geometric_mean, median
from zipfile import Path as ZipPath, ZipFile

from activity import LIMIT, assigned_load
from batch_cpu import ORDER
from compare import (ROUND_FILE, COPIES, HERE, PHASES, PROCESS_ENV, ROUNDS,
                     check_copies, source_hashes, suite_filters)
from residency import FIELDS, check_result

ENGINES = ("zig", "zig-previous", "v8")
LABELS = ("wall_ms", "cpu_ms", "peak_MiB", "batch_us_per_call")
LIBRARIES = {key for key in ROUNDS if key.startswith("libraries/")}
APPS = LIBRARIES | {key for key in ROUNDS if key.startswith("octane/")}


def cases(phase):
    if phase == "startup":
        return {"startup/print"}
    if phase == "load":
        return {key.replace("libraries/", "load/") for key in LIBRARIES}
    return APPS


def check_point(row, phase, case, signatures):
    assert row["failure"] is None, row
    resources = (row["wall_ns"] / 1e6, row["cpu_us"] / 1e3, row["rss_kib"] / 1024)
    assert all(isfinite(x) and x > 0 for x in resources)
    data = row["measurement"]
    key = ("main", case.replace("load/", "libraries/"))
    if phase == "startup":
        assert data is None and row["output"] is None
        return resources
    if phase == "load":
        assert data is None and row["output"]
        signature = row["output"]
        values = resources
    else:
        assert row["output"] is None
        signature = data["signature"]
        if case in ("octane/splay", "octane/navier-stokes") and phase in ("short", "interpreted", "steady"):
            key = ("short" if phase == "interpreted" else phase, case)  # Different number of state updates.
        points = data["times"]
        width = 1 if case.startswith("octane/") or case == "libraries/acorn" else 2
        calls = width if phase in ("short", "interpreted") else ROUNDS[case] * width
        assert len(points) == PHASES[phase][1]
        assert all(p["ms"] > 0 and isfinite(p["ms"]) and type(p["calls"]) is int and p["calls"] > 0 and
                   p["calls"] % width == 0 for p in points)
        assert isfinite(data["warmed"]) and type(data["warmCalls"]) is int
        assert data["warmCalls"] > 0 and data["warmCalls"] % width == 0
        rate = median(p["ms"] * 1000 / p["calls"] for p in points)
        if phase == "warm":
            if case in ("octane/splay", "octane/navier-stokes"):
                initial, count = (31, 32) if case == "octane/splay" else (14, 8)
                assert data["warmCalls"] == initial and all(p["calls"] == count for p in points)
                assert data["warmCalls"] + sum(p["calls"] for p in points) == calls
            else:
                assert data["warmed"] >= 250
            values = (rate,)  # Adaptive runs perform unequal work.
        else:
            assert all(p["calls"] == calls for p in points)
            if phase == "steady":
                assert data["warmed"] > 0 and data["warmCalls"] == calls
            else:
                assert data["warmed"] == 0 and data["warmCalls"] == width
            values = (*resources, rate)
    assert signature and signatures.setdefault(key, signature) == signature, (key, signature)
    return values


def read(stream, phase, signatures):
    trials = PHASES[phase][0]
    expected = cases(phase)
    groups = defaultdict(dict)
    for i, row in enumerate(map(json.loads, stream)):
        case = row["suite"] + "/" + row["name"]
        trial, engine = row["trial"], row["engine"]
        if phase == "interpreted":
            assert engine.endswith("-off")
            engine = engine.removesuffix("-off")
        assert case in expected and engine in ENGINES
        assert 1 <= trial <= row["planned"] == trials
        assert row["executable_copy"] == (trial - 1) % COPIES + 1
        assert row["position"] == i % len(ENGINES) + 1
        if row["position"] == 1:
            current = case, trial
        assert current == (case, trial) and trial not in groups[case, engine]
        groups[case, engine][trial] = check_point(row, phase, case, signatures)
    assert len(groups) == len(expected) * len(ENGINES)
    assert all(len(group) == trials for group in groups.values())
    return {key: [group[i] for i in range(1, trials + 1)] for key, group in groups.items()}


def ratios(medians, phase, other):
    for case in sorted(cases(phase)):
        current, ref = medians[case, "zig"], medians[case, other]
        yield tuple(x / y for x, y in zip(current, ref))


def check_activity(folder, env, batch=False):
    info = (env["batch_cpu"] if batch else env).get("activity")
    if batch:
        assert bool(info) == ("activity" in env)
    if info is None:
        return
    assert info["limit"] == LIMIT
    phases = ("steady",) if batch else env["phases"]
    prefix = "batch-" if batch else ""
    expected = [(phase, suite) for phase in phases for suite in suite_filters(phase)]
    done = 0
    for i, attempt in enumerate(info["attempts"], 1):
        phase, suite = expected[done]
        assert (attempt["phase"], attempt["suite"]) == (phase, suite)
        assert attempt["cpus"] == env["single_cpu" if phase == "single" else "cpus"]
        assert type(attempt["samples"]) is int and attempt["samples"] >= 0
        assigned = attempt["assigned"]
        for name in ("busy_ticks", "hz", "elapsed_us", "child_us"):
            assert type(assigned[name]) is int and assigned[name] >= 0
        assert assigned["hz"] > 0 and assigned["elapsed_us"] > 0
        outside, sibling = attempt["outside"], attempt["sibling"]
        assert 0 <= outside <= 1 and 0 <= sibling <= 1
        load = assigned_load(attempt["cpus"], assigned)
        assert attempt["accepted"] is (max(outside, sibling, load) <= LIMIT)
        if attempt["accepted"]:
            done += 1
        else:
            raw = (folder / f"{prefix}attempt-{i}.jsonl").read_bytes()
            assert sha256(raw).hexdigest() == attempt["sha256"]
    assert done == len(expected)


def check_residency(stream):
    """Compare medians at the highest sampled RSS, independently of wait4."""
    expected = {(case, engine, trial) for case in APPS for engine in ENGINES
                for trial in range(1, 4)}
    groups = defaultdict(list)
    rows = csv.DictReader(stream)
    assert rows.fieldnames == ["case", "trial", "engine", "observations", *FIELDS]
    for row in rows:
        key = row["case"], row["engine"]
        point = (*key, int(row["trial"]))
        assert point in expected and None not in row, point
        expected.remove(point)
        sample = tuple(int(row[field]) for field in FIELDS)
        assert int(row["observations"]) > 0 and min(sample) >= 0 and min(sample[:2]) > 0
        groups[key].append(sample)
    assert not expected, expected
    return {key: tuple(map(median, zip(*samples))) for key, samples in groups.items()}


def intervals(groups, phase, repeats=5000):
    """Resample whole trials within each case, keeping all three engines paired."""
    trials, _, seed = PHASES[phase]
    rng = Random(seed)
    results = defaultdict(list)
    programs = sorted(cases(phase))
    for _ in range(repeats):
        medians = {}
        for case in programs:
            chosen = [rng.randrange(trials) for _ in range(trials)]
            for engine in ENGINES:
                rows = groups[case, engine]
                columns = zip(*(rows[i] for i in chosen))
                medians[case, engine] = tuple(map(median, columns))
        for other in ENGINES[1:]:
            result = tuple(map(geometric_mean, zip(*ratios(medians, phase, other))))
            results[other].append(result)
    cut = repeats // 40
    return {other: [(col[cut], col[-cut - 1]) for col in map(sorted, zip(*samples))]
            for other, samples in results.items()}


def read_batch(stream, reference):
    """Compare each warmed replay with the already verified steady row."""
    groups = defaultdict(list)
    for raw, earlier in zip(stream, reference, strict=True):
        row, expected = json.loads(raw), json.loads(earlier)
        assert all(row[k] == expected[k] for k in ORDER)
        data = row["measurement"]
        check_result(data, expected)
        cpu, elapsed = row["cpu_ns"], row["elapsed_ns"]
        assert type(cpu) is type(elapsed) is int and cpu > 0 and elapsed > 0
        assert isfinite(data["warmed"]) and data["warmed"] > 0
        assert all(isfinite(p["ms"]) and p["ms"] > 0 for p in data["times"])
        # JS performance.now() can round the endpoints of each batch.
        assert sum(p["ms"] for p in data["times"]) <= elapsed / 1e6 + 1
        key = row["suite"] + "/" + row["name"], row["engine"]
        groups[key].append((row["trial"], (cpu / 1e6, elapsed / 1e6)))
    return {key: [value for _, value in sorted(points)] for key, points in groups.items()}


def report(args, groups, phase, batch=False):
    title = "batch-cpu" if batch else phase
    medians = {key: tuple(map(median, zip(*rows))) for key, rows in groups.items()}
    labels = LABELS[-1:] if phase == "warm" else LABELS[:len(next(iter(medians.values())))]
    if batch:
        labels = ("warmed_cpu_ms", "warmed_wall_ms")
    suffix = "-off" if phase == "interpreted" else ""
    if args.details:
        if args.details != title:
            return
        print("case engine", *labels)
        for case in sorted(cases(phase)):
            for engine in ENGINES:
                print(case, engine + suffix, *(f"{x:.5f}" for x in medians[case, engine]))
        return
    for other in ENGINES[1:]:
        columns = list(zip(*ratios(medians, phase, other)))
        summary = [f"{label}={geometric_mean(c):.4f}x ({sum(x < 1 for x in c)}/{len(c)})"
                   for label, c in zip(labels, columns)]
        print(title, "vs", other + suffix, *summary)
    if args.intervals and cases(phase) == APPS:
        for other, bounds in intervals(groups, phase).items():
            stats = [f"{label}=[{lo:.4f}, {hi:.4f}]" for label, (lo, hi) in zip(labels, bounds)]
            print(title, "95% interval vs", other + suffix, *stats)


def main():
    if not __debug__:
        raise RuntimeError("Run without -O so checks remain enabled")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, nargs="?", default=HERE / "runs.zip")
    parser.add_argument("--phase", choices=PHASES, action="append", help="Only check the selected phases")
    parser.add_argument("--details", choices=[*PHASES, "residency", "batch-cpu"])
    parser.add_argument("--check-source", action="store_true",
                        help="Check the working tree against the archived source and harness hashes")
    parser.add_argument("--intervals", action="store_true",
                        help="Include paired 95%% bootstrap intervals for application ratios")
    args = parser.parse_args()
    source = args.source
    signatures = {}
    total = 0
    with ExitStack() as stack:
        folder = ZipPath(stack.enter_context(ZipFile(source))) if source.is_file() else source
        env = json.loads((folder / "environment.json").read_text())
        assert env["process_environment"] == PROCESS_ENV
        manifest = (folder / "binaries.json").read_bytes()
        assert sha256(manifest).hexdigest() == env["sha256"]["binaries.json"]
        binaries = json.loads(manifest)
        if args.check_source:
            for name, actual in source_hashes().items():
                assert env["sha256"].get(name) == actual, name
        check_copies(env, binaries)
        check_activity(folder, env)
        assert all(len(value) == 64 and int(value, 16) for value in binaries.values())
        original = json.loads((ROUND_FILE.parent / "environment.json").read_text())["sha256"]
        assert all(env["sha256"][k] == v for k, v in original.items() if k.startswith("data/"))
        if not args.phase:
            assert env["phases"].keys() == env["raw_sha256"].keys() == PHASES.keys()
        for phase in args.phase or PHASES:
            trials, samples, seed = PHASES[phase]
            assert env["phases"][phase] == [trials, samples, seed], phase
            path = folder / (phase + ".jsonl")
            assert sha256(path.read_bytes()).hexdigest() == env["raw_sha256"][phase], phase
            with path.open("rb") as data:
                groups = read(data, phase, signatures)
            total += trials * len(groups)
            report(args, groups, phase)
            if phase == "steady" and ("batch_cpu" in env or args.details == "batch-cpu"
                                      or (folder / "batch-cpu.jsonl").is_file()):
                check_activity(folder, env, batch=True)
                info = env["batch_cpu"]
                cpu = (folder / "batch-cpu.jsonl").read_bytes()
                assert sha256(cpu).hexdigest() == info["sha256"]
                script = (folder / "batch-cpu.js").read_bytes()
                assert sha256(script).hexdigest() == info["script_sha256"]
                with path.open("rb") as reference:
                    replays = read_batch(cpu.splitlines(), reference)
                report(args, replays, phase, batch=True)
                print(trials * len(replays), "verified warmed CPU replays")
        samples = folder / "residency.csv"
        if samples.is_file() or args.details == "residency" or "residency" in env:
            assert sha256(samples.read_bytes()).hexdigest() == env["residency"]["sha256"]
            with samples.open("r", newline="") as stream:
                components = check_residency(stream)
            if args.details == "residency":
                print("case engine", *(name + "_KiB" for name in FIELDS))
                for (case, engine), counts in sorted(components.items()):
                    print(case, engine, *counts)
            elif not args.details:
                for other in ENGINES[1:]:
                    for i, name in enumerate(FIELDS[:2]):
                        values = [components[k, "zig"][i] / components[k, other][i] for k in sorted(APPS)]
                        print("sampled", name, "vs", other,
                              f"{geometric_mean(values):.4f}x ({sum(x < 1 for x in values)}/{len(values)})")
            print(len(components) * 3, "verified separate RSS samples")
    print(total, "verified process records")


if __name__ == "__main__":
    main()
