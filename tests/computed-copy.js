(function () {
    "use strict";
    function copy(row, name, out) {
        let value;
        while (row) {
            if (name.indexOf("/") > 0) {
                const path = name.split("/");
                value = row.data;
                let i = 0;
                while (i < path.length && value != null) value = value[path[i++]];
                break;
            }
            if (name in row.data) {
                value = row.data[name];
                break;
            }
            row = row.parent;
        }
        out[name] = value;
        return value;
    }
    function pair(row, out) { return copy(row, "a", out) + copy(row, "b", out); }
    const row = {data: {a: 9, b: 3}, parent: null};
    let sum = 0, calls = 0;
    for (let i = 0; i < 2000; ++i) sum += pair(row, {});
    print(sum);
    const out = {};
    const child = {data: {x: {y: 14}}, parent: row};
    print(pair(child, out), copy(child, "x/y", out), JSON.stringify(out));
    const inherited = Object.create({set b(v) { calls++; this.seen = v; }});
    print(pair(row, inherited), JSON.stringify(inherited), calls);
    const target = {};
    const changed = {data: {
        get a() {
            calls++;
            Object.defineProperty(target, "a", {set(v) { calls += v; }});
            return 4;
        },
        b: 1
    }};
    print(pair(changed, target), calls, JSON.stringify(target));
    try { pair(row, Object.freeze({})); } catch (error) { print(error.name); }
    const proxy = new Proxy({}, {set(obj, k, v) { calls++; obj[k] = 2 * v; return true; }});
    print(pair(row, proxy), JSON.stringify(proxy), calls);
    const key = {
        indexOf() { calls++; return -1; },
        [Symbol.toPrimitive]() { calls++; return "a"; }
    };
    print(copy(row, key, {}), calls);
})();
