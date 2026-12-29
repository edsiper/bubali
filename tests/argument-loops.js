(function () {
    "use strict";
    const collect = typeof gc === "function" ? gc : () => {};
    function sum() {
        let n = 0;
        for (let i = 0; i < arguments.length; ++i) n += arguments[i];
        return n;
    }
    function squares() {
        let n = 0;
        for (let i = 0; i < arguments.length; ++i) {
            const v = arguments[i];
            n += v * v;
        }
        return n;
    }
    function combine(x) { return sum(1, 2, 3, 4, 5, 6, x, 8); }
    function distance(x) { return squares(1, 2, 3, 4, 5, 6, x, 8); }
    let total = 0, effects = 0;
    for (let i = 0; i < 600; ++i) total += combine(i) + distance(i);
    print(total, sum(), sum(1e18, -1e18, 1), sum(1, 1e18, -1e18));

    // A late guard failure must preserve evaluation order and coercions.
    const box = { valueOf() { effects++; collect(); return 5; } };
    for (const x of [10, "xy", 2.5, NaN, null, undefined, box, 10n, Symbol(), -0, Infinity]) {
        for (const f of [combine, distance]) {
            try { print(String(f(x))); } catch (e) { print(e.name); }
        }
    }
    print(effects);

    // A getter can replace both the loop bound and subsequent elements.
    function partial(k) {
        let n = 0;
        if (k) n += arguments[k];
        for (let i = 0; i < arguments.length; ++i) n += arguments[i];
        return n;
    }
    for (let i = 0; i < 300; i++) partial(0, 1, 2, 3);
    let escaped;
    Object.defineProperty(Object.prototype, "12", {
        configurable: true,
        get() {
            this.length = 2;
            this[0] = 10;
            this[1] = 20;
            escaped = this;
            collect();
            return 3;
        }
    });
    try { print(partial(12, 1, 2, 3), escaped[0], escaped[1], escaped.length); }
    finally { delete Object.prototype[12]; }

    function suffix(k) {
        let n = 0;
        for (let i = k; i < arguments.length; i++) n += arguments[i];
        return n;
    }
    const a = Array.from({ length: 256 }, (_, i) => i);
    for (let i = 0; i < 90; i++) {
        if (suffix(0, ...a) !== 32640) throw Error("long list");
    }
    a[0] = "a";
    const text = suffix(0, ...a);
    print(text.length, text.slice(0, 5), text.slice(-5), suffix(-1, 1, 2, 3));
    a[0] = 12;
    a[121] = box;
    print(suffix(3, ...a), effects);
    a[121] = 1n;
    try { print(suffix(2, ...a)); } catch (e) { print(e.name); }
})();
