// Check collection scans at every early exit, with mutable receivers,
// readers that invoke JS and mixed SameValueZero keys.
(function () {
    function total(m, keys, n) {
        let s = -0;
        for (let i = 0; i < n; i++) s += m.get(keys[i]) || 7;
        return s;
    }
    function shifted(m, keys, n) {
        let s = 0;
        for (let i = 1; i <= n; i += 2) s -= m.get(keys[(i * 3 + 1) % n]) ?? 4;
        return s;
    }
    function masked(m, keys, n) {
        let s = 3;
        for (let i = 0; i < n; i++) s += m.get(keys[(i + 4) & 15]);
        return s;
    }
    function count(m, keys) {
        let s = 0;
        for (let i = 0; i < keys.length; ++i) s += m.has(keys[i]);
        return s;
    }
    function purge(m, keys) {
        let s = 0;
        for (let i = 0; i < keys.length; i++) s += m.delete(keys[i]);
        return s;
    }
    function drop(m, keys, n) {
        for (let i = 0; i < n; i += 3) m.delete(keys[i]);
    }
    function plain(m, keys, n) {
        let s = 0;
        for (let i = 0; i < n; ++i) s += m.get(keys[i]);
        return s;
    }
    const id = Symbol("key");
    const ks = ["a", "b", 1, 1.1, {}, [], null, undefined, 0, -0, NaN, 1n, id, false, true, "🙂"];
    const initial = ks.map((x, i) => [x, i - 4]);
    const pairs = new Map(initial);
    for (let i = 0; i < 70; ++i) {
        const m = new Map(initial), set = new Set(ks);
        const n = i % 19;
        const cursor = m.entries();
        const before = cursor.next().value;
        print(total(m, ks, n), shifted(m, ks, n), masked(m, ks, n), plain(m, ks, n));
        drop(m, ks, n);
        print(before[1], Array.from(cursor, v => v[1]).join(), count(m, ks), count(set, ks));
        print(purge(set, ks), purge(m, ks), set.size, m.size);
    }
    for (const v of [undefined, null, false, true, 0, -0, NaN, Infinity, -Infinity, "", "5", "x", 1n, id]) {
        const m = new Map(initial);
        m.set(ks[6], v);
        for (const fn of [total, shifted, masked, plain]) {
            try { print(fn(m, ks, 16)); } catch (e) { print(e.name); }
        }
    }
    for (let n = 0; n < ks.length; ++n) {
        const m = new Map(initial);
        const a = ks.slice();
        const order = [];
        Object.defineProperty(a, n, {get() {
            order.push(m.size);
            m.delete = function (key) {
                order.push("delete");
                return Map.prototype.delete.call(this, key);
            };
            return ks[n];
        }});
        print(purge(m, a), m.size, order.join());
        const b = ks.slice();
        delete b[n];
        Object.setPrototypeOf(b, {[n]: ks[n]});
        print(total(pairs, b, 16), count(pairs, b), count(new Set(ks), b));
    }
    const coercions = [];
    const m = new Map(initial);
    m.set(ks[5], { valueOf() {
        coercions.push("v");
        m.get = function () { coercions.push("g"); return 3; };
        return -4;
    }});
    print(total(m, ks, 16), coercions.join());
    const again = new Set(ks);
    const before = again.values();
    before.next();
    Object.defineProperty(again, "delete", {get() {
        print("method", this.size);
        return Set.prototype.delete;
    }});
    drop(again, ks, 16);
    print(Array.from(before, x => typeof x).join());
    print(count({has(x) { return x ? "t" : 0; }}, ks));
    // The accumulator and bound may alias. A changed counter or a second
    // effect in the loop cannot be skipped by a native lookup.
    function moving(m, keys, s) {
        for (let i = 0; i < s; i++) s += m.get(keys[i]);
        return s;
    }
    print(moving(new Map(ks.map(k => [k, -1])), ks, 14));
    for (const n of [0, 3, 12, 16, 4.5, NaN, "6", -1]) {
        print(total(pairs, ks, n), shifted(pairs, ks, n));
    }
})();

// Optimizations of arithmetic indexes must distinguish multiplication on
// either side from the non-commutative forms and preserve call order.
(function () {
    const keys = Array.from({length: 64}, (_, i) => "k" + i);
    const m = new Map(keys.map((k, i) => [k, i % 9 === 0 ? null : i]));
    function multiply(m, keys, n) {
        let s = 0;
        for (let i = 0; i < n; ++i) s += m.get(keys[(3 * i + 2) % n]) ?? 5;
        return s;
    }
    function modulo(m, keys, n) {
        let s = 1;
        for (let i = 1; i < n; ++i) s -= m.get(keys[n % i]) || 4;
        return s;
    }
    function masked(m, keys, n) {
        let s = 0;
        for (let i = 0; i < n; i += 5) s += m.has(keys[(65535 * i + 4294967294) & 63]);
        return s;
    }
    function keyed(m, keys, n) {
        let s = 0;
        for (let i = 0; i < n; ++i) s += m["get"](keys[(2 + i) & 31]) ?? 7;
        return s;
    }
    function mismatch(m, keys, n) {
        let s = -0;
        for (let i = 0; i < n; ++i) s += (m.get(keys[i]) || 3) + 1;
        return s;
    }
    function compare(a) {
        return [multiply(m, a, 64), modulo(m, a, 64), masked(m, a, 64),
                keyed(m, a, 33), mismatch(m, a, 43), multiply(m, a, 60)].join();
    }
    for (let i=0;i<64;++i) compare(keys);
    print(compare(keys));
    const log = [];
    const watched = new Proxy(keys,{get(t,k,r){log.push(k);return Reflect.get(t,k,r)}});
    print(compare(watched), log.join());
    Object.defineProperty(keys, "10", {get() {
        m.set("k14", -30);
        log.push("changed");
        return "k1";
    }});
    log.length=0;
    print(compare(keys), log.join());
    let reads=0;
    Object.defineProperty(m, "get", {get() {
        ++reads;
        return reads & 1 ? Map.prototype.get : function () { return 1; };
    }});
    print(compare(keys), reads);
})();
