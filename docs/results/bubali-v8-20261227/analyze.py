#!/usr/bin/env python3
"""Verify all passes, calculate paired intervals and rebuild the portable report."""
import argparse
from collections import defaultdict
import csv
import gzip
import hashlib
import json
import math
from pathlib import Path
from random import Random
from statistics import median

HERE = Path(__file__).resolve().parent
ENGINES = ('zig', 'v8', 'zig-256')
PAIRS = ((0, 1), (2, 1), (2, 0))
METRICS = ('wall_ms', 'cpu_ms', 'peak_rss_mib', 'warm_us_per_call')
ROUNDS = json.loads((HERE / 'rounds.json').read_text())
TRIALS = 11
RESAMPLES = 5000
PHASES = ('fixed', 'warm', 'single')
GROUPS = {
    'apps': ('libraries', 'octane'),
    'single': ('single',),
    'libraries': ('libraries',), 'octane': ('octane',),
    'zig': ('zig',), 'wasm': ('wasm',), 'load': ('load',), 'startup': ('startup',)
}


def trials(case):
    return 41 if case == 'startup/print' else TRIALS


def inputs(case):
    if case.startswith('octane/') or case.split('/')[-1] == 'acorn':
        return 1
    return 4 if case.startswith('wasm/') else 2


def read(folder, phase):
    """Fail closed on omissions, substitutions, mismatches and unequal work."""
    if not __debug__:
        raise RuntimeError('Run without -O so all input checks run')
    fixed = phase != 'warm'
    wanted = set(ROUNDS)
    if phase == 'single':
        wanted = {k for k in wanted if k.startswith(('libraries/', 'octane/'))}
    elif fixed:
        wanted |= {k.replace('libraries/', 'load/') for k in ROUNDS if k.startswith('libraries/')}
        wanted.add('startup/print')
    results = defaultdict(dict)
    path = folder / (phase + '.jsonl')
    lines = (path.read_bytes() if path.exists()
             else gzip.decompress(path.with_suffix('.jsonl.gz').read_bytes()))
    env = json.loads((folder / 'environment.json').read_text())
    hashes = env.get('raw_sha256', {})
    if phase in hashes:
        assert hashlib.sha256(lines).hexdigest() == hashes[phase], phase
    if phase + '_resume' in env:
        resume = env[phase + '_resume']
        n = resume['verified_records']
        assert n > 0 and n % len(ENGINES) == 0
        prefix = b''.join(lines.splitlines(keepends=True)[:n])
        assert hashlib.sha256(prefix).hexdigest() == resume['prefix_sha256']
    fingerprints = {}
    for i, line in enumerate(lines.splitlines()):
        r = json.loads(line)
        k = r['suite'] + '/' + r['name']
        n, e = r['trial'], r['engine']
        assert k in wanted and e in ENGINES and not r['failure'], r
        assert 1 <= n <= trials(k) == r['planned'] and (n, e) not in results[k], r
        assert r['position'] == i % 3 + 1
        if i % 3 == 0:
            current = (k, n)
        assert current == (k, n)
        assert all(isinstance(r[x], int) and r[x] > 0 for x in ('wall_ns', 'rss_kib', 'cpu_us'))
        m = r['measurement']
        if k in ROUNDS:
            assert r['output'] is None and m and m['signature'] and len(m['times']) == (1 if fixed else 7), r
            assert all(batch['ms'] > 0 and math.isfinite(batch['ms']) and batch['calls'] > 0
                       and batch['calls'] % inputs(k) == 0
                       for batch in m['times'])
            if fixed:
                assert m['warmed'] == 0 and m['warmCalls'] == inputs(k)
                assert m['times'][0]['calls'] == ROUNDS[k] * inputs(k), r
            else:
                assert math.isfinite(m['warmed']) and m['warmed'] > 0 and m['warmCalls'] > 0
                if k in ('octane/navier-stokes', 'octane/splay'):
                    # The two stateful tests use the same number of updates in both passes.
                    assert m['warmCalls'] + sum(x['calls'] for x in m['times']) == ROUNDS[k]
                else:
                    assert m['warmed'] >= 250 and m['warmCalls'] % inputs(k) == 0
            signature = m['signature']
        else:
            assert m is None
            if k == 'startup/print':
                # The driver only accepts "42" and discards this constant.
                assert r['output'] is None
                signature = '42'
            else:
                signature = r['output']
        assert signature and fingerprints.setdefault(k, signature) == signature, r
        results[k][n, e] = r
    assert set(results) == wanted
    assert all(len(g) == trials(k) * len(ENGINES) for k, g in results.items())
    if fixed:
        for k in wanted:
            if k.startswith('load/'):
                assert fingerprints[k] == fingerprints[k.replace('load/', 'libraries/')], k
    print(phase, 'verified', len(lines.splitlines()), 'processes across', len(wanted), 'cases')
    return results, fingerprints


