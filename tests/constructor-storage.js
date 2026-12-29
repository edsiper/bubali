// Exercise a virtual receiver followed by a real instance. Both checks
// must keep using the live constructor, even after prototype changes.
(function () {
    function Point(a, b, c) { this.a = a; this.b = b; this.c = c; }
    function pair(a, b) {
        const input = new Point(a, b, a);
        return new Point(input.b, input.a, input.c);
    }
    function inspect(a, b) {
        const point = pair(a, b);
        return [point.a, point.b, point.c, Object.keys(point).join("")];
    }
    function hot(n) {
        let sum = 0;
        for (let i = 0; i < n; ++i) {
            const p = pair(i, 2 * i);
            sum = (sum + p.a + p.b + p.c) | 0;
        }
        return sum;
    }
    function collect(i) {
        if (typeof gc !== "function") return;
        if (i % 3) gc({type: "minor"});
        else gc();
    }
    const proto = Point.prototype;
    const saved = [];
    for (let round = 0; round < 8; ++round) {
        print(hot(1200), inspect(-0, round + 0.5).join("/"));
        const first = pair(round, {owner: round});
        const second = pair(round + 1, "row" + round);
        saved.push(first, second);
        if (first === second || first.a.owner !== round) throw Error("identity");
        first.extra = second;
        first.last = pair(round, round + 0.25);
        collect(round);
    }
    for (let i = 0; i < saved.length; i += 2) {
        const p = saved[i];
        if (p.extra !== saved[i + 1] || p.last.c !== i / 2 || p.a.owner !== i / 2)
            throw Error("retained");
    }
    let calls = 0;
    const parent = {set b(value) {
        if (++calls === 1) collect(0);
        Object.defineProperty(this, "b", {value: -value, enumerable: true});
    }};
    for (const next of [Object.create(null), Object.create(Object.create(parent)),
                        null, {}, 42, proto]) {
        Point.prototype = next;
        const p = pair(4, 9);
        print(hot(750), calls, p.a, p.b, Object.getPrototypeOf(p) === next);
    }
    function Wrap() { this.init.apply(this, arguments); }
    function init(a, b) { this.a = a; this.b = b; }
    Wrap.prototype = {init};
    function use(n) {
        const obj = new Wrap(n, n + 1);
        return obj.a + obj.b;
    }
    function warm() {
        let v = 0;
        for (let i = 0; i < 1500; ++i) v += use(i);
        return v;
    }
    const apply = Function.prototype.apply;
    print(warm());
    let observed;
    try {
        Function.prototype.apply = function (obj, args) {
            obj.a = 2 * args[0];
            obj.b = args[1];
        };
        observed = warm();
    } finally {
        Function.prototype.apply = apply;
    }
    collect(1);
    print(observed, warm());
})();
