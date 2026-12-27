// Test masked indexes and assignments before a second guarded access.
// A side exit must expose the original counter to user code.
(function () {
    function update(a, i, m, x) {
        if ((i = a[i & m]) > x) return ">" + i;
        return "." + (Object.is(i, -0) ? "-0" : i);
    }
    function shift(a, b, i, k) {
        if ((i = a[(i >>> k) & 7]) === b[(i << k) & 7]) return [1, i].join();
        return [0, i].join();
    }
    function combine(a, i, k) {
        if ((i = a[(~i ^ k) & 7]) + a[(i | 1) & 7] < a[(i >> k) & 7]) return "y" + i;
        return "n" + i;
    }
    function chain(a, i, limit) {
        let n = 0;
        do {++n} while ((i = a[i & 7]) > limit && n < 11);
        return n + "/" + i;
    }
    for (const View of [Uint8Array, Int16Array, Uint32Array, Float32Array, Float64Array]) {
        const a = new View([7, 3, -0, -1, 6.75, NaN, Infinity, 2]);
        const b = new View([7, 2, 1, 3, 2, 0, 1, 4]);
        const other = new Uint32Array([4, 6, 1, 0, 5, 3, 2, 7]);
        const fns = [update, shift, combine, chain].map(fn => eval("(" + fn + ")"));
        const [u, s, c, h] = fns;
        for (let i = 0; i < 80; ++i) {
            u(a, i, 7, 2); s(a, b, i, 3); c(a, i, 1); h(a, i, 2);
        }
        for (const i of [0, 1, 2, 3, 4, 5, 6, 7, -1, -0, 0.5, Infinity, NaN, 2**63 + 4096, -(2**76 + 2**24)]) {
            print(View.name, u(a, i, 7, 2), s(a, b, i, -17), c(a, i, 2), h(a, i, 1), u(other, i, 3, 2));
        }
        let log = "";
        const k = {valueOf(){log += "k";return 0}};
        const input = {valueOf(){log += "i";return 3}};
        const last = new Proxy({}, {get(_, key){log += key; return 4}});
        print(s(a, last, input, k), log);
        const newStore = b.buffer.transfer();
        print(s(a, b, 1, 0), newStore.byteLength);
        let count = 0;
        const bad = {get 1() {count++;throw new TypeError("stop")}};
        try {u(bad, 1, 3, 0)} catch (e) {print(e.name, count)}
    }
    try { update(new BigInt64Array(4), 1n, 7, 1) } catch (e) { print(e.name) }
})();
