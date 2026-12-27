// Each measured call performs one search. Alternate near-worst-case
// successes with misses. The arrays and needles are built before warmup.
"use strict";
(function (name) {
    const a = [];
    const n = 4096;
    let run, hit, miss = -1;
    if (name === "search-number") {
        for (let i = 0; i < n; ++i) a.push(i + 0.5);
        run = seed => a.indexOf(n - 1.5 + 2 * seed);
        hit = n - 2;
    } else if (name === "search-identity") {
        for (let i = 0; i < n; ++i) a.push({ i });
        const needles = [a[1], { i: 1 }];
        run = seed => a.lastIndexOf(needles[seed]);
        hit = 1;
    } else if (name === "search-holes") {
        for (let i = 0; i < n; ++i) a.push(i);
        delete a[n - 2];
        const needles = [undefined, NaN];
        run = seed => +a.includes(needles[seed]);
        hit = 1;
        miss = 0;
    } else if (name === "search-string") {
        for (let i = 0; i < n; ++i) a.push("item-" + (10000 + i));
        const needles = ["item-" + (10000 + n - 1), "item-" + (10000 + n)];
        run = seed => a.indexOf(needles[seed], 2);
        hit = n - 1;
    } else if (name === "search-short") {
        const o = {};
        a.push("a", o, true, 11, -0, 13, "last");
        run = seed => a.indexOf(seed, -4);
        hit = 4;
    } else if (name === "search-sparse-forward") {
        a[32767] = 909;
        a[24192] = 909;
        a[13730] = 14;
        a[21] = 909;
        run = seed => a.indexOf(909 + seed, 22);
        hit = 24192;
    } else if (name === "search-sparse-reverse") {
        const ref = {};
        const needles = [ref, {}];
        a[3] = ref;
        a[32767] = ref;
        a[21296] = 1;
        a[4900] = ref;
        run = seed => a.lastIndexOf(needles[seed], -2);
        hit = 4900;
    } else if (name === "search-sparse-nan") {
        a[32767] = NaN;
        a[13730] = 42;
        const needles = [NaN, 1];
        run = seed => +a.includes(needles[seed]);
        hit = 1;
        miss = 0;
    } else if (name === "search-sparse-getter") {
        let seen = 0;
        a[32767] = "last";
        Object.defineProperty(a, 27001, {get() { ++seen; return "value"; }});
        const needles = ["value", "missing"];
        run = seed => {
            const count = seen;
            const index = a.indexOf(needles[seed]);
            if (seen !== count + 1) throw Error("Unexpected number of getter calls");
            return index;
        };
        hit = 27001;
    } else if (name === "search-sparse-tail") {
        a.length = 32768;
        a[9] = 73;
        const needles = [undefined, "absent"];
        run = seed => +a.includes(needles[seed], 10);
        hit = 1;
        miss = 0;
    } else throw Error("Unknown search workload");
    if (run(0) !== hit || run(1) !== miss) throw Error("Wrong array search result");
    globalThis.chosenCase = run;
})(arguments[1]);