def values(record, warm):
    if warm:
        return median(s['ms'] * 1000 / s['calls'] for s in record['measurement']['times'])
    return record['wall_ns']/1e6, record['cpu_us']/1e3, record['rss_kib']/1024


def extract(fixed, warm, single):
    # Keep the control in its own panel, never pooled with the main trials.
    groups = {**fixed, **{'single/' + k: v for k, v in single.items()}}
    rows = {}
    for k, group in sorted(groups.items()):
        engines = []
        for engine in ENGINES:
            keys = [(i + 1, engine) for i in range(trials(k))]
            fields = list(zip(*(values(group[p], False) for p in keys)))
            if k in warm:
                fields.append([values(warm[k][p], True) for p in keys])
            engines.append(fields)
        rows[k] = engines
    return rows


def interval(values):
    v = sorted(values)
    return [v[int((len(v)-1)*p)] for p in (.025, .975)]


def ratios(a, b):
    return [x / y for x, y in zip(a, b)]


def summarize(rows):
    # One bootstrap draw selects whole trial numbers with replacement. It
    # preserves engine pairing and uses the same draw for every program in
    # each fixed panel. The two timing passes are never pooled.
    samples = {}
    for n in (TRIALS, 41):
        rng = Random(20261227 + n)
        samples[n] = [[rng.randrange(n) for _ in range(n)] for _ in range(RESAMPLES)]
    summaries = {}
    for group, suites in GROUPS.items():
        keys = [k for k in rows if k.split('/')[0] in suites]
        size = len(rows[keys[0]][0])
        summaries[group] = dict(keys=keys, intervals=[[[0.0] * RESAMPLES for _ in range(size)]
                                                     for _ in PAIRS])

    cases = {}
    for k, engines in rows.items():
        centers = [[median(field) for field in fields] for fields in engines]
        # Time-weighted CPU occupancy. A single saturated thread is 100%.
        occupancy = [100 * sum(vals[1]) / sum(vals[0]) for vals in engines]
        original = k.removeprefix('single/')
        count = 0 if k == 'startup/print' else inputs(original) * (ROUNDS.get(original, 0) + 1)
        item = cases[k] = dict(n=trials(k), calls=count, values=centers, occupancy=occupancy,
                               intervals=[[] for _ in PAIRS])
        groups = [g for g in summaries.values() if k in g['keys']]
        for m in range(len(centers[0])):
            indices = samples[trials(k)]
            draws = [[median([data[m][j] for j in draw]) for draw in indices] for data in engines]
            for p, (a, b) in enumerate(PAIRS):
                pair = ratios(draws[a], draws[b])
                item['intervals'][p].append(interval(pair))
                logs = list(map(math.log, pair))
                for g in groups:
                    target = g['intervals'][p][m]
                    for j, v in enumerate(logs):
                        target[j] += v
    for g in summaries.values():
        keys = g['keys']
        g['intervals'] = [[interval([math.exp(v/len(keys)) for v in vals]) for vals in fields]
                          for fields in g['intervals']]
        g['occupancy'] = [
            100 * sum(sum(rows[k][e][1]) for k in keys) / sum(sum(rows[k][e][0]) for k in keys)
            for e in range(3)]
        g['values'] = [[math.exp(sum(math.log(cases[k]['values'][e][m]) for k in keys)/len(keys))
                        for m in range(len(cases[keys[0]]['values'][e]))] for e in range(3)]
    return dict(cases=cases, groups=summaries)


