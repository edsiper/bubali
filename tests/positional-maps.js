// Probe every vector tail, shifted origins and partial rewrites of a
// positional table. A range crossing zero must publish +0 as the key.
(function () {
    function fill(m, base, count, factor) {
        for (let i = 0; i < count; ++i) m.set(i + base, i * factor);
    }
    function record(m, base, count) {
        for (let i = 0; i < count; ++i) m.set(i + base, { id:i, y:-i });
    }
    function put(s, base, count) {
        for (let i = 0; i < count; ++i) s.add(i + base);
    }
    function transform(m, base, input) {
        for (let i = 0; i < input.length; ++i) m.set(i + base, input[i] * 3);
    }
    function repr(x) { return Object.is(x, -0) ? "-0" : String(x); }
    function show(m) {
        return Array.from(m, ([k, v]) =>
            repr(k) + "/" + (typeof v === "object" ? v.id + "=" + repr(v.y) : repr(v))).join();
    }
    for (const start of [0, -3, -2147483648, 2147483647, 3.5, -0]) {
        for (let n = 0; n < 20; ++n) {
            const m = new Map(), s = new Set();
            fill(m, start, n, -4);
            put(s, start, n);
            const iterator = m.keys();
            const first = iterator.next();
            fill(m, start + (n >> 1), n, NaN);
            put(s, start + (n >> 1), n);
            print(first.done, repr(first.value), Array.from(iterator, repr).join(), show(m));
            record(m, start, n);
            print(show(m), Array.from(s, repr).join());
            const keys = Array.from(m.keys());
            if (n) m.delete(keys[1]);
            fill(m, start, n, -1);
            print(show(m), repr(m.get(-0)), m.size);
        }
    }
    for (let n = 0; n <= 16; ++n) {
        const input = Array.from({length:18}, (_, i) => i);
        const m = new Map();
        input[n] = { valueOf() {
            print("exit", n, m.size, show(m));
            m.set("extra", 5);
            return -n;
        }};
        transform(m, -8, input);
        print(show(m));
    }
})();
