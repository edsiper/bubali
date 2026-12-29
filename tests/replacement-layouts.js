// An index into a replacement table can be reused while its keys stay
// the same. The values, receiver and set of matched characters can change.
(function () {
    let table = {a: "old", b: "B", "!": "*", "\0": "@", "\x7f": "?"};
    const get = c => table[c];
    function wrap(s) { return String(s).replace(/[a!b]/g, c => table[c]); }
    const first = /[a!\0]/g, second = /[b\x7f]/g, all = /[a!b\x7f\0]/g;
    const text = "😀a!\0bé\x7f";
    let sum = 0;
    for (let i = 0; i < 128; ++i) {
        table.a = "a".repeat((i & 3) + 1);
        sum += text.replace(first, get).length + text.replace(second, get).length;
        sum += text.replace(all, get).length + wrap(text).length;
    }
    table.a = "$&";
    print(sum, wrap("!a!"), text.replace(all, get), RegExp.lastMatch.charCodeAt(0));
    table = {a: "new", b: "", "!": "é", "\0": "🔔", "\x7f": "#"};
    if (typeof gc === "function") gc();
    print(wrap("ab!"), text.replace(all, get));
    const long = "β".repeat(32768) + "a!";
    print(wrap(long).slice(-4), wrap("ab!".repeat(130)).length);
    table.a = 42;
    print(wrap("a!b"), text.replace(all, get));
    table.a = {toString() { table.b = "next"; return "start"; }};
    print(wrap("ab"), "ab".replace(all, get));
    table = Object.freeze({b: "B", a: "A", "!": "|"});
    print(wrap("ab!"), "ab!".replace(all, get), "a\0b".replace(all, get));
    let calls = 0;
    const parent = {get b() { calls++; return "inherited"; }};
    table = {__proto__: parent, a: "own", "!": "."};
    print(wrap("a!b"), "bab".replace(all, get), calls);
    table = {a: "abc", b: "def", "!": "-"};
    for (let i = 0; i < 128; ++i) wrap("!ba");
    Object.defineProperty(table, "b", {get() {
        ++calls;
        const old = table;
        table = {a: "^", "!": "$", b: "changed"};
        return old.a;
    }});
    print(wrap("bab!"), calls, wrap("!ab"), Object.keys(table).join());
})();