def tables(report, dest):
    with (dest / 'medians.csv').open('w', newline='') as f:
        output = csv.writer(f, lineterminator='\n')
        output.writerow(['case', 'engine', 'trials', 'fixed_calls', *METRICS, 'cpu_percent'])
        for k, r in report['cases'].items():
            for i, engine in enumerate(ENGINES):
                v = r['values'][i]
                output.writerow([k, engine, r['n'], r['calls'], *[f'{x:.8f}' for x in v],
                                 *(['']*(4-len(v))), f"{r['occupancy'][i]:.5f}"])
    with (dest / 'ratios.csv').open('w', newline='') as f:
        output = csv.writer(f, lineterminator='\n')
        output.writerow(['group', 'cases', 'numerator', 'denominator', 'metric',
                         'geomean_ratio', 'ci95_low', 'ci95_high', 'lower_in_numerator'])
        for group, g in report['groups'].items():
            for p, (a,b) in enumerate(PAIRS):
                for m, value in enumerate(ratios(g['values'][a], g['values'][b])):
                    wins = sum(report['cases'][k]['values'][a][m] < report['cases'][k]['values'][b][m]
                               for k in g['keys'])
                    output.writerow([group, len(g['keys']), ENGINES[a], ENGINES[b], METRICS[m],
                                     *[f'{x:.8f}' for x in [value, *g['intervals'][p][m]]], wins])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('folder', type=Path, nargs='?', default=HERE, help='raw logs or archived data')
    parser.add_argument('--dest', type=Path, help='new report directory', default=HERE)
    args = parser.parse_args()
    fixed, a = read(args.folder, 'fixed')
    warm, b = read(args.folder, 'warm')
    single, c = read(args.folder, 'single')
    for signatures in (b, c):
        for k, signature in signatures.items():
            assert a[k] == signature, k
    report = summarize(extract(fixed, warm, single))
    dest = args.dest
    dest.mkdir(exist_ok=True, parents=True)
    tables(report, dest)
    for phase in PHASES:
        path = args.folder / (phase + '.jsonl')
        archive = dest / (phase + '.jsonl.gz')
        if path.exists():
            archive.write_bytes(gzip.compress(path.read_bytes(), mtime=0))
        elif dest.resolve() != args.folder.resolve():
            archive.write_bytes(path.with_suffix('.jsonl.gz').read_bytes())
    env = json.loads((args.folder / 'environment.json').read_text())
    env['raw_sha256'] = {s:hashlib.sha256(gzip.decompress((dest / (s + '.jsonl.gz')).read_bytes())).hexdigest()
                         for s in PHASES}
    (dest / 'environment.json').write_text(json.dumps(env, indent=2) + '\n')
    page = (HERE / 'index.html').read_text()
    before, marker, after = page.partition('<!-- MEASUREMENTS -->')
    _, end, tail = after.partition('<!-- END MEASUREMENTS -->')
    assert marker and end
    # Embed just the machine and build fields needed for an offline rerun.
    report['system'] = {k: env[k] for k in (
        'start_utc', 'cpus', 'cpu', 'kernel', 'architecture', 'git_base', 'git_dirty',
        'zig', 'v8', 'optimization', 'heap_limit_bytes')}
    data = json.dumps(report, separators=(',', ':'), allow_nan=False).replace('<', r'\u003c')
    (dest / 'index.html').write_text(before + marker + '<script type="application/json" id="benchmark-results">' +
                                     data + '</script>' + end + tail)


if __name__ == '__main__':
    main()
