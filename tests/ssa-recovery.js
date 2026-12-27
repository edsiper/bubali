// Exercise optimized call chains with late effects and compare the visible
// order with d8. Every effect before the failing guard must occur once.
(function () {
    function step(o, a, i) {
        const x = o.left;
        o.count++;
        a[i] = x + o.count;
        return x + a[i] + o.read();
    }
    function run(o, a, i) {
        try { return step(o, a, i) + 1; }
        catch (e) { return "caught " + e; }
    }
    function read() { return this.right; }
    const o = {left: 2, right: 3, count: 0};
    const log = [];
    Object.setPrototypeOf(o, {read});
    let r;
    for (let i = 0; i < 500; i++) r = run(o, new Array(4), 2);
    print(r, o.count);
    const proto = Object.create(Array.prototype);
    Object.defineProperty(proto, 2, {
        get() { log.push("get"); return 17; },
        set(v) { log.push("set" + v); o.left++; }
    });
    const a = Object.setPrototypeOf(new Array(4), proto);
    print(run(o, a, 2), o.left, o.count, log.join());
    Object.defineProperty(o, "right", {
        get() { log.push("throw"); throw "late"; }
    });
    print(run(o, a, 2), o.left, o.count, log.join());
    Object.setPrototypeOf(o, {read() { return 9; }});
    print(run(o, Object.freeze([1, 2, 3]), 2), o.left, o.count, log.join());
})();

(function () {
    function choose(o, x, y, obj) {
        let code = o.seed[0];
        const equal = x === y;
        if (equal) code += 1;
        if (x !== y) code += 2;
        if (x < y) code += 4;
        if (x <= y) code += 8;
        if (x > y) code += 16;
        if (x >= y) code += 32;
        if (obj != null) code += 64;
        if (obj === undefined) code += 128;
        if (obj) code += 256;
        o.total += code;
        return (equal ? code : 0) + o.total;
    }
    function run(o, x, y, obj) { return choose(o, x, y, obj); }
    const o = {seed: [0], total: 0};
    for (let i = 0; i < 500; i++) run(o, i % 3, 1, i % 2 ? o : null);
    const values = [-Infinity, -1, -0, 0, Number.MIN_VALUE, 3, Infinity, NaN];
    for (const obj of [null, undefined, {}, 0, "x", false]) {
        let sum = 0;
        for (const x of values) for (const y of values) sum += run(o, x, y, obj);
        print(sum, o.total);
    }
})();

(function () {
    function change(a, b, x) {
        const n = a.length, before = a[1];
        const removed = b.pop();
        const after = a[1], size = a.length;
        const pushed = b.push(x);
        return before + removed + after + a[1] + size + n + pushed;
    }
    function run(a, b, x) { return change(a, b, x); }
    const a = [1, 2], b = [3, 4];
    let last;
    for (let i = 0; i < 500; i++) last = run(a, b, i);
    print(last, run(a, a, 9), a.join(), b.join());
    const events = [];
    const c = [2, 0];
    Object.defineProperty(c, 1, {configurable: true, get() { events.push("read"); return 4; }});
    print(run(a, c, 5), c.join(), events.join());
    const d = [0, 0];
    d.push = function (v) { events.push("push" + v); return 11; };
    print(run(a, d, 8), d.join(), events.join());
    try { run(a, Object.freeze([1, 2]), 5); } catch (e) { print(e.name); }
})();

(function () {
    function Create() { this.init.apply(this, arguments); }
    function init(x, y) { this.x = x; this.y = y; }
    Create.prototype.init = init;
    function make(v) { return new Create(v.x + 1, v.y + 2); }
    function sum(v) { const z = make(v); return z.x + z.y; }
    const v = {x: 3, y: 4};
    let r;
    for (let i = 0; i < 500; i++) r = sum(v);
    print(r);
    Create.prototype.init = function (x, y) { this.x = x * 3; this.y = y; };
    print(sum(v));
    Create.prototype = {init};
    print(sum(v));
    const apply = Function.prototype.apply;
    Function.prototype.apply = function (self, args) { self.x = 10; self.y = args[1]; };
    const changed = sum(v);
    Function.prototype.apply = apply;
    print(changed, sum(v));
    let count = 0;
    Object.defineProperty(Create.prototype, "x", {
        set(v) { count++; this.value = v * 4; }, get() { return this.value; }
    });
    print(sum(v), count);
})();

// Both constructors share wrapper code. The live prototypes, initializer
// and global selector must still be checked on every construction.
function makeWrapper() { return function () { this.init.apply(this, arguments); }; }
var Envelope = makeWrapper(), Payload = makeWrapper();
var registry = {types: {Payload}};
Envelope.prototype.init = function (x) { this.payload = new registry.types.Payload(x, 2); };
Payload.prototype.init = function (x, y) { this.x = x; this.y = y + 1; };
function wrap(x) { return new Envelope(x); }

(function () {
    let a;
    const events = [], input = {};
    for (let i = 0; i < 600; i++) a = wrap(input);
    const b = wrap(input);
    print(a !== b, b.payload !== a.payload, b.payload.x === input, b.payload.y);
    const type = makeWrapper();
    type.prototype.init = function (x, y) { events.push("init"); this.x = x + y; };
    registry.types.Payload = type;
    print(wrap(7).payload.x, events.join());
    registry.types.Payload = Payload;
    Object.defineProperty(Payload.prototype, "x", {
        set(x) { events.push("inner"); this.state = x * 2; }
    });
    Object.defineProperty(Envelope.prototype, "payload", {
        set(p) { events.push("outer"); this.child = p; }
    });
    print(wrap(8).child.state, events.join());
    Object.defineProperty(registry, "types", {
        get() { events.push("get"); throw "stop"; }
    });
    try { wrap(4); } catch (e) { print(e, events.join()); }
})();

(function () {
    function Item(x, next) { this.x = x; this.next = next; }
    Item.prototype.read = function () { return this.x; };
    Item.prototype.advance = function () { return this.next; };
    function walk(o, start) {
        o.item = start;
        let sum = 0;
        while (o.item != null) {
            o.count++;
            sum += o.item.read();
            o.item = o.item.advance();
        }
        return sum;
    }
    function run(o, start) { return walk(o, start); }
    const b = new Item(3, null), a = new Item(4, b);
    const o = {item: null, count: 0}, log = [];
    for (let i = 0; i < 400; i++) run(o, a);
    const proto = Object.create(Item.prototype);
    Object.defineProperty(proto, "read", {
        get() {
            log.push(this === b, o.count);
            return function () { return 3 * this.x; };
        }
    });
    Object.setPrototypeOf(b, proto);
    print(run(o, a), o.count, log.join());
    Object.setPrototypeOf(b, Item.prototype);
    Item.prototype.read = function () { log.push(this.x); return this.x + 1; };
    print(run(o, null), run(o, a), o.count, log.join());
})();

(function () {
    function Bag(n) { this.values = new Array(n); }
    function make(o, n) { o.count++; return new Bag(n); }
    function run(o, n) { return make(o, n); }
    const o = {count: 0};
    let a;
    for (let i = 0; i < 400; i++) a = run(o, 3);
    const x = {valueOf() { throw "coercion"; }};
    const b = run(o, x).values;
    print(a instanceof Bag, a.values.length, 0 in a.values, b.length, b[0] === x);
    const results = [];
    for (const n of [0, -0, 4, 5, 4294967295, 4294967296, -1, 0.5, NaN]) {
        try { results.push(run(o, n).values.length); }
        catch (e) { results.push(e.name); }
    }
    print(results.join(), o.count);
    const original = Array;
    let calls = 0;
    Array = new Proxy(original, {construct(t, args) { calls++; return {n: args[0]}; }});
    const list = run(o, 17).values;
    Array = original;
    Object.defineProperty(Bag.prototype, "values", {set(x) { this.saved = x; }});
    print(list.n, calls, run(o, 2).saved.length, o.count);
})();

(function () {
    function A() { this.init.apply(this, arguments); }
    function B() { this.init.apply(this, arguments); }
    function C(n) { this.items = new Array(n); }
    A.prototype.init = function (n) { this.x = new B(n); };
    B.prototype.init = function (n) { this.y = new C(n); };
    function make(o, n) { o.count++; return new A(n); }
    function run(o, n) { return make(o, n); }
    const o = {count: 0}, events = [];
    let first;
    for (let i = 0; i < 400; i++) first = run(o, 2);
    Object.defineProperty(B.prototype, "y", {
        set(v) { events.push("set", o.count); this.saved = v; }
    });
    print(run(o, 4).x.saved.items.length, first.x.y.items.length, events.join(), o.count);
    try { run(o, -1); } catch (err) { print(err.name, o.count, events.join()); }
})();

(function () {
    function Item(x) { this.x = x; this.y = 2; }
    function attach(box, x, value) {
        const n = new Item(x);
        box.count++;
        box.ref = n;
        n.a = value;
        n.b = x;
        n.c = value;
        return n;
    }
    function run(box, x, value) { return attach(box, x, value); }
    const box = {count: 0, ref: null}, value = {}, events = [];
    let last;
    for (let i = 0; i < 500; i++) last = run(box, i, value);
    print(box.count, last === box.ref, last.a === last.c, last.b, Object.keys(last).join());
    Object.defineProperty(Item.prototype, "b", {
        set(v) {
            events.push(this === box.ref, this.a === value, box.count, v);
            throw "stop";
        }
    });
    try { run(box, 777, value); } catch (e) { events.push(e); }
    print(events.join(), box.count, box.ref.x, Object.keys(box.ref).join(), last.b);
})();

(function () {
    function Record(x) { this.x = x; this.y = 2; }
    Record.prototype.extra = 9;
    const ref = new Record(50);
    function read(flag, change, n) {
        const o = new Record(n);
        const alias = flag ? o : ref;
        const first = alias.x;
        if (change) o.extra = n;
        o.info = alias;
        return first + alias.extra + o.info.x;
    }
    function run(flag, change, n) { return read(flag, change, n); }
    let sum = 0, hits = 0;
    for (let i = 0; i < 600; i++) sum += run(i % 2 === 0, i % 3 === 0, 4);
    print(sum, run(true, false, 7), run(true, true, 7), run(false, true, 7), ref.extra);
    Object.defineProperty(Record.prototype, "extra", {
        get() { hits++; return this.x + 1; },
        set(v) { hits += v; }
    });
    print(run(true, false, 7), run(false, true, 7), hits);
})();

(function () {
    function calc(o, x, y) {
        const a = o.a + 1, b = o.b + 2, c = o.c + 3, d = o.d + 4;
        o.count++;
        const r = x % y, q = x ** y;
        const p = Math.min(x, y) + Math.max(x, y) + Math.clz32(y);
        return a + b + c + d + r + q + p + Math.sin(0) + Math.imul(x, y);
    }
    function run(o, x, y) { return calc(o, x, y); }
    const o = {a: 1, b: 2, c: 3, d: 4, count: 0}, log = [];
    let r;
    for (let i = 0; i < 400; i++) r = run(o, 3, 2);
    print(r, o.count, Number.isNaN(run(o, 3, 0)));
    const original = Math.min;
    Math.min = function (x, y) { log.push(o.count); return x + y; };
    const v = run(o, 3, 2);
    Math.min = original;
    try { run(o, 4, {valueOf() { log.push(o.count); throw "stop"; }}); }
    catch (e) { log.push(e); }
    print(v, o.count, log.join());
    function signs(o, x, y) {
        o.r = x % y;
        o.p = Math.pow(x, y);
        o.m = Math.min(x, 0);
        return Math.round(x);
    }
    function check(o, x, y) { return signs(o, x, y); }
    const m = {r: 0, p: 0, m: 0};
    for (let i = 0; i < 400; i++) check(m, -2, 3);
    const z = check(m, -0, 3);
    print([z, m.r, m.p, m.m].map(n => 1 / n).join());
})();

(function () {
    function leaf(x, obj, y) { this.reads++; return obj.value + x + y; }
    function mid(h, o, n) { "use strict"; h.calls++; return h.invoke(n+2, o, n*3); }
    function relay(o, h, n) { "use strict"; return mid(h, o, n+1); }
    function run(h, o, n) { return relay(o, h, n) + 4; }
    function batch(h, o, n, count) {
        let r;
        for (let i = 0; i < count; i++) r = run(h, o, n);
        return r;
    }
    const h = {invoke: leaf, calls: 0, reads: 0}, o = {value: 5}, log = [];
    print(batch(h, o, 2, 400), h.calls, h.reads);
    Object.defineProperty(o, "value", {get() {
        const args = leaf.arguments;
        log.push(args.length, args[0], args[1] === this, args[2], h.reads);
        return 10;
    }});
    print(batch(h, o, 5, 1), log.join(), h.calls);
    h.invoke = function (x, obj, y) { throw [this === h, x, obj === o, y].join(); };
    try { batch(h, o, 3, 1); } catch (err) { print(err, h.calls, h.reads); }
})();

(function () {
    function probe(o, n, flag) {
        if (flag) n += 10;
        else n -= 2;
        o.reads++;
        return Math.max(o.x, 0);
    }
    function forward(o, n, flag) { "use strict"; return probe(o, n+1, flag); }
    function batch(o, n, count) {
        let total = 0;
        for (let i = 0; i < count; i++) total += forward(o, n, i % 2 === 0);
        return total;
    }
    const obj = {reads: 0, x: 3}, seen = [];
    print(batch(obj, 1, 400));
    Object.defineProperty(obj, "x", {get() {
        const a = probe.arguments;
        seen.push(a[0] === this, a[1], a[2], this.reads);
        return 4;
    }});
    print(batch(obj, 7, 2), seen.join());
})();

(function () {
    function check(o, v) { "use strict"; o.n++; return Array.isArray(v); }
    function batch(o, v, n) {
        let r;
        for (let i = 0; i < n; i++) r = check(o, v);
        return r;
    }
    const o = {n: 0}, a = [];
    print(batch(o, a, 400), batch(o, 3, 1), batch(o, null, 1), o.n);
    const pair = Proxy.revocable(a, {}), log = [];
    log.push(batch(o, pair.proxy, 1));
    pair.revoke();
    try { batch(o, pair.proxy, 1); } catch (e) { log.push(e.name, o.n); }
    const saved = Array.isArray;
    Array.isArray = function (v) { log.push(this === Array, v === a); return "new"; };
    log.push(batch(o, a, 1), o.n);
    Array.isArray = saved;
    print(log.join());
})();

(function () {
    function lookup(o, k) {
        o.calls++;
        const v = o.map.get(k);
        return o.map.has(k) && o.set.has(k) ? v : -1;
    }
    function run(o, k, n) {
        let r;
        for (let i = 0; i < n; i++) r = lookup(o, k);
        return r;
    }
    const o = {map: new Map(), set: new Set(), calls: 0}, key = {};
    o.map.set(key, 37).set(0, 5).set(NaN, 8);
    o.set.add(key).add(-0).add(NaN);
    print(run(o, key, 400), run(o, -0, 1), run(o, NaN, 1), run(o, {}, 1));
    o.map.set(key, 41);
    const log = [run(o, key, 1)];
    o.set.delete(key);
    log.push(run(o, key, 1));
    o.set.add(key);
    const get = Map.prototype.get;
    Map.prototype.get = function (k) { log.push(o.calls, k === key); return 12; };
    log.push(run(o, key, 1));
    Map.prototype.get = get;
    o.map = Object.create(Map.prototype);
    try { run(o, key, 1); } catch (e) { log.push(e.name, o.calls); }
    print(log.join());
})();

(function () {
    String.prototype.amount = 5;
    function read(s, x) {
        s.n++;
        const a = x.amount;
        return Math.max(x.length + a + x.amount, 0);
    }
    function batch(s, v, n) {
        let total = 0;
        for (let i = 0; i < n; i++) total += read(s, v[i & 1]);
        return total;
    }
    const s = {n: 0}, v = ["💡a", {amount: 2, length: 6}];
    print(batch(s, v, 500), s.n);
    String.prototype.amount = 7;
    const first = batch(s, v, 2), log = [];
    Object.defineProperty(String.prototype, "amount", {get() {
        "use strict";
        log.push(typeof this, s.n);
        return 3;
    }});
    const second = batch(s, v, 2);
    delete String.prototype.amount;
    print(first, second, s.n, log.join());
})();

(function () {
    const s = {calls: 0}, v = [], log = [];
    function read(s, o) { s.calls++; return Math.max(o.x + o.y + o.x, 0); }
    function batch(s, v, n) {
        let sum = 0;
        for (let i = 0; i < n; i++) sum += read(s, v[i & 15]);
        return sum;
    }
    for (let i = 0; i < 16; i++) {
        const o = {};
        for (let j = 0; j < (i & 7); j++) o["p" + j] = j;
        o["q" + i] = i;
        o.x = i;
        o.y = 1;
        v.push(o);
    }
    print(batch(s, v, 512), s.calls);
    v[5].x = 50;
    log.push(batch(s, v, 16));
    Object.defineProperty(v[5], "x", {get() { log.push(this === v[5], s.calls); return 20; }});
    log.push(batch(s, v, 6));
    v[0] = new Proxy({x: 5, y: 7}, {get(t, k) { log.push(k, s.calls); return t[k]; }});
    log.push(batch(s, v, 1), s.calls);
    print(log.join());
})();

(function () {
    const p = {}, t = Object.create(p), o = Object.create(t), s = {calls: 0, x: 3};
    function read(s, o) {
        s.calls++;
        const x = Math.max(1, s.x);
        return o.key === undefined ? x : o.key;
    }
    function batch(s, o, n) {
        let v = 0;
        for (let i = 0; i < n; i++) v += read(s, o);
        return v;
    }
    print(batch(s, o, 400), s.calls);
    p.key = 9;
    const values = [batch(s, o, 1)];
    Object.setPrototypeOf(t, {key: 17});
    values.push(batch(s, o, 1));
    Object.defineProperty(t, "key", {get() { values.push(this === o, s.calls); throw "stop"; }});
    try { batch(s, o, 1); } catch (e) { values.push(e); }
    print(values.join());
})();

(function () {
    function at(s, x, i) { s.n++; s.unit = x.charCodeAt(i); return x.codePointAt(i); }
    function batch(s, x, i, n) {
        let a;
        for (let j = 0; j < n; j++) a = at(s, x, i);
        return a;
    }
    const s = {n: 0, unit: 0}, log = [];
    print(batch(s, "abc", 1, 400), s.unit, s.n);
    for (const i of [1.5, 2, -1, NaN, Infinity, 1e200, -0])
        log.push(batch(s, "A💡z", i, 1), s.unit);
    for (const i of [2.9, NaN, -Infinity, -0.5, 4])
        log.push(batch(s, "abcd", i, 1), s.unit);
    const index = {valueOf() { log.push(s.n); return 2; }};
    log.push(batch(s, "abc", index, 1), s.unit);
    const method = String.prototype.charCodeAt;
    String.prototype.charCodeAt = function (i) { log.push(s.n, i); return 42; };
    log.push(batch(s, "abc", 0, 1), s.unit);
    String.prototype.charCodeAt = method;
    print(log.join());
})();

(function () {
    function find(s, x, q, i) { s.n++; s.first = x.indexOf(q, i); return x.includes(q, i); }
    function batch(s, x, q, i, n) {
        let a;
        for (let j = 0; j < n; j++) a = find(s, x, q, i);
        return a;
    }
    const s = {n: 0, first: 0}, log = [];
    print(batch(s, "a💡ab", "a", 1, 400), s.first, s.n);
    const i = {valueOf() { log.push("i", s.n); return 1; }};
    log.push(batch(s, "aba", "a", i, 1), s.first);
    const q = {
        get [Symbol.match]() { log.push("match", s.first); throw "stop"; },
        toString() { log.push("q", s.n); return "b"; }
    };
    try { batch(s, "aba", q, 0, 1); } catch (e) { log.push(e); }
    print(log.join(), s.n);
})();

(function () {
    function test(s, x, y) { s.n = Math.max(0, s.n + 1); return x != y ? Math.max(2, s.a) : 1; }
    function batch(s, x, y, n) {
        let r = 0;
        for (let i = 0; i < n; i++) r += test(s, x, y);
        return r;
    }
    const s = {n: 0, a: 3}, o = {}, a = {};
    print(batch(s, o, null, 400), s.n);
    const log = [batch(s, o, o, 1), batch(s, a, o, 1), batch(s, null, undefined, 1)];
    const t = {valueOf() { log.push(s.n); throw "stop"; }};
    try { batch(s, t, 3, 1); } catch (e) { log.push(e, s.n); }
    print(log.join());
})();

(function () {
    function test(s, x, y) { s.n = Math.max(0, s.n + 1); s.same = x == y; return y != x ? 7 : 1; }
    function batch(s, x, y, n) {
        let r = 0;
        for (let i = 0; i < n; i++) r += test(s, x, y);
        return r;
    }
    const s = {n: 0, same: false};
    const log = [batch(s, 1, true, 400), s.same, batch(s, -0, false, 2), s.same, batch(s, NaN, true, 2), s.same];
    const t = {valueOf() { log.push(s.n); return 1; }};
    log.push(batch(s, t, true, 1), s.same, s.n);
    print(log.join());
})();

(function () {
    Object.prototype.added = 2;
    function update(s, a, b, k) {
        s.n++;
        const old = a.added;
        let target = a;
        for (var i = 0; i < k; i++) target = b;
        target.added = 9;
        return old + Math.max(0, a.added) + a.x;
    }
    function batch(s, n) {
        let r = 0;
        for (let i = 0; i < n; i++) r += update(s, {x: 1}, {x: 2}, i & 1);
        return r;
    }
    const s = {n: 0}, log = [];
    print(batch(s, 400), s.n);
    Object.defineProperty(Object.prototype, "added", {
        get() { log.push("get", s.n, this.x); return 2; },
        set(v) { log.push("set", s.n, this.x, v); throw "stop"; },
        configurable: true
    });
    try { batch(s, 1); } catch (e) { log.push(e, s.n); }
    delete Object.prototype.added;
    print(log.join());
})();

(function () {
    function update(s, o, x) { "use strict"; s.n = Math.max(0, s.n + 1); o.link = x; return o.link; }
    function batch(s, o, x, n) {
        let r;
        for (let i = 0; i < n; i++) r = update(s, i === n - 1 ? o : {x: 1}, x);
        return r;
    }
    const s = {n: 0}, root = {x: 1};
    print(batch(s, {x: 1}, 7, 400), s.n);
    batch(s, root, {value: 42}, 1);
    const log = [root.link.value, s.n];
    for (const o of [null, 3, Object.preventExtensions({x: 1})]) {
        try { batch(s, o, 1, 1); } catch (e) { log.push(e.name, s.n); }
    }
    const p = new Proxy({x: 1}, {set(t, k, v) { log.push(k, v, s.n); throw "stop"; }});
    try { batch(s, p, 3, 1); } catch (e) { log.push(e, s.n); }
    print(log.join());
})();

(function () {
    function sum(s, a, stop) {
        let t = 0;
        for (let i = 0; i < a.length; i++) {
            t += a[i].x;
            s.n++;
            if (i === stop) return lateHook(s, i, t);
        }
        return t;
    }
    function batch(s, a, stop, n) {
        let t = 0;
        for (let i = 0; i < n; i++) t += sum(s, a, stop);
        return t;
    }
    const s = {n: 0}, a = [{x: 1}, {x: 2}, {x: 3}, {x: 4}], log = [];
    print(batch(s, a, -1, 300), s.n);
    try { batch(s, a, 2, 1); } catch (e) { log.push(e.name, s.n); }
    globalThis.lateHook = function (state, i, t) { log.push(state === s, i, t, state.n); return 100 + t; };
    log.push(batch(s, a, 2, 1));
    delete globalThis.lateHook;
    Object.defineProperty(a, 2, {get() { log.push("get", s.n); return {x: 9}; }});
    log.push(batch(s, a, -1, 1), s.n);
    print(log.join());
})();

(function () {
    function code(s, x, y) {
        s.n = Math.max(s.n + 1, 0);
        let t = (x & y) != 0 ? 1 : 0;
        if (0 === (x ^ y)) t += 2;
        if (!(x | y)) t += 4;
        if (x << y) t += 8;
        if ((x >>> y) == 0) t += 16;
        if (~x) t += 32;
        if ((x >> y) !== 0) t += 64;
        return t;
    }
    function batch(s, x, y, n) {
        let t = 0;
        for (let i = 0; i < n; i++) t += code(s, x, y);
        return t;
    }
    const s = {n: 0}, log = [];
    print(batch(s, 6, 2, 500), s.n);
    for (const x of [NaN, Infinity, 0, -1, -2.5, 4294967297, 2**64 + 65536, 2**82 + 2**30, 2**85])
        for (const y of [0, -1, 1, 32, 2147483648, NaN]) log.push(batch(s, x, y, 1));
    const x = {valueOf() { log.push(s.n); throw "stop"; }};
    try { batch(s, x, 1, 1); } catch (e) { log.push(e, s.n); }
    print(log.join());
})();

(function () {
    function code(s, x, y) {
        s.n = Math.max(0, s.n + 1);
        const w = x >>> y;
        if (w === 0) return 9;
        return Math.max(w, s.x);
    }
    function batch(s, x, n) {
        let t = 0;
        for (let i = 0; i < n; i++) t = code(s, x, 0);
        return t;
    }
    const s = {n: 0, x: 1}, log = [batch(s, 2, 400)];
    Object.defineProperty(s, "x", {get() { log.push(s.n); return 0; }});
    log.push(batch(s, -1, 1), batch(s, 0, 1), s.n);
    print(log.join());
})();

(function () {
    function either(s, x) { return (x & s.mask) !== 0 || x === s.z; }
    function both(s, x) { return (x & s.mask) !== 0 && x !== s.z; }
    function decide(s, x) {
        s.n = Math.max(0, s.n + 1);
        let t = 0;
        if (either(s, x)) t++;
        if (both(s, x)) t += 2;
        return t;
    }
    function batch(s, n) {
        let t = 0;
        for (let i = 0; i < n; i++) t += decide(s, i & 3);
        return t;
    }
    const s = {n: 0, mask: 2, z: 1}, log = [];
    print(batch(s, 400), s.n);
    s.mask = 1;
    log.push(batch(s, 4), s.n);
    Object.defineProperty(s, "z", {get() { log.push(this.n); return 2; }});
    log.push(batch(s, 4), s.n);
    print(log.join());
})();

(function () {
    function either(s, x) { return (x & s.mask) !== 0 || x === s.z; }
    function decide(s, x) {
        s.n = Math.max(0, s.n + 1);
        const yes = either(s, x);
        if (yes) s.count++;
        s.value = s.input;
        return yes;
    }
    function batch(s, n) {
        let t;
        for (let i = 0; i < n; i++) t = decide(s, i & 3);
        return t;
    }
    const s = {n: 0, mask: 2, z: 1, count: 0, input: 4, value: 0}, log = [];
    print(batch(s, 400), s.n, s.count);
    Object.defineProperty(s, "input", {get() { log.push(this.n, this.count); return 5; }});
    log.push(batch(s, 1), batch(s, 2), s.value);
    print(log.join());
})();

(function () {
    function read(s, o) { s.calls++; const x = Math.max(0, o.x); o.y = x + o.z; return o.y; }
    function run(s, items, n) {
        let r = 0;
        for (let i = 0; i < n; i++) r += read(s, items[i & 3]);
        return r;
    }
    const p = [{x: 1}, {x: 2}, {x: 3}, {x: 4}];
    const v = [{y: 0, z: 1}, {y: 0, z: 2}, {z: 3, y: 0}, {z: 4, k: 0, u: 1, w: 2, y: 0}];
    for (let i = 0; i < 4; i++) Object.setPrototypeOf(v[i], p[i]);
    const s = {calls: 0}, log = [];
    print(run(s, v, 400), s.calls, v[0].y, v[1].y, v[2].y, v[3].y);
    p[2].x = 12;
    log.push(run(s, v, 4));
    Object.defineProperty(p[1], "x", {get() { log.push("get", s.calls, this === v[1]); return 19; }});
    Object.defineProperty(v[1], "y", {set(n) { log.push("set", s.calls, n); throw "stop"; }});
    try { run(s, v, 4); } catch (e) { log.push(e); }
    log.push(v[0].y, v[2].y, v[3].y);
    print(log.join());
})();

(function () {
    class Cell { constructor(x) { this.x = x; } }
    function save(s, o, v) { s.n = Math.max(0, s.n + 1); o.x = v; return o.x; }
    function run(s, o, v, n) {
        let a;
        for (let i = 0; i < n; i++) a = save(s, o, v);
        return a;
    }
    const s = {n: 0}, o = new Cell(3);
    print(run(s, o, 1, 400), s.n);
    run(s, o, {value: 41}, 1);
    const log = [o.x.value, s.n], b = new Cell(0.5);
    log.push(run(s, b, 3.5, 1), b.x, run(s, o, 9, 1), o.x);
    Object.defineProperty(o, "x", {set(v) { log.push(s.n, v, this === o); throw "stop"; }});
    try { run(s, o, 11, 1); } catch (e) { log.push(e); }
    print(log.join());
})();

(function () {
    function make(n) { return function read(v, x) { this.steps++; return this.data.x + v + x + n; }; }
    function other(v, x) { this.steps++; return this.data.x + v - x; }
    function via(s, fn, v) { s.calls++; return fn.call(s.receiver, v + 1, 3) + 1; }
    function run(s, fn, v, n) {
        let a;
        for (let i = 0; i < n; i++) a = via(s, fn, v);
        return a;
    }
    const a = make(1), b = make(9), data = {x: 7}, r = {data, steps: 0};
    const s = {receiver: r, calls: 0}, log = [];
    via(s, a, 2);
    via(s, other, 2);
    print(run(s, a, 2, 200), run(s, b, 2, 100), run(s, other, 2, 100), s.calls, r.steps);
    Object.defineProperty(data, "x", {get() {
        const args = b.arguments;
        log.push(args.length, args[0], args[1], r.steps, s.calls, b.caller === via);
        return 17;
    }});
    log.push(run(s, b, 10, 1));
    const alt = new Proxy(a, {apply(t, self, args) { return self.steps + args[0] - args[1]; }});
    log.push(run(s, alt, 4, 1));
    b.call = function(self, x, y) { log.push(this === b, self === r, x, y); throw 27; };
    try { run(s, b, 5, 1); } catch (e) { log.push(e); }
    log.push(s.calls, r.steps);
    print(log.join());
})();

(function () {
    function leaf(s, n) { s.reads++; return s.data.value + n; }
    function relay(s, n) { "use strict"; s.calls++; return leaf(s, n + this); }
    function via(s, n) { "use strict"; return relay.call(3, s, n + 4); }
    function run(s, n, count) {
        let a;
        for (let i = 0; i < count; i++) a = via(s, n);
        return a;
    }
    const s = {calls: 0, reads: 0, data: {value: 7}}, log = [];
    print(run(s, 2, 400));
    Object.defineProperty(s.data, "value", {get() {
        const a = leaf.arguments;
        log.push(a.length, a[0] === s, a[1], s.calls, s.reads);
        throw "caught";
    }});
    try { run(s, 10, 1); } catch (e) { log.push(e); }
    print(log.join());
})();

