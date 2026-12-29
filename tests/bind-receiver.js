// Reuse call sites with new iterators and with observable length and name.
(function () {
    "use strict";
    const collect = typeof gc === "function" ? gc : () => {};
    function check(x, expected) {
        if (!Object.is(x, expected)) throw Error(String(x) + " expected " + String(expected));
    }
    function forward(fn, obj) { return fn.call(obj); }
    function bind(fn, receiver) { return fn.bind(receiver); }
    function read(array) {
        const method = array[Symbol.iterator];
        const it = forward(method, array);
        return bind(it.next, it);
    }
    let total = 0;
    for (let i = 0; i < 350; ++i) {
        const next = read([i]);
        check(next.length, 0);
        check(next.name, "bound next");
        total += next().value;
        check(next().done, true);
    }
    check(total, 61075);
    const next = read("🌍!");
    check(next().value, "🌍");
    check(next().value, "!");
    check(forward(Array.prototype.values, {0: "k", length: 1}).next().value, "k");
    const original = Array.prototype.values;
    const fn = function (x, y) { return this.answer + x + y; };
    const receiver = {answer: 1};
    const first = bind(fn, receiver);
    check(first(2, 3), 6);
    check(first.length, 2);
    check(first.name, "bound fn");
    const again = bind(first, {answer: 20});
    check(again.name, "bound bound fn");
    check(again(2, 3), 6);
    const log = [];
    const proto = Object.create(Function.prototype);
    Object.setPrototypeOf(fn, proto);
    Object.defineProperty(fn, "length", {
        configurable: true,
        get() {
            log.push("length");
            collect();
            Object.defineProperty(fn, "name", {
                configurable: true,
                get() { log.push("name"); return "changed"; }
            });
            return 7.75;
        }
    });
    const changed = bind(fn, receiver);
    check(changed.name, "bound changed");
    check(changed.length, 7);
    check(Object.getPrototypeOf(changed), proto);
    const proxy = new Proxy(fn, {
        get(t, k, r) { log.push("get " + k); return Reflect.get(t, k, r); },
        getOwnPropertyDescriptor(t, k) {
            log.push("own " + k);
            return Reflect.getOwnPropertyDescriptor(t, k);
        },
        getPrototypeOf(t) { log.push("proto"); return Object.getPrototypeOf(t); }
    });
    check(bind(proxy, receiver)(3, 4), 8);
    Object.defineProperty(fn, "length", {value: 2});
    Object.defineProperty(fn, "name", {configurable: true, get() { throw fn; }});
    try { bind(fn, receiver); throw 0; } catch (e) { check(e, fn); }
    try { forward(original, null); throw 0; } catch (e) { check(e instanceof TypeError, true); }
    const custom = {call(a) { log.push("call"); return a; }};
    check(forward(custom, receiver), receiver);
    check(bind({bind(a) { log.push("bind"); return a; }}, custom), custom);
    check(read([15])().value, 15);
    print(total, log.join(","));
}());
