#!/usr/bin/env python3
"""Compare Bubali with and without --jit-background, an earlier build and d8.

Run from the repository root with no other load on the machine:
  measure.py run OUT --bubali PATH --previous PATH --d8 PATH --data DIR
  measure.py memory OUT --bubali PATH --previous PATH --d8 PATH --data DIR
  measure.py report OUT

Linux counts the memory of the launching process in a child's peak, and this
script is larger than most of the programs. The memory run therefore starts
each program from GNU time, which needs about 2 MiB.

The harness, batch sizes and inputs are those of bubali-v8-20261229."""
import argparse
from collections import defaultdict
from hashlib import sha256
import json
import math
import os
from pathlib import Path
import random
import shutil
import subprocess
import sys
import tempfile
import time
from statistics import median

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
OCTANE = "deltablue navier-stokes raytrace richards splay".split()
LIBRARIES = "acorn babel handlebars lodash marked mustache pako prettier react typescript".split()
INPUTS = {"react": ["react", "render"], "prettier": ["prettier2", "parser-babel"], "acorn": ["acorn", "acorn-source"]}
ENGINES = ("previous", "off", "on", "d8")
COPIES = 11
# Trials, logical CPUs and seed. They were set before the first run.
PHASES = {"fixed": (22, {8, 9, 10, 11}, 270101), "single": (11, {10}, 270102), "startup": (44, {8, 9, 10, 11}, 270103)}
MEMORY_TRIALS = 11
ENV = {"PATH": "/usr/bin:/bin", "TZ": "UTC", "LC_ALL": "C"}


def command(app, harness, data):
    if app == "startup":
        return ["-e", "print(42)"]
    if app in OCTANE:
        files, suite = [data / "base.js", data / f"{app}.js"], "octane"
    else:
        names = INPUTS.get(app, [app])
        files = [ROOT / "benchmarks/host.js", *(data / f"{n}.js" for n in names), ROOT / "benchmarks/libraries.js"]
        suite = "libraries"
    return [*map(str, files), str(harness), "--", suite, app, "250", "100", "1"]


def measure(cmd, cpus):
    os.sched_setaffinity(0, cpus)
    begin = time.monotonic_ns()
    child = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=ENV)
    output = child.stdout.read()
    _, status, usage = os.wait4(child.pid, 0)
    end = time.monotonic_ns()
    child.returncode = status
    if status:
        raise ValueError(f"{cmd} failed with {status}")
    return {"wall_ns": end - begin, "cpu_us": round((usage.ru_utime + usage.ru_stime) * 1e6)}, output


def run(args):
    args.out.mkdir(parents=True)
    sys.path.insert(0, str(HERE.parent / "bubali-v8-20261229"))
    import compare
    source = {"bubali": args.bubali, "previous": args.previous, "d8": args.d8}
    hashes = {k: sha256(p.read_bytes()).hexdigest() for k, p in source.items()}
    (args.out / "binaries.json").write_text(json.dumps(hashes, indent=2) + "\n")
    with tempfile.TemporaryDirectory(dir=args.scratch) as tmp, (args.out / "samples.jsonl").open("x") as log:
        tmp = Path(tmp)
        compare.prepare(tmp)
        harness = tmp / "fixed/benchmarks/measure.js"
        for name, path in source.items():
            (tmp / name).mkdir()
            for extra in ("icudtl.dat", "snapshot_blob.bin"):
                if name == "d8" and path.with_name(extra).is_file():
                    shutil.copy(path.with_name(extra), tmp / name)
            for i in range(COPIES):
                shutil.copy(path, tmp / name / f"{path.name}.{i}")
        for phase, (trials, cpus, seed) in PHASES.items():
            rng = random.Random(seed)
            apps = ["startup"] if phase == "startup" else OCTANE + LIBRARIES
            for trial in range(trials):
                for app in rng.sample(apps, len(apps)):
                    expected = None
                    for engine in rng.sample(ENGINES, len(ENGINES)):
                        kind = "bubali" if engine in ("on", "off") else engine
                        binary = tmp / kind / f"{source[kind].name}.{trial % COPIES}"
                        flags = ["--jit-background"] if engine == "on" else []
                        row, output = measure([str(binary), *flags, *command(app, harness, args.data)], cpus)
                        result = output.decode().strip() if phase == "startup" else json.loads(output)["signature"]
                        if expected not in (None, result):
                            raise ValueError(f"{app} on {engine} gave {result}, not {expected}")
                        expected = result
                        log.write(json.dumps({"phase": phase, "app": app, "trial": trial, "engine": engine, **row, "signature": result}) + "\n")
            print("measured", phase, flush=True)


