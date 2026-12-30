(function () {
    function combine(a, b, c) { return a + b + c; }
    function append(a, b) { return a + b + "!"; }
    function alias(a, b) { return (a = a + b) + a; }
    function uninitialized(a, b) {
        let joined = a + b + late;
        let late = "x";
        return joined;
    }
    for (let i = 0; i < 300; ++i) {
        combine("one", "two", "three");
        append("one", "two");
        alias("a", "b");
    }
    for (const n of [0, 21, 22, 23, 24, 25, 122, 124, 125, 126, 127, 128, 4096]) {
        const a = "x".repeat(n);
        const out = combine(a, "\ud83d", "\udc2e");
        print(n, out.length, out.codePointAt(n), append(a, "é").slice(-2));
    }
    const events = [];
    function value(tag, v) {
        return { [Symbol.toPrimitive](hint) { events.push(tag, hint); return v; } };
    }
    print(combine(value("a", 1), value("b", 2), value("c", "3")), events.join(","));
    print(append("a", new String("b")), alias("a", "b"));
    try { combine("a", "b", Symbol()); } catch (e) { print(e.name); }
    try { uninitialized("a", "b"); } catch (e) { print(e.name); }
    print(combine("a", "b", "c"), append("", ""));
})();

(function () {
    const keys = new Map();
    for (let i = -2; i < 600; ++i) keys.set("" + i, i);
    if (typeof gc === "function") gc();
    for (let i = -2; i < 600; ++i) {
        if (String(i) !== i + "" || keys.get(String(i)) !== i) throw "decimal key";
    }
    print(keys.size, [NaN, -0, 0, 0.5, 511, 512, -1, Infinity].map(x => "" + x).join());
}());

(function () {
    "use strict";
    let calls = 0;
    function word(n) {
        ++calls;
        if (n === 53) throw new Error("stop");
        if (n === 71 && typeof gc === "function") gc();
        return String(n);
    }
    function join(a, b, n) {
        return a + b + "…" + word(n) + "." + word(n + 1) + "/" + (n ? word(n + 2) : "") + "!";
    }
    const keys = new Map();
    for (let i = 0; i < 1200; ++i) {
        const n = i % 89;
        const a = "x".repeat((13 * i) % 155), b = i % 3 ? "😀" : "";
        let value;
        try {
            value = join(a, b, n);
        } catch (e) {
            if (e.message !== "stop" || n < 51 || n > 53) throw e;
            continue;
        }
        const expected = [a, b, "…", n, ".", n + 1, "/", n ? n + 2 : "", "!"].join("");
        if (value !== expected) throw new Error("chained strings");
        if (i % 7 === 0) keys.set(value, expected);
    }
    for (const [key, expected] of keys) {
        if (key !== expected || keys.get(expected) !== expected) throw new Error("published string");
    }
    print(calls, keys.size);
})();