(function () {
    const s = {calls: 0, steps: 0, data: {x: 3}};
    function read() { "use strict"; s.steps++; return this === undefined ? s.data.x : -1; }
    function via(fn, s) { s.calls++; return fn.call(); }
    function run(fn, s, n) {
        let a;
        for (let i = 0; i < n; i++) a = via(fn, s);
        return a;
    }
    print(run(read, s, 400));
    Object.defineProperty(s.data, "x", {get() { return 11; }});
    print(run(read, s, 1), s.calls, s.steps);
})();

(function () {
    function plus(s, n) { s.x++; return n + 1; }
    function minus(s, n) { s.x++; return n - 1; }
    function mix(s, a, b, c, d, e, f) { return f(s, e(s, d(s, c(s, b(s, a(s, 0)))))); }
    function run(s, p, q, fn, n) {
        let t;
        for (let i = 0; i < n; i++) t = mix(s, p, q, p, q, p, fn);
        return t;
    }
    const s = {x: 0}, log = [];
    mix(s, plus, minus, plus, minus, plus, minus);
    mix(s, minus, plus, minus, plus, minus, plus);
    print(run(s, plus, minus, minus, 200), run(s, minus, plus, plus, 200), s.x);
    const last = (s, n) => { log.push(s.x, n); s.x++; return n + 7; };
    log.push(run(s, plus, minus, last, 1), s.x);
    print(log.join());
})();

(function () {
    function add(s, x) { return s.n + x; }
    function sub(s, x) { return s.n - x; }
    function apply(s, fn, x) { s.n++; return fn(s, x); }
    function run(s, fn, x, n) {
        let a;
        for (let i = 0; i < n; i++) a = apply(s, fn, x);
        return a;
    }
    const s = {n: 0}, log = [];
    apply(s, add, 2);
    apply(s, sub, 3);
    print(run(s, add, 4, 200), run(s, sub, 5, 200));
    try { run(s, 0, 1, 1); } catch (e) { log.push(e.name, s.n); }
    const foreign = Realm.eval(Realm.createAllowCrossRealmAccess(), "(s,x)=>s.n*x");
    log.push(run(s, foreign, 2, 1), run(s, sub, 6, 1), s.n);
    print(log.join());
})();

(function () {
    function C(x, y) { this.x = x; this.y = y; }
    function use(p, s) { const a = p.x + p.y; s.p.x = a + 1; return p.x + p.y; }
    function fresh(s, x) { s.n++; const p = new C(x, x + 1); s.p = p; return use(p, s); }
    function run(s, x, n) {
        let a;
        for (let i = 0; i < n; i++) a = fresh(s, x);
        return a;
    }
    const s = {p: null, n: 0}, log = [];
    const value = run(s, 2, 400), first = s.p;
    print(value, first.x, first.y, s.n);
    Object.defineProperty(C.prototype, "x", {
        set(v) { log.push("set", v, s.n); this._x = v * 2; },
        get() { log.push("get", this._x); return this._x; }
    });
    log.push(run(s, 3, 1), s.n, s.p === first, s.p.y, first.x);
    print(log.join());
})();

(function () {
    function make(c) { return function(x) { return c + x; }; }
    function shared(fn, n) { return fn(n); }
    function sub(n) { return 100 - n; }
    function pair(s, fn, n) {
        const old = s.op(n);
        s.calls++;
        s.op = fn;
        return old + s.op(n + 1) + shared(fn, n + 2);
    }
    function run(s, fn, n) {
        let a;
        for (let i = 0; i < n; i++) a = pair(s, fn, 3);
        return a;
    }
    const a = make(1), b = make(10), s = {op: a, calls: 0}, log = [];
    shared(sub, 1);
    print(run(s, a, 400), run(s, b, 1), s.calls);
    const changed = new Proxy(sub, {apply(t, receiver, args) {
        log.push(s.op === changed, s.calls, args[0]);
        return t(args[0]);
    }});
    log.push(run(s, changed, 1), s.calls);
    print(log.join());
})();

(function () {
    function Cell(x) { this.x = x; }
    function pair(s, C, x) { s.first = new C(x); s.second = new C(x + 1); return s.check.x; }
    function run(s, C, x, n) {
        let t;
        for (let i = 0; i < n; i++) t = pair(s, C, x);
        return t;
    }
    const s = {first: null, second: null, check: {x: 9}}, log = [];
    print(run(s, Cell, 2, 400));
    Cell.prototype = {id: 17};
    Object.defineProperty(s.check, "x", {get() {
        log.push(s.first !== s.second, s.first.id, s.second.id, s.first.x, s.second.x);
        throw "stop";
    }});
    try { run(s, Cell, 7, 1); } catch (e) { log.push(e); }
    print(log.join());
})();

(function () {
    function C() { this.init.apply(this, arguments); }
    function set(x) { this.x = x; }
    function change(x) { this.x = x + 30; }
    C.prototype = {init: set};
    function both(C, s, h, fn, x, flag) {
        s.a = new C(x);
        if (flag) h.init = fn;
        s.b = new C(x + 1);
        return s.a.x + s.b.x;
    }
    function run(s, h, fn, n) {
        let a;
        for (let i = 0; i < n; i++) a = both(C, s, h, fn, 2, (i & 1) === 0);
        return a;
    }
    const s = {a: null, b: null};
    print(run(s, C.prototype, set, 400));
    print(run(s, C.prototype, change, 1), s.a.x, s.b.x, s.a !== s.b);
})();

(function () {
    function combine(s, x, y) {
        s.n = Math.max(0, s.n + 1);
        s.a = (x ^ y) >>> 0;
        s.b = x & y;
        s.c = (x | y) >>> 0;
        s.d = x >>> y;
        s.e = y << x;
        s.f = ~y;
        return ((x & y) !== 0 ? 1 : 0) + ((x ^ y) === 0 ? 2 : 0);
    }
    function run(s, x, y, n) {
        let v;
        for (let i = 0; i < n; i++) v = combine(s, x, y);
        return v;
    }
    const s = {n: 0, a: 0, b: 0, c: 0, d: 0, e: 0, f: 0};
    run(s, 7, 3, 400);
    function check(x, y) { print(run(s, x, y, 1), s.a, s.b, s.c, s.d, s.e, s.f); }
    for (let k = 62; k <= 85; k++) {
        const a = 2 ** k + 3 * 2 ** (k - 52), b = -(2 ** k + 5 * 2 ** (k - 52));
        check(a, b);
        check(b, 7);
        check(13, a);
    }
    check(NaN, -Infinity);
    check(Infinity, NaN);
    check(-(2 ** 63), -0);
    print(s.n);
})();

(function () {
    function examine(s, p, q) {
        s.n = Math.max(0, s.n + 1);
        let a = 0;
        if (p != null) a = p.x;
        return a + (q?.x ?? 0);
    }
    function run(s, p, q, n) {
        let a;
        for (let i = 0; i < n; i++) a = examine(s, p, q);
        return a;
    }
    const proto = {x: 2}, p = Object.create(proto), q = {x: 5}, s = {n: 0}, log = [];
    examine(s, null, undefined);
    print(run(s, p, q, 400));
    log.push(run(s, null, q, 1), run(s, undefined, null, 1), run(s, p, undefined, 1), s.n);
    Object.defineProperty(Number.prototype, "x", {
        configurable: true,
        get() { log.push("number", s.n); return +this; }
    });
    try { log.push(run(s, 42, q, 1), run(s, p, 0, 1)); }
    finally { delete Number.prototype.x; }
    Object.defineProperty(proto, "x", {get() { log.push("proto", this === p, s.n); throw "stop"; }});
    try { run(s, p, q, 1); } catch (e) { log.push(e); }
    log.push(s.n);
    print(log.join());
})();

(function () {
    const token = function rawValue(a) { return a[1]; };
    function run(a, b, n) {
        let v;
        for (let i = 0; i < n; i++) v = token(i & 1 ? a : b);
        return v;
    }
    const a = [0, "ok"], b = [0, 17], log = [];
    print(run(a, b, 400));
    b.length = 1;
    log.push(run(a, b, 1), run(a, b, 2));
    Object.setPrototypeOf(b, { get 1() { log.push(this === b); throw "stop"; } });
    try { run(a, b, 2); } catch (e) { log.push(e); }
    log.push(run(a, new Proxy(a, { get(t, k) { log.push(k); return 8; } }), 1));
    print(log.join());
})();

(function () {
    function match(s, r, t, p) {
        s.n++;
        const m = r.exec(t);
        if (m) return p.first ? m[1] : m;
        return null;
    }
    function run(r, t, p, n) {
        let v;
        for (let i = 0; i < n; i++) v = match(s, r, t, p);
        return v;
    }
    const r = /(?<letter>[a-z])/d, s = {n: 0}, p = {first: true}, log = [];
    match(s, r, "", p);
    print(run(r, "🌿a", p, 400));
    const q = {get first() { log.push(RegExp.$1, s.n); return false; }};
    const cap = run(r, "🌿b", q, 1);
    log.push(cap.groups.letter, cap.index, cap.indices[1].join("/"), cap.input);
    const g = /([a-z])/g;
    log.push(run(g, "cc", p, 1), g.lastIndex);
    r.lastIndex = {valueOf() { log.push("index", s.n); throw "stop"; }};
    try { run(r, {toString() { log.push("string", s.n); return "d"; }}, p, 1); }
    catch (e) { log.push(e); }
    r.lastIndex = 0;
    log.push(run(r, "!", p, 1), RegExp.$1, s.n);
    print(log.join());
})();

(function () {
    function accepts(r, t, s) { s.n++; return r.test(t); }
    function run(r, t, n) {
        let v;
        for (let i = 0; i < n; i++) v = accepts(r, t, s);
        return v;
    }
    const r = /^(ab)\1$/, s = {n: 0}, log = [];
    print(run(r, "abab", 400));
    log.push(RegExp.$1, run(r, "abaa", 1), RegExp.$1);
    log.push(run(r, {toString() { log.push("coerce", s.n); return "abab"; }}, 1));
    Object.defineProperty(r, "exec", {get() { log.push("get", s.n); throw "stop"; }});
    try { run(r, "abab", 1); } catch (e) { log.push(e); }
    log.push(s.n);
    print(log.join());
})();

(function () {
    function Node(value, next) { this.value = value; this.next = next; }
    const parent = {getValue() { return this.value; }}, middle = Object.create(parent);
    Node.prototype = Object.create(middle);
    function sum(p, o) {
        let n = 0;
        while (p != null) { o.n++; n += p.getValue(); p = p.next; }
        return n;
    }
    function top(p, o) { return sum(p, o); }
    const b = new Node(7, null), a = new Node(3, b), o = {n: 0}, log = [];
    let answer;
    for (let i = 0; i < 400; i++) answer = top(a, o);
    print(answer);
    const other = Object.create(middle);
    Object.defineProperty(other, "getValue", {get() { log.push(this === b, o.n); throw "stop"; }});
    Object.setPrototypeOf(b, other);
    try { top(a, o); } catch (e) { log.push(e); }
    Object.setPrototypeOf(b, Node.prototype);
    Object.setPrototypeOf(middle, {getValue() { log.push(this.value, o.n); return 2 * this.value; }});
    log.push(top(a, o), top(null, o), o.n);
    print(log.join());
})();

(function () {
    function size(v, s) {
        s.n++;
        return v.length + v.byteLength + v.byteOffset + v.length + (v.buffer === s.buf ? 1 : 0);
    }
    function run(v, n) {
        let result;
        for (let i = 0; i < n; i++) result = size(v, s);
        return result;
    }
    const buf = new ArrayBuffer(64), s = {n: 0, buf}, a = new Uint16Array(buf, 8, 6), log = [];
    print(run(a, 400));
    log.push(run(new BigUint64Array(buf, 16, 2), 1));
    buf.transfer();
    log.push(run(a, 1));
    const b = new Uint8Array(5);
    Object.defineProperty(b, "length", {get() { log.push("length", s.n); return 2; }, configurable: true});
    log.push(run(b, 1));
    delete b.length;
    Object.defineProperty(Uint8Array.prototype, "byteLength", {
        configurable: true,
        get() { log.push("throw", this === b, s.n); throw "stop"; }
    });
    try { run(b, 1); } catch (e) { log.push(e); }
    finally { delete Uint8Array.prototype.byteLength; }
    log.push(s.n);
    print(log.join());
})();

(function () {
    function size(v) { return v.length + v.byteLength; }
    function run(v, n) {
        let result;
        for (let i = 0; i < n; i++) result = size(v);
        return result;
    }
    print(run(new Uint32Array(9), 400));
    const b = new ArrayBuffer(32, {maxByteLength: 64}), v = new Uint16Array(b, 4);
    const log = [run(v, 1)];
    b.resize(10);
    log.push(run(v, 1));
    b.resize(2);
    log.push(run(v, 1));
    print(log.join());
})();

(function () {
    function clip(t, a, b, s) { s.n++; return t.slice(a, b); }
    function run(t, a, b, n) {
        let result;
        for (let i = 0; i < n; i++) result = clip(t, a, b, s);
        return result;
    }
    const source = new Int16Array([0, -4, 3, 8, 7, 9, 12]), v = source.subarray(1, 6);
    const s = {n: 0}, log = [];
    const got = run(v, -4.5, -1, 400);
    got[0] = 122;
    print([got.join("/"), got.buffer === v.buffer, v[1], got.byteOffset, s.n].join());
    log.push(run(v, Infinity, 0, 1).length, run(v, NaN, 2, 1).join("/"));
    const a = {valueOf() { log.push("start", s.n); v[1] = 77; return 1; }};
    const b = {valueOf() { log.push("end", s.n); return 3; }};
    log.push(run(v, a, b, 1).join("/"));
    v.constructor = {get [Symbol.species]() { log.push("species", s.n); return Uint32Array; }};
    const custom = run(v, 1, 3, 1);
    log.push(custom instanceof Uint32Array, custom.join("/"));
    v.constructor = {get [Symbol.species]() { log.push("throw", s.n); throw "stop"; }};
    try { run(v, 0, 1, 1); } catch (e) { log.push(e); }
    source.buffer.transfer();
    try { run(v, a, b, 1); } catch (e) { log.push(e.name); }
    log.push(s.n);
    print(log.join());
})();

(function () {
    function clip(t, a, b) { return t.slice(a, b); }
    const bits = new Uint32Array([0, 0x7fc0beef, 0x80000000, 0x3f800000]);
    const v = new Float32Array(bits.buffer, 4), log = [];
    for (let i = 0; i < 400; i++) clip(v, 0, 2);
    const out = new Uint32Array(clip(v, undefined, Infinity).buffer);
    log.push(out[0].toString(16), out[1].toString(16), out[2].toString(16));
    const shared = new Uint8Array(new SharedArrayBuffer(4));
    shared[1] = 76;
    log.push(clip(shared, 1)[0], clip(new BigInt64Array([3n, 4n]), -1)[0]);
    const buf = new ArrayBuffer(16, {maxByteLength: 32}), t = new Uint8Array(buf);
    t.fill(7);
    const shrink = {valueOf() { buf.resize(3); return 1; }};
    log.push(clip(t, shrink, 5).join("/"));
    print(log.join());
})();

(function () {
    function small(v, s) { s.n++; return v.slice(0, 1); }
    function run(v, n) {
        let r;
        for (let i = 0; i < n; i++) r = small(v, s);
        return r;
    }
    const x = new Uint8Array([10, 20]), s = {n: 0}, log = [];
    print(run(x, 400)[0]);
    const shared = Object.getPrototypeOf(Uint8Array.prototype);
    const original = shared.slice;
    try {
        shared.slice = function (a, b) { log.push("method", this === x, s.n, a, b); return 9; };
        log.push(run(x, 1));
        Object.defineProperty(Uint8Array.prototype, "slice", {
            configurable: true,
            get() { log.push("get", this === x, s.n); throw "stop"; }
        });
        try { run(x, 1); } catch (e) { log.push(e); }
    } finally {
        delete Uint8Array.prototype.slice;
        shared.slice = original;
    }
    log.push(s.n);
    print(log.join());
})();

// A global binding can be hoisted if the loop only reads it. Capture
// the original number before a late accessor changes that binding.
var ssaLoopMask = -0;
(function () {
    function fold(p, s) {
        let n = 0;
        while (p != null) {
            s.count++;
            let m = ssaLoopMask;
            n += p.k & m;
            s.last = m;
            p = p.next;
        }
        return n;
    }
    function run(p, s) { return fold(p, s); }
    const p = {k: 7, next: {k: 3, next: null}}, s = {count: 0, last: 0}, log = [];
    for (let i = 0; i < 400; i++) run(p, s);
    print([s.count, 1 / s.last].join());
    const late = {get k() { log.push(s.count); ssaLoopMask = 1; return 7; }, next: null};
    log.push(run(late, s), 1 / s.last);
    ssaLoopMask = 0;
    log.push(run(p, s), 1 / s.last);
    ssaLoopMask = 4294967300.75;
    log.push(run(p, s), s.last);
    ssaLoopMask = {valueOf() { log.push("coerce", s.count); throw "stop"; }};
    try { run(p, s); } catch (e) { log.push(e); }
    log.push(run(null, s), s.count);
    print(log.join());
    let total = 0;
    for (let i = 0; i < 500; i++) { ssaLoopMask = i & 1 ? 1 : 4; total += run(p, s); }
    print([total, s.count, s.last].join());
    ssaLoopMask = {valueOf() { log.push("late", s.count); return 2; }};
    print([run(p, s), s.count, log.slice(-4)].join());
})();

(function () {
    function flags(x,y){
      let v=0;
      if(x&0)v+=1;
      if(x&128)v+=2;
      if(x&255)v+=4;
      if((x&256)!=0)v+=8;
      if((x&0x80000000)===0)v+=16;
      if(x&0x5a5a5a5a)v+=32;
      if(x&-1)v+=64;
      if(x&y)v+=128;
      if(x^0)v+=256;
      if(x|0)v+=512;
      if(x^y)v+=1024;
      if(x|y)v+=2048;
      if(x<<0)v+=4096;
      if(x>>32)v+=8192;
      return v
    }
    function probe(x,y){return flags(x,y)}
    for(let i=0;i<400;i++)probe(0,1);
    const nums=[NaN,Infinity,-0,-1.5,127,128,255,256,0x80000000,4294967551,2**63+65536,2**84];
    let result=[];
    for(const v of nums)result.push(probe(v,128),probe(v,v));
    print(result.join());
})();

(function () {
    function mathFrame(s,x,y){
      const a=s.a+1,b=s.b+2,c=s.c+3,d=s.d+4,e=s.e+5,f=s.f+6,g=s.g+7,h=s.h+8,j=s.j+9,k=s.k+10,l=s.l+11;
      s.n++;
      s.u=Math.imul(x,y);
      s.v=Math.imul(x,0x80000001);
      s.w=Math.clz32(y);
      s.p=1/Math.min(x,y);
      s.q=1/Math.max(x,y);
      s.s=a+b+c+d+e+f+g+h+j+k+l+Math.abs(x);
      return s.u
    }
    function callMath(s,x,y){return mathFrame(s,x,y)}
    const s={a:1,b:2,c:3,d:4,e:5,f:6,g:7,h:8,j:9,k:10,l:11,n:0,u:0,v:0,w:0,p:0,q:0,s:0},log=[];
    for(let i=0;i<400;i++)callMath(s,5,7);
    log.push(s.s,s.n);
    for(const [x,y] of [[-0,0],[0,-0],[NaN,-1],[2**63+65536,-2.2],[4294967299,2**63+65536],[Infinity,0x80000000]]) {
      log.push(callMath(s,x,y),s.v,s.w,s.p===Infinity,s.p===-Infinity,s.q===Infinity,s.q===-Infinity,Number.isNaN(s.q));
    }
    const x={valueOf(){log.push("first",s.n);return 3}},y={valueOf(){log.push("second",s.n);throw "stop"}};
    try{callMath(s,x,y)}catch(e){log.push(e,s.n,s.u)}
    print(log.join());
})();

(function () {
    const log=[];
    function family(fn){
      function apply(){return fn.apply(null,arguments)}
      function spread(){return fn(...arguments)}
      function project(o,x,y) {
        o.count++;
        o.product=apply(x,y);
        o.calls++;
        return o.product+spread(x,y)+apply(y,x);
      }
      return {project,replace(value){fn=value}};
    }
    function run(a,o,x,y){return a.project(o,x,y)}
    const o={count:0,calls:0,product:0},one=family(Math.imul),other=family(Math.max);
    let t=0;
    for(let i=0;i<400;i++)t+=run(one,o,i,3);
    log.push(t,o.count,o.calls,run(other,o,4,5),o.product);
    log.push(run(one,o,2**63+65536,3),run(one,o,NaN,1),run(one,o,-0,2));
    const x={valueOf(){log.push("x",o.count,o.calls);return 3}};
    const y={valueOf(){log.push("y",o.count,o.calls);throw "stop"}};
    try{run(one,o,x,y)}catch(e){log.push(e,o.count,o.calls)}
    one.replace(Math.min);
    log.push(run(one,o,6,7),o.count,o.calls);
    print(log.join());
})();

(function () {
    const log=[];
    const fn=Math.imul;
    function apply(){return fn.apply(null,arguments)}
    function spread(){return fn(...arguments)}
    function outer(s,a,b){s.n++;s.first=apply(a,b);s.m++;return spread(b,a)+s.first}
    function run(n,s,a,b){let r=0;for(let i=0;i<n;i++)r=outer(s,a,b);return r}
    let s={n:0,m:0,first:0};
    run(400,s,2,3);
    const nextProto=Object.getPrototypeOf([][Symbol.iterator]()),next=nextProto.next;
    nextProto.next=function(){log.push("next",s.n,s.m,s.first);let r=next.call(this);if(!r.done)++r.value;return r};
    try{log.push(run(1,s,2,3))}finally{nextProto.next=next}
    Object.defineProperty(fn,"apply",{configurable:true,get(){log.push("get",s.n,s.m);throw "own"}});
    try{run(1,s,3,4)}catch(e){log.push(e,s.n,s.m)}
    delete fn.apply;
    const original=Function.prototype.apply;
    Object.defineProperty(Function.prototype,"apply",{configurable:true,get(){log.push("proto",s.n,s.m);return function(){return -7}}});
    try{log.push(run(1,s,4,5),s.n,s.m)}finally{Object.defineProperty(Function.prototype,"apply",{value:original,writable:true,configurable:true})}
    print(log.join());
})();

(function () {
    function create(s,x){
      s.entered++;
      const o={x:x+1,token:s.token,rec:s};
      const a=[o,,s.token,o,x,x+2,x+3,x+4,x+5,x+6,x+7,x+8,x+9,x+10,x+11,x+12,x+13];
      const packet={first:o,items:a};
      s.packet=packet;
      return packet;
    }
    function consume(s,t,x){
      const pair=create(s,x);
      s.seen++;
      return pair.first.x+t.value+pair.items[16]
    }
    function run(s,t,x,n){let r=0;for(let i=0;i<n;i++)r+=consume(s,t,x+i);return r}
    const s={entered:0,seen:0,token:{value:1},packet:null},t={value:3},log=[];
    log.push(run(s,t,0,400),s.entered,s.seen);
    const saved=s.packet;
    let observed;
    const late={get value(){
      observed=s.packet;
      log.push(s.entered,s.seen,saved!==observed,observed.items[3]===observed.first);
      observed.items[16]=100;
      return 2;
    }};
    log.push(run(s,late,6,1),observed===s.packet,s.packet.items[0].token===s.token);
    const bad={get value(){log.push(s.entered,s.seen);throw s.packet}};
    try{run(s,bad,1,1)}catch(e){log.push(e===s.packet,s.entered,s.seen)}
    log.push(saved.first.x,1 in saved.items,saved.first.rec===s,observed.items[16]);
    print(log.join());
})();

(function () {
    function inspect(o,a,b,y,x) {
      const first=o.n+a[0]+a[2]+a.length+b[1];
      y.n=x+10;
      a[0]=x+1;
      const changed=a[0]+o.n;
      a.pop();
      return first+changed+a.length
    }
    function pack(s,x) {
      const o={n:x+1,label:s.label},a=[x,2,x+3],b=[10,20,30,40,50,60];
      s.a=a;s.obj=o;
      return inspect(o,a,b,s.obj,x);
    }
    function run(s,n){let total=0;for(let i=0;i<n;i++)total+=pack(s,i);return total}
    const s={a:null,obj:null,label:"ok"},log=[];
    log.push(run(s,400),s.obj.n,s.obj.label,s.a.length,s.a[0]);
    const old=s.obj,prior=s.a;
    const pop=Array.prototype.pop;
    Array.prototype.pop=function(){log.push(this===s.a,s.obj.n,this[0]);this.length=1;return 0};
    try{log.push(run(s,1),s.a.length)}finally{Array.prototype.pop=pop}
    log.push(prior!==s.a,old!==s.obj,prior.join(),old.n);
    print(log.join());
})();

(function () {
    function choose(s,p,q){
      s.n=Math.max(0,s.n+1);
      let a=3;if(p!=null)a=p.x;
      return a+(q?.x??7)
    }
    function sum(s,p,q){return choose(s,p,q)+s.n}
    function run(s,p,q,n){let last;for(let i=0;i<n;i++)last=sum(s,p,q);return last}
    const s={n:0},p={x:42},q={x:11},log=[];
    sum(s,null,undefined);sum(s,p,q);
    log.push(run(s,p,q,420));
    for(const x of [null,undefined,p])for(const y of [q,null,undefined])log.push(run(s,x,y,1));
    Object.defineProperty(String.prototype,"x",{get(){log.push("read",s.n);return this.length},configurable:true});
    log.push(run(s,"abc",q,1),run(s,p,"hello",1),s.n);
    delete String.prototype.x;
    print(log.join());
})();

(function () {
    function compute(s,p,x,y) {
      const a=x+1,b=x+2,c=x+3,d=x+4,e=x+5,f=x+6,g=x+7,h=x+8;
      const i=y*2,j=y*3,k=y*4,l=y*5,m=y*6,n=y*7,r=y*8,t=y*9;
      s.n=Math.max(0,s.n+1);
      const bits=((r^h)>>>0)+(t>>>e)+(m&b)+(f|n);
      return (t<a?2:7)+bits+p.v+(l-g)+(d/k)+(c-j)+(i-a)
    }
    function run(s,p,x,y,N){let v;for(let i=0;i<N;i++)v=compute(s,p,x,y);return v}
    const s={n:0},p={v:13},log=[];
    log.push(run(s,p,12,3,400));
    log.push(run(s,p,-14,-9,1),run(s,p,0,1,1));
    log.push(run(s,p,-0,0,1),run(s,p,30,-0,1));
    log.push(run(s,p,NaN,3,1),run(s,p,5,Infinity,1));
    Object.defineProperty(p,"v",{get(){log.push("get",s.n);return 50}});
    log.push(run(s,p,27,4,1),s.n);
    print(log.join());
})();

(function () {
    function Pair(x,y){this.x=x?x:0;this.y=y?y:10}
    function make(s,x,y){s.n++;const q=new Pair(x,y);s.last=q;return q}
    function run(s,x,y,n){let q;for(let i=0;i<n;i++)q=make(s,x,y);return q}
    const s={n:0,last:null},log=[];
    run(s,1,2,400);
    for(const v of [-0,0,NaN,-1,2,5e-324,Infinity,-Infinity]){
      let q=run(s,v,v,1);log.push(q.x,1/q.x,q.y,s.last===q)
    }
    const box={valueOf(){log.push("coerced");return 6}};
    const q=run(s,box,"abc",1);
    log.push(q.x===box,q.y,s.last===q,s.n);
    print(log.join());
})();

(function () {
    function score(s,x){
      const y=x*2;
      s.n=Math.max(0,s.n+1);s.f=!y;
      if(y)return 17;
      return 3
    }
    function run(s,x,n){let r;for(let i=0;i<n;i++)r=score(s,x);return r}
    const s={n:0,f:false},log=[];
    score(s,0);run(s,1,400);
    for(const v of [0,-0,NaN,-1,1,1e-300,Infinity,-Infinity])log.push(run(s,v,1),s.f);
    log.push(run(s,{valueOf(){log.push("coerce",s.n);return -0}},1),s.f,s.n);
    print(log.join());
})();

(function () {
    function Point(a,b,c,d){this.a=a;this.b=b;this.c=c;this.d=d}
    function make(s,x,v){const p=new Point(x,x+1,v,s);s.n++;return p}
    function run(s,x,v,n){let p;for(let i=0;i<n;i++)p=make(s,x,v);return p}
    const s={n:0},log=[];
    const a=run(s,2,5,400);
    const b=run(s,2.5,a,1);
    const c=run(s,4,"abc",1);
    a.b=91;
    log.push(a.a,a.b,b.b,b.c===a,b.c.b,c.c,c.d===s,a!==b,s.n,Object.keys(c).join());
    const proto={p:1};Point.prototype=proto;
    const d=run(s,1.5,c,3);log.push(Object.getPrototypeOf(d)===proto,d.p,d.c===c);
    Object.defineProperty(proto,"a",{set(v){log.push("set",s.n);this.out=v*2}});
    const e=run(s,5,a,1);
    log.push(e.out,e.b,e.c===a,"a" in e,s.n);
    print(log.join());
})();

(function () {
    function masked(s,x){s.n=Math.max(0,s.n+1);if(x&0x80001000)return 7;return 4}
    function opt(s,x){return masked(s,x)+1}
    function run(s,x,n){let r;for(let i=0;i<n;i++)r=opt(s,x);return r}
    const s={n:0},log=[];
    masked(s,4096);log.push(run(s,3,400));
    for(const x of [4096,-0,-1,NaN,Infinity,-Infinity,2**63+4096,-(2**63),2**82+2**30,2**84])log.push(run(s,x,1));
    const v={valueOf(){log.push("value",s.n);return 4096}};
    log.push(run(s,v,1),run(s,"4096",1),run(s,null,1));
    try{run(s,Symbol("m"),1)}catch(e){log.push(e.name,s.n)}
    try{run(s,3n,1)}catch(e){log.push(e.name,s.n)}
    print(log.join());
})();

(function () {
    function lookup(s,o){s.n=Math.max(0,s.n+1);return o.key+o.bias}
    function run(s,o,n){let z;for(let i=0;i<n;i++)z=lookup(s,o);return z}
    const p={key:10},q={key:20},r={key:30};
    const a={bias:1},b={bias:2},c={z:1,bias:3},d={y:1,bias:4};
    Object.setPrototypeOf(a,p);Object.setPrototypeOf(b,q);
    Object.setPrototypeOf(c,p);Object.setPrototypeOf(d,r);
    const s={n:0},log=[];
    for(const o of [a,b,c,d])lookup(s,o);
    for(const o of [a,b,c,d])log.push(run(s,o,140));
    q.key=17;log.push(run(s,b,1));
    Object.setPrototypeOf(d,q);log.push(run(s,d,1));
    c.key=41;log.push(run(s,c,1));
    Object.defineProperty(p,"key",{get(){log.push("get",s.n,this===a);return 6}});
    log.push(run(s,a,1));
    Object.setPrototypeOf(b,null);log.push(run(s,b,1),s.n);
    print(log.join());
})();

(function () {
    function pick(s,item,b){
      if(b)return [s.n++,item,++s.n][1];
      return {a:s.n++,v:item,c:++s.n}.v
    }
    function read(s,item,b){const v=pick(s,item,b);return v.x+s.n}
    function run(s,item,n){let r=0;for(let i=0;i<n;i++)r+=read(s,item,i&1);return r}
    const s={n:0},x={x:5},log=[];
    read(s,x,1);read(s,x,0);
    log.push(run(s,x,400),s.n);
    Object.defineProperty(x,"x",{get(){log.push(this===x,s.n);return 7}});
    log.push(run(s,x,2),s.n);
    print(log.join());
})();

