(function () {
    "use strict";
    function define(record, key, value) {
        Object.defineProperty(record, key, {
            value, writable: true, enumerable: true, configurable: true
        });
    }
    const record = Object.create(null);
    for (let i = 0; i < 4096; ++i) define(record, i % 513, i);
    print(Object.keys(record).length, record[0], record[511], record["512"]);

    const symbol = Symbol("field");
    const hints = [];
    for (const key of [-0, "-0", "02", -1, 0.25, 2 ** 32 - 1, 2 ** 32,
                       Infinity, -Infinity, NaN, 9007199254740993123n, symbol]) {
        const field = { [Symbol.toPrimitive](hint) { hints.push(hint); return key; } };
        const obj = {};
        define(obj, field, 37);
        const [name] = Reflect.ownKeys(obj);
        print(typeof name, String(name), name === symbol, obj[key], Object.hasOwn(obj, field));
    }
    try {
        define(record, { toString() { throw new RangeError(); } }, 7);
    } catch (error) {
        print(error.name, hints.join(), Object.keys(record).length);
    }
})();

// Warm numeric reads and writes before passing a different kind of key.
// A failed index conversion must still use the original key exactly once.
(function () {
    let calls = 0;
    const symbol = Symbol("element");
    const index = { [Symbol.toPrimitive](hint) {
        ++calls;
        if (hint !== "string") throw Error(hint);
        return "2";
    }};
    const failure = { toString() { ++calls; throw new RangeError(); } };
    const keys = [-0, "-0", 1.25, Number.MIN_VALUE, 0.9999999999999999, NaN,
        Infinity, -Infinity, 2 ** 63, 0xffffffff, false, null, undefined,
        "02", 2n, symbol, index, failure];
    for (const key of keys) {
        const a = [5, 6, 7, 8];
        const read = Function("a", "i", "return a[i]");
        const set = Function("a", "i", "v", "a[i] = v");
        const arg = Function("i", "a", "b", "return arguments[i]");
        for (let n = 0; n < 128; ++n) {
            set(a, n & 3, read(a, n & 3) + 1);
            arg(n % 3, 21, 42);
        }
        try { set(a, key, 19); } catch (error) { print("set", error.name); }
        try { print("read", read(a, key), a[0], a[2], a.length); }
        catch (error) { print("read", error.name); }
        try { print("arg", String(arg(key, 21, 42))); }
        catch (error) { print("arg", error.name); }
        print("calls", calls);
    }
})();
