// Independent call sites ensure every representation warms up first.
(function () {
    const values = [0, -0, 3, -3.9, -1, 65535, 0x80000000, 0xffffffff,
        2**32 + 316, 2**60 + 2048, -(2**65 + 8192), 2**78 + 2**27,
        -(2**90), Infinity, -Infinity, 1e310, 1e-320, NaN, 0.1, -0.1];
    function show(n) { return Object.is(n, -0) ? "-0" : String(n); }
    for (const C of [Int8Array, Uint8Array, Int16Array, Uint16Array,
        Int32Array, Uint32Array, Float32Array, Float64Array]) {
        const get = Function("a", "i", "return a[i]");
        const exchange = Function("a","i","v","'use strict';const old=a[i];a[i]=v;return old;");
        const data = new C(16).fill(5);
        const a = data.subarray(3,9);
        for (let i=0; i<200; i++) {
            exchange(a, i%6, i);
            get(a, i%6);
        }
        const out = [];
        for (const [i, v] of values.entries()) {
            const k = i % 6;
            out.push(show(exchange(a,k,v)), show(get(a,k)));
        }
        print(C.name,out.join(),data.join());
        const events = [];
        for (const k of [0, -0, -1, 0.5, 6, 2**32, NaN, Infinity, '4', '-0', '04',
            {toString(){events.push("key");return "2"}}]) {
            exchange(a,k,{valueOf(){events.push("rhs");return 497}});
            events.push(show(get(a,k)));
        }
        print(events.join(), data.join());
        if (C === Float64Array || C === Float32Array) {
            const raw = new Uint8Array(a.buffer);
            raw.fill(255);
            print(show(get(a,0)), show(exchange(a,1,0.125)), show(get(a,1)));
        }
        try { exchange(a,0,22n); } catch (e) { print(e.name); }
        const p = new Proxy(a, {get(v,k){events.push("proxy");return v[k]}});
        print(show(get(p,1)), show(get([42],0)), show(get({0:true},0)),events.pop());
        const buffer = a.buffer.transfer();
        print(get(a,0),exchange(a,0,123),get(new C(buffer),3));
        const changing = new ArrayBuffer(64,{maxByteLength:128});
        const tracking = new C(changing);
        const fixed = new C(changing,0,4);
        print(exchange(tracking,3,9),get(fixed,3));
        changing.resize(0);
        print(get(fixed,3),exchange(tracking,3,13));
        changing.resize(64);
        print(exchange(fixed,3,31),get(tracking,3));
        const shared = new C(new SharedArrayBuffer(64));
        print(exchange(shared,3,87),get(shared,3));
        const b = new C(4);
        print(exchange(b,0,{valueOf(){b.buffer.transfer();return 31}}),get(b,0));
    }
})();
