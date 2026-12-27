// Alternating control flow must preserve evaluation order, observable
// mutations and the exact final induction value at every entry phase.
(function () {
    function show(v) { return Object.is(v, -0) ? "-0" : String(v); }
    function alternate(a, b, start, end) {
        let sum = 0, i = start;
        for (; i < end; i++) {
            let r = (i & 1) !== 1 ? a : b;
            r.v += r.step;
            sum += r.v;
        }
        return [sum, i, a.v, b.v].map(show).join(" ");
    }
    function parity(start, end) {
        let sum = -0, x = 4, y = 5, i = start;
        for (; i <= end; i++) {
            const t = !(i & 1) ? x + i : y * i;
            x = i & 1 ? y : x - 2;
            y = 1 === i % 2 ? t / 3 : t;
            sum += t;
        }
        return [sum, x, y, i].map(show).join(" ");
    }
    function cycle(start, end) {
        let a = 7, b = 8, c = 9;
        for (let i = start; i < end; i++) {
            let t = a;
            a = (i & 1) ? b : c;
            b = (i & 1) ? c : t;
            c = (i & 1) ? t : b;
        }
        return [a,b,c].join(",");
    }
    for (let i = 0; i < 85; i++) {
        alternate({v: 1, step: 3}, {step: 2, v: 0}, i % 5, 35);
        parity(i % 3, 28);
        cycle(i % 4, 32);
    }
    for (let [start, end] of [[0, 14], [1, 8], [1, 9], [2, 9], [3, 4],
                              [0, 0], [-0, -1], [-0, 6], [-5, 7], [0.5, 8],
                              [2, 6.25], [NaN, 3], [0, NaN], [Infinity, 1],
                              [2147483646, 2147483650], [4294967291, 4294967295],
                              [4294967295, 4294967299]]) {
        print(alternate({v: 1, step: 3}, {step: 2, v: 0}, start, end));
        const same = {v: 2, step: 1};
        print(alternate(same, same, start, end));
        print(parity(start, end));
        print(cycle(start, end));
    }
    print(alternate({v: 1e30, step: 1}, {v: -1e30, step: 2}, 0, 7));
    print(alternate({v: -0, step: -0}, {v: NaN, step: Infinity}, 0, 6));
    const log = [];
    const observable = {
        get v() { log.push("read"); return 4; },
        set v(v) { log.push(v); },
        step: 1
    };
    print(alternate(observable, {step: 3, v: 1}, 1, 8), log.join(","));
})();
