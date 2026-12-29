"use strict";
(function () {
    function strip(s) { return s.replace(/[ab]/g, ""); }
    function dollar(s) { return s.replace(/[ab]/g, "<$&>"); }
    function fromLocal(s, table) { return s.replace(/[ab]/g, function (c) { return table[c]; }); }
    for (let i = 0; i < 400; i++) {
        if (strip("xaba") !== "x" || dollar("ab") !== "<a><b>") throw Error("substitution");
        if (fromLocal("ab", {a: "A", b: "B"}) !== "AB") throw Error("local");
    }
    print(strip("a😃b"), RegExp.input, RegExp.lastMatch, RegExp.leftContext, RegExp.rightContext);
    print(fromLocal("ab", {a: "α", b: "X"}), dollar("aa"));
    function create(table) {
        return {
            replace(s) { return s.replace(/[ab]/g, c => table[c]); },
            set(value) { table = value; }
        };
    }
    const first = {a: "x", b: "y"};
    const left = create(first), right = create({a: "1", b: "2"});
    function check(obj, input, expected) {
        const output = obj.replace(input);
        if (output !== expected) throw Error(input + " gave " + output);
    }
    for (let i = 0; i < 600; i++) {
        check(left, "caba", "cxyx");
        check(right, "a🙂b", "1🙂2");
    }
    print(left.replace("a-b!"), RegExp.input, RegExp.lastMatch, RegExp.leftContext, RegExp.rightContext);
    print(left.replace("un"), RegExp.input, RegExp.lastMatch);
    first.a = "xy";
    check(left, "aa", "xyxy");
    left.set({a: "α", b: "β"});
    print(left.replace("aab"), right.replace("aab"));

    let gets = 0;
    left.set({
        a: "before",
        get b() {
            ++gets;
            left.set({a: "after"});
            if (typeof gc === "function") gc();
            return "!";
        }
    });
    print(left.replace("aba"), gets);
    left.set({get a() { ++gets; throw "lookup"; }});
    try { left.replace("aa"); } catch (e) { print(e, gets); }
    left.set(new Proxy({a: "proxy"}, {
        get(obj, key) { ++gets; return obj[key]; }
    }));
    print(left.replace("aab"), gets);

    for (let i = 0; i < 500; i++) check(right, "ab", "12");
    const saved = String.prototype.replace;
    let previous, callback;
    String.prototype.replace = function (re, fn) {
        if (re === previous || fn === callback || re.lastIndex !== 0) throw Error("reused literal");
        previous = re;
        callback = fn;
        re.lastIndex = 10;
        return this + fn("a");
    };
    try {
        print(right.replace("a"), right.replace("b"), previous.lastIndex);
    } finally { String.prototype.replace = saved; }
    for (let i = 0; i < 500; i++) check(right, "ab", "12");
    const native = RegExp.prototype[Symbol.replace];
    RegExp.prototype[Symbol.replace] = function (s, fn) {
        return s + this.global + (typeof fn === "function" ? fn("b") : "text");
    };
    try { print(right.replace("a"), strip("ab")); } finally { RegExp.prototype[Symbol.replace] = native; }
    for (let i = 0; i < 500; i++) check(right, "ab", "12");
    const exec = RegExp.prototype.exec;
    let calls = 0;
    RegExp.prototype.exec = function (s) {
        ++calls;
        return exec.call(this, s);
    };
    try { print(right.replace("ab"), calls); } finally { RegExp.prototype.exec = exec; }
}());
