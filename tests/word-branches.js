// A bit test can reuse an integer on either branch. Converting an object
// twice may have two different results. Merges still need the right value.
"use strict";
(function () {
    function shift(x) {
        if ((x & 1) === 0) return x >> 1;
        return (x >> 1) ^ 0xd008;
    }
    function merge(x, y, choose) {
        let z = choose ? (x & 7) : (y | 8);
        return (z >>> 1) ^ 17;
    }
    function mixed(x, y) {
        const z = (x | 1) >>> 3;
        return [z, (z << 4) ^ 11, ~z, (z << y) | x].join();
    }
    function probe(x, y) {
        return [shift(x), merge(x, y, true), merge(x, y, false), mixed(x, y)].join();
    }
    for (let i = 0; i < 180; ++i) probe(i - 50, i);
    for (const n of [-0, 1, 2, -3, 7.5, NaN, Infinity, 2 ** 63 + 4096,
                     -(2 ** 63), 2 ** 80, "4294967297", false, undefined]) {
        print(probe(n, 7));
    }
    const calls = [];
    const box = {valueOf() { calls.push("x"); return calls.length; }};
    print(shift(box), shift(box), calls.join());
    try { shift(1n); } catch (e) { print(e.name); }
    try { shift(Symbol()); } catch (e) { print(e.name); }
    print(probe(-1, 4));
})();
