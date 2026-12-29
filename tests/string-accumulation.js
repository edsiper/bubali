// Only the last value escapes from build. Retaining a prefix or
// observing the local in a closure requires immutable copies.
(function () {
    function build(parts) {
        var s = "";
        for (var i = 0; i < parts.length; ++i) {
            var t = parts[i];
            if (t !== undefined) s += t;
        }
        return s;
    }
    function retain(parts) {
        var s = "";
        var saved = [];
        for (var i = 0; i < parts.length; ++i) {
            var t = parts[i];
            saved.push(s);
            s += t;
        }
        return [s, saved.join("|")];
    }
    function closure(parts) {
        var s = "", log = [];
        function observe() { log.push(s); }
        for (var i = 0; i < parts.length; ++i) {
            var t = parts[i];
            observe();
            s += t;
        }
        return [s, log.join("|")];
    }
    const stable = new Map();
    for (let n = 0; n < 256; ++n) {
        const part = "x".repeat(n);
        const input = [part, "é", "", "中", "😀", part];
        const out = build(input);
        if (out !== input.join("")) throw Error("lost units at " + n);
        stable.set(out, n);
        const kept = retain(input);
        const observed = closure(input);
        const prefix = input.map((_, i) => input.slice(0, i).join("")).join("|");
        if (kept[0] !== out || observed[0] !== out || kept[1] !== prefix || observed[1] !== prefix)
            throw Error("changed prefix at " + n);
    }
    print(stable.size, stable.get("xxé中😀xx"), build(["", "", "a", undefined, "b"]));
    let calls = 0;
    const convert = { [Symbol.toPrimitive]() { ++calls; return build(["a", "b", "c"]); } };
    print(build(["start", "=", convert, "!"]), calls);
    try { build(["a", "b", Symbol(), "c"]); } catch (e) { print(e.name); }
    print(build(["a", "b", 7, "c"]), retain(["d", "e", "f"]));

    // Retain and branch off a long prefix, then index both results across
    // buffer and checkpoint boundaries including a split surrogate pair.
    const prefix = build(["p".repeat(127), "é", "中"]);
    const parts = [prefix, "", "a", "😀", "\ud801", "\udc01"];
    for (let i = 0; i < 256; ++i) parts.push(i & 1 ? "€" : "xy");
    const large = build(parts);
    const branch = build([prefix, "other", "z".repeat(256)]);
    const expected = parts.join("");
    if (prefix !== "p".repeat(127) + "é中" || branch !== prefix + "other" + "z".repeat(256))
        throw Error("changed shared prefix");
    for (let i = 0; i < expected.length; ++i) {
        if (large.charCodeAt(i) !== expected.charCodeAt(i) ||
            large.slice(i, i + 35) !== expected.slice(i, i + 35))
            throw Error("wrong checkpoint at " + i);
    }
    print(prefix.length, large.length, branch.length);
})();
