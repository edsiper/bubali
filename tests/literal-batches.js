// Every object in a batch must remain independent after mutation, partial
// collection, descriptor changes and an observable exit during a later loop.
(function () {
    function arr(n, a) {
        for (let i = 0; i < n; ++i) a.push({ x: i, y: i + 1, z: -i, flag: 9 });
        return a;
    }
    function entries(n, m) {
        for (let i = 0; i < n; ++i) m.set(i, { id: i + 7, cost: i * i });
        return m;
    }
    function verify(a, start) {
        let sum = 0;
        const seen = new Set();
        for (let i = start; i < a.length; ++i) {
            const p = a[i];
            if (p.x !== i - start || p.y !== p.x + 1 || p.flag !== 9 ||
                    !Object.is(p.z, -p.x) || Object.getPrototypeOf(p) !== Object.prototype) throw Error(i);
            seen.add(p);
            sum += p.x + p.y;
        }
        print(a.length, seen.size, sum);
    }
    const survive = [];
    for (const n of [1, 5, 50, 511, 25, 700, 1025, 8191, 849, 320]) {
        const a = arr(n, [null, "ok"]);
        verify(a, 2);
        for (let i=2; i<a.length; i+=97) {
            const p=a[i];
            p.more = { q: i };
            if (i%2) Object.defineProperty(p,"x",{value:i});
            else Object.seal(p);
            survive.push(p);
        }
        const m=entries(n,new Map());
        const points=new Set(m.values());
        const sample=m.get(n-1);
        print(m.size, points.size, sample.id, sample.cost, [...m.keys()].pop());
        sample.cost=3;
        print(m.get(0).cost, m.get(n-1).cost);
    }
    print(survive.reduce((sum,p)=>sum+p.x+p.y+p.z+p.flag+p.more.q,0));
    const stored = [];
    function read(a,b) { for(let i=0;i<a.length;i++) b.push({x:i,y:a[i],z:-i,flag:9}) }
    const src=Array.from({length:900},(_,i)=>i+1);
    for(let i=0;i<10;i++)read(src,[]);
    Object.defineProperty(src,513,{get(){print(stored.length,stored[512].y);throw 42}});
    try {read(src,stored)}catch(e){print("caught",e)}
    verify(stored,0);
})();
