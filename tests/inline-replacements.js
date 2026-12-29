// Exercise a returned replacement inside a second optimized caller. Check
// the original argument order and the live closure when a late guard fails.
"use strict";
(function () {
    const log = [];
    function collect() { if (typeof gc === "function") gc(); }
    function factory(table) {
        return {
            lookup(c) { return table[c]; },
            literal(value) { return String(value).replace(/[ab]/g, c => table[c]); },
            constant(value) { return String(value).replace(/[ba]/g, "_"); },
            swap(value) { table = value; }
        };
    }
    function literal(obj, value) { return obj.literal(value); }
    function constant(obj, value) { return obj.constant(value); }
    function apply(re, value, replacement) { return String(value).replace(re, replacement); }
    function call(re, value, replacement) {
        const before = re.lastIndex;
        const result = apply(re, value, replacement);
        return [before, result, re.lastIndex, RegExp.lastMatch].join("/");
    }
    const left = factory({a:"A", b:"B"}), right = factory({a:"X", b:"Y"});
    const pattern = /[ab]/g;
    for (let i = 0; i < 900; i++) {
        const obj = i & 1 ? left : right;
        const expected = i & 1 ? "B/A" : "Y/X";
        if (literal(obj, "b/a") !== expected || constant(obj, "abc") !== "__c" ||
            call(pattern, "b/a", obj.lookup) !== "0/" + expected + "/0/a") throw Error(i);
    }
    left.swap({a:"αα", b:"😀"});
    for (const n of [0, 1, 62, 63, 64, 65, 127, 254, 255, 256, 511, 512, 513, 65535, 65536]) {
        const sparse = "x".repeat(n) + "a!b";
        const dense = "b".repeat(Math.min(n, 520));
        if (literal(left, sparse) !== "x".repeat(n) + "αα!😀" ||
            constant(left, sparse) !== "x".repeat(n) + "_!_" ||
            apply(pattern, dense, left.lookup) !== "😀".repeat(dense.length)) throw Error(n);
    }
    for (const value of [0, -0, -1.7, NaN, Infinity, null, undefined, true, false, Symbol("a"), -1n,
        "βa😀b", {}, {[Symbol.toPrimitive](hint) { log.push(hint); collect(); return "aba"; }}]) {
        print(literal(left, value), constant(left, value), call(pattern, value, left.lookup));
    }
    for (const index of [-0, .25, 4, null, undefined, -1n, NaN, {}, "abc"]) {
        pattern.lastIndex = index;
        print(call(pattern, "xaba", left.lookup), Object.is(pattern.lastIndex, -0));
    }
    left.swap({
        get a() { log.push("a"); collect(); return "R"; },
        get b() { log.push("b"); return "L"; }
    });
    print(literal(left, "aab"), call(pattern, "abc", left.lookup));
    left.swap({a:0, b:{}});
    print(literal(left, "aaab"), call(pattern, "abc", left.lookup));
    print(call(pattern, "abc", "$&-$&"), call(pattern, "abc", "x!"));
    print(call(pattern, "ab0a", (m, p, s) => { collect(); log.push(m + p); return s; }));
    const old = RegExp.prototype[Symbol.replace];
    RegExp.prototype[Symbol.replace] = function (s) { log.push(s); return "custom"; };
    print(literal(right, "u"), constant(left, "u"), call(pattern, "abc", left.lookup));
    RegExp.prototype[Symbol.replace] = old;
    pattern.exec = () => null;
    print(call(pattern, "xyz", left.lookup));
    delete pattern.exec;
    Object.freeze(pattern);
    try { call(pattern, "a", left.lookup); } catch (e) { log.push(e.name); }
    print(log.join(","));
})();
