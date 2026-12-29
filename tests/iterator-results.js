(function () {
    const collect = typeof gc === "function" ? gc : () => {};
    function step(next) { return next(); }
    let total = 0;
    const retained = [];
    for (let n = 0; n < 125; n++) {
        const it = [n, n + 1].values();
        const next = it.next.bind(it);
        const a = step(next), b = step(next);
        const end = step(next), again = step(next);
        total += a.value + b.value;
        if (a === b || end === again || !again.done || b.done) throw Error("identity");
        if (n % 62 === 0) retained.push(a, b, end, again);
        a.value = -1;
        end.done = false;
    }
    collect();
    print(total, JSON.stringify(retained));
    print(JSON.stringify(Object.getOwnPropertyDescriptors(retained[1])));
    const proto = Object.create(Array.prototype);
    const items = [1, , "abc", { live: true }];
    const iter = items.values(), next = iter.next.bind(iter);
    Object.setPrototypeOf(items, proto);
    Object.defineProperty(proto, 1, {get() { collect(); print("getter"); return 5; }});
    print(step(next).value, step(next).value);
    items.push(1.25);
    print(JSON.stringify([step(next), step(next), step(next)]));
    print(step(next).done);
    items.push(8);
    print(step(next).done);
    const throwing = [0, 1, 2];
    Object.defineProperty(throwing, 1, { get() { throw "stopped"; } });
    const other = throwing.values();
    const read = other.next.bind(other);
    print(step(read).value);
    try { step(read); } catch (e) { print(e); }
    print(step(read).value);
    const keys = [9].keys();
    const entries = [8].entries();
    print(step(keys.next.bind(keys)).value, JSON.stringify(step(entries.next.bind(entries))));
    const original = Object.getPrototypeOf(iter).next;
    try { step(original.bind({})); } catch (e) { print(e.name); }
    function all(...args) { collect(); return [this.tag, args]; }
    const bound = all.bind({ tag: "first" });
    print(JSON.stringify([bound(), bound(1, 2), bound.bind(null, 3)(), bound.bind(null, 4)(5)]));
    function Pair(a, b) { collect(); this.args = [a, b]; this.target = new.target === Pair; }
    const First = Pair.bind(null, 1);
    const Both = First.bind(null, 2);
    print(JSON.stringify([new First(2), new Both(), new (Pair.bind(null))(3, 4)]));
    const target = new Proxy(all, { apply(fn, receiver, args) {
        collect(); return Reflect.apply(fn, receiver, args.reverse());
    } });
    print(JSON.stringify(target.bind({ tag: 7 }, "x", "y")()));
})();