(function () {
    function first(o){return o.a}
    function next(s,o,alias,value){
      const a=first(o);s.n++;alias.x=value;
      return a+o.b+o.x
    }
    function run(s,o,p,v,n){let last;for(let i=0;i<n;i++)last=next(s,o,p,v);return last}
    const common={a:2,b:3},p={x:4},q={x:7};
    Object.setPrototypeOf(p,common);Object.setPrototypeOf(q,common);
    const a={t:1},b={k:1},s={n:0},log=[];
    Object.setPrototypeOf(a,p);Object.setPrototypeOf(b,q);
    next(s,a,p,5);next(s,b,q,9);
    log.push(run(s,a,p,10,210),run(s,b,q,20,210));
    common.b=14;
    log.push(run(s,a,p,25,1),run(s,b,p,18,1));
    Object.setPrototypeOf(a,q);
    log.push(run(s,a,p,33,1));
    Object.defineProperty(common,"b",{get(){log.push("get",this===b,s.n,q.x);return 1}});
    log.push(run(s,b,q,15,1),s.n);
    print(log.join());
})();

(function () {
    function factory(k){return function read(x,y){this.steps++;return this.data.x+x+y+k}}
    function sub(x,y){this.steps++;return this.data.x+x-y}
    function run(fn,r,n,x){let a;for(let i=0;i<n;i++)a=fn.call(r,x,3);return a}
    const a=factory(1),b=factory(5),r={steps:0,data:{x:7}},log=[];
    run(a,r,1,4);run(sub,r,1,4);
    log.push(run(a,r,300,4),run(b,r,100,5),run(sub,r,100,6),r.steps);
    Object.defineProperty(r.data,"x",{get(){
      const args=b.arguments;
      log.push(r.steps,args.length,args[0],args[1],b.caller===run);
      throw 27
    }});
    try{run(b,r,1,9)}catch(e){log.push(e)}
    b.call=function(self,x,y){log.push(this===b,self===r,x,y);return 12};
    log.push(run(b,r,1,11),r.steps);
    const proxy=new Proxy(a,{apply(t,self,args){return args[0]-args[1]+self.steps}});
    log.push(run(proxy,r,1,17),r.steps);
    print(log.join());
})();

(function () {
    function bits(s,x,y){s.count=Math.max(0,s.count+1);s.out=x>>>y;return s.out}
    function mask(s,x,y){s.count=Math.max(0,s.count+1);return (x&y)!==0}
    function run(s,x,y,n){let v;for(let i=0;i<n;i++)v=bits(s,x,y);return v}
    function test(s,x,y,n){let v;for(let i=0;i<n;i++)v=mask(s,x,y);return v}
    const s={count:0,out:0},log=[];
    log.push(run(s,-3,4,300),test(s,5,4,300),run(s,2**63+4096,2,1),run(s,NaN,-1,1));
    const a={valueOf(){log.push("x",s.count,s.out);return -9}};
    const b={valueOf(){log.push("y",s.count,s.out);return 2}};
    log.push(run(s,a,b,1),test(s,-8,b,1),run(s,-7,b,1),test(s,a,16,1));
    try{run(s,9,Symbol(),1)}catch(e){log.push(e.name)}
    try{test(s,7n,3,1)}catch(e){log.push(e.name)}
    log.push(s.out,s.count);
    print(log.join());
})();

(function () {
    var bitset=7,bias=3;
    function odd(s,n){let x=bias,m=bitset;s.odd++;return s.a.x+(n&m)+x}
    function even(s,n){let x=bias,m=bitset;s.even++;return s.b.x+n+m+x}
    function fold(s,n){let r=0;while(n>0){if(n&1)r+=odd(s,n);else r+=even(s,n);n--}return r}
    function top(s,n){return fold(s,n)}
    const s={a:{x:4},b:{x:11},odd:0,even:0},log=[];
    let r;for(let i=0;i<350;i++)r=top(s,6);
    log.push(r,s.odd,s.even);
    bias=-4;log.push(top(s,5));
    Object.defineProperty(s.b,"x",{get(){log.push(s.odd,s.even);bias+=20;bitset=2;return 17}});
    log.push(top(s,4),s.odd,s.even,top(s,0),top(s,3),s.odd,s.even);
    print(log.join());
})();

(function () {
    const log=[],r={n:0,x:2};
    function apply(f,r){return f(r)+1}
    const make=Function("k","function read(a){return k+a.x}return function(a){a.n++;return read(a)*2}");
    const a=make(5),b=make(20);
    for(let i=0;i<500;i++)apply(a,r);
    log.push(apply(b,r),apply(a,r));
    Object.defineProperty(r,"x",{get(){log.push(this.n);if(this.n%2===0)throw "exit";return 8}});
    for(let i=0;i<4;i++)try{log.push(apply(i%2?b:a,r))}catch(e){log.push(e)}
    log.push(r.n);
    print(log.join());
})();

(function () {
    function lookup(o,k,t){t.n++;const x=o[k];return x+o[k]}
    function read(o,k,t){return lookup(o,k,t)+1}
    const o={a:2,b:7},t={n:0},log=[];
    const key={[Symbol.toPrimitive](hint){log.push(hint,t.n);return "a"}};
    const keys=["a","b",key];
    let result;
    for(let i=0;i<=700;i++)result=read(o,keys[i===700?2:i&1],t);
    log.push(result);
    const stop={toString(){log.push("stop",t.n);throw 42}};
    try{read(o,stop,t)}catch(e){log.push(e)}
    Object.defineProperty(o,"a",{get(){log.push("get",t.n);return 4}});
    log.push(read(o,"a",t),read([9],0,t));
    const p=new Proxy(o,{get(o,k){log.push("proxy",k,t.n);return 8}});
    log.push(read(p,"b",t));
    try{read(null,key,t)}catch(e){log.push(e.name)}
    const symbol=Symbol();
    log.push(read({[symbol]:3},symbol,t),t.n);
    print(log.join());
})();

(function () {
    const log=[], t={n:0};
    function part(x,k){t.n++;return `(${x})`+k}
    function label(x,k){return "["+part(x,k)+"]"}
    const x={[Symbol.toPrimitive](hint){log.push(hint,t.n);return "changed"}};
    const stop={[Symbol.toPrimitive](hint){log.push(hint,t.n);throw "stop"}};
    const cases=["ok",x,"",stop,Symbol("s"),17,"after"],tag=[-5,7,x,9,10,-0,0.5];
    for(let i=0;i<606;i++){
      const p=i<600?0:i-599;
      try{const v=label(cases[p],tag[p]);if(i>=599)log.push(v)}
      catch(e){log.push(e==="stop"?e:e.name)}
    }
    log.push(t.n);
    print(log.join());
})();

(function () {
    const log=[],o={ticks:0};
    function join(a,b,o){o.ticks++;const r=a+b;return "#"+r}
    function hot(a,b,o){return join(a,b,o)+"!"}
    const x=new String("x"),y=new String("y");
    x.valueOf=function(){log.push("left",o.ticks);return 3};
    y.valueOf=function(){log.push("right",o.ticks);return 4};
    const fail={[Symbol.toPrimitive](hint){log.push(hint,o.ticks);throw 55}};
    const a=["a",x,fail,"b",2n],b=["z",y,y,fail,3n];
    for(let i=0;i<604;i++){
      const k=i<600?0:i-599;
      try{const r=hot(a[k],b[k],o);if(i>=599)log.push(r)}catch(e){log.push(e)}
    }
    log.push(o.ticks);
    print(log.join());
})();

(function () {
    function eq(x){return x===3.25}
    function rev(x){return 3.25!==x}
    function loose(x,o){o.n++;if(x==3.25)return 1;return 0}
    function probe(x,o){
      let n=0;
      if(eq(x))n+=1;
      if(rev(x))n+=2;
      if(0===x)n+=4;
      if(x===5e-324)n+=8;
      return n+16*loose(x,o);
    }
    const log=[],o={n:0};
    const changed={valueOf(){log.push("v",o.n);return 3.25}};
    const a=[3.25,0,-0,NaN,5e-324,Infinity,-Infinity,3.2500000000000004,"3.25",changed,false,null];
    for(let i=0;i<512;i++){
      const n=probe(a[i<500?i&1:i-500],o);
      if(i>=500)log.push(n);
    }
    log.push(o.n);
    print(log.join());
})();

(function () {
    var pivot=3, other=-0;
    const log=[],s={starts:0,calls:0};
    function work(o,n){
      o.starts++;
      let total=0;
      while(n>0){o.calls++;if(n==pivot)total+=10;if(n-1===other)total++;n--}
      return total;
    }
    function run(n){return work(s,n)}
    let answer;
    for(let i=0;i<300;i++)answer=run(4);
    log.push(answer);
    pivot=2;other=1;log.push(run(4));
    pivot={valueOf(){log.push(s.starts,s.calls);return 1}};
    log.push(run(0),run(2));
    other=NaN;log.push(run(1),s.starts,s.calls);
    print(log.join());
})();

(function () {
    const log=[], o={n:0,prefix:"ab"};
    function last(i,s){const t=s+i;return t.charCodeAt(t.length-1)}
    function take(i,s){s.n++;return last(i,s.prefix)}
    function run(s,k,count){let v;while(count-->0)v=take(k,s);return v}
    log.push(run(o,37,500),o.n);
    const value={[Symbol.toPrimitive](hint){log.push(hint,o.n);return "Q"}};
    log.push(run(o,value,1),o.n);
    const old=Object.getOwnPropertyDescriptor(String.prototype,"charCodeAt");
    Object.defineProperty(String.prototype,"charCodeAt",{configurable:true,get(){
      log.push("get",String(this),o.n);
      return function(at){log.push("call",String(this),at);return 77};
    }});
    try{log.push(run(o,-42,1),o.n)}finally{Object.defineProperty(String.prototype,"charCodeAt",old)}
    log.push(run(o,8,1),o.n);
    print(log.join());
})();

(function () {
    const log=[],o={n:0};
    function Node(x,next,peer){this.x=x;this.next=next;this.peer=peer}
    const root={more(){return this.next},read(){return this.x}};
    Node.prototype=Object.create(root);
    const peer=new Node(4,null,null);
    const b=new Node(3,null,peer),a=new Node(2,b,peer);
    function sum(o,p){
      let total=0;
      while(p!==null){
        o.n++;
        const next=p.more();
        total+=p.peer.read()+p.read();
        p=next;
      }
      return total;
    }
    function run(o,p){return sum(o,p)}
    let result=0;
    for(let j=0;j<450;j++)result=run(o,a);
    log.push(result,o.n);
    const alt={get read(){log.push("getter",this.x,o.n);return function(){return this.x*3}}};
    const late=new Node(7,null,null);
    Object.setPrototypeOf(late,alt);b.peer=late;
    log.push(run(o,a),o.n);
    b.peer=peer;
    root.read=function(){log.push("call",this.x,o.n);return this.x*2};
    log.push(run(o,null),run(o,a),o.n);
    print(log.join());
})();

(function () {
    const log=[];
    function Counter(x){this.x=x;this.starts=0;this.visits=0}
    Counter.prototype.read=function(){return this.x};
    function walk(o,p){
      o.starts++;
      let s=0;
      while(p!=null){o.visits++;s+=p.item.read();p=p.next}
      return s;
    }
    function run(o,p){return walk(o,p)}
    const a=new Counter(2),b=new Counter(3),c=new Counter(5);
    const list={item:b,next:{item:c,next:null}};
    let total;
    for(let i=0;i<430;i++)total=run(a,list);
    log.push(total,a.starts,a.visits);
    const alternate={get read(){log.push("get",this.x,a.visits);return function(){return this.x*3}}};
    Object.setPrototypeOf(c,alternate);
    log.push(run(a,list),a.starts,a.visits);
    Object.setPrototypeOf(c,Counter.prototype);
    Object.setPrototypeOf(a,alternate);
    log.push(run(a,null),a.starts,a.visits,run(a,list),a.starts,a.visits);
    print(log.join());
})();

(function () {
    function read(s,o){s.n=Math.max(0,s.n+1);return o.key+o.x}
    function run(s,o,n){let z=0;for(let i=0;i<n;i++)z+=read(s,o);return z}
    const s={n:0},log=[];
    const pp=[{key:3},{key:5},{key:8},{key:13}];
    const list=pp.map((p,i)=>Object.setPrototypeOf({x:i+1},p));
    for(const o of list)read(s,o);
    for(const o of list)log.push(run(s,o,160));
    pp[2].key=20;log.push(run(s,list[2],1));
    const odd={x:1,extra:0};
    Object.setPrototypeOf(odd,pp[0]);odd.key=31;
    log.push(run(s,odd,1));
    delete odd.key;log.push(run(s,odd,1));
    Object.defineProperty(pp[0],"key",{get(){log.push(s.n,this===list[0]);return 50}});
    log.push(run(s,list[0],1));
    Object.setPrototypeOf(list[1],null);log.push(run(s,list[1],1),s.n);
    print(log.join());
})();

(function () {
    function read(s,o){s.n=Math.max(0,s.n+1);return o.key+o.x}
    function run(s,o,n){let z=0;for(let i=0;i<n;i++)z+=read(s,o);return z}
    const s={n:0},log=[],p={key:7};
    const list=[{x:1},{x:2,y:1},{x:3,y:1,z:1},{x:4,y:1,z:1,w:0}];
    for(const o of list){Object.setPrototypeOf(o,p);read(s,o)}
    for(const o of list)log.push(run(s,o,160));
    p.key=11;log.push(run(s,list[3],1));
    Object.setPrototypeOf(list[2],{key:18});
    log.push(run(s,list[2],1),s.n);
    print(log.join());
})();

(function () {
    var index=-0;
    const log=[],o={ticks:0,visits:0,a:[2,4],v:new Uint8Array([6,9])};
    function step(o){o.visits++;o.v[1]=o.a[index]+o.v[0];return o.v[1]}
    function run(o,n){o.ticks++;let sum=0;while(n>0){n--;sum+=step(o)}return sum}
    function loop(o,n){return run(o,n)}
    let x=0;
    for(let i=0;i<450;i++)x=loop(o,2);
    log.push(x,o.ticks,o.visits,1/index);
    index=1;log.push(loop(o,2),o.ticks,o.visits);
    index=0.5;o.a[index]=23;log.push(loop(o,1),o.visits);
    index=-0.5;o.a[index]=3;log.push(loop(o,1),o.visits);
    index=0;
    Object.defineProperty(o.a,"0",{get(){log.push("getter",o.visits);return 13}});
    log.push(loop(o,1),o.ticks,o.visits);
    print(log.join());
})();

(function () {
    function write(a,v,high){a[1]=v[1]+high;return a[0]+a[1]+v[0]}
    function work(s,a,v){
      s.n++;
      const high=a[3]+v[3];
      s.visits++;
      return write(a,v,high);
    }
    function run(s,a,v){return work(s,a,v)}
    const log=[],s={n:0,visits:0},v=new Int32Array([2,3,4,5]);
    const a=[7,8,9,10],proto=Object.create(Array.prototype);
    Object.setPrototypeOf(a,proto);
    let val;
    for(let i=0;i<460;i++)val=run(s,a,v);
    log.push(val,a[1],s.n,s.visits);
    Object.defineProperty(proto,"0",{get(){log.push("get0",s.visits);return 17}});
    delete a[0];log.push(run(s,a,v));
    Object.defineProperty(proto,"1",{
      set(x){log.push("put",x,s.n,this===a)},
      get(){log.push("get1",s.visits);return 21}
    });
    delete a[1];log.push(run(s,a,v),Object.hasOwn(a,1));
    log.push(run(s,[5,6,7,8],new Int32Array(2)),s.n,s.visits);
    print(log.join());
})();

(function () {
    const log=[],s={n:0,m:0};
    function pick(a,v,i){return a[i&7]+v[i>>>29]}
    function work(s,a,v,i){
      s.n++;
      const upper=a[7]+v[7];
      s.m++;
      return upper+pick(a,v,i);
    }
    function run(s,a,v,i){return work(s,a,v,i)}
    const a=[2,3,5,7,11,13,17,19],v=new Uint8Array([1,2,3,4,5,6,7,8]);
    const proto=Object.create(Array.prototype);
    Object.setPrototypeOf(a,proto);
    let sum=0;
    for(let i=0;i<500;i++)sum+=run(s,a,v,i);
    log.push(sum,s.n,s.m);
    for(const i of [-1,-2,2**33+4,3.9,-0,NaN,Infinity])log.push(run(s,a,v,i));
    Object.defineProperty(proto,"3",{get(){log.push("hole",s.n,s.m);return 29}});
    delete a[3];log.push(run(s,a,v,3));
    log.push(run(s,a,v,{valueOf(){log.push("coerce",s.m);return 6}}),s.n,s.m);
    print(log.join());
})();

(function () {
    function inc(s,x){s.n++;return x+2}
    function dec(s,x){s.n++;return x-1}
    function stages(s,a,b,c,d,e,f,g,h,i,j,k,l){let x=0;
    x=a(s,x);x=b(s,x);x=c(s,x);x=d(s,x);x=e(s,x);x=f(s,x);x=g(s,x);x=h(s,x);x=i(s,x);x=j(s,x);x=k(s,x);x=l(s,x);
    return x}
    function repeat(s,a,b,c,d,e,f,g,h,i,j,k,l,runs){let y;for(let t=0;t<runs;t++)y=stages(s,a,b,c,d,e,f,g,h,i,j,k,l);return y}
    let s={n:0},log=[];
    stages(s,inc,dec,inc,dec,inc,dec,inc,dec,inc,dec,inc,dec);stages(s,dec,inc,dec,inc,dec,inc,dec,inc,dec,inc,dec,inc);
    log.push(repeat(s,inc,dec,inc,dec,inc,dec,inc,dec,inc,dec,inc,dec,220),repeat(s,dec,inc,dec,inc,dec,inc,dec,inc,dec,inc,dec,inc,220),s.n);
    function late(s,x){log.push(x,s.n);s.n++;return x+10}
    log.push(repeat(s,inc,dec,inc,dec,inc,dec,inc,dec,inc,dec,inc,late,1),s.n);
    print(log.join());
})();

(function () {
    function make(){
      let self=function(n){return n<2?n:self(n-1)+self(n-2)};
      return {fn:self,replace(x){self=x}}
    }
    function step(s,fn,n){s.count=Math.max(0,s.count+1);return fn(n)+s.count}
    function batch(s,fn,n,k){let r;for(let j=0;j<k;j++)r=step(s,fn,n);return r}
    let a=make(),b=make(),s={count:0},log=[];
    for(let j=0;j<50;++j)a.fn(10);
    log.push(batch(s,a.fn,10,450),batch(s,b.fn,10,12),s.count);
    log.push(batch(s,b.fn,12,1),batch(s,a.fn,12,1),s.count);
    b.replace(function(n){log.push(s.count,n);return 2*n});
    log.push(batch(s,b.fn,10,1),s.count,batch(s,a.fn,10,1));
    print(log.join());
})();

(function () {
    function one(x){return this.n+x}
    function two(x){return this.n-x}
    function three(x){return this.n*2+x}
    function make(fn,n){let o=Object.create({read:fn});o.n=n;return o}
    function sum(s,items){
      let t=0;
      for(let i=0;i<items.length;i++){
        s.visits++;
        t+=items[i].read(i)
      }
      return t
    }
    function batch(s,items,n){let t;for(let j=0;j<n;j++)t=sum(s,items);return t}
    let a=make(one,3),b=make(two,8),c=make(three,5);
    let items=[a,a,b,b,c,c,a,a,b,b,c,c],s={visits:0},log=[];
    log.push(batch(s,items,400),s.visits);
    Object.getPrototypeOf(b).read=one;
    log.push(batch(s,items,1),s.visits);
    Object.setPrototypeOf(a,{get read(){log.push(s.visits);return two}});
    log.push(batch(s,items,1),s.visits);
    items[4]=0;
    try{batch(s,items,1)}catch(e){log.push(e.name,s.visits)}
    print(log.join());
})();

(function () {
    function plus(x){return x+1}
    function minus(x){return x-1}
    function twice(x){return x*2}
    function change(items,owner,f,g){
      let total=0;
      for(let i=0;i<items.length;++i){
        owner.read=(i&1)?f:g;
        total+=items[i].read(i);
      }
      return total
    }
    function batch(items,owner,f,g,n){let t;for(let j=0;j<n;j++)t=change(items,owner,f,g);return t}
    let holder={read:plus},a=Object.create(holder),b=Object.create({read:minus}),c=Object.create({read:twice});
    let items=[a,a,b,b,c,c,a,a,a],log=[];
    log.push(batch(items,holder,plus,minus,400),holder.read(0));
    log.push(batch(items,holder,minus,twice,1),holder.read(3));
    print(log.join());
})();

(function () {
    function p(x){return this.k+x}
    function q(x){return this.k-x}
    function inner(x){return this.f(x)}
    function alpha(x){return this.k+x*2}
    function beta(x){return this.k+x*3}
    function gamma(x){return this.k+x*4}
    function entry(m,k,f){let v=Object.create({m:m});v.k=k;v.f=f;return v}
    let a=entry(inner,1,p),b=entry(alpha,2,p),c=entry(beta,3,q),d=entry(gamma,4,q);
    let e=Object.create(Object.getPrototypeOf(a));e.k=10;e.f=q;
    function walk(s,v){
      let total=0;
      for(let j=0;j<v.length;j++){
        s.n++;
        total+=v[j].m(j)
      }
      return total
    }
    function loop(s,v,n){let total;for(let i=0;i<n;i++)total=walk(s,v);return total}
    let list=[a,a,e,e,b,b,c,c,d,d],s={n:0},log=[];
    log.push(loop(s,list,400),s.n);
    Object.getPrototypeOf(b).m=gamma;
    log.push(loop(s,list,1),s.n);
    Object.getPrototypeOf(c).m=function(j){log.push(this===c,s.n,j);return j};
    log.push(loop(s,list,1),s.n);
    Object.getPrototypeOf(d).m=null;
    try{loop(s,list,1)}catch(ex){log.push(ex.name,s.n)}
    print(log.join());
})();

(function () {
    function make(z){let o=Object.create({f:function(x){return this.k+x+z}});o.k=z;return o}
    function body(v){
      let total=0;
      for(let j=0;j<v.length;j++)total+=v[j].f(j);
      return total
    }
    function loop(v,n){let total;for(let i=0;i<n;i++)total=body(v);return total}
    let a=make(2),b=make(3),c=make(4),log=[];
    let list=[a,a,b,b,c,c];
    log.push(loop(list,400));
    Object.getPrototypeOf(b).f=c.f;
    log.push(loop(list,2));
    Object.getPrototypeOf(a).f=function(x){log.push(this===a,x);return 20+x};
    log.push(loop(list,1));
    print(log.join());
})();

(function () {
    function read(s){s.reads++;return this.owner.total+this.owner.total}
    function dispatch(s,node){this.total+=2;return node.read(s)+this.total}
    function run(root,node,s,n){let t;for(let i=0;i<n;++i)t=root.dispatch(s,node);return t}
    let root={total:0,dispatch},other={total:25,dispatch},node={owner:root,read},s={reads:0},log=[];
    log.push(run(root,node,s,400),s.reads);
    node.owner=other;
    log.push(run(root,node,s,1),s.reads,root.total);
    node.owner={get total(){log.push(s.reads);return 5}};
    log.push(run(root,node,s,1),s.reads);
    node.owner=null;
    try{run(root,node,s,1)}catch(e){log.push(e.name,s.reads,root.total)}
    node.owner=other;
    log.push(run(root,node,s,200),s.reads);
    print(log.join());
})();

(function () {
    function a(i){return this.x+i}
    function b(i){return this.x-i}
    function c(i){return this.x*2}
    function loop(items,s){
      let n=0;
      for(let j=0;j<items.length;j++){s.t++;n+=items[j].m(j)}
      return n
    }
    function batch(items,s,n){let t;for(let i=0;i<n;i++)t=loop(items,s);return t}
    let p=[{m:a},{m:b},{m:c}],s={t:0},items=[],log=[];
    for(let i=0;i<24;i++){let o=Object.create(p[i%3]);o.x=i+10;items.push(o)}
    log.push(batch(items,s,400),s.t);
    p[0].m=b;
    log.push(batch(items,s,1),s.t);
    items[6].m=c;
    log.push(batch(items,s,1),s.t);
    Object.setPrototypeOf(items[3],{get m(){log.push(this.x,s.t);return a}});
    log.push(batch(items,s,1),s.t);
    items[0]=Object.create({});
    try{batch(items,s,1)}catch(e){log.push(e.name,s.t)}
    print(log.join());
})();

(function () {
    function getA(o){return o.data.list.length+o.data.cost}
    function getB(o){return o.data.cost-o.data.list.length}
    function work(s,o,n){
      s.calls++;
      let total=0;
      for(let i=0;i<n;++i){
        s.steps++;
        total+=(i&1)?getA(o):getB(o)
      }
      return total
    }
    function batch(s,o,n,k){let r;for(let j=0;j<k;++j)r=work(s,o,n);return r}
    let s={calls:0,steps:0},o={data:{list:[9,3],cost:4}},log=[];
    log.push(batch(s,o,4,400),s.calls,s.steps);
    o.data.cost=7;
    o.data.list.push(5);
    log.push(batch(s,o,3,1),s.calls,s.steps);
    o.data=null;
    log.push(batch(s,o,0,1),s.calls,s.steps);
    o.data={list:[0],get cost(){log.push(s.steps);return s.steps%10}};
    log.push(batch(s,o,3,1),s.calls,s.steps);
    o.data={list:[],get cost(){throw s.steps}};
    try{batch(s,o,4,1)}catch(e){log.push(e,s.calls,s.steps)}
    print(log.join());
})();

(function () {
    function leaf(root){return root.data.list.length+root.data.n}
    function work(root,a,b,n){
      let t=0;
      for(let i=0;i<n;i++){
        t+=leaf(root);
        if((i&1)===1){a.n+=3;b.pop()}
      }
      return t
    }
    function batch(root,a,b,k){let t;for(let j=0;j<k;j++)t=work(root,a,b,5);return t}
    let d={list:[1,2,3,4,5],n:1},root={data:d},other={list:[],n:3},log=[];
    log.push(batch(root,other,[0,1,2],400),other.n);
    log.push(batch(root,d,d.list,1),d.n,d.list.length);
    log.push(batch(root,d,d.list,1),d.n,d.list.length);
    print(log.join());
})();

(function () {
    function left(i){return this.k+i}
    function right(i){return this.k-i}
    function twice(i){return this.k+i+i}
    function scan(task,state,n){
      state.runs++;
      let t=0;
      for(let i=0;i<n;i++){
        state.calls++;
        t+=task.cursor.left(i)+task.cursor.right(i)
      }
      return t
    }
    function batch(task,state,n,k){let t;for(let j=0;j<k;++j)t=scan(task,state,n);return t}
    let p={left,right},cursor=Object.create(p),state={runs:0,calls:0},log=[];
    cursor.k=7;
    let task={cursor};
    log.push(batch(task,state,4,400),state.runs,state.calls);
    p.right=twice;
    log.push(batch(task,state,3,1),state.runs,state.calls);
    Object.setPrototypeOf(cursor,{left,get right(){log.push(state.calls);return right}});
    log.push(batch(task,state,0,1),state.runs,state.calls);
    log.push(batch(task,state,2,1),state.runs,state.calls);
    Object.defineProperty(cursor,"right",{get(){throw state.calls}});
    try{batch(task,state,4,1)}catch(e){log.push(e,state.runs,state.calls)}
    print(log.join());
})();

(function () {
    function update(m,s,key,value,state){
      state.calls++;
      let prev=m.get(key);
      let a=m.set(key,value);
      let b=s.add(key);
      let x=m.get(key);
      return a===m && b===s && s.has(key) && x===value && prev!==x
    }
    function erase(m,s,key,state){
      state.deletes++;
      let p=m.delete(key),q=s.delete(key);
      return p===q && !m.has(key) && !s.has(key)
    }
    function batch(m,s,state,n){let ok=true;
      for(let i=0;i<n;i++){
        ok=update(m,s,i,i+10,state)&&ok;
        if(i>=4)ok=erase(m,s,i-4,state)&&ok
      }
      return ok
    }
    let m=new Map,s=new Set,state={calls:0,deletes:0},log=[];
    log.push(batch(m,s,state,400),m.size,s.size,state.calls,state.deletes);
    let it=m.keys(),jt=s.values();
    log.push(it.next().value,jt.next().value);
    log.push(batch(m,s,state,180),state.calls,state.deletes);
    log.push([...it].join("/"),[...jt].join("/"));
    s.add=function(k){log.push(k,state.calls,m.get(k));throw 9};
    try{batch(m,s,state,1)}catch(e){log.push(e,state.calls,m.size,s.size)}
    print(log.join());
})();

(function () {
    function Box(v,parent){this.v=v;this.data={entry:this.v};this.copy=this.data;this.v=0;this.parent=parent}
    function build(s,v){s.n++;let o=new Box(v,s);s.last=o;return o.data}
    function batch(s,v,n){let t;for(let i=0;i<n;++i)t=build(s,v);return t}
    let s={n:0,last:null},a={x:5},b={x:9},log=[];
    let first=batch(s,a,400);
    log.push(first.entry===a,first===s.last.copy,s.n,s.last.v,s.last.parent===s);
    let next=batch(s,b,1);
    log.push(next.entry===b,next===s.last.copy,next!==first,first.entry.x,s.n);
    Object.defineProperty(Box.prototype,"copy",{configurable:true,set(v){log.push(this.v.x,s.n,v===this.data);this.observed=v}});
    let last=batch(s,a,1);
    log.push(last===s.last.observed,s.n,s.last.v);
    Object.defineProperty(Box.prototype,"v",{set(v){log.push(v.x,s.n);throw 73}});
    try{batch(s,b,1)}catch(e){log.push(e,s.n,last===s.last.data)}
    print(log.join());
})();

(function () {
    function Record(x,y){let a=[x,y,x];this.items=a;this.other=a}
    function pack(s,x,y){s.n++;let v=new Record(x,y);s.v=v;return v.items}
    function batch(s,x,n){let v;for(let i=0;i<n;i++)v=pack(s,x,i);return v}
    let s={v:null,n:0},v={id:6},log=[],a=batch(s,v,400);
    log.push(a===s.v.other,a[0]===a[2],a[1],s.n);
    let b=batch(s,v,1);
    log.push(a!==b,a[1],b[1],b[2].id,s.n);
    Object.defineProperty(Record.prototype,"items",{set(x){throw x}});
    try{batch(s,v,1)}catch(e){log.push(e[0]===v,e[1],s.n,b===s.v.items)}
    print(log.join());
})();

(function () {
    function Owner(){this.box={link:this}}
    function Coerce(){this.box={};this.y=+this.box}
    function make(s){s.visits++;return new Owner}
    function num(s){s.visits++;return new Coerce}
    function batch(s,n){let a,b;for(let i=0;i<n;i++){a=make(s);b=num(s)}return [a.box.link===a,Number.isNaN(b.y),s.visits]}
    let s={visits:0};
    print(batch(s,400).join());
})();

