(function () {
    const collect = typeof gc === "function" ? gc : () => {};
    function first(a) {
        "use strict";
        a = -1;
        return arguments.length + (arguments[0] || 0) + (arguments[1] || 0);
    }
    function indirect(k, value) {
        "use strict";
        const a = arguments[k];
        return [a, arguments["length"], arguments[1]];
    }
    function copy() {
        "use strict";
        const values = [];
        for (let i = 0; i < arguments.length; i++) values.push(arguments[i]);
        return values;
    }
    let sum = 0;
    for (let i = 0; i < 150; i++) {
        sum += first(i, 2) + first(1) + first();
        sum += indirect(1, i)[0] + copy(i, 1, 2)[0];
    }
    print(sum, JSON.stringify(copy(1, undefined, "abc", 3)));
    let calls = 0, escaped;
    function change() {
        calls++;
        escaped = this;
        this.length = 8;
        this[1] = "updated";
        collect();
        return "from prototype";
    }
    Object.defineProperty(Object.prototype, "6", { configurable: true, get: change });
    let result;
    try {
        result = indirect(6, "initial");
    } finally {
        delete Object.prototype[6];
    }
    collect();
    print(JSON.stringify(result), calls, escaped[1]);
    const key = Symbol("missing");
    Object.defineProperty(Object.prototype, key, { configurable: true, get: change });
    try {
        print(JSON.stringify(indirect(key, 1)), calls);
    } finally {
        delete Object.prototype[key];
    }
    const lookup = { [Symbol.toPrimitive]() { calls++; collect(); return "1"; } };
    print(JSON.stringify(indirect(lookup, 5)), calls);
    print(JSON.stringify(indirect("01", 6)), JSON.stringify(indirect(-0, 7)));
    function catches(k) {
        "use strict";
        try { return arguments[k]; }
        catch (e) { return e.name + "/" + arguments.length; }
    }
    print(catches("callee"), catches({toString() { throw Error("once"); }}));
    function method() { "use strict"; return arguments[0](); }
    function receiver() { "use strict"; return this[1] + this.length; }
    function edits(x) { "use strict"; arguments[0] = 8; return x + arguments[0]; }
    function leaky() { "use strict"; return [() => arguments[0], arguments[0]]; }
    function dynamic() { "use strict"; eval("arguments[0] = 9"); return arguments[0]; }
    function mapped(x) { x = 11; return arguments[0]; }
    function defaults(x = arguments.length, y = arguments[0]) { return x + (y || 0); }
    print(method(receiver, 5), edits(3), leaky(4)[0](), dynamic(1), mapped(2), defaults(), defaults(3));
})();

(function () {
    "use strict";
    function pick(k) { return arguments[k]; }
    function bounded(i, x) { return pick((i & 3) + 1, x, 4, 7, i); }
    function shifted(i, x) { return pick(((i & 1) << 1) + 1, x, 4, i); }
    function read(i, x) { return pick(i, x, 13); }
    let total = 0;
    for (let i = 0; i < 900; i++) total += bounded(i, i) + shifted(i, i) + read(i % 3, i);
    print(total);
    for (const x of [null, "tagged", 5n, undefined, {}, -0]) {
        print(Object.is(x, bounded(4, x)), Object.is(x, shifted(2, x)), Object.is(x, read(1, x)));
    }
    let keys = 0;
    const key = { [Symbol.toPrimitive]() { keys++; return "2"; } };
    for (const k of [NaN, Infinity, -Infinity, -1, -0, 0, 0.5, 1.25, 2, 3, 65536,
                     2147483647, 4294967294, 4294967295, 1e18, 1n, "-0", "2", "02",
                     "length", key, Symbol(), undefined, null, false]) {
        print(String(read(k, 45)));
    }
    print(keys);
})();
