(function () {
    const collect = typeof gc === "function" ? gc : () => {};
    const log = [];
    function attempt(action) {
        try {
            log.push(action());
        } catch (e) {
            log.push(e.name);
        }
    }
    function local(write) {
        if (write) value = 1;
        return value;
        let value;
    }
    attempt(() => local(false));
    attempt(() => local(true));
    function capture() {
        const read = () => value.x;
        const write = x => { value = {x}; };
        attempt(read);
        attempt(write);
        let value = {x: 7};
        return {read, write};
    }
    const cell = capture();
    collect();
    for (let i = 0; i < 100; ++i) cell.write(i);
    collect();
    attempt(cell.read);

    class Base {
        constructor(x) { this.x = x; }
    }
    class Derived extends Base {
        constructor(x) {
            const read = () => this.x;
            attempt(read);
            try { log.push(this); } catch (e) { log.push(e.name); }
            super(x);
            attempt(read);
        }
    }
    new Derived(123);

    let defaults = 0;
    function* sequence(a, b = ++defaults) {
        let value = 2;
        const next = () => ++value;
        yield () => [a, b, value];
        yield next();
        return value;
    }
    const it = sequence("first");
    const read = it.next().value;
    attempt(read);
    collect();
    log.push(it.next().value, it.next().value);
    attempt(read);
    print(JSON.stringify(log), defaults);

    let conversions = 0;
    function arithmetic(value, other) {
        const original = value++;
        --value;
        return [original, value, -value, value + other, value * other,
                value >>> other, value < other, value === other].join(",");
    }
    let count = 0;
    for (let i = 0; i < 100; i++) count += arithmetic(i, 3).length;
    print(count);
    const operand = {valueOf() { ++conversions; collect(); return 7; }};
    for (const v of [3, -0, 1.5, NaN, Infinity, 2 ** 40, "4", null, operand, 2n]) {
        try { print(arithmetic(v, 3)); } catch (e) { print(e.name); }
    }
    print(conversions);

    // A failed numeric index check can run JS or throw. A handler must
    // see the access that failed, even on the far side of a loop branch.
    let reads = 0;
    const keys = [-0, 1, 1.5, -1, 4294967294, 4294967295, "01", {
        [Symbol.toPrimitive]() { ++reads; collect(); return 1; }
    }, {
        [Symbol.toPrimitive]() { ++reads; collect(); throw "key"; }
    }];
    const table = {0: "z", 1: "o", "1.5": "p", "-1": "m", "01": "s",
                   4294967294: "i", 4294967295: "n"};
    function* lookup(base) {
        for (let i = 0; i < keys.length; ++i) {
            try {
                yield base[keys[i]];
            } catch (e) {
                yield e === "key" ? e : e.name;
            }
        }
    }
    for (let i = 0; i < 12; ++i) {
        const row = Array.from(lookup(table));
        if (row.join(",") !== "z,o,p,m,i,n,s,o,key") throw Error(row.join(","));
    }
    print(reads, lookup(null).next().value);
})();
