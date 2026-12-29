// All matches are gathered before the first call. Changing the captured
// object, a descriptor or the regexp must affect the correct operation.
(function () {
    let table = {a: "A", b: "B", c: "C"};
    const translate = function translate(s) { return table[s]; };
    const arrow = s => table[s];
    const re = /[abc]/g;
    let sum = 0;
    for (let i = 0; i < 200; i++) {
        sum += "bacab".replace(re, translate).length;
        sum += "bc".replace(re, arrow).length;
    }
    print(sum, "zcbba!".replace(re, translate), RegExp.lastMatch, RegExp.leftContext, RegExp.rightContext);
    re.lastIndex = 42;
    print("xyz".replace(re, translate), re.lastIndex, RegExp.lastMatch, RegExp.input);
    const log = [];
    Object.defineProperty(table, "b", {get() {
        log.push([re.lastIndex, RegExp.lastMatch, RegExp.leftContext, RegExp.rightContext]);
        re.compile(/x/g);
        re.lastIndex = 77;
        table = {a: "new", b: "updated", c: "!"};
        if (typeof gc === "function") gc();
        return "read";
    }});
    print("aabcb-a".replace(re, translate), JSON.stringify(log), re.lastIndex);
    re.compile(/[abc]/g);
    let hits = 0;
    table = Object.create({get b() { ++hits; return "inherited"; }});
    table.a = "";
    table.c = {toString() { table.a = "changed"; ++hits; return "text"; }};
    print("abca".replace(re, arrow), hits);
    table = new Proxy({a: "p", b: "q"}, {get(target, key) { ++hits; return target[key]; }});
    print("abca".replace(re, translate), hits);
    table = {a: "a", get b() { ++hits; throw "caught"; }};
    try { "abba".replace(re, translate); } catch (e) { print(e, hits, re.lastIndex); }
    table = {a: "value", b: 3, c: false};
    print("cab".replace(re, translate));
    const dollar = "$&:$'$$";
    for (const pattern of [/[aB]/gi, /./gu, /[ab]/gy, /(a)|b/g, /a?/g]) {
        let result;
        for (let i = 0; i < 80; i++) result = "ab-c".replace(pattern, dollar);
        print(result, pattern.lastIndex, "a😃b".replace(pattern, (m, i) => m + i));
    }
    const wide = /[\u0000-\u007f]/g;
    for (let i = 0; i < 100; i++) {
        const s = "abc".repeat(i % 24);
        if (s.replace(wide, "x") !== "x".repeat(s.length)) throw Error("short scan");
    }
    for (const len of [63, 64, 65]) {
        const input = "a".repeat(len);
        print(input.replace(wide, (m, k) => k).length, wide.lastIndex);
    }
    print("aBcz".replace(/[ab]/ig, function (s) {
        ++hits;
        return table[s];
    }), hits);
}());
