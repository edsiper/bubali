// Check the ordering, the original positions of ties and the observable
// conversions that keep a comparator on the ordinary callback path.
"use strict";
(function () {
    const ascending = (a, b) => a - b;
    const descending = (a, b) => b - a;
    function byKey(a, b) {
        const x = a.k, y = b.k;
        return x - y;
    }
    function hash(items) {
        let n = 0;
        for (const item of items) n = Math.imul(n, 31) + item.id | 0;
        return n;
    }
    function numbers(values) {
        return values.map(x => Object.is(x, -0) ? "-0" : String(x)).join();
    }
    for (const n of [3, 4, 17, 32, 33, 257, 1024, 4173]) {
        const items = [];
        for (let id = 0; id < n; id++) {
            const k = (id * 97 % 173) % 17 - 9;
            items.push(id & 1 ? {k, id} : {id, k});
        }
        const original = hash(items);
        const copy = items.toSorted(byKey);
        if (hash(items) !== original) throw new Error("changed input");
        print(n, hash(copy), hash(items.sort(byKey)), hash(items.sort((a, b) => b.k - a.k)));
        const zeros = Array.from({length: n}, (_, i) => [0, -1, -0, 1][i % 4]);
        print(zeros.sort(ascending).reduce((h, v) => Math.imul(h, 7) + (Object.is(v, -0) ? 3 : v) | 0, 0));
    }
    for (const cmp of [ascending, descending]) {
        const data = [1, 0, -0, Infinity, 0, -0, -Infinity, Infinity, 1, 2];
        print(numbers(data.toSorted(cmp)), numbers(data.sort(cmp)));
        print(numbers([4, NaN, 3, -1, 2, NaN, 0].sort(cmp)));
    }
    function literals() { return [5, 1, 4, 2, 3]; }
    function dispatch(values) { return values.sort(ascending); }
    for (let i = 0; i < 96; i++) dispatch(literals());
    const borrowed = {0: 6, 2: 3, 3: 1, sort: Array.prototype.sort};
    let reads = 0;
    Object.defineProperty(borrowed, "length", {get() { reads++; return 4; }});
    print(dispatch(borrowed) === borrowed, reads, borrowed[0], borrowed[1], borrowed[2], 3 in borrowed);
    print(dispatch(new Uint16Array([8, 3, 5])).join());
    const a = literals(), b = literals();
    print(a.sort(ascending) === a, a.join(), b.join());
    print(Object.freeze(b).toSorted(descending).join());
    try { b.sort(ascending); } catch (e) { print(e.name); }
    print([3, undefined, 2, , 1, 4].sort(ascending).join());
    const log = [];
    const key = {get k() { log.push("get"); return 2; }};
    const proxy = new Proxy({k: 3, id: 1}, {get(t, k) { log.push(k); return t[k]; }});
    const group = [proxy, Object.create(key), {k: 4}, {k: 1}];
    group.sort(byKey);
    print(log.join(), group.map(item => item.k).join());
    const discarded = [{k: 1}, {k: 2}, {k: 3}, {k: 4}];
    Object.defineProperty(discarded[1], "extra", {get() { throw 42; }});
    try { discarded.sort((x, y) => (x.extra, x.k - y.k)); } catch (e) { print(e); }
    try { discarded.sort((x, y) => { const z = missing; let missing; return x.k - y.k; }); }
    catch (e) { print(e.name); }
    const converted = {valueOf() { log.push("convert"); return 3; }};
    print([4, converted, 1, 2].sort(ascending).indexOf(converted), log.join());
    try { [4n, 3n, 2n, 1n].sort(ascending); } catch (e) { print(e.name); }
    const called = new Proxy(ascending, {apply(f, t, args) {
        log.push("apply");
        return Reflect.apply(f, t, args);
    }});
    print([5, 1, 3, 2, 4].sort(called).join(), log.join());
    const words = Array.from({length: 91}, (_, i) => ["😀", "!", "é", "\ue000", "a", "ab", "\udfff"][i % 7]);
    print(words.sort().map(x => x.charCodeAt(0)).join());
})();