(function () {
    function walk(o,n){
      let v=0;
      for(let j=0;j<n;++j){o.count++;v+=j}
      return v
    }
    function body(s,o,n){
      o.r++;
      let before=s.k;
      let v=walk(o,n);
      return before+s.k+v
    }
    function batch(s,o,n,k){let t;for(let i=0;i<k;i++)t=body(s,o,n);return t}
    let o={r:0,count:0,k:5},log=[];batch(o,o,0,1);
    log.push(batch(o,o,4,400),o.count);
    log.push(batch(o,o,0,1),o.count);
    Object.defineProperty(o,"k",{get(){log.push(o.count);return o.count}});
    log.push(batch(o,o,3,1),o.count);
    print(log.join());
})();

(function () {
    function walk(s,a,n){
      for(let j=0;j<n;++j){
        if((j&1)===0){s.k+=4;a.pop()}
      }
    }
    function body(o,s,a,b,n){
      o.r++;
      let before=o.k+a.length;
      walk(s,b,n);
      return before+o.k+a.length
    }
    function batch(o,s,a,b,n){let t;for(let i=0;i<n;i++)t=body(o,s,a,b,4);return t}
    let o={r:0,k:5},s={k:1},a=[1,2,3,4],log=[];
    log.push(batch(o,s,a,[1],400),s.k);
    log.push(batch(o,o,a,a,1),o.k,a.length);
    log.push(batch(o,o,a,a,1),o.k,a.length);
    print(log.join());
})();

(function () {
    function visit(node,n){
      let r=0;
      for(let i=0;i<n;i++){node.visits++;r+=node.value}
      return r
    }
    function maybe(node,n){
      let offset=node.offset;
      if(n<=0)return offset;
      return visit(node,n)+node.offset
    }
    function batch(node,n,k){let t;for(let j=0;j<k;j++)t=maybe(node,n);return t}
    let node={visits:0,value:3,offset:5},log=[];
    log.push(batch(node,0,1),batch(node,4,400),node.visits);
    Object.defineProperty(node,"value",{get(){log.push(node.visits);return 9}});
    log.push(batch(node,0,1),batch(node,2,1),node.visits);
    print(log.join());
})();

(function () {
    function flags(s,x){s.calls=Math.max(0,s.calls+1);return (x&4)!==0}
    function neg(s,x){s.n=Math.max(0,s.n+1);if((x&128)===0)return 9;return 2}
    function batch(s,x,n){let a,b;for(let i=0;i<n;i++){a=flags(s,x);b=neg(s,x)}return +a+b}
    let s={calls:0,n:0},log=[];
    log.push(batch(s,5,400));
    for(let x of [0,1,3.99999,4,4.99,7.99,8,12,127,128,255,256,-0,-1,-128,-132,2**35+132,2**63+4096,Infinity,NaN]){
      log.push(batch(s,x,1))
    }
    let y={valueOf(){log.push(s.calls,s.n);return 132}};
    log.push(batch(s,y,1),s.calls,s.n);
    try{batch(s,Symbol(),1)}catch(e){log.push(e.name,s.calls,s.n)}
    print(log.join());
})();

(function () {
    function Pair(x){this.pair=[x,x];this.alias=this.pair}
    function Wrapped(){this.init.apply(this,arguments)}
    Wrapped.prototype.init=function(v){this.point={v:v}};
    let events=[], item={name:"one"}, saved, count=0;
    for(let i=0;i<600;i++){
      if(i===598) Object.defineProperty(Pair.prototype,"pair",{set(x){events.push(x.length,x[0]===item);this.kept=x},get(){return this.kept}});
      if(i===599) Wrapped.prototype.init=function(v){this.point={v:"other"};events.push(v.name)};
      let p=new Pair((count++,item)), w=new Wrapped((count++,item));
      if(i>597) events.push(p.alias[0].name,p.alias===p.pair,p.alias!==saved,w.point.v===item);
      saved=p.pair;
    }
    events.push(count);
    print(events.join());
})();

(function () {
    function Point(){this.start.apply(this,arguments)}
    function begin(x){this.x=x;this.y=x+1}
    Point.prototype.start=begin;
    function other(x){this.y=3*x}
    let events=[],hits=0,prior;
    function make(x){return new Point(x)}
    for(let i=0;i<650;i++) prior=make(i);
    events.push(prior.x,prior.y);
    Point.prototype.start=other;
    events.push(make(7).y,make(8).y);
    Point.prototype.start=begin;
    events.push(make(9).y);
    const original=Function.prototype.apply;
    Function.prototype.apply=function(self,args){hits++;self.y=args[0]+10};
    let a=make(4),b=make(5);
    Function.prototype.apply=original;
    events.push(hits,a.y,b.y,make(10).y);
    begin.apply=function(self,args){hits++;self.y=args[0]-1};
    events.push(make(8).y,hits);
    delete begin.apply;
    let root=Object.create(null);
    Object.setPrototypeOf(Point.prototype,root);
    events.push(make(3).x,make(4).y);
    Object.defineProperty(root,"x",{set(v){events.push("set",v);this.v=v},configurable:true});
    let c=make(35);
    events.push(c.v,c.y);
    delete root.x;
    events.push(make(1).x);
    Object.setPrototypeOf(root,{set y(value){events.push("parent",value);throw this.x}});
    try{make(88)}catch(e){events.push(e)}
    Point.prototype={start:begin};
    events.push(make(10).y,prior instanceof Point);
    print(events.join());
})();

(function () {
    function checksum(a,b,n){
      let sum=0;
      for(let i=0;i<n;i++){
        b.count++;
        if(i&1)sum+=a[i&3]+a[2];else sum+=a[2]+a[i&3];
      }
      return sum;
    }
    function run(a,b,n){b.runs++;return checksum(a,b,n)}
    let b={count:0,runs:0}, log=[],a=[2,3,4,5],total=0;
    for(let j=0;j<400;j++)total+=run(a,b,5);
    log.push(total,b.count,b.runs);
    delete a[1];
    let parent=Object.create(Array.prototype);
    Object.defineProperty(parent,"1",{get(){log.push("hole",b.count);return 20}});
    Object.setPrototypeOf(a,parent);
    log.push(run(a,b,4),b.count,b.runs);
    let short=[2,3,4];
    short.length=2000;
    log.push(run(short,b,3),b.count,b.runs);
    log.push(run(null,b,0),b.count,b.runs);
    let key={0:1,1:2,get 2(){log.push("read",b.count);throw 9}};
    try{run(key,b,2)}catch(e){log.push(e,b.count,b.runs)}
    print(log.join());
})();

(function () {
    function edit(a,b,n){
      let t=0;
      for(let i=0;i<n;i++){
        if(i&1)b.pop();
        a[i&3]=i+10;
        t+=a[i&3];
      }
      return t;
    }
    function worker(a,b,n){return edit(a,b,n)}
    let a=[1,2,3,4],b=[1,2,3],sum=0,log=[];
    for(let i=0;i<400;i++){b.push(i);sum+=worker(a,b,2)}
    log.push(sum,a.join(),b.length);
    log.push(worker(a,a,4),a.join(),a.length);
    let c=[2,3,4,5];
    let parent=Object.create(Array.prototype);
    Object.defineProperty(parent,"1",{set(x){log.push("set",x)},get(){return 91}});
    Object.setPrototypeOf(c,parent);
    delete c[1];
    log.push(worker(c,b,2),c[0],c[1],b.length);
    print(log.join());
})();

(function () {
    function touch(a,b,n){
      for(let i=0;i<n;++i){
        b.count++;
        if(i&1)a[i&3]=i+10;
        else a[(i<<30)>>>30]=i+20;
      }
      return b.count;
    }
    function run(a,b,n){return touch(a,b,n)}
    let a=[0,0,0,0],b={count:0},log=[];
    for(let j=0;j<400;j++) run(a,b,4);
    log.push(a.join(),b.count);
    let parent=Object.create(Array.prototype);
    Object.defineProperty(parent,"1",{set(x){log.push("setter",x,b.count);throw 42}});
    Object.setPrototypeOf(a,parent);
    delete a[1];
    try{run(a,b,3)}catch(e){log.push(e,b.count,a[0])}
    let short=[0];
    log.push(run(short,b,2),short.join());
    print(log.join());
})();

(function () {
    function add(n){return this.x+n}
    function sub(n){return this.x-n}
    function scan(node,task,n){
      let sum=0;
      for(let i=0;i<n;i++){
        node.run=i;
        sum+=task.run(i);
      }
      return sum;
    }
    function work(node,task,n,k){let s;for(let j=0;j<k;j++)s=scan(node,task,n);return s}
    const p={},task=Object.create(p),node={run:0},log=[];
    Object.defineProperty(p,"run",{configurable:true,writable:true,value:add});
    task.x=8;
    log.push(work(node,task,4,400),node.run);
    p.run=sub;
    log.push(work(node,task,3,1),node.run);
    Object.defineProperty(p,"run",{get(){log.push(node.run);return add}});
    log.push(work(node,task,2,1),node.run);
    const q={run:add},alias=Object.create(q);
    alias.x=7;
    try{work(q,alias,3,1)}catch(e){log.push(e.name,q.run)}
    print(log.join());
})();

(function () {
    function visit(p,a,v){
      let i=0,r=0;
      while(p!=null){
        const c=p.child;
        p.tag=v;
        c.last=v;
        a[i]=i;
        if(c.flag)r+=p.a+c.b;
        p.count=p.count+1;
        c.count=c.count+1;
        r+=p.d+c.e;
        p=p.next;
        ++i;
      }
      return r;
    }
    function batch(p,a,v,n){let r;for(let j=0;j<n;j++)r=visit(p,a,v);return r}
    function node(next){return {child:{last:null,b:2,flag:"y",count:0,e:3},tag:null,a:1,count:0,d:4,next:next}}
    const end=node(null),head=node(end),buf=[1,2],log=[];
    log.push(batch(head,buf,{x:5},400));
    const holes=new Array(2);
    log.push(batch(head,holes,{x:7},1),holes.join("/"),head.tag.x,end.child.last.x);
    Object.defineProperty(end.child,"e",{get(){log.push(end.count,end.child.count);return 9}});
    log.push(batch(head,buf,{x:8},1),head.count,end.child.last.x);
    print(log.join());
})();

(function () {
    function Row(a,b,c){this.x=a;this.y=b;this.z=c}
    function make(state,n){
      state.n++;
      const row=new Row(n+1,n+2,n+3);
      state.ref=row;
      return row.x+row.y+row.z;
    }
    function run(s,n){let r;for(let i=0;i<n;++i)r=make(s,i);return r}
    const log=[],s={n:0,ref:null};
    log.push(run(s,400),s.ref.z);
    const first=s.ref;
    Row.prototype={live:true};
    log.push(run(s,1),s.ref.live,first===s.ref);
    Object.defineProperty(Row.prototype,"y",{set(v){log.push(s.n,v,this.x);this.store=v},get(){return this.store*3}});
    log.push(run(s,1),s.n,s.ref.z);
    print(log.join());
})();

(function () {
    function Point(x){this.x=x}
    function scan(holder,buf,out,n){
      let sum=0;
      for(let i=0;i<n;i++){
        const p=new Point(i);
        p.doubled=i+i;
        out.last=p;
        sum+=holder.child.n+buf[1]+p.x+p.doubled;
      }
      return sum;
    }
    function batch(h,b,s,n,k){let a;for(let i=0;i<k;i++)a=scan(h,b,s,n);return a}
    const holder={child:{n:4}},buf=[1,3],out={last:null},log=[];
    log.push(batch(holder,buf,out,8,400),out.last.x);
    Object.defineProperty(holder.child,"n",{get(){log.push("get"+out.last.x);return 6}});
    log.push(batch(holder,buf,out,0,1),batch(holder,buf,out,2,1));
    print(log.join());
})();

(function () {
    function Pixel(){this.set.apply(this,arguments)}
    function init(v){this.x=v;this.y=v+1}
    Pixel.prototype.set=init;
    function make(n){return new Pixel(n)}
    function loop(k){let p;for(let i=0;i<k;i++)p=make(i);return p.x+p.y}
    const log=[loop(400)],apply=Function.prototype.apply;
    Object.defineProperty(init,"apply",{configurable:true,get(){log.push("own");return apply}});
    log.push(loop(1));
    delete init.apply;
    log.push(loop(20));
    Object.defineProperty(Function.prototype,"apply",{configurable:true,get(){log.push("proto");return apply}});
    log.push(loop(1));
    Object.defineProperty(Function.prototype,"apply",{configurable:true,value:apply,writable:true});
    log.push(loop(20));
    print(log.join());
})();

(function () {
    function done(x){return x+4}
    function act(s,o,x){"use strict";s.calls=Math.max(0,s.calls+1);return o.f(x+2)}
    function transit(s,o,x){"use strict";return act(s,o,x)}
    function test(s,o,x){return Reflect.apply(transit,null,[s,o,x])}
    const o={f:done},s={calls:0},log=[];
    let v;
    for(let i=0;i<400;i++)v=test(s,o,i);
    log.push(s.calls,v);
    o.f=function late(x){log.push(s.calls,x);return x*3};
    log.push(test(s,o,8),s.calls);
    print(log.join());
})();

(function () {
    function get(o,s,i){s.calls=Math.max(0,s.calls+1);return o.value+i}
    function forward(o,s,i){"use strict";return get(o,s,i)}
    function drive(o,s,i){return Reflect.apply(forward,null,[o,s,i])}
    const o={value:3},s={calls:0},log=[];
    let v;
    for(let i=0;i<400;i++)v=drive(o,s,i);
    log.push(s.calls,v);
    Object.defineProperty(o,"value",{get(){log.push(get.arguments[2],s.calls);return 17}});
    log.push(drive(o,s,5),s.calls);
    print(log.join());
})();

(function () {
    function get(o,s,i){s.calls=Math.max(0,s.calls+1);return o.value+i}
    function forward(o,s,i){"use strict";return get(o,s,i)}
    function drive(o,s,i){return Reflect.apply(forward,null,[o,s,i])}
    const o={value:3},s={calls:0},log=[];
    let v;
    for(let i=0;i<400;i++)v=drive(o,s,i);
    log.push(s.calls,v);
    const second={value:9};
    Object.defineProperty(o,"value",{get(){log.push("a",s.calls);return drive(second,s,23)}});
    Object.defineProperty(second,"value",{get(){log.push("b",get.arguments[2],s.calls);throw "stopped"}});
    try{drive(o,s,11)}catch(e){log.push(e,s.calls)}
    print(log.join());
})();

(function () {
    function step(p,work){
      let r=0;
      while(p!=null){
        const a=p.a;
        r+=a+p.b;
        p.total=p.total+a;
        if(p.flag)r+=p.c;else r-=p.d;
        p.work=work;
        r+=p.total+p.e;
        p=p.next;
      }
      return r;
    }
    function batch(p,w,n){let r;for(let j=0;j<n;j++)r=step(p,w);return r}
    function node(next,k,on){return {next:next,a:k,b:3,c:4,d:5,e:6,total:0,work:null,flag:on}}
    const end=node(null,2,false),head=node(end,1,"go"),log=[];
    log.push(batch(head,{v:9},400),head.total,end.total);
    Object.defineProperty(end,"e",{get(){log.push(head.total,end.total,this.work.v);return 17}});
    log.push(batch(head,{v:33},1),head.work===end.work);
    print(log.join());
})();

(function () {
    function step(p,work){
      let r=0;
      while(p!=null){
        const a=p.a;
        if(r!==0)r+=a+p.b;
        p.total=p.total+a;
        r+=p.c+p.d;
        p.work=work;
        r+=p.total+p.e;
        p=p.next;
      }
      return r;
    }
    function batch(p,w,n){let r;for(let j=0;j<n;j++)r=step(p,w);return r}
    function node(next,k,on){return {next:next,a:k,b:3,c:4,d:5,e:6,total:0,work:null,flag:on}}
    const end=node(null,2,false),head=node(end,1,"go"),log=[];
    log.push(batch(head,{v:9},400),head.total,end.total);
    Object.defineProperty(end,"e",{get(){log.push(head.total,end.total,this.work.v);return 17}});
    log.push(batch(head,{v:33},1),head.work===end.work);
    print(log.join());
})();

(function () {
    function take(o,a,k){
      o.calls=Math.max(0,o.calls+1);
      return a[k];
    }
    function access(o,a,k,n){let r;for(let i=0;i<n;i++)r=take(o,a,k);return r}
    const a=[7,8],s={calls:0},log=[];
    a["1.25"]=12;a["-1"]=14;a.NaN=16;a.Infinity=18;
    const symbol=Symbol();a[symbol]=22;
    log.push(access(s,a,1,400),access(s,a,-0,1));
    const key={toString(){log.push("key",s.calls);return "1"}};
    log.push(access(s,a,key,1));
    for(const k of [1.25,-1,NaN,Infinity,"1",1n,symbol])log.push(access(s,a,k,1));
    log.push(s.calls);
    print(log.join());
})();

(function () {
    function pick(state,a,b,m) {
      state.calls=Math.max(0,state.calls+1);let p=null;
      if(m===1){state.n=Math.max(0,state.n+a.tag);p=a}
      else if(m===2){state.n=state.n+b.tag;p=b}
      if(p==null)return state.n;
      return p.value+state.n;
    }
    function run(s,a,b,m,n){let v;for(let i=0;i<n;i++)v=pick(s,a,b,m);return v}
    const s={n:0,calls:0},a={tag:1,value:40},b={z:0,tag:2,value:20},log=[];
    for(let j=0;j<12;j++)run(s,a,b,j%4,1);
    for(let j=0;j<4;j++)log.push(run(s,a,b,j,120));
    Object.defineProperty(b,"value",{get(){log.push("getter",s.n);return 13}});
    log.push(run(s,a,b,2,1),run(s,a,b,1,1),s.n,s.calls);
    print(log.join());
})();

(function () {
    function Cell(x){this.x=x}
    function make(x,p,s){
      const c=new Cell(x);
      c.first=p;
      s.calls=Math.max(0,s.calls+1);
      c.next=x+1;
      c.end=s;
      return c;
    }
    function run(x,p,s,n){let r;for(let i=0;i<n;i++)r=make(x,p,s);return r}
    const s={calls:0},p={v:10},log=[];
    const a=run(1,p,s,400);
    log.push(a.x,a.first.v,a.next,a.end===s,s.calls);
    const b=run(3.5,{v:5},s,1);
    log.push(b.x,b.first.v,b.next,b.end===s,s.calls);
    Object.defineProperty(Cell.prototype,"next",{set(v){log.push(s.calls,this.x,this.first.v,v);throw this}});
    try{run(7,p,s,1)}catch(c){log.push(c.first===p,"end" in c,s.calls)}
    print(log.join());
})();

(function () {
    function part(s,x,y,state){
      const a=s.trimStart().trimEnd();
      state.n=Math.max(0,state.n+1);
      const b=a.slice(x,y);
      return b.trim()+":"+a.substring(y,1)+":"+a.substr(1,2)
    }
    function run(s,x,y,state,n){let r;for(let i=0;i<n;i++)r=part(s,x,y,state);return r}
    const s=" \nA🐋BCD\t ",state={n:0},log=[];
    log.push(run(s,1,4,state,350),run(s,-3,undefined,state,1));
    const k={valueOf(){log.push("coerce",state.n);return 3}};
    log.push(run(s,k,5,state,1));
    try{run(s,Symbol(),5,state,1)}catch(e){log.push(e.name,state.n)}
    const old=String.prototype.slice;
    String.prototype.slice=function(x,y){log.push(this.length,x,y,state.n);return " replaced "};
    log.push(run(s,1,3,state,1));
    String.prototype.slice=old;
    print(log.join());
})();

(function () {
    function scan(s,x,step) {
      s.calls=Math.max(0,s.calls+1);
      let n=4;
      while(x>0){
        s.seen=n;
        n=step(n);
        x--;
      }
      return s.calls+n;
    }
    function run(s,x,step,n){let r;for(let i=0;i<n;i++)r=scan(s,x,step);return r}
    const s={calls:0,seen:0},log=[];
    function more(n){log.push(s.calls,n,s.seen);return n+3}
    log.push(run(s,0,more,400),run(s,2,more,1),s.calls,s.seen);
    print(log.join());
})();

(function () {
    function scan(o,limit){
      let v=0;
      while(v<limit){
        if(v===0)o.calls=Math.max(0,o.calls+1);
        if(v===1)o.n=o.n+o.x;
        if(v===2)o.n=o.n+o.y;
        if(v===3)o.n=o.n+o.z.value;
        if(v===4)o.n=o.n+o.x;
        if(v===5)o.n=o.n+o.y;
        if(v===6)o.n=o.n+o.x;
        v+=1;
      }
      return o.n;
    }
    function run(o,l,n){let last;for(let i=0;i<n;i++)last=scan(o,l);return last}
    const o={n:1,x:2,y:3,z:{value:5},calls:0},log=[];
    log.push(run(o,7,400),o.calls,run(o,0,1));
    Object.defineProperty(o.z,"value",{get(){log.push(o.calls,o.n);return 20}});
    log.push(run(o,7,1),o.calls);
    print(log.join());
})();

(function () {
    function cell(v) {
      function add(n) {v=v+n;return v}
      function work(other,flag,o) {
        const start=v;
        if(flag)other.add(2);
        const mark=v;
        v=v+1;
        return start+mark+v+o.end;
      }
      function count(n) {
        let r=v;
        for (let i=0;i<n;i++) {v=v+1;r=r+v}
        return r+v;
      }
      return {add,work,count,get(){return v}}
    }
    function run(a,b,on,o,n){let r;for(let i=0;i<n;i++)r=a.work(b,on,o);return r}
    function sums(c,n){let r;for(let i=0;i<n;i++)r=c.count(3);return r}
    const a=cell(1),b=cell(10),o={end:5},log=[];
    log.push(run(a,a,true,o,400),run(a,b,true,o,1),run(a,b,false,o,1),a.get(),b.get());
    log.push(sums(b,400),b.get());
    Object.defineProperty(o,"end",{get(){log.push("getter",a.get(),b.get());throw b.get()}});
    try{run(a,a,true,o,1)}catch(e){log.push(e,a.get())}
    print(log.join());
})();

(function () {
    function factory(early){
      function replace(state,next) {
        state.writes=Math.max(0,state.writes+1);
        cell=next;
        return cell;
      }
      if(early)return replace;
      let cell=0;
      return replace;
    }
    function run(fn,o,v,n){let r;for(let i=0;i<n;i++)r=fn(o,v);return r}
    const good=factory(false),bad=factory(true),o={writes:0},log=[];
    log.push(run(good,o,37,400),o.writes);
    try{run(bad,o,9,1)}catch(e){log.push(e.name,o.writes)}
    const v={mark:3};
    log.push(run(good,o,v,1)===v,o.writes);
    print(log.join());
})();

(function () {
    function pick(state,a,b,flag) {
      let p,n;
      if(flag){p=a;n=a.v;state.n=Math.max(0,n)}
      else {p=b;n=b.v;state.n=Math.max(1,n)}
      return p.y+n*2;
    }
    function run(s,a,b,flag,n){let r;for(let i=0;i<n;i++)r=pick(s,a,b,flag);return r}
    const s={n:0},a={v:4,y:5},b={z:0,v:6,y:20},log=[];
    run(s,a,b,false,2);
    log.push(run(s,a,b,true,400),run(s,a,b,false,1),s.n);
    const alt={v:{valueOf(){log.push("n",s.n);return 3}},y:30};
    log.push(run(s,alt,b,true,1),s.n);
    print(log.join());
})();

(function () {
    function merge(m,x,y,s) {
      s.n=Math.max(0,s.n);
      let z;
      if(m===1){s.n=Math.max(x,1);z=x}
      else if(m===2){s.n=Math.max(y,2);z=y}
      else z=x;
      return z*3;
    }
    function run(m,x,y,s,n){let r;for(let i=0;i<n;i++)r=merge(m,x,y,s);return r}
    const s={n:0},log=[];
    for(let j=0;j<3;j++)run(j,2,5,s,2);
    log.push(run(1,2,5,s,400),run(2,2,5,s,1),s.n);
    const bad={valueOf(){log.push("convert",s.n);return 4}};
    log.push(run(0,bad,5,s,1),s.n);
    print(log.join());
})();

(function () {
    function scan(o,n) {
      let i=0,acc=1,text="X";
      while(i<n) {
        o.r=Math.max(0,o.r+1);
        acc=acc+o.v;
        text=text+"a";
        i++;
      }
      return text+":"+acc;
    }
    function run(o,n,k){let r;for(let j=0;j<k;j++)r=scan(o,n);return r}
    const o={r:0,v:2},log=[];
    log.push(run(o,4,400),run(o,0,1),o.r);
    o.v={valueOf(){log.push("v",o.r);return 3}};
    log.push(run(o,2,1),o.r);
    print(log.join());
})();

(function () {
    function scan(s,step,n) {
      let x=1,r=0;
      for(let i=0;i<n;i++){
        s.calls=Math.max(0,s.calls+1);
        r=r+x*2;
        if(i===1)x=step;
        else x=x+1;
      }
      return r;
    }
    function run(s,v,n){let r;for(let j=0;j<n;j++)r=scan(s,v,4);return r}
    const s={calls:0},log=[];
    log.push(run(s,3,400),s.calls);
    const key={valueOf(){log.push(s.calls);return 7}};
    log.push(run(s,key,1),s.calls);
    print(log.join());
})();

(function () {
    function swap(p,q,on,y) {
      let o;
      if(on){p.x=y;o=p}
      else {q.x=y+10;o=q}
      return o.x+Math.max(0,o.x);
    }
    function update(o,other,on){
      const v=o.x;
      if(on)o.x=Math.max(0,v+1);
      else other.x=v+2;
      return o.x;
    }
    function one(p,q,flag,y,n){let x;for(let i=0;i<n;i++)x=swap(p,q,flag,y);return x}
    function two(p,q,flag,n){let x;for(let i=0;i<n;i++)x=update(p,q,flag);return x}
    const p={x:1},q={y:2,x:3},log=[];
    for(let j=0;j<4;j++){one(p,q,j===0,3,1);two(p,q,j===1,1)}
    log.push(one(p,q,true,4,400),one(p,q,false,7,1),p.x,q.x);
    log.push(two(p,q,true,400),two(p,q,false,1),q.x,two(p,p,false,1));
    Object.defineProperty(q,"x",{get(){log.push("read");return 31},set(v){log.push("write",v)}});
    log.push(one(p,q,false,5,1),p.x);
    print(log.join());
})();

(function () {
    function round(s,n){
      s.total=1;const t=s.output;
      for(let i=0;i<n;i++){
        if(i&1)s.total=s.total+5;
        else s.total=s.total*2;
        t.last=Math.max(s.total,0);
      }
      return s.total+t.last;
    }
    function run(s,n,count){let r;for(let i=0;i<count;i++)r=round(s,n);return r}
    const s={total:0,output:{last:0}},log=[];
    log.push(run(s,6,400),s.total,s.output.last);
    Object.defineProperty(s.output,"last",{set(v){log.push("set",v,s.total);if(v>10)throw v}});
    try{run(s,6,1)}catch(e){log.push(e,s.total)}
    print(log.join());
})();

(function () {
    function shift(s,steps){
      let a=s.a,b=s.b,c=s.c,d=s.d,e=s.e,f=s.f,g=s.g,h=s.h,i=s.i,j=s.j,k=s.k,l=s.l,m=s.m;
      for(let j0=0;j0<steps;j0++){
        let tmp=a;
        a=b;b=c;c=d;d=e;e=f;f=g;g=h;h=i;i=j;j=k;k=l;l=m;m=tmp;
      }
      s.writes++;
      s.box.check;
      s.a=a;s.b=b;s.c=c;s.d=d;s.e=e;s.f=f;s.g=g;s.h=h;s.i=i;s.j=j;s.k=k;s.l=l;s.m=m;
      return a;
    }
    function run(s,n,count){let x;for(let i=0;i<count;i++)x=shift(s,n);return x}
    const obj={},s={a:-0,b:obj,c:NaN,d:Infinity,e:"s",f:true,g:false,h:null,i:undefined,j:-42,k:1.5,l:22,m:23,writes:0,box:{check:0}},log=[];
    function check(){log.push(s.a,s.b,s.c,s.d,s.e,s.f,s.g,s.h,s.i,s.j,s.k,s.l,s.m,Object.is(s.a,-0),s.b===obj,s.writes)}
    run(s,3,403);
    check();
    Object.defineProperty(s.box,"check",{get(){log.push("get",s.writes)}});
    log.push(run(s,11,1));check();
    print(log.join());
})();

(function () {
    function f1(s){return f2(s)+1}
    function f2(s){return f3(s)+2}
    function f3(s){return f4(s)+3}
    function f4(s){return f5(s)+4}
    function f5(s){return f6(s)+5}
    function f6(s){return f7(s)+6}
    function f7(s){return f8(s)+7}
    function f8(s){return f9(s)+8}
    function f9(s){s.count++;return s.box.x}
    function run(s){return f1(s)}
    const s={count:0,box:{x:7}},log=[];
    for(let i=0;i<400;i++)run(s);
    log.push(run(s),s.count);
    Object.defineProperty(s.box,"x",{configurable:true,get(){log.push("get",s.count);return 9}});
    log.push(run(s),s.count);
    Object.defineProperty(s.box,"x",{get(){log.push("throw",s.count);throw 5}});
    try{run(s)}catch(e){log.push(e,s.count)}
    print(log.join());
})();

(function () {
    function choose(s,flag) {
      const x=s.x,y=s.y;
      let a,b,c;
      if(flag){a=x;b=y;c=x}
      else{a=y;b=x;c=y}
      s.count=Math.max(0,s.count+1);
      const z=s.box.value;
      s.a=a;s.b=b;s.c=c;
      return z;
    }
    function run(s,flag,n){let x;for(let i=0;i<n;i++)x=choose(s,flag);return x}
    const s={x:{},y:-0,count:0,a:null,b:null,c:null,box:{value:42}},log=[];
    function test(flag,n){log.push(run(s,flag,n),s.count,s.a===s.c,s.b===s.x,Object.is(s.c,-0))}
    test(true,1);test(false,1);test(true,400);test(false,1);
    Object.defineProperty(s.box,"value",{get(){log.push("get",s.count);return -1}});
    test(false,1);
    print(log.join());
})();

(function () {
    function plus(i){return this.x+i}
    function sub(i){return this.x-i}
    function mult(i){return this.x*2}
    function loop(items,s){
      let t=0;
      for(let i=0;i<items.length;i++){s.n++;t+=items[i].m(i)}
      return t;
    }
    function run(items,s,n){let t;for(let i=0;i<n;i++)t=loop(items,s);return t}
    const items=[],p=[{m:plus},{m:sub},{m:mult}],s={n:0},log=[];
    for(let i=0;i<24;i++){
      const o=Object.create(p[i%3]);o.x=i;
      if(i%3===1)o.y=1;
      if(i%3===2)o.z=2;
      items.push(o)
    }
    log.push(run(items,s,400),s.n);
    Object.setPrototypeOf(items[6],{get m(){log.push("get",this.x,s.n);return sub}});
    log.push(run(items,s,1),s.n);
    print(log.join());
})();

