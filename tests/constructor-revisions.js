// Initializers can be replaced in place without changing the names or
// order of the properties. A parent can also acquire an inherited setter.
(function () {
    function Record() { this.initialize.apply(this, arguments); }
    function init(n) { this.x = n; this.y = n + 1; }
    function other(n) { this.x = n * 2; this.y = n * 3; }
    function sum() { return this.x + this.y; }
    const proto = {initialize: init, sum};
    Record.prototype = proto;
    function run(n) {
        const a = new Record(n);
        const b = new Record(n + 1);
        return a.sum() + b.sum();
    }
    function round() {
        let total = 0;
        for (let i = 1; i <= 90; ++i) total += run(i);
        print(total);
    }
    round();
    proto.initialize = other;
    round();
    proto.initialize = init;
    const original = Record.prototype;
    Record.prototype = {initialize: other, sum};
    round();
    Record.prototype = original;
    round();
    init.apply = function(obj, args) { return other.call(obj, args[0] + 1); };
    round();
    delete init.apply;
    round();
    let calls = 0;
    const parent = {set x(value) {
        ++calls;
        Object.defineProperty(this, "x", {value: -value});
    }};
    Object.setPrototypeOf(proto, parent);
    round();
    print(calls);
    Object.setPrototypeOf(proto, Object.prototype);
    round();
    let getters = 0;
    Object.defineProperty(proto, "initialize", {configurable: true, get() {
        if (++getters === 1 && globalThis.gc) gc();
        return getters % 2 ? init : other;
    }});
    round();
    print(getters);
    for (let i = 0; i < 10; ++i) {
        Record.prototype = {initialize: i % 2 ? init : other, sum};
        if (globalThis.gc) gc();
        round();
    }
    Record.prototype = {initialize: init, sum};
    Object.defineProperty(Record.prototype, "x", {value: 33});
    round();
})();
