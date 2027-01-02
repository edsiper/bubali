"""Compare builds of the same two versions with code moved by 0 to 9,000 bytes.

  python3 docs/results/simd/layouts.py docs/results/simd/layouts.jsonl"""
import json
import math
import random
import sys
from statistics import median
L = (0, 40, 2100, 9000)
D = {}
for x in map(json.loads, open(sys.argv[1])):
    D.setdefault((x['app'], x['build'], x['padding']), []).append((x['cpu_ms'], x['maxrss_mib']))
apps=sorted({k[0] for k in D})
def m(a,p,d,i=0): return [math.log(median(v[i] for v in d(D[a, p, n]))) for n in L]
def ratio(d,a,i=0): return sum(m(a, 'bubali', d,i))/4-sum(m(a, 'previous', d,i))/4
I=lambda v:v
for a in apps:
    p,n=m(a, 'previous', I),m(a, 'bubali', I); e=lambda v:' '.join(f'{math.exp(x):6.1f}' for x in v)
    print(f'{a:14}{e(p)} | {e(n)} | {(math.exp(ratio(I,a))-1)*100:+.2f}%  spread old {(math.exp(max(p)-min(p))-1)*100:.1f}% new {(math.exp(max(n)-min(n))-1)*100:.1f}%')
for i,name in enumerate(('cpu','rss')):
    g=sum(ratio(I,a,i) for a in apps)/len(apps); rng=random.Random(1)
    # resample layouts as well as runs
    b=[]
    for _ in range(1000):
        t=0
        for a in apps:
            for s,p in ((1, 'bubali'), (-1, 'previous')):
                t+=s*sum(math.log(median(v[i] for v in rng.choices(D[a, p, n],k=9))) for n in rng.choices(L,k=4))/4
        b.append(t/len(apps))
    b.sort(); print(name,f'{math.exp(g):.4f} [{math.exp(b[25]):.4f}, {math.exp(b[974]):.4f}]')