(function () {
    function rare(o,n){return arguments[0].box.value+n}
    function inner(o,flag){
      o.n++;
      if(flag)return rare(o,o.n);
      return Math.max(o.n,10);
    }
    function outer(o,flag){return inner(o,flag)+1}
    const o={n:0,box:{value:7}},log=[];
    log.push(outer(o,true));
    for(let i=0;i<400;i++)outer(o,false);
    log.push(outer(o,false),o.n);
    Object.defineProperty(o.box,"value",{get(){log.push("getter",o.n);return 5},configurable:true});
    log.push(outer(o,true),o.n);
    Object.defineProperty(o.box,"value",{get(){log.push("throw",o.n);throw 19}});
    try{outer(o,true)}catch(e){log.push(e,o.n)}
    for(let i=0;i<16;i++)try{outer(o,true)}catch(e){if(e!==19)throw e}
    log.push(o.n,outer(o,false));
    print(log.slice(0,10).concat(log.slice(-3)).join());
})();

(function () {
    function Box(n){this.x=arguments[0]*3}
    function make(o,on){
      o.calls++;
      if (on) return new Box(++o.built).x;
      return Math.abs(o.calls);
    }
    function test(o,on){return make(o,on)+1}
    const o={calls:0,built:0},log=[test(o,true)];
    for(let i=0;i<400;i++)test(o,false);
    log.push(test(o,true),o.calls,o.built);
    Object.defineProperty(Box.prototype,"x",{set(v){log.push("set",v,o.calls,o.built);throw 47}});
    try{test(o,true)}catch(e){log.push(e,o.calls,o.built)}
    print(log.join());
})();

(function () {
    function take(s,o){ s.n++;const {x,y:{z=8}}=o;return x+z+o.x }
    function run(s,o,count){let x;for(let j=0;j<count;j++)x=take(s,o);return x}
    let s={n:0},o={x:3,y:{z:2}},log=[];
    log.push(run(s,o,400),s.n);
    o.y.z=undefined;log.push(run(s,o,1),s.n);
    o.y=null;
    try{run(s,o,1)}catch(e){log.push(e.name,s.n)}
    let i=0;
    Object.defineProperty(o,"x",{get(){log.push("get",s.n);return ++i}});
    o.y={z:3};log.push(run(s,o,1),s.n);
    try{run(s,null,1)}catch(e){log.push(e.name,s.n)}
    print(log.join());
})();

(function () {
    const log=[],target={set value(v){log.push("stored",v)}};
    function owner(){log.push("target");return target}
    function key(){log.push("key");return "y"}
    function fallback(){log.push("default");return 5}
    const o={get x(){log.push("x");return undefined},get y(){log.push("y");return 11},z:17};
    ({x:owner().value=fallback(),[key()]:owner().value}=o);
    let rest,val;
    ({x:val=fallback(),[key()]:owner().value,...rest}=o);
    log.push(val,Object.keys(rest),rest.z);
    try{({[key()]:owner().value}=null)}catch(e){log.push(e.name)}
    const {length:n}="abcd";log.push(n);
    print(log.join());
})();

(function () {
    let log=[], x={v:2}, s={steps:0};
    function tree(n,o){
        if(n===0)return {value:o.v+1};
        return {l:tree(n-1,o),r:tree(n-1,o)};
    }
    function grow(n,o){return tree(n,o)}
    function effect(n,o,t){
        if(t)o.steps++;
        if(n===0)return 1;
        return effect(n-1,o,t)+1;
    }
    function count(n,o,t){return effect(n,o,t)}
    let sum=0;
    for(let i=0;i<420;i++){
        let z=grow(2,x);
        sum+=z.l.r.value+z.r.l.value+count(2,s,i%2===0);
    }
    log.push(sum,s.steps);
    let h=0;
    Object.defineProperty(x,"v",{get(){h++;if(h===3)throw 19;return 4}});
    try{grow(2,x)}catch(e){log.push(e,h)}
    let d={valueOf(){log.push("depth");return 1}};
    let z=grow(d,x);
    log.push(h,z.l.value,z.r.value,z.l===z.r);
    print(log.join());
})();

(function () {
    let s={n:0},log=[];
    Object.prototype.flag=3;
    function fill(a,b,s){
        "use strict";
        let r=a.flag;
        for(let i=0;i<3;i++){
            r+=a.flag;
            s.n++;
            b[i].flag=5+i;
        }
        return r+a.flag;
    }
    function run(o,b){return fill(o,b,s)}
    let sum=0;
    for(let i=0;i<440;i++){
        let a={v:1};
        sum+=run(a,[a,{v:2},{v:3}]);
    }
    log.push(sum,s.n);
    let a={v:4},b=Object.preventExtensions({v:5}),c={v:6};
    try{run(a,[a,b,c])}catch(e){log.push(e instanceof TypeError,s.n,a.flag,b.flag,c.flag)}
    delete Object.prototype.flag;
    print(log.join());
})();

(function () {
    let log=[],s={count:0},p={score:3};
    function Row(n){this.tag=n}
    Row.prototype=p;
    function adjust(o,s,a){
        "use strict";
        for(let i=0;i<2;i++)s.count+=i;
        let prev=o.score;
        o.score=a;
        o.done=s.count;
        return prev+o.done+o.score.v;
    }
    function batch(o,s,a){return adjust(o,s,a)}
    let sum=0;
    for(let i=0;i<460;i++){
        let o=new Row(i);
        if(i&1)o.score=5;
        sum+=batch(o,s,{v:i});
    }
    log.push(sum,s.count);
    let frozen=new Row(3);
    frozen.score=5;
    Object.preventExtensions(frozen);
    try{batch(frozen,s,{v:7})}catch(e){log.push(e instanceof TypeError,frozen.score.v,s.count,"done" in frozen)}
    Object.defineProperty(p,"score",{get(){log.push("get",this.tag);return 4},set(v){log.push("set",this.tag,v.v,s.count);throw 31}});
    let last=new Row(9);
    try{batch(last,s,{v:11})}catch(e){log.push(e,s.count,"done" in last)}
    print(log.join());
})();

(function () {
    let log=[],s={calls:0};
    function assign(r,s,v){s.calls++;r.x=v;return r.x+s.calls}
    function call(r,s,v){return assign(r,s,v)}
    let sum=0;
    for(let i=0;i<480;i++)sum+=call(i&1?{k:i}:{k:i,x:0},s,i);
    log.push(s.calls,sum);
    let target={k:3};
    Object.defineProperty(Object.prototype,"x",{set(v){log.push("set",v,s.calls);throw 17},configurable:true});
    try{call(target,s,13)}catch(e){log.push(e,s.calls)}
    delete Object.prototype.x;
    print(log.join());
})();

(function () {
    function make(k){return function(i){return this.x+i+k}}
    function primary(i){return this.next(i)}
    function sub(i){return this.x-i}
    function mul(i){return this.x*2}
    function loop(items,s){
        let total=0;
        for(let i=0;i<items.length;i++){s.n++;total+=items[i].run(i)}
        return total;
    }
    function batch(items,s,n){let t;for(let i=0;i<n;i++)t=loop(items,s);return t}
    let base={next:make(3)},a=Object.create(base),s={n:0},items=[],log=[];
    a.run=primary;
    let parents=[a,{run:sub},{run:mul}];
    for(let i=0;i<24;i++){
        let o=Object.create(parents[i%3]);o.x=i+1;items.push(o)
    }
    log.push(batch(items,s,400),s.n);
    base.next=make(12);
    log.push(batch(items,s,2),s.n);
    let alias=Object.create(a);
    Object.defineProperty(alias,"x",{get(){log.push("x",s.n);return 91}});
    items[6]=alias;
    log.push(batch(items,s,1),s.n);
    Object.defineProperty(base,"next",{get(){log.push("get",s.n);throw 33}});
    try{batch(items,s,1)}catch(e){log.push(e,s.n)}
    print(log.join());
})();

(function () {
    function make(k){return function(i){return k+this.x}}
    function use(i){return this.next(i)}
    function sub(i){return this.x-i}
    function plus(i){return this.x+i}
    function update(items,proto,values){
        let sum=0;
        for(let i=0;i<items.length;i++){
            proto.next=values[i&1];
            sum+=items[i].run(i)
        }
        return sum;
    }
    function batch(items,proto,values,n){
        let total=0;for(let j=0;j<n;j++)total+=update(items,proto,values);return total
    }
    let values=[make(2),make(10)],p={run:use,next:values[0]},items=[],parents=[p,{run:sub},{run:plus}];
    for(let j=0;j<24;j++){let o=Object.create(parents[j%3]);o.x=j;items.push(o)}
    print([batch(items,p,values,400),p.next===values[1]].join());
})();

(function () {
    let log=[],s={left:null,right:null,calls:0},obj={seed:5,tail:2};
    function allocate(o,s){
        let seed=o.seed;
        s.calls++;
        let a={x:seed},b={x:seed+2};
        s.left=a;s.right=b;
        return o.tail+seed+a.x+b.x;
    }
    function run(o,s){return allocate(o,s)}
    for(let i=0;i<450;i++)run(obj,s);
    Object.defineProperty(obj,"tail",{get(){
        log.push(s.calls,s.left.x,s.right.x,s.left!==s.right);
        obj.seed=90;s.left.x=11;return 7;
    }});
    log.push(run(obj,s),obj.seed,s.calls);
    print(log.join());
})();

(function () {
    let log=[],s={count:0};
    function compute(f,a,b,s){
        s.count++;
        const v=f.call(null,a,b);
        s.count++;
        return v+2;
    }
    function run(f,a,b,s){return compute(f,a,b,s)}
    for(let i=0;i<420;i++)run(Math.imul,i,3,s);
    log.push(run(Math.max,6,4,s),s.count);
    let arg={valueOf(){log.push("convert",s.count);return 5}};
    log.push(run(Math.imul,arg,2,s),s.count);
    Math.imul.call=function(t,a,b){
        log.push(t===null,this===Math.imul,a,b,s.count);
        return a-b;
    };
    log.push(run(Math.imul,11,5,s),s.count);
    print(log.join());
})();

(function () {
    let log=[],s={n:0,b:0,c:0};
    function pair(f,g,h,x,s){
        s.n++;
        let a=f(x), b=g(), c=h(-x);
        s.b=b;s.c=c;return a;
    }
    function run(f,g,h,x,s){return pair(f,g,h,x,s)}
    const mul=Math.imul.bind(null,3), neg=Math.min.bind(null,-0,+0), abs=Math.abs.bind(null);
    for(let i=0;i<420;i++)run(mul,neg,abs,i,s);
    log.push(run(mul,neg,abs,4,s),Object.is(s.b,-0),s.c);
    const b=Math.imul.bind(null,-4);
    log.push(run(b,neg,abs,7,s),s.n);
    const first={valueOf(){log.push("first",s.n);return 7}};
    const second={valueOf(){log.push("second",s.n);return 3}};
    log.push(run(Math.imul.bind(null,first),neg,abs,second,s));
    const fail={valueOf(){log.push("throw",s.n);throw 19}};
    try{run(Math.imul.bind(null,fail),neg,abs,second,s)}catch(e){log.push(e)}
    print(log.join());
})();

(function () {
    let log=[],s={steps:0},data={a:1,b:2,c:3,d:4,e:5,f:6,g:7,h:8,k:9,l:10,m:11,n:12},v=[1,2,3];
    function sum(o,s,v){
        const a=o.a,b=o.b,c=o.c,d=o.d,e=o.e,f=o.f,g=o.g,h=o.h,k=o.k,l=o.l,m=o.m,n=o.n;
        let total=0;
        for(let i=0;i<3;i++){
            s.steps++;
            total+=v[i]+a+b+c+d+e+f+g+h+k+l+m+n;
        }
        return total;
    }
    function run(o,s,v){return sum(o,s,v)}
    for(let i=0;i<440;i++)run(data,s,v);
    Object.defineProperty(v,1,{get(){
        log.push(s.steps);data.a=117;data.n=212;return 7;
    }});
    log.push(run(data,s,v),s.steps,data.a,data.n);
    print(log.join());
})();

(function () {
    let log=[],s={calls:0,steps:0};
    function make(f,g){
        return function work(s,n){
            s.calls++;
            let out=0;
            for(let i=0;i<n;i++){
                s.steps++;
                out+=f(i)+g.call(null,i,3);
            }
            return out;
        };
    }
    function run(f,s,n){return f(s,n)}
    const product=Math.imul.bind(null,-2);
    const first=make(product,Math.max);
    for(let i=0;i<430;i++)run(first,s,5);
    log.push(run(first,s,4),s.calls,s.steps);
    const arg={valueOf(){log.push("arg",s.calls,s.steps);return 7}};
    const other=make(Math.imul.bind(null,arg),Math.min);
    log.push(run(other,s,0),s.calls,s.steps);
    log.push(run(other,s,2),s.calls,s.steps);
    Object.defineProperty(Math.max,"call",{get(){
        log.push("late",s.calls,s.steps);
        return function(_,a,b){return a-b};
    }});
    log.push(run(first,s,2),s.calls,s.steps);
    print(log.join());
})();

(function () {
    let log=[],s={calls:0,saved:null},src={a:20,b:22};
    function clone(src,s){
        s.calls++;
        const o={...src};
        s.saved=o;
        return o.a+o.b;
    }
    function run(src,s){return clone(src,s)}
    for(let i=0;i<430;i++)run(src,s);
    let old=s.saved;
    log.push(run(src,s),s.saved!==old,s.saved!==src,s.calls);
    let key=Symbol();
    const late={get a(){log.push("get",s.calls);return 5},b:7,[key]:93};
    log.push(run(late,s),s.saved[key],Object.keys(s.saved).join(":"));
    let keep=s.saved;
    try{run({get a(){throw 91},b:2},s)}catch(e){log.push(e,s.calls,s.saved===keep)}
    let proxy=new Proxy(src,{ownKeys(o){log.push("keys",s.calls);return ["b","a"]}});
    log.push(run(proxy,s),Object.keys(s.saved).join(":"),s.calls);
    print(log.join());
})();

(function () {
    let log=[],s={calls:0,saved:null},src={x:20,y:22};
    function clone(src,s){
        s.calls++;
        const dst=Object.assign({},src);
        s.saved=dst;
        return dst.x+dst.y;
    }
    function run(src,s){return clone(src,s)}
    for(let i=0;i<430;i++)run(src,s);
    const prev=s.saved;
    log.push(run(src,s),s.saved!==prev,s.saved!==src,s.calls);
    Object.defineProperty(Object.prototype,"y",{configurable:true,set(v){
        log.push("setter",v,this.x,s.calls);
        Object.defineProperty(this,"y",{value:v+1});
    }});
    log.push(run(src,s),s.calls);
    delete Object.prototype.y;
    let keep=s.saved;
    try{run({x:3,get y(){log.push("get",s.calls);throw 9}},s)}
    catch(e){log.push(e,s.saved===keep)}
    const original=Object.assign;
    Object.assign=function(dst,o){
        log.push(this===Object,s.calls,Object.keys(dst).length,o===src);
        return {x:1,y:2};
    };
    log.push(run(src,s),s.calls);
    Object.assign=original;
    print(log.join());
})();

(function () {
    let log=[],s={n:0},src={a:10,b:2};
    function assign(src,s){s.n++;return Object.assign({},src)}
    function run(src,s){return assign(src,s)}
    for(let i=0;i<420;i++)run(src,s);
    Object.defineProperty(Object.prototype,"c",{value:7,writable:false,configurable:true});
    try{run({a:1,c:2},s)}catch(e){log.push(e.name,s.n)}
    delete Object.prototype.c;
    Object.defineProperty(src,"b",{enumerable:false});
    log.push(Object.keys(run(src,s)).join(":"),s.n);
    Object.defineProperty(Object.prototype,"a",{value:8,writable:false,configurable:true});
    try{run(src,s)}catch(e){log.push(e.name,s.n)}
    delete Object.prototype.a;
    log.push(run(src,s).a,s.n);
    print(log.join());
})();

(function () {
    let log=[],s={n:0,part:null,rev:null},items=[1,2,3,4];
    function copies(list,s,index){
        s.n++;
        const part=list.slice(0,3);
        s.part=part;
        const more=part.concat([7,8]);
        const rev=more.toReversed();
        s.rev=rev;
        return Array.from(rev.with(index,91)).toSpliced(2,1,42,43);
    }
    function run(a,s,index){return copies(a,s,index)}
    for(let i=0;i<430;i++)run(items,s,1);
    log.push(run(items,s,1).join(":"),s.part.join(":"),s.rev.join(":"),s.n);
    const index={valueOf(){log.push("index",s.n,s.rev[1]);s.rev[1]=77;return 0}};
    log.push(run(items,s,index).join(":"),s.n);
    let input=[5,6,7];
    Object.defineProperty(input,"constructor",{get(){
        log.push("species",s.n);return Array;
    }});
    log.push(run(input,s,2).join(":"),s.n);
    try{run(items,s,99)}catch(e){log.push(e.name,s.n,s.part[1])}
    print(log.join());
})();

(function () {
    let log=[],s={n:0,prior:null};
    function move(a,b,index,s){
        s.n++;
        let start=a[0],len=a.length;
        b.unshift(11);
        b.copyWithin(0,index,3);
        let mid=a[0],out=a.shift();
        const taken=b.splice(1,1,17);
        s.prior=taken;
        return start+len+mid+out+taken[0]+a.length+a[1];
    }
    function run(a,b,index,s){return move(a,b,index,s)}
    for(let i=0;i<430;i++){let a=[1,2,3,4];run(a,a,1,s)}
    let a=[1,2,3,4];
    log.push(run(a,a,1,s),a.join(":"),s.prior[0],s.n);
    let index={valueOf(){log.push("key",s.n,a.length,a[0]);return 2}};
    log.push(run(a,a,index,s),a.join(":"),s.prior[0],s.n);
    try{run(a,a,{valueOf(){throw a.length}},s)}catch(e){log.push(e,a.join(":"),s.n)}
    print(log.join());
})();

(function () {
    let log=[],s={v:0,n:0};
    function change(a,b,move,s){
        s.n++;
        s.v=a[0];
        if(move)b.copyWithin(0,1,2);
        else b.reverse();
        return a[0];
    }
    function run(a,b,m,s){return change(a,b,m,s)}
    for(let i=0;i<430;i++){let a=[i,i+1];run(a,a,(i&1)===0,s)}
    let a=[7,,9];
    log.push(run(a,a,true,s)===undefined,0 in a,s.v,s.n);
    a=[8,9,,];
    log.push(run(a,a,false,s)===undefined,0 in a,s.v,s.n);
    print(log.join());
})();

(function () {
    let log=[],s={calls:0};
    function change(src,n,s){
        const a=src.slice();
        for(let i=0;i<n;i++){a.unshift(i);a.shift()}
        s.calls++;
        return a[3];
    }
    function run(a,n,s){return change(a,n,s)}
    const a=[4,5,6,7];
    for(let i=0;i<400;i++) run(a,4,s);
    log.push(run(a,2,s),run([2,3,4,,],5,s)===undefined,run([1],1,s)===undefined,s.calls);
    print(log.join());
})();

(function () {
    let log=[],s={n:0,v:0};
    function move(src,n,s){
        const a=src.slice();
        for(let i=0;i<n;i++){
            s.n++;
            a.unshift(i);
            a.copyWithin(1,0,2);
            s.v=a.shift();
            a.splice(2,1,5);
        }
        return a[2];
    }
    function run(a,n,s){return move(a,n,s)}
    let a=[1,2,3,4];
    for(let i=0;i<400;i++)run(a,5,s);
    const desc=Object.getOwnPropertyDescriptor(Array.prototype,"copyWithin");
    let seen="";
    Object.defineProperty(Array.prototype,"copyWithin",{configurable:true,get(){
        seen+=this.length+":"+s.n+"|";
        return desc.value;
    }});
    let empty,changed;
    try{empty=run(a,0,s);changed=run(a,3,s)}
    finally{Object.defineProperty(Array.prototype,"copyWithin",desc)}
    log.push(empty,changed,seen,s.n,s.v,a.join(":"));
    print(log.join());
})();

(function () {
    let log=[],s={calls:0},o={x:0,y:2,z:3};
    Object.defineProperty(o,"z",{writable:false,configurable:false});
    function store(obj,v,s){
        "use strict";
        ++s.calls;
        obj.x=v;
        const copy={...obj};
        return copy.x+obj.x+copy.y;
    }
    function run(obj,v,s){return store(obj,v,s)}
    for(let i=0;i<430;i++)run(o,i,s);
    delete o.x;o.x=0;
    log.push(run(o,17,s),o.x,o.y,s.calls);
    let ref={a:23};
    Object.defineProperty(o,"x",{get(){log.push("get");return 8},set(v){log.push("set",v.a,s.calls)}});
    log.push(run(o,ref,s),s.calls);
    Object.defineProperty(o,"x",{value:42,writable:false});
    try{run(o,9,s)}catch(e){log.push(e.name,s.calls,o.x)}
    print(log.join());
})();

(function () {
    let log=[],s={calls:0},obj={x:0,a:2};
    Object.defineProperty(obj,"a",{configurable:false});
    function update(p,q,n,s){
        let sum=0;
        for(let i=0;i<n;i++){
            ++s.calls;
            sum+=p.x;
            if(i&1)q.x=i;
            sum+=p.x;
        }
        return sum;
    }
    function run(p,q,n,s){return update(p,q,n,s)}
    for(let i=0;i<430;i++){obj.x=0;run(obj,obj,6,s)}
    log.push(run(obj,obj,8,s),s.calls,obj.x);
    let alt={a:7,x:0};
    Object.defineProperty(alt,"a",{configurable:false});
    log.push(run(obj,alt,8,s),s.calls,obj.x,alt.a,alt.x);
    Object.freeze(alt);
    log.push(run(obj,alt,4,s),s.calls,alt.x);
    print(log.join());
})();

(function () {
    let log=[],s={calls:0,held:null};
    function lock(x,s){
        s.calls++;
        const r=Object.freeze({x:x,y:2});
        s.held=r;
        return r.x+r.y;
    }
    function run(x,s){return lock(x,s)}
    for(let i=0;i<420;i++)run(i,s);
    let first=s.held;
    log.push(run(8,s),Object.isFrozen(s.held),first===s.held,first.x,s.held.x,s.calls);
    let v={valueOf(){log.push(Object.isFrozen(s.held),s.held.x===v,s.calls);return 20}};
    log.push(run(v,s),s.calls);
    const freeze=Object.freeze;
    let changed;
    try{
        Object.freeze=function(r){log.push("custom",r.x,s.calls);r.x++;return {x:30,y:r.x}};
        changed=run(7,s);
    }finally{Object.freeze=freeze}
    log.push(changed,Object.isFrozen(s.held),s.held.y,s.calls);
    print(log.join());
})();

(function () {
    let log=[],s={calls:0,held:null};
    function seal(v,s){
        "use strict";
        ++s.calls;
        let p={x:v,y:2},q=Object.seal(p);
        q.x=v+2;
        s.held=p;
        return p.x+q.y;
    }
    function run(v,s){return seal(v,s)}
    for(let i=0;i<430;i++)run(i,s);
    log.push(run(3,s),s.calls,s.held.x,Object.isSealed(s.held),Object.isFrozen(s.held));
    const before=s.held;
    try{run({valueOf(){throw s.calls}},s)}catch(e){log.push(e,before===s.held)}
    print(log.join());
})();

(function () {
    let s={ticks:0,prior:0},log=[];
    function scale(x,y){return Math.sqrt(x*x)+Math.sin(y)+(x+y)}
    function outer(x,y,k,s){
        const value=scale(x,y);
        s.ticks++;
        s.prior=value;
        const again=scale(x,y);
        return (again-value)+(k+1);
    }
    function run(x,y,k,s){return outer(x,y,k,s)}
    for(let i=0;i<460;i++)run(i,0,1,s);
    log.push(run(9,0,8,s),s.ticks,s.prior);
    let key={valueOf(){log.push("input",s.ticks,s.prior);return 42}};
    log.push(run(-5,0,key,s));
    let v={valueOf(){log.push(s.ticks);return 6}};
    log.push(run(v,0,1,s),s.ticks,s.prior);
    print(log.join());
})();

(function () {
    let s={calls:0,a:0,b:0},log=[];
    function loop(x,n,s){
        let total=0;
        for(let i=0;i<n;i++){
            if(i&1)s.a=(x+i)/(x-i);
            else s.b=(x+i)/(x-i);
            ++s.calls;
            total+=(x+i)/(x-i);
        }
        return total;
    }
    function run(x,n,s){return loop(x,n,s)}
    for(let i=0;i<410;i++)run(4,3,s);
    log.push(run(3,3,s),s.calls,s.a,s.b,run(-0,2,s),run(1,2,s),s.calls);
    let key={valueOf(){log.push("k",s.calls);return 4}};
    log.push(run(key,1,s),s.calls);
    print(log.join());
})();

(function () {
    var stamp=11;
    let log=[];
    function Node(n){this.n=n}
    Node.prototype.value=function(){return this.n};
    function save(owner,source,value,n){
        owner.current=source;
        for(let i=0;i<n;i++){
            owner.ticks+=source.value();
            owner.flag=stamp;
            owner.last=value;
        }
        return owner.ticks;
    }
    function run(s,o,v,n){return save(s,o,v,n)}
    const s={current:null,ticks:0,flag:0,last:null},node=new Node(2);
    for(let i=0;i<405;i++)run(s,node,node,5);
    const value={v:21};
    log.push(run(s,node,value,3),s.current===node,s.flag,s.last===value);
    stamp={v:33};
    log.push(run(s,node,value,2),s.flag.v);
    log.push(run(s,null,node,0),s.current===null);
    let other=new Node(5);
    Object.defineProperty(other,"value",{get(){log.push("getter",s.current===other,s.ticks);throw 99}});
    try{run(s,other,node,4)}catch(e){log.push(e,s.ticks,s.last===value)}
    print(log.join());
})();

(function () {
    let log=[],s={a:0,b:0,v:0};
    function bump(x,y,s){
        if(x<y){
            ++s.a;
            if(x<y)s.v+=2;
            else s.v+=17;
        }else{
            ++s.b;
            if(x<y)s.v+=19;
            else s.v+=3;
        }
        if(x<y)s.v+=5;
        else s.v+=7;
        return s.v;
    }
    function run(x,y,s){s.a=Math.abs(s.a);return bump(x,y,s)}
    for(let i=0;i<430;i++)run(i&1,1,s);
    log.push(run(0,1,s),run(NaN,1,s),run(-0,0,s),s.a,s.b);
    let count=0,key={valueOf(){
        log.push("key",s.v);
        if(++count===3)throw s.v;
        return count&1;
    }};
    try{run(key,1,s)}catch(e){log.push(e,s.a,s.b,s.v)}
    print(log.join());
})();

(function () {
    let s={n:0,v:0},log=[];
    function first(x,y,a){return x===y?a.left:a.right}
    function second(x,y,a){return x===y?a.right:a.left}
    function read(x,y,a,s){
        s.n++;
        const v=first(x,y,a);
        s.v=v;
        return v+second(x,y,a);
    }
    function run(x,y,a,s){s.n=Math.abs(s.n);return read(x,y,a,s)}
    const p={left:3,right:4};
    for(let i=0;i<447;i++){
        if(i===446)Object.defineProperty(p,"right",{get(){log.push("getter",s.n,s.v);throw s.n}});
        try{
            let result=run(i,i===445?0:i,p,s);
            if(i>=445)log.push(result,s.n,s.v);
        }catch(e){log.push(e,s.v)}
    }
    print(log.join());
})();

(function () {
    var key=4;
    let log=[],s={n:0,sum:0};
    function get(a){return a[key]}
    function work(a,n,s){
        for(let i=0;i<n;i++){
            s.n++;
            s.sum+=get(a);
        }
        return s.sum;
    }
    function run(a,n,s){return work(a,n,s)}
    let a=[1,2,3,4,5];
    for(let i=0;i<408;i++)run(a,5,s);
    log.push(run(a,3,s),s.n);
    let short=[7];
    Object.defineProperty(short,"4",{get(){log.push("get",s.n);return 99}});
    log.push(run(short,1,s),s.n);
    key=-0;
    log.push(run(a,3,s),s.n);
    key={toString(){log.push("key",s.n);return "2"}};
    log.push(run(a,2,s),s.n);
    print(log.join());
})();

(function () {
    let s={n:0,writes:0},log=[];
    function get(a,i){return a[i]}
    function put(a,i,v){a[i]=v}
    function loop(a,b,s){
        let sum=0;
        for(let i=0;i<6;i++){
            ++s.n;
            let value=get(a,i);
            put(b,i,value+1);
            ++s.writes;
            sum+=value;
        }
        return sum;
    }
    function run(a,b,s){return loop(a,b,s)}
    const a=[1,2,3,4,5,6],b=[s.n,0,0,0,0,0];
    for(let i=0;i<420;i++)run(a,b,s);
    log.push(run(a,b,s),b.join(":"),s.n,s.writes);
    let short=[7,8,9];
    log.push(run(a,short,s),short.join(":"),s.n,s.writes);
    log.push(run([2,3],b,s),s.n,s.writes);
    let trap=[2,3,,5,6,7];
    Object.defineProperty(trap,"2",{get(){log.push("trap",s.n,s.writes,b[0],b[1]);throw 17}});
    try{run(trap,b,s)}catch(e){log.push(e,s.n,s.writes)}
    print(log.join());
})();

(function () {
    let log=[],s={ticks:0};
    function get(a,i){return a[i]}
    function loop(a,step,s){
        let sum=0;
        for(let i=0;i<=3;i+=step){
            ++s.ticks;
            sum+=get(a,i);
        }
        return sum;
    }
    function run(a,step,s){return loop(a,step,s)}
    const a=[1,2,3,4];
    for(let i=0;i<440;i++)run(a,1,s);
    Object.defineProperty(a,"1.5",{get(){log.push("half",s.ticks);return 9}});
    log.push(run(a,1.5,s),s.ticks);
    let b=[2,3,4,5];
    b["0.5"]=3;b["1.5"]=5;b["2.5"]=7;
    log.push(run(b,0.5,s),s.ticks);
    print(log.join());
})();

(function () {
    let log=[],s={n:0,v:0};
    function size(q){return q.a.length}
    function at(q,i){return q.a[i]}
    function scan(q,s){
        let value=0;
        for(let i=0;i<size(q);i++){
            s.n++;
            const item=at(q,i);
            s.v=item;
            if(item!==undefined)value+=item;
        }
        return value;
    }
    function run(q,s){return scan(q,s)}
    const q={a:[1,2,3,4,5]};
    for(let i=0;i<455;i++)run(q,s);
    log.push(run(q,s),s.v,s.n);
    q.a=[7,8];q.a.length=11;
    log.push(run(q,s),s.v,s.n);
    q.a=[9,,10,5];
    log.push(run(q,s),s.n,s.v);
    q.a=[2,3,4];
    Object.defineProperty(q.a,"1",{get(){log.push("get",s.n,s.v);throw 42}});
    try{run(q,s)}catch(e){log.push(e,s.n,s.v)}
    print(log.join());
})();

(function () {
    let log=[],s={n:0};
    function size(a){return a.length}
    function at(b,i){return b[i]}
    function scan(a,b,s){
        let value=0;
        for(let i=0;i<size(a);i++){s.n++;value+=at(b,i)}
        return value;
    }
    function run(a,b,s){return scan(a,b,s)}
    const a=[1,2,3,4],b=[3,4,5,6];
    for(let i=0;i<423;i++)run(a,b,s);
    log.push(run(a,b,s),s.n,run(a,[7],s),s.n);
    print(log.join());
})();