def memory(args):
    sys.path.insert(0, str(HERE.parent / "bubali-v8-20261229"))
    import compare
    source = {"previous": args.previous, "off": args.bubali, "on": args.bubali, "d8": args.d8}
    known = json.loads((args.out / "binaries.json").read_text())
    for name, path in source.items():
        assert known["bubali" if name in ("on", "off") else name] == sha256(path.read_bytes()).hexdigest()
    with tempfile.TemporaryDirectory(dir=args.scratch) as tmp, (args.out / "memory.jsonl").open("x") as log:
        tmp = Path(tmp)
        compare.prepare(tmp)
        harness, peak = tmp / "fixed/benchmarks/measure.js", tmp / "peak"
        rng = random.Random(270104)
        os.sched_setaffinity(0, {8, 9, 10, 11})
        for trial in range(MEMORY_TRIALS):
            for app in rng.sample(OCTANE + LIBRARIES + ["startup"], 16):
                for engine in rng.sample(ENGINES, len(ENGINES)):
                    flags = ["--jit-background"] if engine == "on" else []
                    subprocess.run(["/usr/bin/time", "-f", "%M", "-o", peak, source[engine], *flags, *command(app, harness, args.data)],
                                   env=ENV, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                    log.write(json.dumps({"phase": "startup" if app == "startup" else "fixed", "app": app, "trial": trial,
                                          "engine": engine, "rss_kib": int(peak.read_text())}) + "\n")


def report(args):
    rows = [json.loads(x) for x in (args.out / "samples.jsonl").read_text().splitlines()]
    peaks = defaultdict(list)
    for r in map(json.loads, (args.out / "memory.jsonl").read_text().splitlines()):
        peaks[r["phase"], r["app"], r["engine"]].append(r["rss_kib"])
    assert len(peaks) == 64 and all(len(v) == MEMORY_TRIALS for v in peaks.values())
    data, signatures = defaultdict(list), defaultdict(set)
    for r in rows:
        data[r["phase"], r["app"], r["engine"]].append(r)
        signatures[r["phase"], r["app"]].add(r["signature"])
    for phase, (trials, _, _) in PHASES.items():
        for app in ["startup"] if phase == "startup" else OCTANE + LIBRARIES:
            assert len(signatures[phase, app]) == 1, app
            assert all(len(data[phase, app, e]) == trials for e in ENGINES), app
    print(f"{len(rows)} processes, all signatures agree")
    fields = (("elapsed", "wall_ns", 1e6), ("CPU", "cpu_us", 1e3), ("peak", "rss_kib", 1024))

    def sample(phase, app, engine, field):
        return peaks[phase, app, engine] if field == "rss_kib" else [r[field] for r in data[phase, app, engine]]
    rng = random.Random(1)
    for phase in PHASES:
        apps = ["startup"] if phase == "startup" else OCTANE + LIBRARIES
        print(f"\n## {phase}\n\n| Ratio | Elapsed | CPU | Peak RSS |\n| --- | ---: | ---: | ---: |")
        for top, base in (("off", "previous"), ("on", "previous"), ("on", "off"), ("previous", "d8"), ("off", "d8"), ("on", "d8")):
            cells = []
            for _, field, _ in fields:
                values = {(a, e): sample(phase, a, e, field) for a in apps for e in (top, base)}
                if not all(values.values()):
                    cells.append("")
                    continue

                def mean(pick):
                    return math.exp(sum(math.log(median(pick(values[a, top])) / median(pick(values[a, base]))) for a in apps) / len(apps))
                draws = sorted(mean(lambda v: rng.choices(v, k=len(v))) for _ in range(2000))
                cells.append(f"{mean(lambda v: v):.4f} [{draws[50]:.4f}, {draws[1949]:.4f}]")
            print(f"| {top} / {base} | " + " | ".join(cells) + " |")
        for label, field, unit in fields:
            if not sample(phase, apps[0], "on", field):
                continue
            print(f"\n{label}\n\n| Program | " + " | ".join(ENGINES) + " | on / off |\n| --- |" + " ---: |" * 5)
            for a in apps:
                m = [median(sample(phase, a, e, field)) / unit for e in ENGINES]
                print(f"| {a} | " + " | ".join(f"{x:.1f}" for x in m) + f" | {m[2] / m[1]:.3f} |")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("action", choices=("run", "memory", "report"))
    parser.add_argument("out", type=Path)
    for name in ("bubali", "previous", "d8", "data"):
        parser.add_argument("--" + name, type=lambda x: Path(x).resolve())
    parser.add_argument("--scratch", type=Path)
    args = parser.parse_args()
    {"run": run, "memory": memory, "report": report}[args.action](args)
