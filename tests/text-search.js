"use strict";
(function () {
    let cases = 0, checksum = 0;
    function check(ok, n, pos) {
        if (!ok) throw new Error("string mismatch at " + n + ", " + pos);
        ++cases;
        checksum = Math.imul(checksum ^ n, 65599) + pos | 0;
    }
    function find(a, q) {
        return a.indexOf(q) + a.lastIndexOf(q) * 129 + (a.includes(q) ? 90000 : 0);
    }
    const lengths = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 12, 14, 15, 16, 17, 22, 23, 24, 25, 30, 31, 32, 33,
        47, 48, 49, 63, 64, 65, 95, 96, 97, 119, 127, 128, 129, 192, 193, 255, 256, 257, 512, 1025];
    for (const n of lengths) {
        const data = ("123456789".repeat((n + 8) / 9)).slice(0, n);
        const buffer = "++++" + data + data + "***";
        const query = buffer.slice(4, n + 4);
        const copy = buffer.slice(n + 4, n * 2 + 4);
        const longer = ">" + copy;
        const below = data.length ? data.slice(0, -1) : ".";
        const table = new Map([[query, n]]);
        check(query === copy && copy === data && table.get(copy) === n, n, -1);
        check(query !== longer && query !== below, n, -2);
        const a = [];
        for (let i = 0; i < 64; ++i) a.push(i % 3 === 0 ? longer : i % 3 === 1 ? below : i);
        a[5] = data;
        a[60] = copy;
        check(find(a, query) === 90000 + 60 * 129 + 5, n, -3);
        check(a.indexOf(query, 6) === 60 && a.lastIndexOf(query, -8) === 5, n, -4);
        for (let pos = 0; pos < n; ++pos) {
            const miss = buffer.slice(4, pos + 4) + "#" + copy.slice(pos + 1);
            if (pos & 1) table.set(miss, -pos);
            check(copy !== miss && !data.startsWith(miss) && !data.endsWith(miss), n, pos);
            check(find(a, miss) === -130 && find(a, miss) === -130, n, pos);
            a[0] = miss;
            a[63] = miss;
            check(find(a, query) === 90000 + 60 * 129 + 5, n, pos);
        }
    }
    for (const fragment of ["π", "あ", "🐦", "\uD800", "\uDC00", "\0", "e\u0301"]) {
        const root = fragment.repeat(350);
        const q = root.slice(5, 295);
        const copy = root.slice(5 + fragment.length, 295 + fragment.length);
        const miss = copy.slice(0, 127) + "?" + copy.slice(128);
        const arr = new Array(65).fill(miss);
        const set = new Set([miss, q]);
        check(set.size === 2 && set.has(copy), fragment.length, 0);
        for (let i = 0; i < 20; ++i) check(find(arr, q) === -130, fragment.length, i);
        arr[57] = copy;
        check(find(arr, q) === 90000 + 57 * 130, fragment.length, -1);
        check(("." + q + ".").startsWith(copy, 1) && ("." + q + ".").endsWith(copy, q.length + 1),
              fragment.length, -2);
    }
    let reads = 0;
    const probe = "m".repeat(100);
    const mixed = [null, 0, false, {}, Symbol("k")];
    Object.defineProperty(mixed, 17, {get() { ++reads; return probe.slice(0); }});
    mixed[23] = probe;
    check(find(mixed, probe) === 90000 + 23 * 129 + 17 && reads === 2, 100, 0);
    print(cases, checksum);
})();
