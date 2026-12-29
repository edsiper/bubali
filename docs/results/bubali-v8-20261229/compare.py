#!/usr/bin/env python3
"""Run three standalone engines through the repository's native benchmark driver."""
import argparse
from datetime import datetime, timezone
from hashlib import sha256
import json
import os
import platform
from pathlib import Path
import shutil
import subprocess

import activity

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
ROUND_FILE = HERE.parent / "bubali-v8-20261227/rounds.json"
ROUNDS = json.loads(ROUND_FILE.read_text())
COPIES = 11
# Process initialization can influence the allocator's choice of free lists.
# Start all three engines with the same small, reproducible environment.
PROCESS_ENV = {"PATH": "/usr/bin:/bin", "TZ": "UTC", "LC_ALL": "C"}


# Each group has its own seed and fresh processes. A round visits every input.
# Keep the counts fixed independently of which engine is faster.
PHASES = {
    "startup": (41, 1, 282100),
    "load": (11, 1, 282110),
    "short": (11, 1, 282190),
    "interpreted": (7, 1, 282460),
    "fixed": (11, 1, 282120),
    "single": (7, 1, 282130),
    "steady": (7, 3, 282170),
    "warm": (7, 7, 282180),
}


def prepare(work):
    """Keep setup, check calls, batch, signatures and teardown from measure.js."""
    original = ROOT / "benchmarks"
    prefix, marker, _ = (original / "measure.js").read_text().partition("    let warmCalls =")
    if not marker:
        raise ValueError("Cannot locate the adaptive timer")
    prefix += "    const counts = " + ROUND_FILE.read_text().strip() + ";\n" + """
    const rounds = counts[suite + "/" + name];
    if (!Number.isSafeInteger(rounds) || rounds < 1) throw Error("Missing rounds");
"""
    fixed = prefix + """    const point = batch(rounds);
    const signature = finish ? finish() : expected.join(":");
    print(JSON.stringify({signature, warmed:0, warmCalls:inputs.length, times:[point]}));
})(arguments);
"""
    if sha256(fixed.encode()).hexdigest() != "8310648fe0880110834e3ba924e8f54d25735eba6abad1e7384a3447fe211ea6":
        raise ValueError("The frozen harness differs from the original comparison")
    # A short process makes the normal check pass and one timed pass.
    # Keep it separate from the historical fixed amounts of work.
    short = fixed.replace("const point = batch(rounds);", "const point = batch(1);")
    steady = prefix + """    const warm = batch(rounds);
    const times = [];
    for (let i = 0; i < samples; ++i) times.push(batch(rounds));
    const signature = finish ? finish() : expected.join(":");
    print(JSON.stringify({signature, warmed:warm.ms, warmCalls:warm.calls, times}));
})(arguments);
"""
    scripts = {"short": short, "fixed": fixed, "steady": steady}
    for name, harness in scripts.items():
        folder = work / name / "benchmarks"
        folder.mkdir(parents=True)
        for path in original.iterdir():
            if path.name != "measure.js":
                (folder / path.name).symlink_to(path)
        (folder / "measure.js").write_text(harness)


def warm_file(path):
    """Populate the page cache without variable read-ahead on fresh copies."""
    digest = sha256()
    page = os.sysconf("SC_PAGE_SIZE")
    with path.open("rb", buffering=0) as src:
        os.posix_fadvise(src.fileno(), 0, 0, os.POSIX_FADV_RANDOM)
        while block := src.read(page):
            digest.update(block)
    return digest.hexdigest()


def copy_name(name, index):
    return name if index == 1 else f"{name}.{index}"


def stage_engines(args):
    """Give all engines independent copies with the same page preparation."""
    binary = {role: getattr(args, role) for role in ("current", "stock", "d8")}
    hashes = {}
    expected = {}

    def stage(role, source, index=1):
        if source not in expected:
            expected[source] = digest(source)
        key = role + "/" + copy_name(source.name, index)
        target = args.out / "bin" / key
        # A hard link would share the same cached pages. Apply hints only
        # to these private files. All copying and reads precede timing.
        with source.open("rb") as src, target.open("xb") as dst:
            shutil.copyfileobj(src, dst, length=1 << 20)
            dst.flush()
            os.fsync(dst.fileno())
            os.posix_fadvise(dst.fileno(), 0, 0, os.POSIX_FADV_DONTNEED)
        hashes[key] = warm_file(target)
        if hashes[key] != expected[source]:
            raise ValueError(f"Copy failed for {source}")
        if source == binary[role]:
            target.chmod(0o755)

    roles = list(binary)
    for role in roles:
        (args.out / "bin" / role).mkdir(parents=True)
    for name in ("icudtl.dat", "snapshot_blob.bin"):
        sidecar = args.d8.with_name(name)
        if sidecar.is_file():
            stage("d8", sidecar)
    for index in range(1, COPIES + 1):
        for role in roles:
            stage(role, binary[role], index)
        roles = roles[1:] + roles[:1]
    for role, path in binary.items():
        setattr(args, role, args.out / "bin" / role / path.name)
    (args.out / "binaries.json").write_text(json.dumps(hashes, indent=2) + "\n")


def check_copies(env, hashes):
    """Check that every selected executable has the same digest as copy one."""
    if env["copies"] != COPIES or set(env["executables"]) != {"current", "stock", "d8"}:
        raise ValueError("Unexpected executable schedule")
    extra = set(hashes)
    for role, name in env["executables"].items():
        if not name or Path(name).name != name:
            raise ValueError("Invalid executable name")
        key = role + "/" + name
        for i in range(1, COPIES + 1):
            other = copy_name(key, i)
            if hashes[other] != hashes[key]:
                raise ValueError(f"Different executable in {other}")
            extra.remove(other)
    if extra - {"d8/icudtl.dat", "d8/snapshot_blob.bin"}:
        raise ValueError("Unexpected file in executable manifest")


