// The same call site sees several distinct code bodies and then changes
// kind. Collect output from callbacks to catch repeated side effects.
(function () {
    const log = [];
    function dispatch(obj, n) {
        try { return obj.run(n, n + 1); }
        catch (e) { return e.name; }
    }
    function sum(a, b) {
        if (a < 0) throw new RangeError("negative");
        return this.k + a + b;
    }
    function product(a, b) {
        "use strict";
        const result = this.k + a * b;
        if (a === 11) log.push("called", this.k, b);
        return result;
    }
    const list = [
        {k: 1, run: sum},
        {k: 3, run: product},
        {k: 5, run(a, b) { return this.k + arguments.length + b; }},
        {k: 7, run(a, b) { if (b < 2) throw new Error(); return this.k - a; }},
        {k: 9, run: function(a, b) { return this.k * b - a; }}
    ];
    let total = 0;
    for (let i = 0; i < 2500; ++i) total += dispatch(list[i % list.length], i % 29 + 1);
    print(total, log.length, log.slice(-3));
    print(dispatch(list[0], -1), dispatch(list[3], -3));
    list[1].run = list[0].run;
    print(dispatch(list[1], 12));
    const probe = {k: 22, run: new Proxy(product, {
        apply(f, obj, args) { log.push("proxy"); return Reflect.apply(f, obj, args); }
    })};
    print(dispatch(probe, 4), log.pop());
    probe.run = function* (x) { yield x * 2; };
    print(dispatch(probe, 5).next().value);
    probe.run = class Example {};
    print(dispatch(probe, 6));
    probe.run = (x, y) => this === globalThis ? y : x;
    print(dispatch(probe, 7));
    probe.run = product.bind({k: 44});
    print(dispatch(probe, 8));
    probe.run = Math.min;
    print(dispatch(probe, 9));
    probe.run = null;
    print(dispatch(probe, 10));
    probe.run = product;
    print(dispatch(probe, 11), log.slice(-3));
    function invoke(f, n) { return f(n); }
    function strict(n) { "use strict"; return this === undefined ? n : -n; }
    function loose(n) { return this === globalThis ? n : -n; }
    for (let i = 0; i < 400; ++i) total += invoke(i % 2 ? strict : loose, i);
    print(total, invoke(strict, 6), invoke(loose, 9));
})();

