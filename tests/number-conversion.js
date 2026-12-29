// Primitive, effectful and exceptional conversions at the same call sites.
"use strict";
(function () {
    function convert(x) { return Number(x); }
    function flag(x) { return Boolean(x); }
    function residue(x, y) { return x % y; }
    function show(x) { return Object.is(x, -0) ? "-0" : String(x); }
    for (let i = 0; i < 140; ++i) {
        convert(i);
        flag(i);
        residue(i, i + 1);
    }
    const events = [];
    const value = {[Symbol.toPrimitive](hint) { events.push(hint); return 9n; }};
    const abrupt = {valueOf() { events.push("valueOf"); throw new RangeError(); }};
    for (const v of [-0, NaN, Infinity, "  ", "-0", "0x100", "0b1", "3.1e2", "no",
                     null, undefined, true, 0n, 9007199254740995n, 10n ** 430n,
                     value, abrupt, Symbol("s")]) {
        try { print(flag(v), show(convert(v))); } catch (e) { print(flag(v), e.name); }
    }
    const savedNumber = Number, savedBoolean = Boolean;
    Number = x => x + 3;
    Boolean = x => 2 * x;
    print(convert(12), flag(11));
    Number = savedNumber;
    Boolean = savedBoolean;
    print(convert(12), flag(11), events.join());
    const tiny = Number.MIN_VALUE, big = Number.MAX_VALUE;
    for (const x of [0, -0, 1.1, 0.3, 2 ** 53 + 2, tiny, 77 * tiny, 2 ** -1022, big, Infinity, NaN]) {
        print([0, 3, 0.1, 5 * tiny, 1e-200, 1e200, big, -Infinity, NaN]
            .map(y => show(residue(-x, y))).join());
    }
    print(residue("123", 4), show(residue(-12, -2)));
    try { residue(3n, 2); } catch (e) { print(e.name); }
    print(String(residue(7n, 3n)));
})();

// Recheck the global binding and its own data slot on each loop entry.
(function () {
    const original = Object.getOwnPropertyDescriptor(globalThis, "Number");
    const ctor = original.value, tiny = ctor.MIN_VALUE;
    const a = [], b = [];
    for (let i = 0; i < 256; i++) {
        a.push((i - 128) * tiny);
        b.push((i + 1) * tiny);
    }
    function sum(x, y, seed) {
        let s = seed;
        for (let i = 0; i < x.length; i++) {
            s = Math.imul(s, 31) + (x[i] % y[i]) / Number.unit | 0;
        }
        return s;
    }
    function run() {
        let result = 0;
        for (let j = 0; j < 25; j++) result ^= sum(a, b, j);
        print(result);
    }
    let reads = 0;
    try {
        ctor.unit = tiny;
        run();
        ctor.unit = 2 * tiny;
        run();
        Object.defineProperty(ctor, "unit", {
            get() { reads++; return tiny; }, configurable: true
        });
        run();
        print(reads);
        Number = {unit: 3 * tiny};
        run();
        Number = new Proxy({unit: tiny}, {
            get(target, key) { reads++; return target[key]; }
        });
        run();
        print(reads);
        Object.defineProperty(globalThis, "Number", {
            get() { reads++; return ctor; }, configurable: true
        });
        run();
        print(reads);
        Object.defineProperty(globalThis, "Number", original);
        Object.defineProperty(ctor, "unit", {value: tiny, configurable: true});
        run();
        const saved = a[17];
        Object.defineProperty(a, 17, {
            get() { Number = {unit: 4 * tiny}; return saved; }
        });
        run();
    } finally {
        Object.defineProperty(globalThis, "Number", original);
        delete ctor.unit;
    }
})();