(function () {
    let s={n:0,held:null},log=[];
    function Color(r,g,b){this.r=r||0;this.g=g||0;this.b=b||0}
    function build(s,x){
        ++s.n;
        const c=new Color(0,0,6);
        s.held=c;
        return c.r+c.g+c.b+x;
    }
    function run(s,x){return build(s,x)}
    for(let i=0;i<440;i++)run(s,1);
    const before=s.held;
    log.push(run(s,2),Object.is(s.held.r,0),s.held!==before,s.n,before.b);
    log.push(run(s,{valueOf(){log.push(s.held.b,s.n);return 5}}));
    Object.defineProperty(Color.prototype,"b",{set(v){log.push("set",v,s.n);throw v}});
    try{run(s,1)}catch(e){log.push(e,s.n,s.held.b)}
    print(log.join());
})();

(function () {
    const log=[],s={n:0,held:null};
    function Thing(x){this.x=x}
    function size(q){return q.a.length}
    function get(q,i){return q.a[i]}
    function scan(q,s){
        let total=0;
        for(let i=0;i<size(q);i++){
            ++s.n;
            const value=new Thing(get(q,i));
            value.index=i;
            s.held=value;
            total+=value.x;
        }
        return total;
    }
    function run(q,s){return scan(q,s)}
    const q={a:[1,2,3]};
    for(let i=0;i<427;i++)run(q,s);
    log.push(run(q,s),s.n,s.held.index,s.held.x);
    q.a=[];
    log.push(run(q,s),s.n);
    q.a=[8,4];
    Object.defineProperty(q.a,"1",{get(){log.push("get",s.n,s.held.x);throw 19}});
    try{run(q,s)}catch(e){log.push(e,s.n,s.held.index)}
    q.a=[5];
    Object.defineProperty(Thing.prototype,"index",{set(v){log.push("set",s.n,this.x);throw 20}});
    try{run(q,s)}catch(e){log.push(e,s.n,s.held.x)}
    print(log.join());
})();

(function () {
    let log=[],s={n:0,last:null};
    function Box(){this.init.apply(this,arguments)}
    Box.prototype.init=function(x){this.value=x};
    function Other(x){this.value=x+100}
    function fill(o,s,n){
        let total=0;
        for(let i=0;i<n;i++){
            ++s.n;
            let b=new o.C(i);
            s.last=b;
            total+=b.value;
        }
        return total;
    }
    function run(o,s,n){return fill(o,s,n)}
    const o={C:Box};
    for(let i=0;i<420;i++)run(o,s,3);
    log.push(run(o,s,2),s.n,s.last.value);
    o.C=Other;
    log.push(run(o,s,0),run(o,s,2),s.n,s.last.value);
    o.C=Box;
    Box.prototype.init=function(x){log.push("init",x,s.n);throw 23};
    try{run(o,s,1)}catch(e){log.push(e,s.n,s.last.value)}
    Object.defineProperty(o,"C",{get(){log.push("get",s.n);throw 72}});
    log.push(run(o,s,0));
    try{run(o,s,1)}catch(e){log.push(e,s.n)}
    print(log.join());
})();

(function () {
    const log=[],s={n:0,last:null};
    function Item(x){this.x=x}
    function Other(x){this.x=x+30}
    const table={inner:{Ctor:Item}};
    function build(s,o,f,n){
        let value=new table.inner.Ctor(1);
        const old=value.x;
        o.Ctor=f;
        for(let i=0;i<n;i++){
            ++s.n;
            value=new table.inner.Ctor(i);
            s.last=value;
        }
        return old+value.x;
    }
    function run(s,o,f,n){return build(s,o,f,n)}
    const obj={Ctor:Item};
    for(let i=0;i<426;i++)run(s,obj,Item,3);
    log.push(run(s,table.inner,Other,2),s.n,s.last.x);
    table.inner.Ctor=Item;
    let reads=0;
    Object.defineProperty(table.inner,"Ctor",{get(){
        if(++reads===2)throw 38;
        return Item;
    }});
    try{run(s,obj,Item,1)}catch(e){log.push(e,s.n,s.last.x,reads)}
    print(log.join());
})();

(function () {
    let log=[],s={n:0,v:0};
    function Node(x){this.x=x;this.next=null}
    Node.prototype.step=function(){return this.x};
    function walk(head,s,limit){
        let node=head;
        for(;node!=null;){
            const value=node.step();
            ++s.n;
            s.v+=value;
            if(s.n>=limit)break;
            node=node.next;
        }
        return s.v;
    }
    function run(p,s,n){return walk(p,s,n)}
    const a=new Node(1),b=new Node(2);
    a.next=b;b.next=a;
    for(let i=0;i<370;i++)run(a,s,s.n+48);
    log.push(run(a,s,s.n+5),s.n);
    let many=a;
    for(let i=1;i<=48;i++){
        const h=new Node(i);
        h.next=many;
        many=h;
    }
    log.push(run(many,s,s.n+78),s.n);
    b.next=null;
    log.push(run(a,s,s.n+50),s.n);
    const c=new Node(8);
    b.next=c;
    Object.setPrototypeOf(c,{get step(){log.push("get",s.n,s.v);throw 72}});
    try{run(a,s,s.n+5)}catch(e){log.push(e,s.n,s.v)}
    b.next=3;
    try{run(a,s,s.n+5)}catch(e){log.push(e.name,s.n,s.v)}
    Node.prototype.step=function(){return this.x+100};
    b.next=null;
    log.push(run(a,s,s.n+5),s.n);
    print(log.join());
})();

(function () {
    const log=[],s={n:0};
    function unusual(k){return {valueOf(){log.push(s.n,k);return k}}}
    function scan(s,n,a,b,c,d){
        let sum=0;
        for(let i=0;i<n;i++){
            s.n++;
            sum+=i===63?a:1;
            sum+=i===150?b:1;
            sum+=i===240?c:1;
            sum+=i===330?d:1;
        }
        return sum;
    }
    log.push(scan(s,410,unusual(2),unusual(3),unusual(4),unusual(5)),s.n);
    print(log.join());
})();

(function () {
    function collect(row,state) {
      ++state.calls;
      const keys=Object.keys(row);
      state.latest=keys;
      return keys.length;
    }
    const state={calls:0,latest:null}, row={alpha:3,beta:4}, log=[];
    let previous, count=0;
    for(let i=0;i<=600;++i) {
      count+=collect(i===600 ? {get alpha(){throw 1},beta:4} : row,state);
      if(state.latest===previous || state.latest[0]!=="alpha") throw Error("alias");
      previous=state.latest;
      previous[0]="mutated";
    }
    log.push(count,previous[0]);
    function inspect(row){log.push(collect(row,state),state.latest.join("|"))}
    inspect({b:1,22:1,3:1,a:2,[Symbol()]:3});
    inspect(Object.defineProperty({get k(){throw 1}},"hidden",{value:1}));
    inspect([1,,3]);
    try { collect(new Proxy(row,{ownKeys(){log.push("trap");throw "once"}}),state) } catch(e){log.push(e)}
    Object.keys=()=>["replaced"];
    inspect(row);
    log.push(state.calls);
    print(log.join());
})();

(function () {
    const log=[];
    function A(x){this.x=x}
    function B(x){this.x=x;this.extra=1}
    A.prototype.first=function(){return this.x};
    B.prototype.first=function(){return -this.x};
    A.prototype.read=function(){return this.first()+1};
    B.prototype.read=function(){return this.first()+3};
    function walk(arr,s){
      let sum=0;
      for(let i=0;i<arr.length;i++){
        s.n++;
        sum+=arr[i].read();
      }
      return sum;
    }
    function run(arr,s){return walk(arr,s)}
    const arr=[],s={n:0};
    for(let i=0;i<50;i++)arr.push(i%4===0?new B(i):new A(i));
    for(let i=0;i<400;i++)run(arr,s);
    log.push(run(arr,s),s.n);
    A.prototype.first=function(){return this.x+10};
    log.push(run(arr,s),s.n);
    arr[29]=Object.create({get read(){log.push("get",s.n);throw 11}});
    try{run(arr,s)}catch(e){log.push(e,s.n)}
    print(log.join());
})();

(function () {
    "use strict";
    const keys=Array.from({length:4},(_,i)=>"k"+i),log=[],s={n:0};
    function set(o,key,value) {o[key]=value}
    function read(o,key){return o[key]}
    function run(o,key,value,s) {
        ++s.n;
        set(o,key,value);
        return read(o,key);
    }
    const d=Object.defineProperty(Object.create(null),"tag",{value:true});
    for(const k of keys)d[k]=0;
    for(let i=0;i<=640;++i)if(run(d,i===640?{toString(){log.push("late",s.n);return keys[0]}}:keys[i&3],i,s)!==i)throw i;
    log.push(d.k3,s.n);
    const k=keys[2];
    for(let i=0;i<160;++i)d["long"+i]=i;
    log.push(run(d,k,710,s),d.k2);
    Object.defineProperty(d,k,{set(v){log.push("set",v,s.n)},get(){log.push("get",s.n);return 22}});
    log.push(run(d,k,803,s));
    Object.defineProperty(d,k,{writable:false,value:9});
    try{run(d,k,804,s)}catch(e){log.push(e.name,s.n,d.k2)}
    const prop={toString(){log.push("key",s.n);return keys[0]}};
    log.push(run(d,prop,12,s),s.n);
    print(log.join());
})();

(function () {
    const log=[],keys=Array.from({length:2},(_,i)=>"a"+i);
    function write(o,k,v){o[k]=v;return o[k]}
    function mutate(row,t,k,v,ok) {
        const before=row.a0;
        const prev=row[k];
        if(ok)write(t,k,v);
        return before*10000+prev*100+row.a0+row[k];
    }
    const row={a0:1,a1:2},other={a0:3,a1:4};
    let checksum=0;
    for(let i=0;i<700;i++){
      checksum+=mutate(row,i&2?row:other,keys[i&1],i%71,i%5!==0);
    }
    log.push(checksum,row.a0,row.a1,other.a0,other.a1);
    let calls=0;
    const proto={set a0(v){++calls},get a0(){return 17}};
    let alt=Object.create(proto);
    log.push(mutate(row,alt,keys[0],16,true),calls);
    let x=17;
    Object.defineProperty(row,keys[0],{get(){log.push("get");return x},set(v){log.push("set");x=v}});
    log.push(mutate(row,row,keys[0],33,true),x);
    print(log.join());
})();

(function () {
    function bit(s){s.visits=Math.max(0,s.visits+1);return (s.x&4)!==0}
    function both(s){let b=bit(s);if((s.y&8)===0)return b?1:2;return b?3:4}
    function repeat(s,n){let t=0;for(let i=0;i<n;i++)t+=both(s);return t}
    let s={visits:0,x:5.1,y:2.1},events=[repeat(s,400)];
    for(let n of [3.9,4,7.99,8,12,-12,-8,-1,NaN,Infinity,2**44+8,2**63+2048]){
      s.x=n;s.y=n;events.push(repeat(s,1))
    }
    let v={valueOf(){events.push(s.visits);return 12}};
    s.x=v;s.y=v;events.push(repeat(s,1),s.visits);
    try{s.y=Symbol();repeat(s,1)}catch(e){events.push(e.name,s.visits)}
    print(events.join());
})();

(function () {
    function examine(s,x){s.n=Math.max(0,s.n+1);if(x==null)return -1;return x.value}
    function dispatch(s,x){if(x==null)return examine(s,x)-1;return examine(s,x)+2}
    function batch(s,x,n){let t=0;for(let i=0;i<n;i++)t+=dispatch(s,x);return t}
    let s={n:0},x={value:3},events=[];
    events.push(batch(s,x,420),batch(s,null,2),batch(s,undefined,3),s.n);
    Object.defineProperty(x,"value",{get(){events.push(s.n);return -1}});
    events.push(batch(s,x,3),s.n);
    print(events.join());
})();

(function () {
    function Node(x){this.x=x;this.next=null;this.peer=null}
    Node.prototype.read=function(){return this.x};
    Node.prototype.extra=function(){return this.x+2};
    function walk(p,s,n){
      let sum=0;
      while(p!=null){
        sum+=p.read();s.hits++;let q=p.peer;
        sum+=q.extra();if(s.hits>=n)break;
        p=p.next
      }
      return sum
    }
    function run(p,s,n){return walk(p,s,n)}
    let a=new Node(1),b=new Node(2),s={hits:0},log=[];
    a.next=b;b.next=a;a.peer=a;b.peer=a;
    for(let i=0;i<400;i++)run(a,s,s.hits+48);
    log.push(run(a,s,s.hits+5),s.hits);
    b.peer=b;log.push(run(a,s,s.hits+2),s.hits);
    let c=new Node(9);
    Object.setPrototypeOf(c,{get extra(){log.push("get",s.hits);throw 91}});
    b.peer=c;try{run(a,s,s.hits+4)}catch(e){log.push(e)}
    b.peer=null;try{run(a,s,s.hits+4)}catch(e){log.push(e.name,s.hits)}
    print(log.join());
})();

(function () {
    globalThis.inlineValue=1;
    function advance(s,x){s.n=Math.max(0,s.n+1);inlineValue+=x;return inlineValue}
    function outer(s,x){let a=advance(s,x);return a+s.tail+inlineValue}
    function run(s,n){let t=0;for(let i=0;i<n;i++)t+=outer(s,1);return t}
    let s={n:0,tail:2},log=[run(s,400),s.n,inlineValue];
    Object.defineProperty(s,"tail",{get(){log.push(inlineValue,s.n);return 10}});
    log.push(run(s,2),s.n,inlineValue);
    Object.defineProperty(globalThis,"inlineValue",{get(){return 9},set(v){log.push("set",s.n,v)}});
    log.push(run(s,1),s.n,inlineValue);
    delete globalThis.inlineValue;
    print(log.join());
})();

(function () {
    globalThis.inlineDelta=0;
    function put(s,v){s.n=Math.max(0,s.n+1);inlineDelta+=v;return inlineDelta}
    function top(s,n){let t=0;for(let i=0;i<n;i++){let a=put(s,1);t+=a+inlineDelta}return t}
    function invoke(s,n){return top(s,n)}
    let s={n:0},events=[invoke(s,500),s.n,inlineDelta];
    Object.defineProperty(globalThis,"inlineDelta",{writable:false});
    events.push(invoke(s,4),s.n,inlineDelta);
    delete globalThis.inlineDelta;
    print(events.join());
})();

(function () {
    globalThis.inlineSum=2;
    function step(s){s.n=Math.max(0,s.n+1);inlineSum+=2;return inlineSum}
    function sum(s,n){let t=0;for(let i=0;i<n;i++){
      let old=inlineSum;if(i&1)step(s);
      t+=old+inlineSum
    }return t}
    function run(s,n){return sum(s,n)}
    let s={n:0},log=[];
    for(let i=0;i<370;i++)run(s,8);
    log.push(run(s,5),s.n,inlineSum);
    Object.defineProperty(globalThis,"inlineSum",{get(){log.push("r",s.n);return 5},set(x){log.push("w",x);throw "stop"}});
    try{run(s,3)}catch(e){log.push(e,s.n)}
    delete globalThis.inlineSum;
    print(log.join());
})();

(function () {
    function measure(s){s.count=Math.max(0,s.count+1);return s.value}
    function choose(s,n){if(s.active)return s.hook(n);if(n===1)return measure(s);return 7}
    function batch(s,n){let sum=0;for(let i=0;i<n;i++)sum+=choose(s,i&3);return sum}
    let events=[],s={active:false,count:0,value:4,hook(n){events.push(n,this.count);return n}};
    events.push(batch(s,600),s.count);
    s.active=true;events.push(batch(s,3),s.count);
    s.active=false;Object.defineProperty(s,"value",{get(){events.push(s.count);return 10}});
    events.push(batch(s,4),s.count);
    print(events.join());
})();

(function () {
    function Left(value,link){this.value=value;this.link=link}
    function Right(value,link){this.extra=2;this.value=value;this.link=link}
    Left.prototype.minus=function(){return this.value-1};
    Left.prototype.read=function(){return this.minus()};
    Right.prototype.read=function(){return this.value+this.extra};
    function sum(node){let s=0;while(node!=null){s+=node.read();node=node.link}return s}
    function run(node){return sum(node)}
    let x=new Left(8,null),y=new Right(3,x),total=0;
    for(let i=0;i<480;i++)total+=run(i%3===0?null:i%3===1?y:x);
    let log=[total,run(y),run(null)];
    Object.defineProperty(Left.prototype,"minus",{get(){log.push(this.value);return function(){return 17}}});
    log.push(run(null),run(y),run(x));
    print(log.join());
})();

(function () {
    let log=[];
    function Left(){this.x=5}
    function Right(){this.y=9}
    Left.prototype.read=function(s){s.hits++;return this.x};
    Right.prototype.read=function(s){s.hits+=2;return this.y};
    Object.defineProperty(Left.prototype,"y",{get(){log.push(this.x,stats.hits);return 30}});
    function read(obj,s){return obj.read(s)}
    function narrow(obj,s){return obj.x+read(obj,s)}
    function run(obj,s){return narrow(obj,s)}
    let a=new Left(),b=new Right(),stats={hits:0},total=0;
    for(let i=0;i<16;i++){read(a,stats);read(b,stats)}
    for(let i=0;i<641;i++){
        if(i===640){log.push(total,stats.hits);Left.prototype.read=Right.prototype.read}
        total+=run(a,stats);
    }
    log.push(total,stats.hits);
    print(log.join());
})();

(function () {
    function inc(s,x){s.a++;s.b++;s.c++;s.d++;s.e++;s.f++;s.g++;s.h++;s.i++;s.n++;return x+2}
    function dec(s,x){s.a++;s.b++;s.c++;s.d++;s.e++;s.f++;s.g++;s.h++;s.i++;s.n++;return x-1}
    function apply(s,a,b,c,d,e,f,g,h){
        let y=a(s,0);y=b(s,y);y=c(s,y);y=d(s,y);
        y=e(s,y);y=f(s,y);y=g(s,y);return h(s,y);
    }
    function repeat(s,a,b,c,d,e,f,g,h,n){
        let y=apply(s,a,b,c,d,e,f,g,b);
        while(n-->0)y+=apply(s,a,b,c,d,e,f,g,h);
        return y;
    }
    function drive(s,a,b,c,d,e,f,g,h,n){return repeat(s,a,b,c,d,e,f,g,h,n)}
    let s={a:0,b:0,c:0,d:0,e:0,f:0,g:0,h:0,i:0,n:0},total=0,log=[];
    for(let i=0;i<16;i++){
        repeat(s,inc,dec,inc,dec,inc,dec,inc,dec,1);
        repeat(s,dec,inc,dec,inc,dec,inc,dec,inc,1);
    }
    function late(s,x){log.push(x,s.n);s.a++;s.b++;s.c++;s.d++;s.e++;s.f++;s.g++;s.h++;s.i++;s.n++;return x+20}
    for(let i=0;i<400;i++)total+=drive(s,inc,dec,inc,dec,inc,dec,inc,i===398?late:dec,i%3);
    log.push(total,s.a,s.n);
    print(log.join());
})();

(function () {
    function Cell(k) {
        this.k=k; this.a=1; this.b=2; this.c=3; this.d=4; this.next=null;
    }
    Cell.prototype.read=function(){return this.k+this.a+this.b+this.c+this.d};
    function walk(p,stop) {
        let total=0;
        while(p!=null) {
            total+=p.read();
            if(total>=stop) break;
            p=p.next;
        }
        return total;
    }
    function run(p,n){return walk(p,n)}
    const a=new Cell(1), b=new Cell(3);
    a.next=b; b.next=a;
    for(let i=0;i<500;i++) run(a,3000);
    const log=[run(b,40),run(a,40),run(null,3)];
    b.k=8;
    log.push(run(a,40));
    let calls=0;
    Object.defineProperty(b,"k",{get(){calls++;return 4}});
    log.push(run(a,40),calls);
    b.next=null;
    log.push(run(b,80),calls);
    print(log.join());
})();

(function () {
    function len(b){return b.a.length}
    function get(b,i){return b.a[i]}
    function scan(b,s) {
        let sum=0,i=-1;
        while(++i<len(b)){
            s.n++;
            sum+=get(b,i);
        }
        return sum;
    }
    function run(b,s){return scan(b,s)}
    const b={a:[3,7,9,4]},log=[],s={n:0};
    for(let i=0;i<400;i++)run(b,s);
    log.push(run(b,s),s.n);
    Object.defineProperty(b.a,2,{get(){log.push("get",s.n);return 30}});
    log.push(run(b,s),s.n);
    b.a=[];
    log.push(run(b,s),s.n);
    print(log.join());
})();

(function () {
    function get(b,i){return b.a[i]}
    function scan(b,s) {
        let sum=0,i=-2;
        while(4>(i=2+i)){
            s.n++;
            sum+=get(b,i);
        }
        return sum;
    }
    function run(b,s){return scan(b,s)}
    const b={a:[3,7,9,4]},log=[],s={n:0};
    for(let i=0;i<400;i++)run(b,s);
    log.push(run(b,s),s.n);
    Object.defineProperty(b.a,2,{get(){log.push("get",s.n);return 30}});
    log.push(run(b,s),s.n);
    b.a=[];
    log.push(run(b,s),s.n);
    print(log.join());
})();

(function () {
    function len(b){return b.a.length}
    function get(b,i){return b.a[i]}
    function scan(b,s) {
        let sum=0,i=-2;
        while(++i<len(b)){
            if(!s.skip || i>=0){
                s.n++;
                sum+=get(b,i);
            }
        }
        return sum;
    }
    function run(b,s){return scan(b,s)}
    const b={a:[3,7,9,4]},log=[],s={n:0,skip:true};
    for(let i=0;i<400;i++)run(b,s);
    log.push(run(b,s),s.n);
    s.skip=false;
    Object.defineProperty(b.a,"-1",{get(){log.push("get",s.n);return 30}});
    log.push(run(b,s),s.n);
    b.a=[];
    log.push(run(b,s),s.n);
    print(log.join());
})();

(function () {
    function len(b){return b.a.length}
    function get(b,i){return b.a[i]}
    function scan(b,s) {
        let sum=0,i=-1;
        while(true){
            if(++i>=len(b))break;
            s.n++;
            sum+=get(b,i);
        }
        return sum;
    }
    function run(b,s){return scan(b,s)}
    const b={a:[3,7,9,4]},log=[],s={n:0};
    for(let i=0;i<400;i++)run(b,s);
    log.push(run(b,s),s.n);
    Object.defineProperty(b.a,2,{get(){log.push("get",s.n);return 30}});
    log.push(run(b,s),s.n);
    b.a=[];
    log.push(run(b,s),s.n);
    print(log.join());
})();

(function () {
    function len(b){return b.a.length}
    function get(b,i){return b.a[i]}
    function scan(b,s) {
        let sum=0,i=-1;
        while(true){
            if(++i>=len(b) && i!==s.extra)break;
            s.n++;
            sum+=get(b,i);
        }
        return sum;
    }
    function run(b,s){return scan(b,s)}
    const b={a:[3,7,9,4]},log=[],s={n:0,extra:-1};
    for(let i=0;i<400;i++)run(b,s);
    log.push(run(b,s),s.n);
    s.extra=4;
    log.push(run(b,s),s.n);
    Object.setPrototypeOf(b.a,{get 4(){log.push("get",s.n);return 30}});
    log.push(run(b,s),s.n);
    b.a=[];
    log.push(run(b,s),s.n);
    print(log.join());
})();

(function () {
    function len(b){return b.a.length}
    function get(b,i){return b.a[i]}
    function scan(b,s) {
        let sum=0,i=0,n=len(b);
        while(i<n){
            s.n++;
            sum+=get(b,i++);
        }
        return sum;
    }
    function run(b,s){return scan(b,s)}
    const b={a:[3,7,9,4]},log=[],s={n:0};
    for(let i=0;i<400;i++)run(b,s);
    log.push(run(b,s),s.n);
    Object.defineProperty(b.a,2,{get(){log.push("get",s.n);return 30}});
    log.push(run(b,s),s.n);
    b.a=[1,2];b.a.length=8;
    log.push(run(b,s),s.n);
    b.a=[];
    log.push(run(b,s),s.n);
    print(log.join());
})();

(function () {
    function len(b){return b.a.length}
    function get(b,i){return b.a[i]}
    function shrink(t){return t.pop()}
    function scan(b,s) {
        let sum=0,i=0,n=len(b);
        shrink(s.alias);
        while(i<n){
            s.n++;
            sum+=get(b,i++);
        }
        return sum;
    }
    function run(b,s){return scan(b,s)}
    const b={a:[3,7,9,4]},log=[],s={n:0,alias:[0,1,2,3]};
    for(let i=0;i<400;i++){run(b,s);s.alias.push(i)}
    s.alias=b.a;
    log.push(run(b,s),s.n,b.a.length);
    s.alias=[];
    Object.defineProperty(b.a,2,{get(){log.push("get",s.n);return 30}});
    log.push(run(b,s),s.n);
    b.a=[1,2];b.a.length=8;
    log.push(run(b,s),s.n);
    b.a=[];
    log.push(run(b,s),s.n);
    print(log.join());
})();

(function () {
    function len(b){return b.other.length}
    function get(b,i){return b.a[i]}
    function scan(b,s) {
        let sum=0,i=0,n=len(b);
        while(i<n){
            s.n++;
            sum+=get(b,i++);
        }
        return sum;
    }
    function run(b,s){return scan(b,s)}
    const b={a:[3,7,9,4],other:[5,6,7,8]},log=[],s={n:0};
    for(let i=0;i<400;i++)run(b,s);
    log.push(run(b,s),s.n);
    Object.defineProperty(b.a,2,{get(){log.push("get",s.n);return 30}});
    log.push(run(b,s),s.n);
    b.a=[1,2];b.a.length=8;
    log.push(run(b,s),s.n);
    b.a=[];
    log.push(run(b,s),s.n);
    print(log.join());
})();

(function () {
    function len(b){return b.a.length}
    function get(b,i){return b.a[i]}
    function scan(b,s) {
        let sum=0,i=len(b);
        while(i--){
            s.n++;
            sum+=get(b,i);
        }
        return sum;
    }
    function run(b,s){return scan(b,s)}
    const b={a:[3,7,9,4]},log=[],s={n:0};
    for(let i=0;i<400;i++)run(b,s);
    log.push(run(b,s),s.n);
    Object.defineProperty(b.a,2,{get(){log.push("get",s.n);return 30}});
    log.push(run(b,s),s.n);
    b.a=[];
    log.push(run(b,s),s.n);
    print(log.join());
})();

(function () {
    function len(b){return b.a.length}
    function get(b,i){return b.a[i]}
    function scan(b,s) {
        let sum=0,i=len(b);
        while((i-=2)>=0){
            s.n++;
            sum+=get(b,i);
        }
        return sum;
    }
    function run(b,s){return scan(b,s)}
    const b={a:[3,7,9,4]},log=[],s={n:0};
    for(let i=0;i<400;i++)run(b,s);
    log.push(run(b,s),s.n);
    Object.defineProperty(b.a,2,{get(){log.push("get",s.n);return 30}});
    log.push(run(b,s),s.n);
    b.a=[1,2,3,4,5];
    log.push(run(b,s),s.n);
    b.a=[];
    log.push(run(b,s),s.n);
    print(log.join());
})();

(function () {
    function len(b){return b.a.length}
    function get(b,i){return b.a[i]}
    function scan(b,s) {
        let sum=0,i=len(b);
        while(i-->=0){
            if(!s.skip||i>=0){s.n++;sum+=get(b,i)}
        }
        return sum;
    }
    function run(b,s){return scan(b,s)}
    const b={a:[3,7,9,4]},log=[],s={n:0,skip:true};
    for(let i=0;i<400;i++)run(b,s);
    log.push(run(b,s),s.n);
    s.skip=false;
    Object.defineProperty(b.a,"-1",{get(){log.push("get",s.n);return 30}});
    log.push(run(b,s),s.n);
    b.a=[];
    log.push(run(b,s),s.n);
    print(log.join());
})();

(function () {
    function len(b){return b.a.length}
    function get(b,i){return b.a[i]}
    function scan(b,s) {
        let sum=0,i=len(b)-1;
        while(i-- && s.n<2000){
            s.n++;
            sum+=get(b,i);
        }
        return sum;
    }
    function run(b,s){return scan(b,s)}
    const b={a:[3,7,9,4]},log=[],s={n:0};
    for(let i=0;i<400;i++)run(b,s);
    log.push(run(b,s),s.n);
    Object.defineProperty(b.a,2,{get(){log.push("get",s.n);return 30}});
    log.push(run(b,s),s.n);
    b.a=[];s.n=1999;
    Object.defineProperty(b.a,"-2",{get(){log.push("last",s.n);return 49}});
    log.push(run(b,s),s.n);
    print(log.join());
})();

(function () {
    function skip(o){return (o.state&4)!==0 || o.state===2}
    function step(o,s){
        s.n=Math.max(0,s.n+1);
        if(skip(o))return 5;
        if(o.state===3)return 7;
        return 9;
    }
    function run(o,s){return step(o,s)}
    const o={state:2},s={n:0},log=[];
    for(let i=0;i<500;i++){
        o.state=i&7;
        run(o,s);
    }
    for(const x of [2,4,3,2.0000000000000004,-8,-4,8,12,16,0,-0,NaN,Infinity,2**32+2]){
        o.state=x;
        log.push(run(o,s));
    }
    o.state={valueOf(){log.push("coerce",s.n);return 4}};
    log.push(run(o,s),s.n);
    print(log.join());
})();

(function () {
    function mix(t,o,s) {
        s.n=Math.max(0,s.n+1);
        let x,y,z;
        if(t===0){
            const k=o.a;
            x=3; y=k; z=k;
        }else if(t===1) {
            const k=o.b, l=o.d;
            x=k; y=l; z=5;
        }else{
            const k=o.c;
            x=k; y=9; z=o.d;
        }
        s.last=z;
        return (x*100+y)*100+z;
    }
    function run(t,o,s){return mix(t,o,s)}
    const o={a:11,b:22,c:33,d:44},s={n:0,last:0},log=[];
    for(let i=0;i<510;i++)run(i%3,o,s);
    for(let t=0;t<3;t++)log.push(run(t,o,s),s.last);
    Object.defineProperty(o,"d",{get(){log.push("get",s.n,s.last);return 71}});
    log.push(run(1,o,s),s.last,run(2,o,s),s.last,s.n);
    print(log.join());
})();

(function () {
    function choose(t,o,s){
        s.n=Math.max(s.n+1,1);
        if(t===1)return o.a;
        for(let i=0;i<t;i++)s.m++;
        if(t===2)return o.b;
        if(t===3)return o.c;
        if(t===4)return o.d;
        return o.e;
    }
    function run(t,o,s){return choose(t,o,s)}
    const o={a:11,b:22,c:33,d:44,e:55},s={n:0,m:0},log=[];
    for(let i=0;i<500;i++)run(i%5,o,s);
    for(let t=0;t<5;t++)log.push(run(t,o,s));
    Object.defineProperty(o,"d",{get(){log.push("get",s.n,s.m);return 71}});
    log.push(run(4,o,s),s.n);
    print(log.join());
})();

