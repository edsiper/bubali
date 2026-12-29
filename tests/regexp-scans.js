// The species constructor can keep the splitter. Its final lastIndex and
// the legacy captures must agree with individual sticky exec calls.
(function () {
    "use strict";
    function split(re, text, limit, change) {
        let actual, calls = 0;
        re.constructor = {
            [Symbol.species]: function (pattern, flags) {
                actual = new RegExp(pattern, flags);
                actual.lastIndex = 1;
                return actual;
            }
        };
        const convert = {
            valueOf() {
                if (change) {
                    const original = actual.exec;
                    actual.exec = function (s) {
                        calls++;
                        return original.call(this, s);
                    };
                }
                return limit;
            }
        };
        const pieces = text.split(re, convert);
        print(JSON.stringify([pieces, actual.lastIndex, calls, RegExp.lastMatch, RegExp.$1]));
    }
    for (const change of [false, true]) {
        split(/(a)|(b)/d, "ccacbabczz", 4, change);
        split(/(a)|(b)/d, "ccacbabczz", 64, change);
        split(/(b)/, "ccacbabcb", 64, change);
        split(/(?=(.))/u, "😺élan\ud800Hi", 64, change);
        split(/(?=.)/u, "abc😺", 64, change);
        split(/()/, "", 5, change);
        split(/[,;]/, "no delimiter here", 5, change);
    }

    const text = "x\n🌕z\udc00";
    for (const re of [/(?:)/gu, /(?<name>((.)))/gdu, /(.)/gys, /(.)(.)/gu,
                      /[\w\d]/gi, /[a-z]+|$/gu, /(.)/gsu, /[a-z]/g]) {
        let value;
        for (let i = 0; i < 80; ++i) value = text.match(re);
        const state = [value, re.lastIndex, RegExp.lastMatch, RegExp.$1, RegExp.lastParen];
        for (const index of [-0, NaN, Infinity, 2.5]) {
            re.lastIndex = index;
            state.push(text.search(re), Object.is(re.lastIndex, index));
        }
        print(JSON.stringify(state));
    }
    const rx = /a/g;
    let runs = 0;
    rx.exec = function (s) {
        ++runs;
        return RegExp.prototype.exec.call(this, s);
    };
    print("aab".match(rx).join(), "bac".search(rx), runs);
    const frozen = Object.freeze(/b/g);
    for (const method of ["match", "search"]) {
        try { print("ab"[method](frozen)); } catch (err) { print(err.name); }
    }
})();
