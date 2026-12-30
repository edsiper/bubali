// Several fields are still live at the final assignment. Some operands
// are used again after a conditional, a conversion or another field.
(function () {
    function Row(n) {
        this.a = n + 1;
        this.b = n + 2;
        this.c = n + 3;
        this.d = n + 4;
        this.e = n + 5;
        this.f = n + 6;
        this.g = n + 7;
        this.h = n + 8;
    }
    function Spread(n, m) {
        this.a = n + 1;
        this.b = m - 2;
        this.c = n * 3;
        this.d = m / 4;
        this.e = n < m ? m + 5 : n - 6;
        this.f = m - n;
        this.g = this.a + this.b;
        this.h = (n + 1) & (m - 2);
    }
    function Using(n) {
        this.a = n + 10;
        this.b = n | 2;
        this.c = n ^ 3;
        this.d = n - 4;
        this.e = n + 5;
        this.f = n * 6;
        this.g = n >>> 7;
        this.h = n + 10;
        this.i = this.c + this.d;
        this.j = n * 2;
        this.k = [n, this.a];
        this.l = this.k;
    }
    function run(n) {
        let total = 0;
        let last, spread, using;
        for (let i = 0; i < n; i++) {
            last = new Row(i);
            spread = new Spread(i, n - i);
            using = new Using(i);
            const row = last.a + last.b + last.c + last.d + last.e + last.f + last.g + last.h;
            const mix = spread.a + spread.b + spread.c + spread.d + spread.e + spread.f + spread.g + spread.h;
            const wide = using.a + using.b + using.c + using.d + using.e + using.f + using.g +
                using.h + using.i + using.j + using.k[0] + using.l[1];
            if (row !== i * 8 + 36 || using.k !== using.l) throw Error("live values");
            total += row + mix + wide;
        }
        print(total, JSON.stringify([last, spread, using]));
    }
    run(2017);
    let count = 0;
    function make(x) { return new Row(x); }
    for (let i = 0; i < 512; ++i) make(i);
    print(JSON.stringify(make({valueOf() { return ++count; }})), count);
    Object.defineProperty(Row.prototype, "c", {configurable: true, set(v) { this.captured = v; }});
    print(JSON.stringify(make(42)), JSON.stringify(make("s")));
    delete Row.prototype.c;
    print(JSON.stringify(make(-1)));
})();

// A remainder may call a native helper after several other values were
// computed. Its destination can reuse an input that has already died.
(function () {
    function Sample(a, b) {
        this.shift = b >> 17;
        this.offset = b + 6;
        this.mask = a ^ 11;
        this.scale = a * 2;
        this.rem = a % 12;
    }
    function sum(a, b) {
        return (b >> 17) + (b + 6) + (a ^ 11) + (a * 2) + (a % 12);
    }
    let rows = 0, calls = 0;
    for (let i = 0; i < 363; ++i) {
        const a = i - 120, b = (i % 31) - 4;
        const row = new Sample(a, b);
        rows = (rows * 7 + row.shift + row.offset + row.mask + row.scale + row.rem) | 0;
        calls = (calls * 17 + sum(a, b)) | 0;
    }
    print(rows, calls);
})();

// Keep every result live while the final field reuses a constant's
// register. An inherited setter must see exactly the preceding writes.
(function () {
    function Wide(n) {
        this.a = n + 1;
        this.b = n + 2;
        this.c = n + 3;
        this.d = n + 4;
        this.e = n + 5;
        this.f = n + 6;
        this.g = n + 7;
        this.h = n + 8;
        this.i = n + 9;
        this.j = n + 10;
        this.k = n + 11;
        this.l = n + 12;
    }
    function make(n) { return new Wide(n); }
    let sum = 0;
    for (let i = 0; i < 700; ++i) {
        const n = i - 300, row = make(n);
        const keys = Object.keys(row);
        if (keys.length !== 12) throw Error("field count");
        for (let j = 0; j < keys.length; ++j) {
            if (row[keys[j]] !== n + j + 1) throw Error("field value");
        }
        sum += row.a + row.j + row.l;
    }
    const log = [];
    Object.defineProperty(Wide.prototype, "j", {
        configurable: true,
        set(v) { log.push(Object.keys(this).join(""), v); }
    });
    print(sum, JSON.stringify(make(1)), log.join());
    delete Wide.prototype.j;
    print(JSON.stringify(make(-13)));
})();

// Retain some records through several collections. A replaced prototype,
// an inherited setter and a changed initializer must all be observed.
(function () {
    function Pixel(x, y, z) { this.x = x; this.y = y; this.z = z; }
    function make(x) { return new Pixel(x, x + 1, x + 2); }
    const old = Pixel.prototype;
    const keep = [];
    for (let i = 0; i < 2048; ++i) {
        const p = make(i);
        if (!(i % 127)) keep.push(p);
    }
    if (globalThis.gc) gc();
    let writes = 0;
    Pixel.prototype = {
        set y(v) { ++writes; this.saved = v; },
        get y() { return this.saved + 10; }
    };
    const q = make(7);
    if (Object.getPrototypeOf(q) !== Pixel.prototype || q.y !== 18 || writes !== 1)
        throw Error("stale constructor layout");
    if (!keep.every((p, i) => Object.getPrototypeOf(p) === old &&
        p.x === i * 127 && p.y === p.x + 1 && p.z === p.x + 2))
        throw Error("retained record");

    function Point() { this.init.apply(this, arguments); }
    Point.prototype.init = function (x, y) { this.x = x; this.y = y; };
    function sum(x) { const p = new Point(x, x + 1); return p.x + p.y; }
    for (let i = 0; i < 1000; ++i)
        if (sum(i) !== i + i + 1) throw Error("forwarded fields");
    Point.prototype.init = function (x, y) { ++writes; this.x = x; this.y = -y; };
    if (globalThis.gc) gc();
    print(keep.length, q.x, q.y, q.z, sum(18), writes);
})();