(function () {
    function accumulate(row,weights,extra,stats) {
        let total=0;
        for(let i=0;i<weights.length;i++){
            stats.n++;
            total+=row.x*weights[i];
            if(extra)total+=row.y;
            total+=row.z;
        }
        return total;
    }
    function run(row,w,extra,s){return accumulate(row,w,extra,s)}
    const s={n:0},a={x:2,y:7,z:4},b={x:3,q:8,z:5},w=[2,5,7],log=[];
    for(let k=0;k<520;k++)run(k%2?a:b,w,k%2===1,s);
    log.push(run(a,w,true,s),run(b,w,true,s),s.n);
    Object.defineProperty(a,"y",{get(){log.push(s.n);return 1}});
    log.push(run(a,w,true,s),s.n);
    print(log.join());
})();

(function () {
    function both(row,labels,s) {
        let sum=0;
        for(let i=0;i<labels.length;i++){
            s.n++;
            if(labels[i]) sum+=row.t.a*3+row.t.b;
            else sum+=row.t.a*2-row.t.b;
        }
        return sum;
    }
    function run(row,w,s){return both(row,w,s)}
    const a={t:{a:2,b:3}},s={n:0},w=[true,false,true],log=[];
    for(let k=0;k<520;k++)run(a,w,s);
    log.push(run(a,w,s),s.n);
    a.t.a={valueOf(){log.push(s.n);return 7}};
    log.push(run(a,w,s),run(a,[],s),s.n);
    print(log.join());
})();

(function () {
    function consume(o,n) { for(let i=0;i<n;i++)o.total++; return o.s }
    function match(o,n,a,b) {
        const v=consume(o,n);
        a.test(v);
        return b.test(v);
    }
    function run(o,n,a,b){return match(o,n,a,b)}
    const o={s:"abab",total:0},log=[],a=/^(?:a|ab|b)+$/,b=/^(ab)+$/;
    let x;
    for(let k=0;k<460;k++)x=run(o,2,a,b);
    log.push(x,o.total);
    b.exec=function(name){log.push(name,o.total);return null};
    log.push(run(o,3,a,b),o.total);
    print(log.join());
})();

(function () {
    function add(o,n) { for(let i=0;i<n;i++)o.total++; return o.s }
    function repeat(o,n,a) {
        let hits=0;
        for(let i=0;i<n;i++){
            const text=add(o,2);
            if(a.test(text))hits++;
        }
        return hits;
    }
    function run(o,n,a){return repeat(o,n,a)}
    const o={s:"abab",total:0},log=[],a=/^(ab)+$/;
    let x;
    for(let k=0;k<460;k++)x=run(o,3,a);
    log.push(x,o.total);
    a.exec=function(name){log.push(name,o.total);return null};
    log.push(run(o,2,a),o.total);
    print(log.join());
})();

(function () {
    function f(x) {
        "use strict";
        if (x<0) throw this.n;
        return this.n+x;
    }
    function make() {
        "use strict";
        return (o,x) => {
            if (x===0) return this.n+1;
            let n=0;
            for(let j=0;j<x;j++) n++;
            for(let j=0;j<2;j++) n+=j;
            return o.call(x+n-1);
        }
    }
    const a=make.call({n:76}),b=make.call({n:99});
    const obj={n:44,call:f},log=[];
    function run(fn,o,x){return fn(o,x)}
    for(let k=0;k<600;k++)run(k%2?a:b,obj,k%11);
    log.push(run(b,obj,0),run(a,obj,3));
    try{run(a,obj,-5)}catch(e){log.push(e)}
    log.push(run((o,x)=>o.n*x,obj,2));
    print(log.join());
})();

(function () {
    function tally(a,b,c,d,e,f,g) {
        "use strict";
        return arguments.length+":"+(a|0)+":"+(g|0);
    }
    function chain(n,x) {
        "use strict";
        if (n===0) return tally(x,1,2,3,4,5,6);
        if(n%5===0) return chain(n-1,x+1,2,3,4,5,6,7,8);
        if(n%5===1) return chain(n-1,x+2,2,3);
        if(n%5===2) return chain(n-1,x+3);
        if(n%5===3) return chain(n-1,x+4,1);
        return chain(n-1,x+5,1,2,3,4);
    }
    function top(n) {return chain(n,7)}
    const log=[];
    for(let i=0;i<144;i++)top(i%7);
    log.push(top(0),top(49),top(150));
    function step(obj, other) {
        "use strict";
        return end(...[other,obj]);
    }
    function end(left, right) { return left.n*10+right.n; }
    function dive(n) {
        if (n===0) return step({n:7},{n:9});
        return 1+dive(n-1);
    }
    log.push(dive(201));
    print(log.join());
})();

(function () {
    function final(x,s) {
        "use strict";
        if(x<0)throw s.n;
        return [x,s.n,arguments.length,this===undefined].join(":");
    }
    function relay(fn,x,s) {
        "use strict";
        s.n=Math.max(0,s.n+1);
        return fn(x+2,s);
    }
    function top(fn,x,s){return relay(fn,x,s)}
    const s={n:0},log=[];
    for(let j=0;j<550;j++)top(final,j,s);
    log.push(top(final,6,s));
    const proxy=new Proxy(final,{apply(t,r,x){log.push(r===undefined,x[0],s.n);return 100}});
    log.push(top(proxy,9,s),s.n);
    try{top(final,-7,s)}catch(e){log.push("caught",e)}
    try{top(null,4,s)}catch(e){log.push(e.name)}
    log.push(top((a,o)=>o.n+a,8,s),s.n);
    print(log.join());
})();

(function () {
    function stop(n,state){if(n<0)throw state.k;return arguments.length+n}
    function route(n,state){"use strict";state.k=Math.max(state.k+1,1);return stop(n,state)}
    function guarded(n,state){try{return route(n,state)+1}catch(e){return "caught"+e}}
    const state={k:0},log=[];
    for(let i=0;i<361;i++)guarded(i,state);
    log.push(guarded(-1,state),guarded(17,state),state.k);
    print(log.join());
})();

(function () {
    function leaf(x,obj,s){ s.m=Math.max(0,s.m+1); return obj.k+x; }
    function wrap(slot,x,obj,s) { "use strict"; s.n=Math.max(0,s.n+1); return slot.call(x+1,obj,s); }
    function run(slot,x,obj,s){return wrap(slot,x,obj,s)+1}
    const slot={call:leaf},good={k:4},s={n:0,m:0},log=[];
    function batch(n,target){let v;for(let i=0;i<n;i++)v=run(slot,i,target,s);return v}
    log.push(batch(520,good),s.n,s.m);
    let seen=0;
    const bad={get k(){seen++;return s.n}};
    log.push(batch(250,bad),seen,s.n,s.m);
    log.push(batch(100,good),seen,s.n,s.m);
    print(log.join());
})();

(function () {
    function step(s, o, x) {
        let sum = x;
        for (let i = 0; i < 3; i++) sum += x + i;
        s.n += 1;
        const a = {
            v0: sum+0, v1: x, v2: x, v3: x, v4: x, v5: x, v6: x, v7: x,
            v8: x, v9: x, v10: x, v11: x, v12: x, v13: x, v14: x, v15: x,
            v16: x, v17: x, v18: x, v19: x, v20: x, v21: x, v22: x, v23: x,
            v24: x, v25: x, v26: x, v27: x, v28: x, v29: x, v30: x, v31: x,
            v32: x, v33: x, v34: x, v35: x, v36: x, v37: x, v38: x, v39: sum+39,
            v40: x, v41: x, v42: x, v43: x, v44: x, v45: x, v46: x, v47: x,
            v48: x, v49: x, v50: x, v51: x, v52: x, v53: x, v54: x, v55: x,
            v56: x, v57: x, v58: x, v59: x, v60: x, v61: x, v62: x, v63: sum+63,
            v64: sum+64, v65: x, v66: x, v67: x, v68: x, v69: x, v70: x, v71: x,
            v72: x, v73: x, v74: x, v75: x, v76: x, v77: x, v78: x, v79: x,
            v80: x, v81: x, v82: x, v83: x, v84: x, v85: x, v86: x, v87: x,
            v88: x, v89: x, v90: x, v91: x, v92: x, v93: x, v94: x, v95: x,
            v96: x, v97: x, v98: x, v99: x, v100: x, v101: x, v102: x, v103: x,
            v104: x, v105: x, v106: x, v107: x, v108: x, v109: x, v110: x, v111: x,
            v112: x, v113: x, v114: x, v115: x, v116: x, v117: x, v118: x, v119: x,
            v120: x, v121: x, v122: x, v123: x, v124: x, v125: sum+125, v126: sum+126, v127: o.y,
        };
        return a.v0 + a.v63 + a.v64 + a.v125 + a.v126 + a.v127;
    }
    function wrap(s, o, x) { return 10 + step(s, o, x); }
    function top(s, o, x) { return 1 + wrap(s, o, x); }
    const s = {n:0}, o = {y:4}, log = [];
    for (let i = 0; i < 401; i++) top(s, o, i % 10);
    log.push(top(s, o, 7), s.n);
    Object.defineProperty(o, "y", { get() {
        log.push(s.n);
        if (s.n === 404) throw s.n;
        return 9;
    } });
    log.push(top(s, o, 8), s.n);
    try { top(s, o, 9); } catch(e) { log.push("throw", e); }
    log.push(s.n);
    print(log.join());
})();

(function () {
    function visit(o, s) {
        let total = 0;
        s.n++;
        for (let k in o) {
            s.count += 1;
            total += 2;
            o.tag = total;
        }
        return total;
    }
    function run(o, s) { return visit(o, s) + 1; }
    const s = {n:0, count:0}, log = [];
    for(let i=0;i<600;i++) run({a:1,b:2,tag:1},s);
    log.push(run({a:1,b:2,tag:1},s),s.n,s.count);
    const a={a:1,b:2,c:3};
    log.push(run(a,s),s.n,s.count,Object.keys(a),a.tag);
    const b={z:8};
    log.push(run(b,s),s.n,s.count,Object.keys(b),b.tag);
    print(log.join());
})();

(function () {
    function walk(o, s) {
        let n = 0;
        s.calls++;
        for (let k in o) {
            s.hits++;
            n += k.length;
        }
        return n;
    }
    function run(o, s) { return walk(o, s) + 10; }
    const s={calls:0,hits:0},o={abba:2,cc:4,xyz:7},log=[];
    for(let i=0;i<600;i++) run(o,s);
    log.push(run(o,s),s.calls,s.hits);
    Object.defineProperty(Object.prototype,"visible",{configurable:true,enumerable:true,value:9});
    try {
        log.push(run(o,s),s.calls,s.hits);
        Object.defineProperty(Object.prototype,"visible",{enumerable:false});
        log.push(run(o,s),s.calls,s.hits);
        log.push(run(Object.create(null),s),s.calls,s.hits);
    } finally { delete Object.prototype.visible; }
    print(log.join());
})();

(function () {
    function scan(o, s) {
        let n = 0;
        s.opens += 1;
        for (let key in o) {
            s.reads += 1;
            n += o[key];
        }
        return n;
    }
    function run(o, s) { return 10 + scan(o, s); }
    const o = {a:1, b:2, c:3}, s = {opens:0, reads:0}, log = [];
    for (let i = 0; i < 600; i++) run(o, s);
    log.push(run(o, s), s.opens, s.reads);
    Object.defineProperty(o, "b", {enumerable:true, get() {
        log.push("get", s.reads);
        delete o.c;
        return 5;
    }});
    log.push(run(o, s), s.opens, s.reads);
    const p = new Proxy({q:7}, {
        ownKeys(t) { log.push("own", s.opens); return ["q"]; },
        get(t, k) { log.push("throw", s.reads); throw 17; }
    });
    try { run(p, s); } catch(e) { log.push(e, s.opens, s.reads); }
    log.push(run({8:2, 10:3, x:4}, s), s.reads);
    print(log.join());
})();

(function () {
    function scan(obj, other, s) {
        let n = 0;
        for (let k in obj) {
            s.steps++;
            n += obj[k] + other[k] + obj[k];
        }
        return n;
    }
    function run(obj, other, s) { return 1 + scan(obj, other, s); }
    const s = {steps:0}, log = [];
    const a = {a:2,b:3,c:4,d:5,e:6}, b = {a:5,b:4,c:3,d:2,e:1};
    for (let i = 0; i < 600; i++) run(a,b,s);
    log.push(run(a,b,s),s.steps);
    log.push(run(b,a,s),s.steps);
    log.push(run(b,b,s),s.steps);
    const c = {e:6,d:7,c:8,b:9,a:10};
    log.push(run(c,b,s),run(b,c,s),s.steps);
    Object.defineProperty(b,"c",{get() {
        log.push("read", s.steps);
        a.c = 42;
        delete a.d;
        return 9;
    }});
    log.push(run(a,b,s),s.steps);
    print(log.join());
})();

(function () {
    function visit(obj, s) {
        let sum = 0;
        for (let k in obj) {
            s.steps++;
            obj.tag = s.steps;
            sum += obj[k];
        }
        return sum;
    }
    function run(obj, s) { return visit(obj, s) + 10; }
    const s = {steps:0}, log = [];
    for (let i = 0; i < 600; i++) run({a:1,b:2,tag:3},s);
    const a = {a:1,b:2,tag:3}, b = {a:4,b:5,c:6,d:7};
    log.push(run(a,s),a.tag,s.steps);
    log.push(run(b,s),b.tag,s.steps);
    print(log.join());
})();

(function () {
    function One(x){this.x=x}
    function Two(x,y){this.x=x;this.y=y}
    function Three(x,y,z){this.x=x;this.y=y;this.z=z}
    function Four(x,y,z,q){this.x=x;this.y=y;this.z=z;this.q=q}
    function Five(x,y,z,q,w){this.x=x;this.y=y;this.z=z;this.q=q;this.w=w}
    function build(s) {
        s.a=new One(-0);
        s.b=new Two(2.5,3);
        s.c=new Three(3.75,4,5);
        s.d=new Four(4.25,5,6,7);
        s.e=new Five(5,6,7,8,9);
        return s.d;
    }
    function run(s) { return build(s); }
    const s={a:null,b:null,c:null,d:null,e:null}, log=[];
    for(let i=0;i<600;i++)run(s);
    const a=s.a,b=s.b,c=s.c,d=s.d,e=s.e;
    const result=run(s);
    log.push(Object.is(a.x,-0),b.x,b.y,c.x,c.z,d.x,d.q,e.w);
    log.push(a===s.a,b===s.b,c===s.c,d===s.d,e===s.e,result===s.d);
    Object.defineProperty(Four.prototype,"q",{set(v){
        log.push("set",this.x,this.z,v,s.c.z);
        throw 23;
    }});
    const prev=s.c;
    try {run(s)} catch(err) {log.push(err,s.c===prev,s.d===result)}
    print(log.join());
})();

(function () {
    function make(z){return function(i){return this.x+z+i}}
    function first(i){return this.next(i)}
    function second(i){return this.x-i}
    function walk(items,s){
        let total=0;
        for(let i=0;i<items.length;i++){
            s.calls++;
            total+=items[i].run(i);
        }
        return total;
    }
    function outer(a,s,n){let t;for(let i=0;i<n;i++)t=walk(a,s);return t}
    const log=[],items=[],s={calls:0},a={run:first,next:make(4)},b={run:second};
    for(let i=0;i<40;i++){
        const x=Object.create(i%3?b:a);
        x.x=i+1;
        items.push(x);
    }
    log.push(outer(items,s,270),s.calls);
    a.next=make(123);
    log.push(outer(items,s,2),s.calls);
    let v=items[21];
    Object.defineProperty(v,"x",{get(){log.push("late",s.calls);return 5}});
    log.push(outer(items,s,1),s.calls);
    Object.defineProperty(b,"run",{get(){log.push("get",s.calls);throw 23}});
    try{outer(items,s,1)}catch(e){log.push(e,s.calls)}
    print(log.join());
})();

(function () {
    function plus(i){return this.x+i}
    function minus(i){return this.x-i}
    function sum(v,s){
        let r=0;
        for(let i=0;i<v.length;i++){
            s.done++;
            r+=v[i].f(i);
        }
        return r;
    }
    function repeat(v,s,n){let t;for(let i=0;i<n;i++)t=sum(v,s);return t}
    let a={f:plus},b={f:minus},s={done:0},log=[],v=[];
    for(let i=0;i<36;i++){
        let x=Object.create(i&1?a:b);x.x=i;v.push(x);
    }
    log.push(repeat(v,s,280),s.done);
    v[25].f=minus;
    log.push(repeat(v,s,1),s.done);
    Object.defineProperty(v[24],"f",{get(){log.push("own",s.done);throw 41}});
    try{repeat(v,s,1)}catch(e){log.push(e,s.done)}
    print(log.join());
})();

(function () {
    function mix(r,x){return r.v+x}
    function two(r,s,a,b){
        let i=0,j=0,t=0;
        while(i<a.length){
            r.n++;
            t+=mix(r,a[i++].x);
        }
        const saved=r.n;
        while(j<b.length){
            s.n++;
            t+=mix(s,b[j++].x)+saved;
        }
        return t+s.n;
    }
    function run(r,s,a,b){return 2+two(r,s,a,b)}
    const r={v:3,n:0},s={v:4,n:0},a=[1,2,3,4].map(x=>({x})),b=[6,7,8].map(x=>({x})),log=[];
    for(let i=0;i<240;i++)run(r,s,a,b);
    log.push(run(r,r,a,b),r.n,s.n);
    log.push(run(r,s,[],b),r.n,s.n);
    b[1].x={valueOf(){log.push("convert",r.n,s.n);r.n=-1;return 9}};
    log.push(run(r,s,a,b),r.n,s.n);
    Object.defineProperty(b,0,{get(){log.push("read",r.n,s.n);throw 83}});
    try{run(r,s,a,b)}catch(e){log.push(e,r.n,s.n)}
    print(log.join());
})();

(function () {
    function choose(a,b,max,which){
        let n=0,i=0,j=0;
        if(which!==3)while(i<a.length){
            a[i].visited++;
            if(i===max)break;
            n+=a[i++].x;
        }
        if(which!==2) while(j<b.length){
            b[j].visited++;
            if(j===max)return n;
            n+=b[j++].x;
        }
        return n+i+j;
    }
    function run(a,b,k,flag){return 2+choose(a,b,k,flag)}
    const x={visited:0,x:1},y={visited:3,x:5},a=[x,y,x],b=[y,x,x,y],log=[];
    for(let i=0;i<300;i++)run(a,b,2,i&1);
    log.push(run(a,b,3,1),run(a,b,2,0),x.visited,y.visited);
    Object.defineProperty(y,"x",{get(){log.push("get",x.visited,y.visited);throw 27}});
    try{run(a,b,5,true)}catch(e){log.push(e)}
    try{run(a,b,4,false)}catch(e){log.push(e)}
    print(log.join());
})();

(function () {
    const log=[], holder={key:17};
    function Cell(x,y){this.x=x;this.y=y}
    function Box(x,y){
        this.head=x;
        this.cell=new Cell(x,y);
        this.tail=y;
        this.tag=holder.key;
        this.count=1;
    }
    function make(s,x,y){s.calls++;s.last=new Box(x,y);return s.last}
    function run(s,x,y){return make(s,x,y)}
    let s={calls:0,last:null}, ref={a:42};
    for(let i=0;i<420;i++)run(s,ref,i);
    let a=s.last,b=run(s,ref,777);
    log.push(a!==b,a.cell!==b.cell,a.cell.x===ref,b.tail,b.tag,Object.keys(a).join("/"));
    Object.defineProperty(Box.prototype,"head",{configurable:true,set(v){
        log.push("head",v===ref,s.calls);
        holder.key=29;
        this.private=v;
    }});
    Object.defineProperty(Cell.prototype,"y",{configurable:true,set(v){
        log.push("child",this.x===ref,v);this.seen=v;
    }});
    let c=run(s,ref,-7);
    log.push(c.private===ref,c.cell.seen,c.tag,c.count);
    Object.defineProperty(holder,"key",{get(){log.push("get",s.calls);throw 9}});
    try{run(s,ref,3)}catch(e){log.push(e,s.last===c)}
    print(log.join());
})();

(function () {
    const log=[];
    function Leaf(){this.x=new Array()}
    function Bag(tag,n,ref){
        this.value=n||11;
        this.ref=ref&&42;
        this.child=new Leaf();
        this.a=tag;
        this.b=ref;
        this.c=n;
        this.d=true;
        this.e=8;
    }
    function make(s,k,n,r){s.n++;return new Bag(k,n,r)}
    function run(s,k,n,r){return make(s,k,n,r)}
    let s={n:0},a={},last;
    for(let i=0;i<430;i++)last=run(s,i,i&7,a);
    let b=run(s,-1,NaN,null);
    log.push(b.child!==last.child,b.child.x!==last.child.x,b.value,b.ref,b.a,b.b,b.c,b.d,b.e);
    let c=run(s,7,-0,a);
    log.push(c.value,c.ref,c.b===a,Object.is(c.c,-0),c.child.x.length);
    Object.defineProperty(Bag.prototype,"d",{set(v){
        log.push("last",v,this.a,this.value,this.ref,this.child instanceof Leaf,this.child.x.length,s.n);
        throw 27;
    }});
    try{run(s,"t",3,a)}catch(e){log.push(e)}
    print(log.join());
})();

(function () {
    function visit(s,w,go){
        let n=0;
        s.current=s.list;
        while(s.current!=null){
            let r=s.current;
            s.calls=s.calls+1;
            s.id=r.id;
            s.work=w;
            if (r.flag) s.a=s.a+r.id;
            else s.b=s.b+r.id;
            n+=s.a+s.b+s.total;
            s.current=r.next;
        }
        return n;
    }
    function batch(s,w,count){let n;for(let i=0;i<count;i++)n=visit(s,w,i&1);return n}
    function make(next,id,flag){return {id,next,flag}}
    const end=make(null,3,false),head=make(end,1,"go");
    const s={list:head,current:null,id:0,calls:0,work:null,a:0,b:0,total:1};
    const log=[];
    log.push(batch(s,{tag:19},400),s.calls,s.id,s.a,s.b,s.current);
    batch;
    Object.defineProperty(end,"id",{get(){log.push(s.calls,s.id,s.work.tag,s.current===end);return 9}});
    log.push(batch(s,{tag:7},1),s.current,s.a,s.b);
    Object.defineProperty(s,"id",{set(v){log.push("set",v,this.calls,this.current===head);throw 73}});
    try{batch(s,{tag:10},1)}catch(e){log.push(e)}
    log.push(s.a,s.b,s.work.tag);
    print(log.join());
})();

(function () {
    const log=[];
    function write(s,target,input) {
        s.writes++;
        s.seen=target;
        target.a=input.x;
    }
    function Entry(s,input) {
        s.calls++;
        this.origin=new.target;
        write(s,this,input);
        this.last=s.writes;
        return 30;
    }
    function make(s,input){return new Entry(s,input)}
    const s={calls:0,writes:0,seen:null},input={x:12};
    let last;
    for(let i=0;i<450;i++)last=make(s,input);
    log.push(s.calls,s.writes,s.seen===last,last.a,last.last,last.origin===Entry);
    Object.defineProperty(input,"x",{get(){
        log.push("get",s.calls,s.writes,s.seen!==last,s.seen.origin===Entry,s.seen instanceof Entry);
        if (typeof gc==="function") gc();
        s.seen.tag=41;
        return 18;
    }});
    let obj=make(s,input);
    log.push(obj===s.seen,obj.tag,obj.a,obj.last,obj.origin===Entry);
    Object.defineProperty(Entry.prototype,"last",{set(v){
        log.push("set",this===s.seen,this.a,v);
        throw this;
    }});
    try {make(s,input)} catch(e) {log.push("throw",e===s.seen,e.tag,e.a)}
    log.push(s.calls,s.writes);
    print(log.join());
})();

(function () {
    const log=[];
    function Base(s,v) {
        s.seen=this;
        s.n++;
        this.x=v.x;
    }
    function Record(s,v) {
        Base.call(this,s,v);
        this.ctor=new.target;
        return {value:this.x,owner:this,type:new.target};
    }
    function create(s,v){return new Record(s,v)}
    let s={seen:null,n:0},v={x:7},old;
    function report(x){log.push(s.n,x!==s.seen,x.owner===s.seen,x.value,x.type===Record,s.seen.ctor===Record)}
    for(let i=0;i<500;i++)old=create(s,v);
    report(old);
    const proto={};
    Record.prototype=proto;
    Object.defineProperty(v,"x",{get(){
        log.push("get",s.n,s.seen!==old.owner,Object.getPrototypeOf(s.seen)===proto);
        return 41;
    }});
    report(create(s,v));
    Object.defineProperty(Base,"call",{get(){
        log.push("call",s.n);
        return function(t,a,b){a.seen=t;t.x=99};
    }});
    report(create(s,v));
    print(log.join());
})();

(function () {
    const log=[];
    function Local(){this.base=11}
    function Remote(){this.code=4}
    Object.setPrototypeOf(Remote.prototype,{limit:31});
    Object.defineProperty(Local.prototype,"limit",{get(){log.push("get",this.base,s.hits);return 7}});
    Local.prototype.read=function(s){s.hits++;return this.base};
    Remote.prototype.read=function(s){s.hits+=5;return this.limit};
    function read(o,s){return o.read(s)}
    function narrow(o,s){return o.base+read(o,s)}
    function run(o,s){return narrow(o,s)}
    const a=new Local(),b=new Remote(),s={hits:0};
    for(let i=0;i<16;i++){read(a,s);read(b,s)}
    let total=0;
    for(let j=0;j<=650;j++){
        if(j===650){log.push(total,s.hits);Local.prototype.read=Remote.prototype.read}
        total+=run(a,s);
    }
    log.push(total,s.hits);
    print(log.join());
})();

(function () {
    function fifth(s,input){s.leaf++;this.x=input.x}
    function fourth(s,input){fifth.call(this,s,input);this.after=1}
    function third(s,input){fourth.call(this,s,input)}
    function second(s,input){third.call(this,s,input)}
    function first(s,input){second.call(this,s,input)}
    function Box(s,input){s.entries++;s.seen=this;first.call(this,s,input);this.type=new.target}
    function make(s,input){return new Box(s,input)}
    const log=[],s={entries:0,leaf:0,seen:null},v={x:7};
    let old;
    for(let i=0;i<400;i++)old=make(s,v);
    log.push(s.entries,s.leaf,old.x,old.after,old.type===Box);
    Object.defineProperty(v,"x",{get(){
        log.push("read",s.entries,s.leaf,s.seen!==old,s.seen instanceof Box);
        return 25;
    }});
    let x=make(s,v);
    log.push(x===s.seen,x.x,x.after,x.type===Box,s.entries,s.leaf);
    print(log.join());
})();

(function () {
    function pick(s,a,i){s.n++;let v=a[i];return v==null?11:v.x}
    function run(s,a,i){return pick(s,a,i)}
    let a=[null,void 0,{x:7},{x:9}],s={n:0},sum=0,log=[];
    for(let i=0;i<1400;i++) sum+=run(s,a,i&3);
    log.push(sum,run(s,a,2),s.n);
    Object.defineProperty(a[2],"x",{get(){log.push("field",s.n);return 5}});
    log.push(run(s,a,2),s.n);
    delete a[1];
    Object.setPrototypeOf(a,Object.create(Array.prototype,{"1":{get(){log.push("hole",s.n);throw 5}}}));
    try{run(s,a,1)}catch(e){log.push(e,s.n)}
    print(log.join());
})();

(function () {
    function save(o,src,i){o.n++;let v=src[i];o.last=v;return v==null?7:v.x}
    function run(o,v,i){return save(o,v,i)}
    let o={n:0,last:null},row=[{x:11},null,void 0,false,0,{x:8}],log=[],sum=0;
    for(let i=0;i<1400;i++)sum+=run(o,row,i&1);
    log.push(sum,run(o,row,2),run(o,row,3),run(o,row,4),run(o,row,5),o.n,o.last.x);
    Object.defineProperty(o,"last",{set(v){log.push("set",o.n,v.x);throw 6}});
    try{run(o,row,0)}catch(e){log.push(e,o.n)}
    print(log.join());
})();

(function () {
    function sum(o,k){o.n++;let t=o.a[k];o.tag=t;let u=o.b[k];o.n++;return t+u+o.c[k]}
    function run(o,k){return sum(o,k)}
    let o={n:0,tag:0},a=[5,9,7,6],b=new Uint16Array([2,4,6,8]),c=[30,40,50,60],s=0,log=[];
    o.a=a;o.b=b;o.c=c;
    for(let i=0;i<1200;i++)s+=run(o,i&3);
    log.push(s,run(o,-0));o.b=b.subarray(0,1);log.push(run(o,2),o.n,o.tag);o.b=b;
    c.length=2;
    Object.defineProperty(c,2,{get(){log.push("get",o.n,o.tag);throw 17}});
    try{run(o,2)}catch(e){log.push(e,o.n)}
    let key={valueOf(){throw 8},toString(){log.push("key",o.n);return "1"}};
    log.push(run(o,key),o.n,run(o,0.5),o.n);
    print(log.join());
})();

(function () {
    function read(o,k){o.first++;let t=o.view[k];o.second++;return t+o.array[k]}
    function run(o,k){return read(o,k)}
    let o={first:0,second:0,view:new Float64Array([1.5,4.5]),array:[7,8]},log=[],sum=0;
    for(let i=0;i<1200;i++)sum+=run(o,i&1);
    log.push(sum,run(o,-0),o.first,o.second);
    let key={toString(){log.push("key",o.first,o.second);return "1"}};
    log.push(run(o,key),o.first,o.second);
    for(let k of [0.5,NaN,-1,Infinity,2**64])log.push(run(o,k));
    try{run(o,{toString(){log.push("throw",o.first,o.second);throw 77}})}catch(e){log.push(e,o.first,o.second)}
    print(log.join());
})();

(function () {
    function plus(z){return function(n){return this.x+n+z}}
    function diff(n){return n-this.x}
    function prod(n){return n*this.x}
    function mask(n){return n^this.x}
    function scan(a,s){
        let total=0;
        for(let i=0;i<a.length;i++){
            s.calls++;
            total+=a[i].run(i)
        }
        return total
    }
    function main(a,s,n){let sum=0;for(let i=0;i<n;i++)sum+=scan(a,s);return sum}
    let ps=[{run:plus(9)},{run:diff},{run:prod},{run:mask}],s={calls:0},a=[],log=[];
    for(let i=0;i<48;i++){let o=Object.create(ps[i<4?i:i%4==0?i%3:2]);o.x=i+1;a.push(o)}
    log.push(main(a,s,220),s.calls);
    ps[0].run=plus(31);
    log.push(main(a,s,2),s.calls);
    Object.setPrototypeOf(a[31],ps[3]);
    log.push(main(a,s,1),s.calls);
    Object.defineProperty(a[28],"x",{get(){log.push("x",s.calls);return 43}});
    log.push(main(a,s,1),s.calls);
    Object.defineProperty(ps[3],"run",{get(){log.push("late",s.calls);throw 7}});
    try{main(a,s,1)}catch(e){log.push(e,s.calls)}
    print(log.join());
})();

