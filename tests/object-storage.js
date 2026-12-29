// Exercise the offsets for bound arguments, four in-object fields and
// array elements in the same hot call. Reuse one literal site on both
// sides of an edit to its properties and a write to borrowed elements.
(function () {
    function read(index, target, delta) {
        return target.values[index] + target.record.a + delta;
    }
    function make(i) {
        return { record: { a: i, b: 2 }, values: [11, 13, 17, 19, 23] };
    }
    function call(fn, target) { return fn(target, 3); }
    const second = read.bind(null, 1);
    const last = read.bind(null, 4);
    const saved = [];
    let total = 0;
    for (let i = 0; i < 6000; ++i) {
        const item = make(i);
        item.record.c = i;
        item.record.d = 4;
        total += call(second, item);
        if (i % 100 === 0) saved.push(item);
    }
    const x = saved[0], y = saved[1];
    x.values[1] = 37;
    x.record.e = y.record;
    x.record[2] = 42;
    delete x.record.b;
    Object.defineProperty(x.record, "a", { get() { return this.e.a; } });
    print(total, call(second, x), call(second, y), call(last, x));
    print(x.record[2], Object.keys(x.record).join(","), make(8).values[1]);

    class Box {
        pair = [1, , 3, 4];
        constructor(v) { this.pair[1] = v; }
    }
    for (const item of saved) {
        const arr = new Box(item).pair;
        arr.push(arr[1].values);
        arr.length = 2;
        arr.push(5, 6, arr[1].record);
        item.box = arr;
    }
    if (typeof gc === "function") gc();
    print(x.box[1] === x, x.box[4] === x.record, call(second, x.box[1]), y.box[4].a);
})();

// Constructor layouts can share the first three names of a four-slot
// buffer. A family or a sealed descriptor list needs the exact prefix.
(function () {
    function Open(wide) {
        this.one = 1;
        this.two = 2;
        this.three = 3;
        if (wide) this.four = 4;
    }
    Open.prototype = null;
    function Sealed(wide) {
        this.x = 1;
        this.y = 2;
        this.z = 3;
        if (wide) this.four = 4;
        Object.seal(this);
    }
    for (const C of [Open, Sealed]) {
        for (let i = 0; i < 100; ++i) {
            const wide = i % 2 === 1;
            const o = new C(wide);
            if (Object.keys(o).length !== (wide ? 4 : 3) ||
                ("four" in o) !== wide || o.four !== (wide ? 4 : undefined)) {
                throw Error("wrong constructor layout");
            }
        }
        print(Object.keys(new C(false)).join(), Object.keys(new C(true)).join());
    }
})();
