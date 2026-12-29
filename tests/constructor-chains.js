// A producer returns a fresh value, which can pass through two consumers.
// Check the final result, visibility and evaluation order after retraining.
(function () {
    "use strict";
    const log = [];
    function Point(x, y) { this.x = x; this.y = y; }
    Point.prototype.sum = function () { return this.x + this.y; };
    Point.prototype.total = function () { return this.sum() + this.x; };

    function point(x) { return new Point(x + 2, x - 1); }
    function scale(p) {
        const t = new Point(0, 0);
        t.x = p.x * 3;
        t.y = p.y * 2;
        return t;
    }
    function add(p) { return p.x + p.y; }
    function keep(p) { return p; }
    function loop(n, start) {
        let sum = 0;
        for (let i = 0; i < n; ++i) {
            const x = start + (i % 11) / 2;
            sum += add(scale(point(x))) + point(x).total() + scale(point(x)).x;
        }
        return sum;
    }
    function escaped(x) { return keep(point(x)); }
    function final(x) { return scale(point(x)); }
    function mixed(x) {
        let original;
        const n = add(original = point(x));
        return [original.x, n].join("/");
    }

    const sum = loop(500, -2.5);
    for (let i = 0; i < 500; ++i) {
        let x = (i % 11 - 5) / 2;
        const a = escaped(x), b = escaped(x);
        if (a === b || a.y !== x - 1 || !(b instanceof Point)) throw "lost identity";
        mixed(x);
    }
    print(sum, mixed(7), loop(1, -0), loop(1, 0.5));
    Object.defineProperty(Point.prototype, "sum", {
        get() {
            log.push("get", this.x, this.y);
            return function () {
                log.push("call", this instanceof Point);
                return this.y - this.x;
            };
        }
    });
    print(loop(1, 4), log.join(","));
    log.length = 0;
    Object.defineProperty(Point.prototype, "x", {
        set(x) { log.push("set", x); this.data = x * 2; },
        get() { log.push("read"); return this.data; }
    });
    print(loop(1, 4), mixed(7), final(1).x, log.join(","));
    log.length = 0;
    try {
        loop(1, { valueOf() { log.push("valueOf"); throw "stop"; } });
    } catch (e) {
        print(e, log.join(","));
    }
})();
