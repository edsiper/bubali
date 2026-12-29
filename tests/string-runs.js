// Reuse the same loop with a new closure, a replaced method and a hole.
// A callback may see every prefix committed before its own conversion.
(function () {
    function writer(s) {
        return {
            put(part) { if (part !== null) s += part; },
            read() { return s; }
        };
    }
    function send(target, items, i) {
        for (; i < items.length - 1; i++) target.put(items[i]);
        return i;
    }
    function collect(items, s) {
        for (let i = 0; i < items.length; ++i) s += items[i];
        return s;
    }
    function visit(emit, items) {
        for (let i = 0; i < items.length; ++i) emit(items[i]);
    }

    const data = ["a", "b", "", "d", "e", "f", "g", "h", "end"];
    let checksum = 0;
    for (let k = 0; k < 140; ++k) {
        const a = writer("a"), b = writer("b");
        checksum += send(a, data, k % 2);
        visit(b.put, data);
        checksum += a.read().length + b.read().length + collect(data, "").length;
    }
    print(checksum);
    const big = Array.from({length: 512}, (_, i) => i % 2 ? "é" : "😀");
    const text = collect(big, "猫");
    print(text.length, text === "猫" + big.join(""), text.codePointAt(766));
    const mixed = [-1073741824, "雪", 511, 512, 1073741823, -0, 0.5, true, null, undefined];
    const output = writer("x");
    visit(output.put, mixed);
    print(collect(mixed, "x"), output.read(), mixed.join(""), mixed.join("😀"));
    const changes = ["A", 45, "B", -80, {toString() { changes[5] = 7; return "C"; }}, 0];
    print(changes.join("|"), changes[5]);
    changes[5] = 0;
    print(collect(changes, ""), changes[5]);

    const a = writer("A"), b = writer("B"), log = [];
    print(send(a, data, 2), send(b, data, 0), a.read(), b.read());
    const copy = data.slice();
    copy[5] = {
        toString() {
            log.push(a.read());
            a.put = x => log.push("new " + x);
            return "!";
        }
    };
    print(send(a, copy, 0), a.read(), log.join(","));
    const changing = data.slice();
    changing[5] = { toString() { changing.length = 2; return "!"; } };
    print(collect(changing, "start"));

    const inherited = data.slice();
    delete inherited[5];
    Object.setPrototypeOf(inherited, {get 5() { log.push(b.read()); return "i"; }});
    print(send(b, inherited, 0), log.pop(), b.read());
    const stop = data.slice();
    Object.defineProperty(stop, 6, {get() { throw new Error("read"); }});
    try { visit(b.put, stop); } catch (e) { print(e.name, b.read()); }
    try { visit(b.put, ["a", "b", "c", "d", Symbol("z")]); }
    catch (e) { print(e.name, b.read()); }

    let calls = 0, c = writer("C");
    const receiver = {get put() { ++calls; return c.put; }};
    print(send(receiver, data, 0), c.read(), calls);
    c.put = x => log.push(x);
    visit(c.put, ["a", "b", "c", "d", "e", null, "z"]);
    print(log.join(","));
    print(collect([1, 2, 3, 4, 5], 0), collect(data, "z".repeat(2048)).length);
})();
