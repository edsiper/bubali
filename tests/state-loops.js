// Exercise the two exits of post-tested integer loops under changing feedback.
(function () {
    "use strict";
    const kinds = [Int8Array, Uint8Array, Int16Array, Uint16Array, Int32Array, Uint32Array];
    const seed = [0, -1, 1024, -361, 65535, 65537, 0x80000001, 0x7fffffff, 0xffffffff, -7, 45];
    function rolling(s, h, x) { return ((h << s.shift) ^ x) & s.mask }
    function index(s, n, update) {
        let h = 0;
        do {
            if (++s.pos <= n) {
                s.hash = update(s, s.hash, s.input[s.pos]);
                h = s.prev[s.pos & s.mask] = s.head[s.hash];
                s.head[s.hash] = s.pos;
            }
        } while (--s.left !== 0);
        return h;
    }
    function chain(last, left, update) {
        const s = {pos:-1, left, hash:0, shift:34, mask:7, input:new Uint8Array(seed),
                   head:new Int16Array(8), prev:new Int32Array(8)};
        const v = index(s, last, update);
        return [v, s.pos, s.left, s.hash, s.head, s.prev].join("/");
    }
    for (let k=0;k<64;++k) chain(10, 12, rolling);
    for (let n of [-1, 0, 4, 9, 10, 11, 12, 19]) print(chain(n, 15, rolling));
    print(chain(10, 15, (s,h,x) => (h+x+1) & s.mask));

    // New functions train each pair of load/store types independently.
    for (let I of kinds) for (let O of kinds) {
        const transform = Function("s", "n", "b", `
            let x = s.seed, prev = 13;
            do {
                prev = x;
                x = ((x >>> b) | (x << (32-b))) ^ s.src[s.i];
                s.dest[s.i++] = (x >> 1) + prev;
            } while (s.i < n);
            return [x, prev, s.i, s.dest].join("/");
        `);
        let src = new I(seed.length+3).subarray(3), dest = new O(seed.length+1).subarray(1);
        src.set(seed);
        let s = {src, dest, seed: -12345678, i:0};
        for (let k=0;k<24;++k) {s.i=0; transform(s, seed.length, 3)}
        for (let b of [-1, 0, 17, 34]) {s.i=0; print(I.name, O.name, b, transform(s, seed.length, b))}
        s.i = -1;
        print(transform(s, seed.length+1, 7));
        const bytes = new ArrayBuffer(64);
        s.src = new I(bytes, 0, seed.length);
        s.dest = new O(bytes, O.BYTES_PER_ELEMENT, seed.length);
        s.src.set(seed);
        s.i = 0;
        print(transform(s, seed.length, 14));
    }

    function advance(s,n) {
        do {
            s.total += s.a[s.i];
            s.b[s.i] = s.total;
            s.c[s.i++] = s.total + 1;
        } while (s.i < n);
        return [s.total, s.i, s.a, s.b, s.c].join("/");
    }
    function instance(n=6) {
        return {a:new Uint8Array([1,2,3,4,5,6]), b:new Int16Array(6), c:new Int16Array(n), i:0, total:0};
    }
    for(let k=0;k<42;++k) advance(instance(),6);
    for(let n of [6,5,3,1,0]) print(advance(instance(n),6));
    let s = instance();
    s.c = s.b;
    print(advance(s,6));
    for(let start of [2147483640, -0, NaN, Infinity, 0.5, "z"]) {
        s = instance(); s.total = start;
        print(advance(s,6));
    }
    s = instance();
    let calls = 0, value = 0;
    Object.defineProperty(s,"total",{get(){++calls;return value},set(t){++calls;value=t}});
    print(advance(s,6),calls);
    s = instance();
    Object.defineProperty(s,"total",{writable:false});
    try{ advance(s,6) } catch(e){ print(e.name,s.i,s.total) }
    s = instance();
    s.a = new Proxy([1,2,3,4,5,6], {get(t,k){ if(k==="3") throw Error(k); return t[k]; }});
    try{ advance(s,6) } catch(e){ print(e.message,s.i,s.total,s.b.join(),s.c.join()) }
    s = instance();
    s.a.buffer.transfer();
    try { print(advance(s,6)) } catch (e) { print(e.name, s.total, s.i, s.b.join(), s.c.join()) }
    for(let view of [new Uint8ClampedArray(seed),new Float64Array(seed),new Uint8Array(new SharedArrayBuffer(8)),
                     new Uint8Array(new ArrayBuffer(10,{maxByteLength:30}))]) {
        s = instance(); s.a = view;
        print(advance(s,6));
    }
    function swap(s,n) {
        let tmp = 0;
        do {
            tmp = s.x;
            s.x = s.y;
            s.y = tmp;
            s.out[--n] = s.y;
        } while (n);
        return [s.x,s.y,tmp,s.out].join("/");
    }
    for(let i=0;i<46;++i) {
        let v = swap({x:8,y:9,out:new Int8Array(11)},10+(i%2));
        if(i>=44) print(v);
    }
    function flag(x) { return x > 3 }
    function bools(s,n) {
        do { s.flag = flag(s.a[--n]) } while(n > 0);
        return typeof s.flag + "/" + s.flag;
    }
    s = instance();
    for(let i=0;i<48;++i) { s.flag=1; const r=bools(s,6); if(i>45) print(r) }
    // A load after a pending store can observe the store through an alias.
    function overlap(dst,src,n) {
        do {dst[n] = n+9; dst[n-1] = src[n]+1} while(--n);
        return dst.join();
    }
    for(let i=0;i<48;++i) {
        let a = new Uint8Array(10);
        const z = overlap(a,i===47?a:a.slice(),9);
        if(i>45) print(z);
    }
})();
