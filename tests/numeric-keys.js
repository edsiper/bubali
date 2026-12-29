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