def digest(path):
    return sha256(path.read_bytes()).hexdigest()


def source_hashes():
    """Hash the source tree and the drivers that define the workloads."""
    files = [ROOT / "build.zig", ROOT / "tools/benchmarks.txt", ROOT / "tools/bench.zig", ROOT / "tools/child.zig",
             *sorted((ROOT / "benchmarks").glob("*.js")), *sorted((ROOT / "benchmarks/wasm").glob("*.wasm")),
             ROUND_FILE, *sorted(HERE.glob("*.py"))]
    hashes = {str(path.relative_to(ROOT)): digest(path) for path in files}
    source = sha256()
    for path in sorted((ROOT / "src").rglob("*.zig")):
        source.update((str(path.relative_to(ROOT)) + "\0" + digest(path) + "\n").encode())
    hashes["src/**/*.zig"] = source.hexdigest()
    return hashes


def environment(args):
    """Record the build, actual inputs and CPU assignment alongside the samples."""
    original = json.loads((ROUND_FILE.parent / "environment.json").read_text())
    hashes = {}
    for name, expected in original["sha256"].items():
        if name.startswith("data/"):
            value = digest(args.data / Path(name).name)
            if value != expected:
                raise ValueError(f"Different benchmark input from the original study: {name}")
            hashes[name] = value
    hashes.update(source_hashes())
    hashes["binaries.json"] = digest(args.out / "binaries.json")
    for phase in ("short", "fixed", "steady"):
        hashes[phase + "-measure.js"] = digest(args.out / phase / "benchmarks/measure.js")
    hashes["driver"] = digest(args.driver)

    def governor(cpu):
        path = Path(f"/sys/devices/system/cpu/cpu{cpu}/cpufreq/scaling_governor")
        return path.read_text().strip() if path.is_file() else None

    models = [line.split(":", 1)[1].strip() for line in Path("/proc/cpuinfo").read_text().splitlines()
              if line.startswith("model name") and ":" in line]
    return {
        "cpu": sorted(set(models)), "machine": platform.machine(), "kernel": platform.release(),
        "cpus": args.cpus, "single_cpu": args.single, "governor": governor(args.single),
        "copies": COPIES, "process_environment": PROCESS_ENV,
        "executables": {role: getattr(args, role).name for role in ("current", "stock", "d8")},
        "python": platform.python_version(),
        "zig": subprocess.check_output(["zig", "version"], text=True).strip() if shutil.which("zig") else None,
        "phases": {p: PHASES[p] for p in (args.phase or PHASES)}, "sha256": hashes,
    }


def suite_filters(phase):
    return {"startup": ["startup/"], "load": ["load/"]}.get(phase, ["libraries/", "octane/"])


def run(args, phase, attempts):
    trials, samples, seed = PHASES[phase]
    suites = suite_filters(phase)
    affinity = args.single if phase == "single" else args.cpus
    folder = args.out / (phase if phase in ("short", "steady") else "fixed")
    if phase == "interpreted":
        folder = args.out / "short"
    if phase in ("warm", "load", "startup"):
        folder = ROOT
    with (args.out / (phase + ".jsonl")).open("xb") as output:
        for i, suite in enumerate(suites):
            cmd = ["taskset", "-c", affinity, args.driver, args.current,
                   f"--previous={args.stock}", f"--v8={args.d8}", f"--copies={COPIES}",
                   f"--libraries={args.data}", f"--octane={args.data}",
                   f"--startup={trials if phase == 'startup' else 0}",
                   f"--filter={suite}", f"--samples={samples}", f"--trials={trials}",
                   f"--seed={seed+i}", "--warmup=250", "--ms=100"]
            if phase == "load":
                cmd.append("--cold")
            if phase == "interpreted":
                cmd.append("--interpreter-only")
            activity.measure(args, phase, suite, affinity, cmd, folder, PROCESS_ENV, output, attempts)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for option in ("driver", "current", "stock", "d8", "data", "out"):
        parser.add_argument("--" + option, required=True, type=Path)
    parser.add_argument("--cpus", default="8-11")
    parser.add_argument("--single", default="10")
    parser.add_argument("--phase", choices=PHASES, action="append", help="Select one or more groups")
    parser.add_argument("--quiet-host", action="store_true",
                        help="Repeat a full group after heavy competing CPU activity (Linux)")
    args = parser.parse_args()
    for key, path in vars(args).items():
        if isinstance(path, Path):
            setattr(args, key, path.resolve())
    args.out.mkdir(parents=True, exist_ok=False)
    prepare(args.out)
    stage_engines(args)
    metadata = environment(args)
    metadata["start_utc"] = datetime.now(timezone.utc).isoformat()
    attempts = []
    for phase in metadata["phases"]:
        print(f"Measuring {phase}", flush=True)
        run(args, phase, attempts)
    if args.quiet_host:
        metadata["activity"] = {"limit": activity.LIMIT, "attempts": attempts}
    metadata["end_utc"] = datetime.now(timezone.utc).isoformat()
    metadata["raw_sha256"] = {p: digest(args.out / (p + ".jsonl")) for p in metadata["phases"]}
    (args.out / "environment.json").write_text(json.dumps(metadata, indent=2) + "\n")


if __name__ == "__main__":
    main()
