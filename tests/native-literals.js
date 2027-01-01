"use strict";
// Records, short arrays and constructor receivers that machine code can
// allocate. Warm each site, then change what its guards rely on.
(function () {
    const keep = [];
    for (let i = 0; i < 97; ++i) keep.push(null);
    let order = "";
    function note(x) { order += x; return x; }
    function collect(minor) {
        if (typeof gc !== "function") return;
        if (minor) gc({type: "minor"});
        else gc();
    }
    const log = {n: 0, add(x) { this.n = x; }};
    function Pair(a, b) { log.add(a); this.a = a; this.b = b; }
    Pair.prototype.sum = function () { return this.a + this.b; };
    class Wide { constructor(i) { log.add(i); this.i = i; this.j = -i; this.k = null; this.l = "l"; this.m = [i]; } }

    const sites = {
        empty: i => ({}),
        none: i => [],
        pair: (i, v) => ({i, v}),
        record: (i, v) => ({i, v, s: "s" + i, n: null, u: undefined, t: i % 2 === 0, last: -0}),
        nested: (i, v) => ({i, inner: {v, list: [v, i]}}),
        list: (i, v) => [i, v],
        holes: (i, v) => [, i, , v],
        constants: i => [1, 2.5, -0, "x"],
        deferred: (i, v) => ({i, items: [1, 2, 3, , 5, "six"]}),
        wider: (i, v) => ({i, v, items: [1, 2, 3, 4, 5], z: 0}),
        receiver: (i, v) => new Pair(i, v),
        wide: i => new Wide(i),
        ordered: (i, v) => order.length < 40 ? [note("a"), {b: note("b"), c: note("c")}] : [0, {b: 1, c: 2}],
    };
    function show(x) {
        if (Object.is(x, -0)) return "-0";
        if (x === undefined) return "undefined";
        if (x === null || typeof x !== "object") return typeof x === "string" ? JSON.stringify(x) : String(x);
        if (Array.isArray(x)) {
            let s = "[" + x.length + ":";
            for (let i = 0; i < x.length; ++i) s += (i in x ? show(x[i]) : "hole") + " ";
            return s + "]";
        }
        return x.constructor.name + "{" + Object.keys(x).map(k => k + "=" + show(x[k])).join(" ") + "}";
    }
    function fill(make, n, v) {
        for (let i = 0; i < n; ++i) keep[i % 97] = make(i, v);
        return keep[(n - 1) % 97];
    }
    for (const name of Object.keys(sites)) {
        const make = sites[name];
        const first = fill(make, 1500, 3);
        collect(true);
        print(name, show(first), show(keep[40]));
        // Other representations of the second field, one at a time.
        for (const v of [0.5, -0, "text", null, undefined, {deep: 1}, NaN, 2 ** 31])
            print(" ", show(fill(make, 2, v)));
        // Each result owns its contents.
        const a = make(1, 2), b = make(1, 2);
        if (Array.isArray(a)) { a.push("more", "and", "more"); a[0] = "changed"; }
        else { a.i = "changed"; a.extra = 1; a.another = 2; if (a.items) a.items[0] = "changed"; }
        print(" ", show(a), show(b), a !== b);
        collect(false);
        print(" ", show(fill(make, 400, 7)), show(first));
    }
    print(order);

    // Guards on prototypes, new.target and frozen or accessor-laden results.
    const before = sites.receiver(1, 2);
    Pair.prototype = {sum() { return "replaced"; }};
    print(before.sum(), sites.receiver(1, 2).sum(), fill(sites.receiver, 300, 1).sum());
    print(Object.getPrototypeOf(Reflect.construct(Pair, [1, 2], Wide)) === Wide.prototype);
    Pair.prototype = 5;
    print(Object.getPrototypeOf(sites.receiver(1, 2)) === Object.prototype);
    let sets = 0;
    Pair.prototype = {set a(v) { sets += v; }, sum() { return this.b; }};
    print(fill(sites.receiver, 10, 4).sum(), sets, Object.keys(keep[3]).join());
    // Literals define their fields without calling an inherited setter.
    Object.defineProperty(Object.prototype, "v", {set() { sets = "called"; }, configurable: true});
    Object.defineProperty(Array.prototype, "1", {set() { sets = "called"; }, configurable: true});
    print(show(sites.pair(1, 2)), show(sites.list(1, 2)), show(sites.holes(1, 2)[3]), sets);
    delete Object.prototype.v;
    delete Array.prototype[1];
    print(show(fill(sites.pair, 300, 9)), show(fill(sites.holes, 300, 9)));
    // An exception while evaluating a later field leaves no result behind.
    let thrown = 0;
    const risky = (i, f) => ({i, v: f(i)});
    const check = i => { if (i % 50 === 49) throw i; return i; };
    for (let i = 0; i < 1000; ++i) try { keep[i % 97] = risky(i, check); } catch (e) { thrown += e === i; }
    print(thrown, show(risky(3, check)));
    let hash = 0;
    for (const o of keep) hash = (hash * 31 + (o.v | 0)) | 0;
    print(hash);
})();
