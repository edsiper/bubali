// Exercise both forms of a counted comparison and every mismatch position.
// Index updates in a condition survive a false result. Body updates do not.
(function () {
    function match(a, b, i, n) {
        while (i < n && a[i] === b[i]) ++i;
        return Object.is(i, -0) ? "-0" : i;
    }
    function shifted(a, b, i, j, n) {
        while (j <= n && a[i] == b[j]) { ++j; ++i; }
        return i + "/" + j;
    }
    function post(a, b, i, j, n) {
        while (a[i++] === b[j++] && i < n) {}
        return i + "/" + j;
    }
    function pre(a, b, i, j, n) {
        while (a[++i] === b[j++] && j <= n) {}
        return i + "/" + j;
    }
    function same(a, i, n) {
        while (i < n && a[i++] === a[i]) {}
        return i;
    }
    function block(a, b, i, j, n) {
        do {} while (a[++i] === b[++j] && a[++i] === b[++j] &&
                    a[++i] === b[++j] && a[++i] === b[++j] && i < n);
        return i + "/" + j;
    }
    function head(a, b, i, j, n) {
        while (i < n && a[i++] === b[j++] && a[i++] === b[j++]) {}
        return i + "/" + j;
    }
    for (const T of [Uint8Array, Int8Array, Uint8ClampedArray, Uint16Array, Int16Array, Uint32Array, Int32Array]) {
        const buffer = new ArrayBuffer(200 * T.BYTES_PER_ELEMENT);
        const a = new T(buffer, T.BYTES_PER_ELEMENT, 83);
        const b = new T(buffer, 97 * T.BYTES_PER_ELEMENT, 85);
        const [m, s, p, r, z, u, h] = [match, shifted, post, pre, same, block, head].map(fn => eval("(" + fn + ")"));
        a.fill(23); b.fill(23);
        for (let k = 0; k < 24; k++) {
            m(a, b, 0, 81); s(a, b, 0, 2, 80); p(a, b, 0, 2, 80); r(a, b, -1, 2, 80);
            z(a, 0, 81); u(a, b, -1, 1, 79); h(a, b, 0, 2, 79);
        }
        for (let k = 0; k < 84; k++) {
            const delta = 2 ** (8 * (k % T.BYTES_PER_ELEMENT));
            a[k] = 23 + delta;
            print(T.name, k, m(a, b, -0, 82), s(a, b, 0, 2, 83), p(a, b, 0, 2, 81),
                  r(a, b, -1, 2, 83), z(a, 0, 82), u(a, b, -1, 1, 80), h(a, b, 0, 2, 81));
            a[k] = 23;
        }
        for (const n of [-5, 0, 0.5, 2, 3, 4, 7, 8, 31, 32, 63, 64, 81, 82, 83, 84, 86, 107, NaN]) {
            print(n, m(a, b, 0, n), s(a, b, 0, 2, n), p(a, b, 0, 2, n), r(a, b, -1, 2, n),
                  u(a, b, -1, 1, n), h(a, b, 0, 2, n));
        }
        print(m(a, a.subarray(2), 2, 112), m(a, new Uint16Array([23, 23, 2]), 0, 80));
        let observed = "";
        const src = new Proxy({}, {get(_, index) {observed += index; return index < 3 ? 23 : 0}});
        const limit = {valueOf() {observed += "+";return 6}};
        print(m(a, src, 0, limit), p(src, b, 0, 2, 8), r(a, src, -1, 0, 8), observed);
        try {u({get 0() {throw new RangeError("stop")}}, b, -1, 1, 7)} catch (e) {print(e.name)}
        const store = buffer.transfer();
        print(store.byteLength, m(a,b,0,100), s(a,b,4,5,30), u(a,b,0,0,16));
        const change = new ArrayBuffer(128, {maxByteLength: 256});
        const x = new T(change), y = new T(128 / T.BYTES_PER_ELEMENT);
        change.resize(8 * T.BYTES_PER_ELEMENT);
        print(m(x,y,0,30), p(x,y,0,0,30));
        const f = new Float64Array([0, -0, NaN, 3]), g = new Float64Array([-0, 0, NaN, 3]);
        print(m(f,g,0,4), p(f,g,0,0,4));
    }
})();
