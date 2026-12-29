// The first match can start at zero. Only the successful result array is
// truthy. Projections still expose UTF-16 offsets and legacy match state.
(function () {
    "use strict";
    function position(re, s) {
        var m = re.exec(s);
        if (m) {
            var sum = 10, start = 3;
            return sum + m.index - start;
        }
        return -1;
    }
    function direct(re, s) { return re.exec(s).index; }
    function optional(re, s) { return re.exec(s)?.index; }
    function later(re, s, keep) {
        var m = re.exec(s);
        if (!m) return "-";
        var i = m.index;
        while (i < s.length) {
            if (keep && i === s.length - 1) return m.input + "," + m[0];
            ++i;
        }
        return i;
    }
    function captured(re, s) {
        const m = re.exec(s);
        function read() { return m[0]; }
        return m ? m.index + "," + read() : "-";
    }
    function evaluated(re, s) {
        const m = re.exec(s);
        return m ? m.index + "," + eval("m[0]") : "-";
    }
    const samples = ["none", "!", "☺!2", "\uD83C\uDF31!3", "x&", "z".repeat(140) + "!"];
    function show(fn, re, s, keep) {
        try {
            return [fn(re, s, keep), re.lastIndex, RegExp.lastMatch, RegExp.$1].join("/");
        } catch (err) {
            return err.name;
        }
    }
    for (const fn of [position, direct, optional, later, captured, evaluated]) {
        for (const re of [/[!&]/, /[!&]/g, /[!&]/y, /(?<mark>[!&])(\d)?/d, /(?=!)/, /[!&]/u]) {
            for (let i = 0; i < 128; ++i) show(fn, re, samples[i % samples.length], false);
            re.lastIndex = 0;
            print(fn.name, re, samples.map(s => show(fn, re, s, true)).join("|"));
        }
        const re = /[!&]/;
        let calls = 0;
        re.lastIndex = {valueOf() { ++calls; return 1; }};
        print(show(fn, re, "a!", true), calls);
        re.lastIndex = {valueOf() { throw new RangeError(); }};
        print(show(fn, re, "!"));
        re.lastIndex = 0;
        re.exec = s => {
            ++calls;
            return {0: "X", input: s, get index() { ++calls; return 0; }};
        };
        print(show(fn, re, "x!", true), calls);
        delete re.exec;
        print(show(fn, re, {toString() { ++calls; return "!"; }}), calls);
        const frozen = Object.freeze(/!/g);
        print(show(fn, frozen, "!"), show(fn, frozen, "none"));
    }
})();
