#!/usr/bin/env python3
"""Measure cold loads of four libraries and single string operations.

Run from the repository root with no other load on the machine:
  measure.py run OUT --bubali PATH --previous PATH --d8 PATH --data DIR
  measure.py report OUT

The 15 applications use ../allocation/measure.py. This script shares its
harness, and takes time and peak memory from separate processes too."""
import argparse
from collections import defaultdict
import importlib.util
import json
import math
from pathlib import Path
import random
from statistics import median
import sys
import tempfile

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("suite", HERE.parent / "allocation/measure.py")
suite = importlib.util.module_from_spec(spec)
spec.loader.exec_module(suite)

ENGINES = suite.ENGINES
LOADS = ("typescript", "babel", "acorn", "lodash")
TRIALS, MEMORY_TRIALS, STRING_TRIALS = 20, 6, 5


def run(args):
    args.out.mkdir(parents=True, exist_ok=True)
    paths = {e: str(getattr(args, e)) for e in ENGINES}
    rng = random.Random(270102)
    expected = {}

    def check(key, value):
        if expected.setdefault(key, value) != value:
            raise ValueError(f"{key} gave {value}, not {expected[key]}")

    with tempfile.TemporaryDirectory() as tmp, (args.out / "loads.jsonl").open("x") as log:
        for phase, trials in (("time", TRIALS), ("memory", MEMORY_TRIALS)):
            for trial in range(trials):
                for app in rng.sample(LOADS, len(LOADS)):
                    files = suite.command(app, Path("benchmarks/load.js"), args.data)
                    files = files[:files.index("--")] + ["--", "libraries", app]
                    for engine in rng.sample(ENGINES, len(ENGINES)):
                        cmd = [paths[engine], *files]
                        row, output = suite.watch(cmd, Path(tmp) / "peak") if phase == "memory" else suite.measure(cmd, suite.CPUS)
                        check(app, output.decode().strip())
                        log.write(json.dumps({"app": app, "trial": trial, "engine": engine, **row}) + "\n")
    with (args.out / "strings.jsonl").open("x") as log:
        for trial in range(STRING_TRIALS):
            for engine in rng.sample(ENGINES, len(ENGINES)):
                _, output = suite.measure([paths[engine], str(HERE / "strings.js")], suite.CPUS)
                times = {}
                for name, time, value in json.loads(output):
                    check(name, value)
                    times[name] = round(time, 4)
                log.write(json.dumps({"trial": trial, "engine": engine, "us": times}) + "\n")


def report(args):
    data = defaultdict(list)
    for line in (args.out / "loads.jsonl").read_text().splitlines():
        row = json.loads(line)
        for field in ("wall_ns", "cpu_us", "rss_kib"):
            if field in row:
                data[row["app"], row["engine"], field].append(row[field])
    fields = (("Elapsed ms", "wall_ns", 1e6), ("CPU ms", "cpu_us", 1e3), ("Peak MiB", "rss_kib", 1024))
    print("| Load | " + " | ".join(f"{n} | ratio | d8" for n, *_ in fields) + " |\n| --- |" + " ---: |" * 9)
    means = [[], [], []]
    for app in LOADS:
        cells = []
        for i, (_, field, unit) in enumerate(fields):
            old, new, d8 = (median(data[app, e, field]) / unit for e in ENGINES)
            means[i].append((new / old, new / d8))
            cells.append(f"{old:.1f} → {new:.1f} | {new / old:.3f} | {d8:.1f}")
        print(f"| {app} | " + " | ".join(cells) + " |")
    for i, (name, *_) in enumerate(fields):
        print(f"{name}:", *(f"{math.exp(sum(math.log(r[k]) for r in means[i]) / len(LOADS)):.3f} vs {base}" for k, base in enumerate(("previous", "d8"))))
    times = defaultdict(list)
    for line in (args.out / "strings.jsonl").read_text().splitlines():
        row = json.loads(line)
        for name, time in row["us"].items():
            times[name, row["engine"]].append(time)
    print("\n| Operation, µs | Previous | This change | Ratio | d8 |\n| --- |" + " ---: |" * 4)
    for name in dict.fromkeys(n for n, _ in times):
        old, new, d8 = (median(times[name, e]) for e in ENGINES)
        print(f"| {name} | {old:.2f} | {new:.2f} | {new / old:.2f} | {d8:.2f} |")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("action", choices=("run", "report"))
    parser.add_argument("out", type=Path)
    for name in (*ENGINES, "data"):
        parser.add_argument("--" + name, type=lambda x: Path(x).resolve())
    args = parser.parse_args()
    {"run": run, "report": report}[args.action](args)
