(function () {
    "use strict";
    function put(target, name, value) {
        target[name] = value;
        return Object.prototype.hasOwnProperty.call(target, name);
    }
    function fill(target, names, values) {
        for (let i = 0; i < names.length; ++i) target[names[i]] = values[i];
        return target;
    }
    function check(x) {
        if (!x) throw Error("unexpected property");
    }
    const proto = { inherited: 1 };
    let total = 0;
    const names = ["alpha", "beta", "inherited", "çç", "count", "", "空", "🍎"];
    for (let i = 0; i < 800; ++i) {
        const obj = Object.create(proto);
        const name = names[i & 3];
        const k = ("-" + name).slice(1);
        check(put(obj, i & 4 ? name : k, i));
        check(Object.keys(obj).join() === name && obj[name] === i);
        check(put(obj, name, i + 0.5));
        total += obj[name];
        const out = fill({}, names.slice(0, 5), [i, "value", i * 3, obj, i + 1]);
        check(out["çç"] === obj && out.count === i + 1);
    }
    let calls = 0;
    Object.defineProperty(proto, "beta", {
        set(v) { ++calls; this.saved = v; },
        configurable: true
    });
    let o = Object.create(proto);
    check(!put(o, "beta", 7) && o.saved === 7);
    Object.defineProperty(proto, "beta", { value: 11, writable: false });
    try { put(Object.create(proto), "beta", 1); throw Error(); } catch (e) { check(e instanceof TypeError); }
    for (const closed of [Object.freeze(Object.create(proto)), Object.preventExtensions(Object.create(proto))]) {
        try { put(closed, "alpha", 1); throw Error(); } catch (e) { check(e instanceof TypeError); }
    }
    const converted = { [Symbol.toPrimitive]() {
        ++calls;
        Object.setPrototypeOf(o, { set alpha(v) { ++calls; this.alt = v; } });
        return "alpha";
    }};
    check(!put(o, converted, 42) && o.alt === 42);
    const symbol = Symbol("alpha");
    check(put(o, symbol, "symbol") && o[symbol] === "symbol");
    check(put(o, "", "empty") && o[""] === "empty");
    const next = { inherited: 17 };
    check(!put(o, "__proto__", next) && o.inherited === 17);
    const nil = Object.create(null);
    check(put(nil, "__proto__", 19) && nil.__proto__ === 19);
    const array = [];
    check(put(array, "5", "x") && array.length === 6);
    const trapped = new Proxy({}, { set(target, key, value) {
        ++calls;
        target.alt = key + value;
        return true;
    }});
    check(!put(trapped, "alpha", 15) && trapped.alt === "alpha15");
    for (let i = 0; i < 100; ++i) {
        const obj = {};
        for (let j = 0; j < 64; ++j) check(put(obj, "property" + j, j));
        check(Object.keys(obj).length === 64);
    }
    print(total, calls, array.length, Object.keys(o).join());
})();
