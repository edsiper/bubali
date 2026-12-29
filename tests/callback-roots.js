// Re-entry can remove an intermediate property, mutate the collection
// under a cursor, or discard every reference to an earlier operand.
"use strict";
(function () {
    function collect(minor) {
        if (!globalThis.gc) return;
        if (minor) gc({type: "minor"});
        else gc();
    }
    const seen = [];
    const left = {valueOf() { return "ab".repeat(101); }};
    const right = {get [Symbol.toPrimitive]() {
        collect(false);
        return hint => { seen.push(hint); collect(true); return 1; };
    }};
    print((left + right).length, +right, right == 1, right < 2);
    try { Symbol() * right; } catch (e) { seen.push(e.name); }
    try { Symbol() < right; } catch (e) { seen.push(e.name); }
    const large = {valueOf() { return BigInt("9".repeat(75)); }};
    print(String(large + {valueOf() { collect(false); return 1n; }}));
    print(seen.join(","));

    const key = {toString() { return "x".repeat(401); }};
    const proxy = new Proxy({}, {get(t, k) {
        collect(false);
        Object.defineProperty(t, k, {value: 43});
        return 43;
    }});
    print(proxy[key], proxy[key]);
    const args = {length: 3, get 0() { return {x: 1}; }, 1: {x: 2}, 2: {x: 3}};
    print(Reflect.apply(function(a, b, c) {
        delete args[1];
        collect(false);
        return a.x + b.x + c.x + this.x;
    }, {x: 4}, args));

    const text = ("a".repeat(34) + "😄").repeat(7);
    const needle = {toString() { return "a".repeat(34); }};
    print(text.replaceAll(needle, (s, i, str) => {
        collect(i % 3 !== 0);
        return [s.length, i, str.length].join("/");
    }));

    const json = '{"a":1,"b":{"c":true},"d":"text","e":1e+3,"f":[1,2]}';
    const trace = [];
    const result = JSON.parse(json, function(k, v, ctx) {
        if (k === "a") {
            this.b = {z: "changed"};
            delete this.d;
            this.f[1] = 5;
        }
        collect(k.length !== 0);
        trace.push(k + "=" + ctx.source);
        return v;
    });
    print(trace.join(","));
    const space = new String(" ");
    space.toString = () => " ".repeat(5);
    print(JSON.stringify(result, function(k, v) {
        if (k === "b") { delete this.f; return [{r: v.z}]; }
        collect(false);
        return v;
    }, space));
    const cycle = {};
    cycle.items = [cycle];
    try { JSON.stringify(cycle, (k,v) => { collect(false); return v; }); }
    catch (e) { print(e.name); }

    const map = new Map();
    const set = new Set();
    for (let i = 0; i < 150; ++i) { map.set(i, {i}); set.add(i); }
    collect(false);
    const keys = map.keys();
    keys.next();
    map.forEach(function(v,k,m) {
        if (k === 0) {
            try { m.forEach(() => { collect(true); throw 7; }); } catch (e) { print(e); }
            for (let i = 0; i < 148; ++i) m.delete(i);
            collect(false);
            m.set(170, {i: 170});
        }
        collect(true);
        print(this.base + v.i);
    }, {base: 3});
    print(Array.from(keys).join(","));
    set.forEach((k, v, s) => {
        if (k === 0) {
            s.clear();
            collect(false);
            s.add(155);
        }
        print(k, v);
    });
    for (let i = 0; i < 6; ++i) {
        const o = {i};
        map.set(170, o);
        set.add(o);
        collect(true);
        collect(true);
        print(map.get(170).i, set.has(o));
    }
})();
