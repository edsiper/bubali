#!/usr/bin/env python3
"""Repeat this comparison from the Bubali root. All build products stay in zig-out."""
import argparse
from hashlib import sha256
import json
import os
from pathlib import Path
import platform
import subprocess
import sys
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
TRIALS = 11
BUDGET = 256 * 1024 * 1024
ARCHIVE = 'e3cfafd57c5f4588d102b0b6059847197d77901fa6d5eb5dd22334de7cfffe2a'
D8 = '0620b70f08b9ef67b8f98680c43759aabb8d0976792e40df6592af643b3b838f'


def digest(file):
    return sha256(file.read_bytes()).hexdigest()


def prepare(work):
    # Only the runner's third command line changes. Spawn the same binary
    # directly so a shell wrapper cannot bias startup or resource accounting.
    source = (ROOT / 'tools/bench.zig').read_text()
    needle = '.name = "zig-previous", .path = path'
    assert source.count(needle) == 1
    instrument = '.name = "zig-256", .path = path, .flag = "--max-heap-bytes=%d"' % BUDGET
    (work / 'driver.zig').write_text(source.replace(needle, instrument))
    (work / 'child.zig').write_bytes((ROOT / 'tools/child.zig').read_bytes())
    subprocess.run(['zig', 'build-exe', '-O', 'fast', work / 'driver.zig',
                    '-femit-bin=' + str(work / 'driver')], check=True)
    # Preserve each workload, input, reference check, batch and teardown.
    # The resource pass uses identical counts instead of adaptive timing.
    fixed = work / 'fixed/benchmarks'
    fixed.mkdir(parents=True, exist_ok=True)
    for file in (ROOT / 'benchmarks').iterdir():
        if file.name == 'measure.js':
            continue
        link = fixed / file.name
        if not link.exists():
            link.symlink_to(file)
        assert link.resolve() == file
    js = (ROOT / 'benchmarks/measure.js').read_text()
    prefix, marker, _ = js.partition('    let warmCalls =')
    assert marker
    counts = (HERE / 'rounds.json').read_text().strip()
    (fixed / 'measure.js').write_text(prefix + '    const counts = ' + counts + ';\n' + """
    const rounds = counts[suite + "/" + name];
    if (!Number.isSafeInteger(rounds) || rounds < 1) throw Error("Missing rounds");
    const point = batch(rounds);
    const signature = finish ? finish() : expected.join(":");
    print(JSON.stringify({signature, warmed:0, warmCalls:inputs.length, times:[point]}));
})(arguments);
""")


def run(work, cpus, phase):
    fixed = phase != 'warm'
    engine = work / 'build/bin/bubali'
    v8 = work / 'v8/d8'
    fixtures = work / 'data'
    stem = work / phase
    output = stem.with_suffix('.jsonl')
    log = stem.with_suffix('.log')
    args = ['taskset', '-c', cpus, work / 'driver', engine, '--previous=' + str(engine),
            '--v8=' + str(v8), '--libraries=' + str(fixtures), '--octane=' + str(fixtures),
            '--wasm', '--allocations', '--trials=' + str(TRIALS), '--timeout=180']
    if phase == 'fixed':
        jobs = [['--cold', '--samples=1', '--startup=41', '--seed=27122601']]
    elif phase == 'single':
        jobs = [['--samples=1', '--startup=0', '--filter=' + suite, '--seed=' + str(seed)]
                for seed, suite in [(27122603, 'libraries/'), (27122604, 'octane/')]]
    else:
        jobs = [['--warmup=250', '--ms=100', '--samples=7', '--startup=0', '--seed=27122602']]
    print(phase, time.strftime('%F %T UTC', time.gmtime()), flush=True)
    with output.open('xb') as out, log.open('xb') as err:
        for job in jobs:
            subprocess.run(args + job, cwd=work / 'fixed' if fixed else ROOT, stdout=out,
                           stderr=err, check=True)
            print(log.read_text().splitlines()[-1], flush=True)


def hashes(work):
    fingerprint = sha256()
    for file in sorted((ROOT / 'src').rglob('*.zig')):
        fingerprint.update((str(file.relative_to(ROOT)) + '\0' + digest(file) + '\n').encode())
    files = [ROOT / 'tools/benchmarks.txt', ROOT / 'tools/bench.zig', ROOT / 'tools/child.zig',
             *sorted((ROOT / 'benchmarks').glob('*.js')),
             *sorted((ROOT / 'benchmarks/wasm').glob('*.wasm'))]
    return {
        'src/**/*.zig': fingerprint.hexdigest(),
        'bubali': digest(work / 'build/bin/bubali'),
        'd8': digest(work / 'v8/d8'),
        'driver': digest(work / 'driver'),
        'fixed-measure.js': digest(work / 'fixed/benchmarks/measure.js'),
        'rounds.json': digest(HERE / 'rounds.json'),
        **{str(f.relative_to(ROOT)): digest(f) for f in files},
        **{'data/' + f.name: digest(f) for f in sorted((work / 'data').glob('*.js'))},
    }


def single_control(work, meta):
    meta['single_cpu'] = meta['cpus'].split(',')[0]
    meta['single_start_utc'] = time.strftime('%FT%TZ', time.gmtime())
    run(work, meta['single_cpu'], 'single')
    meta['end_utc'] = time.strftime('%FT%TZ', time.gmtime())
    if meta['sha256'] != hashes(work):
        sys.exit('Input files changed during the benchmark')
    (work / 'environment.json').write_text(json.dumps(meta, indent=2) + '\n')


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('work', type=Path, help='scratch directory containing build/bin/bubali, v8/d8 and data')
    p.add_argument('--cpus', default='1,2,6,7', help='CPU list for taskset, first CPU for the control')
    args = p.parse_args()
    work = args.work.resolve()
    os.environ.update(TZ='UTC', LC_ALL='C')
    os.chdir(ROOT)
    v8 = work / 'v8/d8'
    if not __debug__:
        sys.exit('Run without -O so all input checks run')
    if (work / 'environment.json').exists():
        sys.exit('Use a fresh work directory to preserve existing measurements')
    if digest(work / 'v8.zip') != ARCHIVE or digest(v8) != D8:
        sys.exit('Unexpected V8 archive or binary')
    cpus = subprocess.check_output(
        ['taskset', '-c', args.cpus, sys.executable, '-c',
         'import os; print(",".join(map(str, sorted(os.sched_getaffinity(0)))))'],
        text=True).strip()
    prepare(work)
    meta = {
        'start_utc': time.strftime('%FT%TZ', time.gmtime()), 'cpus': cpus,
        'cpu': next(line.split(':', 1)[1].strip() for line in Path('/proc/cpuinfo').read_text().splitlines()
                    if line.startswith('model name')),
        'kernel': platform.release(), 'architecture': platform.machine(),
        'git_base': subprocess.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip(),
        'git_dirty': bool(subprocess.check_output(['git', 'status', '--porcelain', '--', 'src'])),
        'zig': subprocess.check_output(['zig', 'version'], text=True).strip(),
        'v8': subprocess.check_output([v8, '-e', 'print(version())'], text=True).strip(),
        'v8_zip_sha256': ARCHIVE, 'optimization': 'fast', 'heap_limit_bytes': BUDGET,
        'sha256': hashes(work),
    }
    assert meta['v8'] == '16.2.68'
    (work / 'environment.json').write_text(json.dumps(meta, indent=2) + '\n')
    for phase in ('fixed', 'warm'):
        run(work, cpus, phase)
    single_control(work, meta)


if __name__ == '__main__':
    main()
