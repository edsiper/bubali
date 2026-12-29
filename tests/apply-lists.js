(function () {
    "use strict";
    const collect = typeof gc === "function" ? gc : () => {};
    function sum() {
        let result = 0;
        for (let i = 0; i < arguments.length; ++i) result += arguments[i];
        return result;
    }
    function first() {
        return [arguments.length, arguments[0], arguments[1], arguments[2],
                arguments[arguments.length - 1]].join();
    }
    function Record() { this.text = first.apply(null, arguments); }
    let result = 0;
    const values = Array.from({ length: 128 }, (_, i) => i);
    for (let i = 0; i < 400; i++) {
        result += sum.apply(null, values);
        result += Reflect.apply(sum, {}, values);
    }
    print(result, Reflect.construct(Record, values).text);
    const list = [1, 2, 3, 4, 5];
    function change(a, b, c) {
        list.length = 0;
        list.push(12, 13, 14);
        collect();
        return first.apply(null, arguments) + "/" + [a,b,c];
    }
    print(change.apply(null, list), list);
    const row = [11, ,3];
    row.length = 129;
    print(first.apply(null,row),Reflect.apply(first,null,row),Reflect.construct(Record,row).text);
    const events = [];
    const inherited = Object.create(Array.prototype, {
        1: { get() { events.push("get"); row[2] = 99; collect(); return 8; } }
    });
    Object.setPrototypeOf(row, inherited);
    print(first.apply(null, row), events.join());
    const data = [1, 2, 3];
    Object.defineProperty(data, 1, {
        get() { events.push("own"); data[2] = 19; return 6; }
    });
    print(first.apply(null, data), events.join());
    const traced = new Proxy({length:3,1:55}, {
        get(o, k) { events.push(k); collect(); return o[k]; }
    });
    print(Reflect.apply(first, null, traced), events.join());
    function repeat(n) {
        if (n === 0) return first.apply(null, arguments);
        const s = repeat.apply(undefined, [n - 1, n, 7, 8, 9]);
        if (arguments[0] !== n || arguments[1] !== n + 1) throw Error("nested");
        return s;
    }
    print(repeat(100,101), first.apply(null, new Uint8Array([11,22,33])));
    const large = Array.from({ length: 5000 }, (_, i) => i);
    print(sum.apply(null, large), first.apply(null, Object.freeze(large)));
    for (const copy of [[], [1], [null, undefined], [, , , ], [1, , 3, 4, , 6], Object.seal([0, , 6])]) {
        print(first.apply(null, copy));
    }
    function* gen() { yield first.apply(null, arguments); }
    const it = gen.apply(null, values);
    values.length = 0;
    collect();
    print(it.next().value);
    function fail() { throw arguments[1]; }
    try { fail.apply(null, [1, "stop", 0]); } catch (e) { print(e); }
    print(first.apply(null, [1, 2, 3]), first.apply(null, null));
})();
