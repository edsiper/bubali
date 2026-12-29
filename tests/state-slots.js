// Reuse a field position across objects, never the previous object's storage.
(function () {
    "use strict";
    const seed = new Uint32Array([1, 0x80000000, 3, 0xffffffff, 5, 6, 7, 8]);
    function update(s, n) {
        do {
            const x = s.a[s.i & 7];
            s.sum = (s.sum + x) | 0;
            s.h = (s.h ^ s.a[s.i & 7]) | 0;
            s.a[s.i & 7] = x + s.i;
            s.i = (s.i + 1) | 0;
        } while (--n);
        return [s.i, s.h, s.sum, s.a].join("/");
    }
    function state(i) { return { i, h: 42, sum: 0, a: seed.slice() }; }
    const old = state(2);
    for (let i = 0; i < 200; ++i) update(state(i), 32);
    for (const i of [0, -1, 0x7ffffffe, -0x80000000]) print(update(state(i), 19));
    if (typeof gc === "function") gc();
    print(update(old, 8), update({ a: seed.slice(), sum: 2, i: 3, h: 1 }, 16));
    const short = state(0);
    short.a = seed.subarray(0, 3);
    print(update(short, 12));
    const changed = state(1);
    delete changed.sum;
    changed.sum = 3;
    print(update(changed, 13));
    let total = 0, reads = 0, writes = 0;
    Object.defineProperty(changed, "sum", {
        get() { ++reads; return total; },
        set(x) { ++writes; total = x; }
    });
    print(update(changed, 7), reads, writes);
    const frozen = state(0);
    Object.defineProperty(frozen, "h", { writable: false });
    try { update(frozen, 5); } catch (e) { print(e.name, frozen.sum, frozen.i); }
    print(update(state(0), 8));
})();

// The read before the condition dominates both arms. A read inside one
// arm must never supply an input on the other arm. Overlapping views
// require a fresh load on every trip.
(function () {
    function copy(a, b, i, n) {
        let sum = 0;
        do {
            if ((a[i] & 1) === 0) {
                sum = (sum + b[i]) | 0;
                a[i] = sum ^ b[i];
            } else {
                sum = (sum - a[i]) | 0;
                b[i] = sum + a[i];
            }
        } while (++i < n);
        return sum;
    }
    const input = Int32Array.from({ length: 33 }, (_, i) => i * 987654321);
    for (let i = 0; i < 200; ++i) copy(input.slice(), input.slice(), 0, 32);
    for (const n of [1, 31, 32, 33]) {
        const a = input.slice();
        print(copy(a, a.subarray(1), 0, n), a.join());
    }
})();
