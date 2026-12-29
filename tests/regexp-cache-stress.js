// Exercise shared dynamic patterns, flag changes, eviction and live
// receivers in two realms. Every object retains its own prototype and index.
(function() {
    const other = Realm.createAllowCrossRealmAccess();
    const Foreign = Realm.eval(other, "RegExp");
    const flags = ["g", "iy", "dg", "dgi", "u", "ms", "gv", "diu"];
    const hot = [];
    const text = "Abab\nab";
    let sum = 0;
    for (let i = 0; i < 96; ++i) {
        const C = i & 1 ? Foreign : RegExp;
        const f = flags[(i >> 1) % flags.length];
        const left = new C("(ab|a.)", f);
        const right = new RegExp(left.source, f);
        left.lastIndex = i % text.length;
        const m = left.exec(text);
        const n = right.exec(text);
        if (Object.getPrototypeOf(left) !== C.prototype ||
            Object.getPrototypeOf(right) !== RegExp.prototype) throw Error("prototype");
        if (m) sum += m.index + m[1].length + (m.indices ? m.indices[0][1] : 0);
        if (n) sum += n.index + n[1].charCodeAt(0);
        if ((i & 7) < 4) hot.push(left);
        if (i % 3 === 0) right.compile("a", "y");
        sum += left.lastIndex + right.lastIndex;
        for (let j = 0; j < 7; ++j) {
            const id = i * 7 + j;
            const r = new C("(?:X" + id + ")|a", flags[j]);
            sum += r.test("x" + id + "a") ? 1 + r.lastIndex : -1;
        }
        if (i % 31 === 0 && typeof gc === "function") gc();
    }
    print(sum, hot.length);
    for (const item of hot) {
        sum += item.lastIndex + Number(item.test(text)) + item.lastIndex;
        item.lastIndex = 0;
        sum += item.exec(text)[1].charCodeAt(0);
    }
    print(sum);
})();
