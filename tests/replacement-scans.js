// Single-character scans can cross multibyte text. Ignore case, nested
// sets and negation can match a non-ASCII character with an ASCII pattern.
"use strict";
(function () {
    let table = {"<": "lt", "&": "λ", ">": "🦊", "0": "", "x": "$&", "\0": "nul"};
    const convert = c => table[c];
    const different = {"<": "'", "&": "X", ">": "", x: "<", "\0": "!!!"};
    const log = [];
    let hits = 0;
    const alt = function (x) { return table[x]; };
    const append = (x, i) => { hits++; return x + i; };
    function compact(s) {
        let h = 0;
        for (let j = 0; j < s.length; j++) h = Math.imul(h, 31) + s.charCodeAt(j) | 0;
        return s.length + "/" + h;
    }
    function check(re, s, fn) {
        let out = "";
        for (let i = 0; i < 48; i++) out = s.replace(re, fn);
        print(compact(out), re.lastIndex, compact(RegExp.lastMatch), compact(RegExp.leftContext), compact(RegExp.rightContext));
    }
    const re = /[<>&x0\0]/g;
    for (const n of [0,1,2,7,8,9,100]) {
        const s = "😃<&\u0000x0>ö".repeat(n) + "\ud800X";
        check(re, s, convert);
        check(re, s, alt);
        check(re, s, "x😀");
        print(compact(s.replaceAll("x", "🙂🙂")), compact(s.replaceAll("<", "")), compact(s.replaceAll(">", "($&)")));
    }
    const old = table;
    table = different;
    print("x<>&".replace(re, convert), "x<>&".replace(re, alt));
    table = old;
    table["<"] = "new";
    print("x<>&".replace(re, convert), "x<>&".replace(re, alt));
    // A getter on a later match can change the rest of the callback results.
    const accessed = Object.create(null);
    accessed.x = "before";
    Object.defineProperty(accessed, "&", {get() {
        log.push(RegExp.lastMatch, re.lastIndex);
        if (typeof gc === "function") gc();
        table = {x:"after", "&":"A", "<":"C"};
        return "G";
    }});
    table = accessed;
    print("xx&x<&".replace(re, convert), log.join(","));
    check(re, "x<&", append);
    print(hits);
    for (let rx of [/K/giu, /[s]/giu, /\w/giu, /[^q]/gu, /./g, /\s/g, /\d/g, /[\u0000-\u00ef]/g]) {
        const s="KKſS\u00a0é🙂4\n";
        check(rx, s, "b");
        const single = new RegExp(rx.source, rx.flags.replace("g",""));
        single.lastIndex = 77;
        for (let i = 0; i < 120; i++) single.test(s);
        print(single.test(s), single.lastIndex, compact(RegExp.lastMatch));
    }
})();
