// Optional controls for the original zig/allocation workload. Each input
// builds 512 records with the same fields. The consumer or lifetime changes.
"use strict";
(function (name) {
    function indexed(n, seed) {
        const points = [];
        for (let i = 0; i < n; i++) points.push({ x: i + seed, y: 2 * i });
        let total = 0;
        for (let i = 0; i < points.length; ++i) total += points[i].x + points[i].y;
        return total;
    }
    function fractional(n, seed) {
        const points = [];
        for (let i = 0; i < n; i++) points.push({ x: i + seed, y: 2 * i });
        let total = 0;
        for (const p of points) total += p.x + p.y;
        return total;
    }
    function retained(n, seed) {
        const points = [];
        for (let i = 0; i < n; i++) points.push({ x: i + seed, y: 2 * i });
        globalThis.retainedPoints = points;
        let total = 0;
        for (const p of points) total += p.x + p.y;
        return total;
    }
    let fn;
    if (name === "allocation-indexed") {
        fn = seed => indexed(512, seed);
    } else if (name === "allocation-fractional") {
        // Both totals are integral. The initial addend is fractional.
        fn = seed => fractional(512, seed + 0.25);
    } else if (name === "allocation-live") {
        fn = seed => retained(512, seed);
    } else throw Error("Unknown allocation workload");
    const shift = name === "allocation-fractional" ? 0.25 : 0;
    if (fn(0) !== 392448 + 512 * shift || fn(1) !== 392960 + 512 * shift) throw Error("Wrong total");
    if (name === "allocation-live") {
        const previous = globalThis.retainedPoints;
        fn(0);
        const active = globalThis.retainedPoints;
        if (active === previous || active.length !== 512 || previous.length !== 512) throw Error("Wrong arrays");
        for (let i = 0; i < 512; ++i) {
            const x = active[i], y = previous[i];
            if (x === y || x.x !== i || x.y !== 2 * i || y.x !== i + 1 || y.y !== x.y) throw Error("Wrong records");
        }
    }
    globalThis.chosenCase = fn;
})(arguments[1]);