(function () {
    function first(){return this.forward?this.a:this.b}
    function last(){return this.forward?this.b:this.a}
    function move(){this.first().x=this.last().x;return this}
    function apply(all,s){for(let i=0;i<all.length;i++){s.hits++;all[i].move()}}
    function loop(all,s,n){for(let k=0;k<n;k++)apply(all,s)}
    function inc(){this.a.x++}
    let plain={first:first,last:last,move:move},other={move:inc},items=[],s={hits:0},log=[];
    for(let i=0;i<36;i++){
        let t=Object.create(i%3?plain:other);
        t.forward=!!(i&1);t.a={x:i};t.b={x:100+i};items.push(t)
    }
    loop(items,s,220);
    log.push(s.hits,items[13].a.x,items[20].b.x,items[27].a.x);
    items[13].b.x=91;items[20].a.x=13;
    loop(items,s,1);
    log.push(s.hits,items[13].a.x,items[20].b.x,items[27].a.x);
    Object.defineProperty(items[13].b,"x",{get(){log.push("get",s.hits);return 14}});
    loop(items,s,1);
    log.push(s.hits,items[13].a.x,items[27].a.x);
    plain.last=function(){log.push("late",s.hits);throw 41};
    try{loop(items,s,1)}catch(e){log.push(e,s.hits,items[0].a.x)}
    print(log.join());
})();

(function () {
    function phase(i){this.v++;return this.v+i}
    function finish(k){return function(i){return this.v-k+i}}
    function work(i){let n=this.begin(i);return n+this.end(i)}
    function spare(i){return this.v-i}
    function visit(a,s){let n=0;for(let i=0;i<a.length;i++){s.calls++;n+=a[i].run(i)}return n}
    function loop(a,s,r){let v=0;for(let i=0;i<r;i++)v+=visit(a,s);return v}
    let s={calls:0},log=[],a=[],p={run:work,begin:phase,end:finish(2)},q={run:spare};
    for(let i=0;i<40;i++){let t=Object.create(i%3?p:q);t.v=i;a.push(t)}
    log.push(loop(a,s,240),s.calls,a[1].v);
    p.end=finish(7);
    log.push(loop(a,s,2),s.calls,a[1].v);
    p.end=function(){log.push("call",this.v,s.calls);throw 47};
    try{loop(a,s,1)}catch(e){log.push(e,s.calls,a[1].v)}
    let gets=0;
    Object.defineProperty(p,"end",{get(){if(!gets++)log.push("get",this.v,s.calls);return finish(73)}});
    log.push(loop(a,s,1),s.calls,a[1].v,gets)
    print(log.join());
})();

(function () {
    let events=[],payload={value:4};
    function save(){this.b=this.a;this.c=this.b;this.d=this.c;this.e=this.d;return this.e}
    function short(){this.b=this.a;this.c=this.b;return this.c}
    let wide={a:payload,b:0,c:1,d:2,e:3},sm={a:payload,b:0,c:1};
    for(let k=0;k<500;k++){save.call(wide);short.call(sm)}
    events.push(wide.e===payload,sm.c===payload);
    payload={value:41};wide.a=sm.a=payload;
    save.call(wide);short.call(sm);
    events.push(wide.e===payload,sm.c===payload);
    let gets=0;
    Object.defineProperty(wide,"a",{get(){events.push(++gets);return 91}});
    Object.defineProperty(wide,"c",{set(x){events.push(x);throw "late"}});
    try{save.call(wide)}catch(e){events.push(e,wide.b,wide.e.value)}
    const proxy=new Proxy(sm,{get(o,k){events.push("g"+k);return o[k]},set(o,k,x){events.push("s"+k);o[k]=x;return true}});
    events.push(short.call(proxy)===payload);
    print(events.join());
})();

(function () {
    let log=[],o={ok:"yes",value:11},wide={ok:1,a:2,b:3,c:4,d:5,e:6,f:7,g:8,value:13};
    function read(x){if(x.ok)return x.value;return 0}
    function take(x){if(x.ok!=null)return x.value;return 0}
    function captured(x){return [function(){if(x.ok)return x.value;return 0},v=>{x=v}]}
    let [pick,replace]=captured(o),v=0;
    for(let i=0;i<500;i++)v+=read.call(null,o)+take.call(null,wide)+pick.call(null);
    log.push(v);
    Object.defineProperty(o,"ok",{get(){log.push("ok");replace({ok:true,value:17});return 2}});
    log.push(pick(),read(o),pick());
    Object.defineProperty(wide,"value",{get(){log.push("bad");throw "stop"}});
    try{take(wide)}catch(e){log.push(e)}
    wide.ok=null;
    log.push(take(wide));
    print(log.join());
})();

(function () {
    let log=[];
    function adjust(a,b,m) {
        let sum=-0;
        for(let i=0;i<a.length;i++){
            a[i]=a[i]*m+b;
            sum+=a[i];
        }
        return sum;
    }
    let v=[0,1,2,3,4,5,6,7,8],q=0;
    for(let j=0;j<450;j++)q+=adjust(v,1,1);
    log.push(q,v.join("-"));
    let x=[1e20,1,-1e20,3,2];
    log.push(adjust(x,0,1),x.join("-"));
    let y=[1,2,3,4,5];
    Object.defineProperty(y,"3",{get(){log.push("get",y[2]);return 7},set(t){log.push("set",t);throw "stop"}});
    try{adjust(y,2,3)}catch(e){log.push(e,y[0],y[1],y[2],y[4])}
    let z=[1,2,3,NaN,5,6,7];
    log.push(adjust(z,-1,2),z.join("-"));
    let w=[-0,-0,-0];
    log.push(1/adjust(w,-0,1),1/w[1]);
    print(log.join());
})();

(function () {
    let log=[];
    function read(a,i){return a[i]}
    function scale(value){return value*2}
    function total(a) {
        let sum=0;
        for(let i=0;i<a.length;i++){
            a[i]=scale(a[i])+1;
            sum+=read(a,i);
        }
        return sum;
    }
    let data=[1,2,3,4,5,6,7],q;
    for(let i=0;i<400;i++){data=[1,2,3,4,5,6,7];q=total(data)}
    log.push(q,data.join("-"));
    let prev=read;
    read=function(a,i){log.push(i,a[i]);if(i===2)throw "break";return 15};
    try{total(data)}catch(e){log.push(e,data.join("-"))}
    read=prev;
    Object.defineProperty(data,"3",{get(){log.push("late",data[2]);throw "stop"}});
    try{total(data)}catch(e){log.push(e,data[0],data[1],data[2],data[4])}
    print(log.join());
})();

(function () {
    let out=[];
    function select(t,o,k){
        t.n=t.n+1;
        let v=o[k];
        if(v==null)return -2;
        return v;
    }
    function sum(t,o){
        return select(t,o,"x")+select(t,o,"b")+select(t,o,"y")+select(t,o,"a");
    }
    let t={n:0}, o={a:7,b:9};
    for(let i=0;i<30;i++){select(t,o,"a");select(t,o,"b")}
    let total=0;
    for(let i=0;i<1600;i++)total+=sum(t,o);
    out.push(total,t.n);
    let p={get x(){out.push("x",t.n);return 32}};
    Object.setPrototypeOf(o,p);
    out.push(sum(t,o),t.n);
    Object.defineProperty(p,"y",{get(){out.push("y",t.n);throw 52}});
    try{sum(t,o)}catch(e){out.push(e,t.n)}
    Object.setPrototypeOf(o,null);
    o.x=29;
    out.push(sum(t,o),t.n);
    print(out.join("|"));
})();

(function () {
    let out=[], s={n:0};
    function item(s,o,k){s.n++;let value=o[k];if(value==null)return -1;return value}
    function f(s,o){return item(s,o,"none")+item(s,o,"a")+item(s,o,"other")+item(s,o,"b")}
    function make(i){
        let o={a:5,b:i};
        Object.defineProperty(o,"visible",{get(){throw "unused"}});
        return o;
    }
    let o={a:5,b:7},q=0;
    for(let i=0;i<60;i++){item(s,o,"a");item(s,o,"b")}
    for(let i=0;i<13;i++){
        o=make(i);
        for(let j=0;j<180;j++)q+=f(s,o);
    }
    out.push(q,s.n);
    Object.defineProperty(o,"none",{get(){out.push(s.n);this.other=31;return 11}});
    out.push(f(s,o),s.n);
    o=make(7);
    Object.setPrototypeOf(o,{get other(){out.push(s.n);throw "end"}});
    try{f(s,o)}catch(e){out.push(e,s.n)}
    print(out.join("|"));
})();

(function () {
    let log=[];
    const value=/ab/;
    function score(s){
        if(s==null)return 0;
        if(value.test(s))return 1;
        return -1;
    }
    function run(s){return score(s)}
    let q=0;
    for(let i=0;i<700;i++)q+=run(i%5?"aba":"x");
    log.push(q,run(null),run("ba"));
    value.exec=function(x){log.push("exec",x);throw "stop"};
    try{run("abc")}catch(e){log.push(e)}
    delete value.exec;
    value.test=function(x){log.push("test",x);return 1};
    log.push(run("b"));
    print(log.join("|"));
})();

(function () {
    let out=[];
    const test=/z/;
    function show(text,fn) {
        "use strict";
        if(text==null)return "";
        if(!test.test(text))return text;
        return text.replace("z",fn);
    }
    function fmt(text,fn){try{return show(text,fn)}catch(e){return e.name||e}}
    let n=0;
    for(let i=0;i<650;i++)n+=fmt(i%3?"one":"zz","ok").length;
    out.push(n,fmt(null,"never"),fmt("zzz",function(x,i,v){out.push(x,i,v,new Error("frame").stack.includes("show"));return "!";}));
    out.push(fmt("z",function(){throw "stop"}));
    const old=String.prototype.replace;
    String.prototype.replace=function(p,x){"use strict";out.push(this,p,x);return "@"};
    out.push(fmt("z","?"));
    String.prototype.replace=old;
    test.exec=function(t){out.push("exec",t);throw 42};
    out.push(fmt("z","x"));
    print(out.join("|"));
})();

(function () {
    let out=[],o={a:3,b:4},s={n:0};
    function read(s,o,k){
        s.n=Math.max(0,s.n+1);
        const v=o[k];
        if(v==null)return 0;
        if(Object.prototype.hasOwnProperty.call(o,k))return v;
        return -1;
    }
    function visit(s,o,k){return read(s,o,k)}
    let n=0;
    for(let i=0;i<820;i++)n+=visit(s,o,i%2?"a":"b");
    out.push(n,s.n);
    const old=Object.prototype.hasOwnProperty;
    Object.prototype.hasOwnProperty=function(k){out.push("own",s.n,k,this.a);return false};
    out.push(visit(s,o,"a"),s.n);
    Object.prototype.hasOwnProperty=old;
    old.call=function(v,k){out.push("override",v.b,k,s.n);throw "stop"};
    try{visit(s,o,"b")}catch(e){out.push(e,s.n)}
    delete old.call;
    let p=Object.create(o);
    out.push(visit(s,p,"b"),s.n);
    Object.defineProperty(o,"a",{get(){out.push("get",s.n);return 8}});
    out.push(visit(s,o,"a"),s.n);
    print(out.join("|"));
})();

(function () {
    let log=[],s={n:0},o={a:undefined,b:5};
    function has(s,o){
        s.n++;
        const v=o.a;
        if(!Object.hasOwn(o,"a"))return -1;
        if(o.hasOwnProperty("a"))return v===undefined?2:v;
        return -2;
    }
    function visit(s,o){return has(s,o)}
    let n=0;
    for(let i=0;i<520;i++)n+=visit(s,o);
    log.push(n,s.n);
    const saved=Object.hasOwn;
    Object.hasOwn=function(t,key){log.push(key,s.n);return false};
    log.push(visit(s,o),s.n);
    Object.hasOwn=saved;
    o.hasOwnProperty=function(key){log.push("self",key,s.n);return false};
    log.push(visit(s,o),s.n);
    delete o.hasOwnProperty;
    Object.defineProperty(o,"a",{configurable:true,get(){delete this.a;log.push("get",s.n);return 12}});
    log.push(visit(s,o),s.n,visit(s,Object.create({a:3})),s.n);
    print(log.join("|"));
})();

(function () {
    let log=[],s={n:0},o={a:undefined,b:7};
    function item(s,o,k){
        s.n++;
        const v=o[k];
        if(Object.hasOwn(o,k))return v===undefined?2:v;
        return -1;
    }
    function sum(s,o){return item(s,o,"none")+item(s,o,"a")+item(s,o,"b")}
    for(let i=0;i<60;i++){item(s,o,"a");item(s,o,"b")}
    let n=0;
    for(let i=0;i<740;i++)n+=sum(s,o);
    log.push(n,s.n);
    o.none=undefined;
    log.push(sum(s,o),s.n);
    delete o.none;
    Object.setPrototypeOf(o,{none:9});
    log.push(sum(s,o),s.n);
    Object.defineProperty(o,"none",{get(){log.push("get",s.n);return 11}});
    log.push(sum(s,o),s.n);
    print(log.join("|"));
})();

(function () {
    let log=[],s={n:0},p={v:9};
    function Cell(p){this.start=p}
    function fill(s,p,t){
        s.n++;
        const o=new Cell(p);
        o.a=p;
        o.b=true;
        o.c=s;
        o.d=p;
        o.e=s;
        s.last=o;
        o.total=t+1;
        return o;
    }
    function build(s,p,t){return fill(s,p,t)}
    let o;
    for(let i=0;i<520;i++)o=build(s,p,i);
    log.push(s.n,o.start===p,o.a===p,o.c===s,o.e===s,o.total,Object.keys(o).join("."));
    o=build(s,1.75,4);
    log.push(s.n,o.a,o.d,o.total);
    const prior=s.last;
    Object.defineProperty(Cell.prototype,"b",{set(v){
        log.push("set",s.n,this.start===p,this.a===p,v);
        if(typeof gc==="function")gc();
        throw this;
    }});
    try{build(s,p,7)}catch(e){log.push(e.a===p,"c" in e,s.last===prior,s.n)}
    print(log.join("|"));
})();

(function () {
    let log=[],s={n:0},effects=0;
    function calc(limit,step,base){
        let out=base;
        for(let i=1;i<=limit;i++)out+=i*(i-step);
        return out;
    }
    let reducer=calc;
    function use(s,n,k,x){s.n++;return reducer(n,k,x)}
    let total=0;
    for(let i=0;i<570;i++)total+=use(s,150+(i%3),i%7,3);
    log.push(total,s.n);
    log.push(use(s,37.5,2,3),Object.is(use(s,0,3,-0),-0));
    log.push(use(s,50,9007199254740990,4));
    log.push(use(s,64,{valueOf(){effects++;return 3}},2),effects);
    try{use(s,{valueOf(){log.push("limit",s.n);throw 15}},1,2)}catch(e){log.push(e,s.n)}
    reducer=new Proxy(calc,{apply(t,r,a){log.push("proxy",s.n);return a[0]}});
    log.push(use(s,52,3,4),s.n);
    print(log.join("|"));
})();

(function () {
    let s={n:0,prior:0},log=[],effects=0;
    function sum(n,k,v){let a=v;for(let i=1;i<=n;i++)a+=i*k;return a}
    function pair(s,n,k,v){
        s.n++;
        const a=sum(n,k,v);
        s.prior=a;
        const b=sum(n,k,v);
        return a+b;
    }
    function call(s,n,k,v){return pair(s,n,k,v)}
    let total=0;
    for(let i=0;i<640;i++)total+=call(s,60+(i&3),i&7,5);
    log.push(total,s.n,s.prior);
    const key={valueOf(){effects++;return effects<=38?3:4}};
    log.push(call(s,38,key,2),s.n,s.prior,effects);
    const fail={valueOf(){log.push(s.n,s.prior);throw 23}};
    try{call(s,50,fail,6)}catch(e){log.push(e,s.n)}
    log.push(call(s,32,5,7),s.n,s.prior);
    print(log.join("|"));
})();

(function () {
    let s={n:0,before:0},log=[];
    function count(n,k,start){let a=start;for(let j=n;j>0;j--)a+=k*j;return a}
    function fold(s,n,k,a,b){
        s.n++;
        const f=count(n,k,a);
        s.before=f;
        return f-count(n,k,b);
    }
    function invoke(s,n,k,a,b){return fold(s,n,k,a,b)+1}
    function use(s,n,k,a,b){return invoke(s,n,k,a,b)+2}
    let t=0;
    for(let j=0;j<640;j++)t+=use(s,50,2,j,j+3);
    log.push(t,s.n,s.before);
    let obj={valueOf(){log.push("value",s.n,s.before);throw "late"}};
    try{use(s,52,3,6,obj)}catch(e){log.push(e,s.n,s.before)}
    log.push(use(s,51,2,3,10),s.n,s.before);
    print(log.join("|"));
})();

(function () {
    function pair(a,i,j,s) {
        const left=a[i];
        s.n=s.n+1;
        return left+a[j];
    }
    function walk(a,n,s) {
        let sum=0;
        for(let k=0;k<n;k++)sum+=pair(a,k&3,(k+1)&3,s);
        return sum;
    }
    function top(a,n,s){return walk(a,n,s)}
    const state={n:0}, a=[1,2,3,4],log=[];
    for(let i=0;i<400;i++)top(a,44,state);
    log.push(top(a,4,state),state.n);
    Object.defineProperty(a,1,{get(){log.push(state.n);return 17}});
    log.push(top(a,4,state),state.n);
    print(log.join("|"));
})();

(function () {
    function Node(k){this.k=k;this.next=null}
    Node.prototype.read=function(){return this.k};
    Node.prototype.add=function(n){return this.k+n};
    function step(a,i,s){
        const v=a[i];
        if(v==null)return v;
        s.n=s.n+1;
        return v.add(s.n)
    }
    function walk(t,a,s){
        let sum=0;
        while(t!=null){
            const k=t.read();
            const u=step(a,k,s);
            const v=step(a,1-k,s);
            if(u!=null)sum+=u+v;
            t=t.next;
        }
        return sum
    }
    function run(t,a,s){return walk(t,a,s)}
    const x=new Node(0), y=new Node(1), s={n:0}, a=[x,y],log=[];
    let head=null;
    for(let i=0;i<40;i++){let t=new Node(i&1);t.next=head;head=t}
    for(let i=0;i<140;i++){s.n=0;run(head,a,s)}
    function call(){s.n=0;log.push(run(head,a,s),s.n)}
    call();a[1]=null;call();a[1]=undefined;call();
    const other=Object.create(Node.prototype);
    Object.defineProperty(other,"add",{get(){if(s.n<5)log.push(s.n);return Node.prototype.add}});
    Object.setPrototypeOf(y,other);
    a[1]=y;call();
    delete a[1];
    const inherited=Object.create(Array.prototype);
    Object.defineProperty(inherited,1,{get(){if(s.n<5)log.push(s.n);return x}});
    Object.setPrototypeOf(a,inherited);call();
    print(log.join("|"));
})();

(function () {
    function A(i){this.n=i;this.a=1;this.b=2;this.c=3;this.d=4}
    function B(i){this.n=i;this.b=1}
    A.prototype.read=function(){return this.n+this.a+this.b+this.c+this.d};
    B.prototype.read=function(){return this.n+this.b};
    function sum(list){
        let n=0;
        for(let i=0;i<list.length;i++)n+=list[i].read();
        return n
    }
    function run(list){return sum(list)}
    const list=[],log=[];
    for(let i=0;i<46;i++)list.push(i%3?new A(i):new B(i));
    for(let i=0;i<360;i++)run(list);
    log.push(run(list));
    const proto=Object.create(A.prototype);
    Object.defineProperty(proto,"read",{get(){log.push(this.n);return B.prototype.read}});
    Object.setPrototypeOf(list[22],proto);
    log.push(run(list));
    delete list[33];
    try{run(list)}catch(e){log.push(e.name)}
    print(log.join("|"));
})();

(function () {
    function contains(o,k,s) {
        s.n++;
        return k in o
    }
    function query(o,k,s){return contains(o,k,s)}
    const s={n:0}, proto={},o=Object.create(proto),log=[];
    o.a=undefined;
    Object.defineProperty(proto,"b",{get(){throw 999}});
    for(let i=0;i<500;i++)query(o,["a","b","c"][i%3],s);
    function test(v,k){
        try{log.push(query(v,k,s))}
        catch(e){log.push(e.name||e)}
        log.push(s.n)
    }
    test(o,"a");test(o,"b");test(o,"c");
    const sym=Symbol("key");proto[sym]=true;test(o,sym);
    const proxy=new Proxy({},{has(t,k){log.push("has",k,s.n);return k==="p"}});
    Object.setPrototypeOf(proto,proxy);
    test(o,"b");test(o,"p");
    const key={[Symbol.toPrimitive](){log.push("key",s.n);return "p"}};
    test(o,key);test(null,key);
    test(o,{toString(){throw 41}});
    print(log.join("|"));
})();

(function () {
    function line(o,k,s){
        const value=o[k];
        if(k in o)s.n++;
        return value;
    }
    function apply(o,k,s){return line(o,k,s)}
    const s={n:0},o={a:undefined,b:2},log=[];
    for(let i=0;i<600;i++)apply(o,i&1?"a":"b",s);
    log.push(apply(o,"a",s),s.n);
    const parent={get a(){log.push("read",s.n);delete this.b;return 12}};
    delete o.a;
    Object.setPrototypeOf(o,parent);
    log.push(apply(o,"a",s),s.n,apply(o,"b",s),s.n);
    print(log.join("|"));
})();

(function () {
    function present(o,k){return o!=null&&typeof o==="object"&&(k in o)}
    function check(o,k){return present(o,k)}
    const o={a:1},log=[];
    for(let i=0;i<640;i++)check(i%7?o:null,i%2?"a":"b");
    log.push(check(o,"a"),check(o,"b"),check(null,"a"),check(1,"a"));
    Object.setPrototypeOf(o,new Proxy({},{has(t,k){log.push(k);return true}}));
    log.push(check(o,"b"));
    print(log.join("|"));
})();

(function () {
    class Stack{
      constructor(values){this.values=values}
      add(x){return this.values.push(x)}
      remove(){return this.values.pop()}
    }
    function batch(s,x,n){
      let y, size;
      for(let i=0;i<n;i++){size=s.add(x);y=s.remove()}
      return y
    }
    function wrap(s,x,n){return batch(s,x,n)}
    let item={}, a=[], s=new Stack(a), log=[];
    for(let j=0;j<100;j++)wrap(s,j,25);
    log.push(wrap(s,item,70)===item,a.length,wrap(s,undefined,50)===undefined,a.length);
    a.length=9;
    log.push(wrap(s,item,20)===item,a.length,0 in a);
    const pop=Array.prototype.pop;
    try{
      Array.prototype.pop=function(){
        log.push(this===a,this.length,this[this.length-1]===item);
        throw 73
      };
      wrap(s,item,1)
    }catch(e){log.push(e)}
    finally{Array.prototype.pop=pop}
    log.push(a.length,a.pop()===item,a.length);
    print(log.join());
})();

(function () {
    class Stack{
      constructor(values){this.a=values}
      add(x){return this.a.push(x)}
    }
    function append(s,x,n){
      let total=0;
      for(let i=0;i<n;i++)total+=s[i&1].add(x);
      return total
    }
    function run(s,x,n){return append(s,x,n)}
    let a=[], b=[], stacks=[new Stack(a),new Stack(b)], log=[], token={};
    for(let i=0;i<150;i++)run(stacks,i,18);
    log.push(run(stacks,token,3),a.length,b.length,a[1351]===token,b[1350]===token);
    a.length=17;
    let seen=0;
    Object.defineProperty(Array.prototype,"17",{configurable:true,
      set(x){if(this===a&&x===token)seen++}
    });
    try{log.push(run(stacks,token,1),seen,Object.hasOwn(a,17),a.length)}
    finally{delete Array.prototype[17]}
    Object.defineProperty(b,"length",{writable:false});
    try{run(stacks,token,2)}catch(e){log.push(e instanceof TypeError)}
    log.push(a.length,b.length,a[18]===token);
    print(log.join());
})();

(function () {
    class Stack {
     constructor(a){this.a=a}
     add(x){return this.a.push(x)}
    }
    function work(){
      let n=0;
      const s=this.stacks;
      for(let i=0;i<18;i++)n+=s[i&1].add(i);
      return n
    }
    const log=[],s=new Stack([]),o={work,stacks:[s,s]};
    for(let i=0;i<82;i++){
      if(i===81)Object.freeze(s.a);
      try{
        const total=o.work();
        if(i===80)log.push(total,s.a.length,s.a[1457])
      }catch(e){log.push(e instanceof TypeError,s.a.length)}
    }
    print(log.join());
})();

(function () {
    "use strict";
    function load(s,x){
      s.reads++;
      return s.value.n+x
    }
    function odd(m,s,ref,value,t){
      if(arguments.length!==5||ref!==s.value||value!==s.reads||t!==m+1)throw "args";
      return even(m-1,s)
    }
    function even(n,s){
      const x=load(s,n);
      if(!n)return x;
      return odd(n-1,s,s.value,s.reads,n)
    }
    function call(n,s){
      try{return even(n,s)+1}catch(e){return String(e)}
    }
    let s={value:{n:8},reads:0},log=[];
    for(let i=0;i<50;i++)call(4,s);
    log.push(s.reads,call(12,s),s.reads);
    let accesses=0;
    Object.defineProperty(s.value,"n",{get(){
      if(++accesses===3)throw "stop";
      return 7
    }});
    log.push(call(12,s),accesses,s.reads,call(2,s),accesses,s.reads);
    print(log.join());
})();

(function () {
    "use strict";
    function left(n,s){
      s.n++;
      if(n===0)return s.finish(s.n,s);
      return right(n-1,s,n,s.key,s.n,n+3,s.key,arguments.length)
    }
    function right(n,s,p,key,k,w,obj,count){
      if(key!==s.key||obj!==key||p!==n+1||k!==s.n||w!==p+3||count!==2||arguments.length!==8)throw "bad args";
      return left(n-1,s)
    }
    function wrap(n,s){
      try{return left(n,s)+1}catch(e){return "caught "+e}
    }
    const s={n:0,key:{},finish(n,self){return this===self?n:-n}},log=[];
    for(let i=0;i<40;i++)wrap(6,s);
    log.push(wrap(60,s),s.n);
    s.finish=function(n){throw n};
    log.push(wrap(60,s),s.n);
    s.finish=((n,t)=>n+t.n).bind(null);
    log.push(wrap(2,s),s.n);
    print(log.join());
})();

(function () {
    function sweep(dst, src, i, stop, cursor, low, high, x) {
      for (; i < stop; ++i)
        x = dst[cursor] = (src[cursor] + (x + dst[++cursor] + dst[++low] + dst[++high])) * 0.25;
      return [i,cursor,low,high,Math.round(x*256),Object.is(i,-0),Object.is(cursor,-0)].join();
    }
    let a = [], b = [];
    for (let i=0;i<128;i++) {a[i]=i; b[i]=i+2}
    for (let k=0;k<100;k++) sweep(a,b,0,24,40,4,75,1);
    let log = [sweep(a,b,-0,0,-0,0,0,1)];
    for (let j=0;j<128;j++) a[j]=j;
    delete a[40];
    log.push(sweep(a,b,0,4,40,4,75,1),a[40]);
    a[44]={valueOf(){log.push(a[43],a[45]);return 44}};
    log.push(sweep(a,b,0,8,40,4,75,1),Math.round(a[43]*256),Math.round(a[46]*256));
    Object.defineProperty(Array.prototype,40,{set(v){log.push("put",v)}, configurable:true});
    try {
      delete a[40];
      log.push(sweep(a,b,0,3,40,4,75,1),Object.hasOwn(a,40));
    } finally {delete Array.prototype[40]}
    print(log.join("|"));
})();

(function () {
    function load(a, i) { return a[i] }
    function total(a, b, i, j, k, limit) {
      let x = 0;
      while (i < limit) {
        x += load(a, j++) * load(b, ++k);
        i++;
      }
      return [i,j,k,x,Object.is(j,-0)].join();
    }
    let a = [], b = [], trace = [];
    for (let i = 0; i < 80; ++i) { a[i] = i; b[i] = 2 }
    for (let t = 0; t < 120; ++t) total(a,b,1,4,24,21);
    trace.push(total(a,b,1,4,24,21),total(a,b,-0,-0,-0,0));
    b[31] = {valueOf(){ trace.push("convert"); a[11] = 100; return 3 }};
    trace.push(total(a,b,1,4,24,21));
    delete b[31];
    trace.push(total(a,b,1,4,24,21));
    print(trace.join("|"));
})();

(function () {
    function pick(a,v,i) {
      const j=(i&7)*4, k=(i>>>29)<<2;
      return a[j+3]+a[j+2]+a[j]+v[k+3]+v[k+1]+v[k]
    }
    function work(s,a,v,i){ s.n++; return pick(a,v,i); }
    function run(s,a,v,i){return work(s,a,v,i)}
    const a=[],v=new Uint8Array(32),s={n:0}, log=[];
    for(let i=0;i<32;i++){a.push(i+1); v[i]=i+1}
    let sum=0;
    for(let i=0;i<500;i++)sum+=run(s,a,v, i*536870913);
    log.push(sum,s.n);
    for(const i of [-1,NaN,-0,3.2,2**40+7,Infinity]) log.push(run(s,a,v,i));
    const p=Object.create(Array.prototype);
    Object.setPrototypeOf(a,p);
    Object.defineProperty(p,"6",{get(){log.push("six",s.n);return 100}});
    delete a[6];log.push(run(s,a,v,1));
    log.push(run(s,a,v,{valueOf(){log.push("key",s.n);return 2}}),s.n);
    print(log.join());
})();

(function () {
    function read(src, dst, keys) {
      const k=keys[0]*4;
      return src[k+3]+src[k+1]+src[k]+dst[k+3]+dst[k+2]+dst[k]
    }
    function run(s,src,dst,keys){s.n++;return read(src,dst,keys)}
    function top(s,src,dst,keys){return run(s,src,dst,keys)}
    const s={n:0},a=[],v=new Uint16Array(32),key=new Uint8Array(1),out=[];
    for(let i=0;i<32;i++){a[i]=i;v[i]=i*3}
    let t=0;
    for(let i=0;i<500;i++){key[0]=i&7;t+=top(s,a,v,key)}
    out.push(t,s.n);
    key[0]=255;
    out.push(top(s,a,v,key));
    out.push(top(s,a,v,new Int8Array([-1])));
    out.push(top(s,a,v,new Float32Array([1.125])));
    key[0]=2;
    Object.defineProperty(a,9,{get(){out.push("get",s.n);return 99}});
    out.push(top(s,a,v,key),s.n);
    print(out.join());
})();

(function () {
    function pick(a,v,i) {
      const k=((i&7)+1)*2;
      return a[16]+v[16]+a[k]+v[k]+a[k+1]+v[k+1]
    }
    function sum(a,v,i){ return pick(a,v,i) }
    function run(a,v,i){return sum(a,v,i)}
    const a=[],v=new Uint16Array(18),out=[];
    for(let i=0;i<18;i++){a[i]=i;v[i]=i*3}
    let t=0;
    for(let i=0;i<500;i++) t+=run(a,v,i);
    out.push(t);
    a.length=17;
    out.push(run(a,v,7));
    Object.defineProperty(a,17,{get(){out.push("last");return 190}});
    out.push(run(a,v,7),run(a,v,6));
    print(out.join());
})();
