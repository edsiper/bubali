// Straight-line code between calls can keep values out of the frame. Warm
// each path, then force an exit in the middle and check that every live
// register, effect and exception handler is exactly where it should be.
const collect = typeof gc === "function" ? gc : () => {};
const out = [];
const check = (name, ...v) => out.push(name + ": " + v.map(x => Object.is(x, -0) ? "-0" : String(x)).join(" "));
const warm = (f, n = 3000) => { let r; for (let i = 0; i < n; ++i) r = f(i); return r; };
function opaque(x) { try { return x; } finally { opaque.count = (opaque.count | 0) + 1; } }

// A getter replaces a field after two stores. Both must stay visible once.
function stores(o, k) {
    const a = o.a, b = o.b;
    o.x = a + k;
    o.y = b + o.x;
    const c = o.c;
    o.z = c + a + o.y;
    return opaque(o.z) + a + b + c;
}
{
    const make = () => ({a: 1, b: 2, c: 3, x: 0, y: 0, z: 0});
    const o = make();
    check("stores", warm(i => stores(o, i & 7)));
    let hits = 0;
    const p = make();
    Object.defineProperty(p, "c", {get() { collect(); return 100 * ++hits + this.x + this.y; }});
    check("getter", stores(p, 5), hits, p.x, p.y, p.z);
    const q = {c: 3, b: "b", a: "a", z: 0, y: 0, x: 0};
    check("layout", stores(q, 5), q.x, q.y, q.z);
    const frozen = Object.freeze(make());
    check("frozen", stores(frozen, 9), frozen.x);
}

// Values trade registers, so the exit needs a parallel copy.
function rotate(o, a, b, c) {
    const first = o.p;
    [a, b] = [b, a];
    let t = a; a = c; c = t;
    t = b; b = a; a = t;
    const second = o.q;
    t = a; a = b; b = t;
    return [first, second, a, b, c, t].join();
}
{
    const o = {p: 1, q: 2};
    check("rotate", warm(() => rotate(o, 7, 8, 9)));
    check("rotate exit", rotate({get p() { collect(); return "p"; }, get q() { collect(); return "q"; }}, {toString: () => "A"}, "B", -0));
}

// The handler reads locals written before and after each field access.
function protectedRead(o) {
    let at = "start", seen = 0;
    try {
        seen = o.a;
        at = "a";
        seen += o.b.v;
        at = "b";
        seen += o.c.v;
        at = "c";
        return seen;
    } catch (e) {
        return at + "/" + seen + "/" + e.constructor.name;
    } finally {
        o.last = at;
    }
}
{
    const good = {a: 1, b: {v: 2}, c: {v: 3}, last: ""};
    check("handler", warm(() => protectedRead(good)));
    check("null b", protectedRead({a: 1, b: null, c: {v: 3}, last: ""}));
    const bad = {a: 4, b: {v: 2}, c: undefined, last: ""};
    check("undefined c", protectedRead(bad), bad.last);
    check("throwing", protectedRead({a: 1, b: {get v() { collect(); throw new RangeError("v"); }}, c: 0, last: ""}));
}

// Line numbers and the chain of names after an exit inside an inlined call.
function leaf(o) {
    const n = o.node;
    return n.value;
}
function middle(o) {
    const k = o.k;
    o.k = k + 1;
    return leaf(o) + k;
}
{
    const o = {k: 0, node: {value: 1}};
    warm(() => middle(o));
    const trace = e => (e.stack.match(/\b(leaf|middle)\b/g) || []).join();
    const p = {k: 10, node: null};
    try { middle(p); check("trace", "none"); } catch (e) { check("trace", e.constructor.name, trace(e), p.k); }
    const q = {k: 20, node: {get value() { return trace(new Error("x")) + ":" + q.k; }}};
    check("live trace", middle(q));
}

// Captured variables, including one written by a callee between reads.
function counter(o) {
    let n = o.start, total = 0;
    const add = d => { n += d; return n; };
    for (let i = 0; i < o.turns; ++i) {
        const before = n;
        total += add(o.step) - before + n;
        if (total > o.limit) return total + ":" + i + ":" + n;
    }
    return total + "/" + n;
}
{
    const o = {start: 1, turns: 4, step: 2, limit: 1e9};
    check("closure", warm(() => counter(o), 800));
    check("closure limit", counter({start: 1, turns: 40, step: 2, limit: 90}));
    check("closure string", counter({start: "s", turns: 3, step: 2, limit: 1e9}));
    const made = [];
    function cells(o) { for (let i = 0; i < 3; ++i) { const v = o.a + i; made.push(() => v + o.a); } }
    warm(() => { made.length = 0; cells({a: 5}); }, 400);
    check("cells", made.map(f => f()).join());
}

// Uninitialized bindings must still throw at the original read.
function early(o, skip) {
    const v = o.v;
    if (skip) return use();
    let late = v + 1;
    return use();
    function use() { return late + v; }
}
{
    const o = {v: 3};
    check("tdz", warm(() => early(o, false)));
    try { early(o, true); check("tdz", "missed"); } catch (e) { check("tdz", e.constructor.name); }
}

// Loops with several exits, and a hole or a different type part way.
function scan(list, o) {
    let sum = 0, last = null;
    for (let i = 0; i < list.length; ++i) {
        const it = list[i];
        if (it === null) continue;
        if (it.kind === o.stop) { last = it; break; }
        sum += it.w * o.scale + it.w;
        o.seen = it;
    }
    return sum + "," + (last && last.kind) + "," + (o.seen && o.seen.w);
}
{
    const item = (kind, w) => ({kind, w});
    const list = [item("a", 1), null, item("b", 2), item("c", -0), item("z", 9)];
    const o = {stop: "z", scale: 2, seen: null};
    check("scan", warm(() => scan(list, o), 1500));
    check("scan string", scan([item("a", 1), item("b", "2"), item("c", 3)], {stop: 0, scale: 1, seen: null}));
    try { scan([item("a", 1), , item("b", 2)], o); } catch (e) { check("scan hole", e.constructor.name, o.seen.w); }
    let reads = 0;
    const odd = {kind: "q", get w() { collect(); return ++reads; }};
    check("scan getter", scan([item("a", 1), odd, item("b", 2)], {stop: 0, scale: 3, seen: null}), reads);
}

// Conversions run once and in order, and a store can alias a read.
function order(o, p) {
    const a = o.n, b = p.n;
    p.n = a + b;
    return o.n * 2 - b + p.n;
}
{
    const o = {n: 4}, p = {n: 5};
    check("alias apart", warm(() => { o.n = 4; p.n = 5; return order(o, p); }));
    const same = {n: 7};
    check("alias same", order(same, same), same.n);
    const log = [];
    const num = (name, v) => ({valueOf() { log.push(name); collect(); return v; }});
    check("conversions", order({n: num("o", 1)}, {n: num("p", 2)}), log.join());
}

// Arguments stay separate from parameters in strict code and alias them in
// sloppy code, also after a write in the middle of the function.
function sloppy(a, o) { const x = o.v; a = x + 1; return arguments[0] + x; }
function strict(a, o) { "use strict"; const x = o.v; a = x + 1; return arguments[0] + x + a; }
check("arguments", warm(() => sloppy(1, {v: 5})), warm(() => strict(1, {v: 5})), sloppy("s", {v: "t"}), strict("s", {v: "t"}));

// Suspended frames keep their registers across a collection.
function* walk(o) {
    let n = o.a;
    for (;;) {
        const b = o.b, r = yield n + b;
        n = r + o.a + b;
        if (n > o.max) return n;
        o.b = b + 1;
    }
}
{
    const run = o => { const g = walk(o), seen = []; let s = g.next(); while (!s.done) { seen.push(s.value); collect(); s = g.next(s.value); } return seen.join() + "=" + s.value; };
    check("generator", warm(() => run({a: 1, b: 2, max: 60}), 200));
    check("generator exit", run({a: "1", b: 2, max: 60, get c() { return 0; }}).length > 0, run({max: 9, b: 1, a: 3}));
}
async function later(o) {
    let n = o.a;
    try {
        n += await o.b;
        n += (await o.c).v;
        return n;
    } catch (e) {
        return n + ":" + e.constructor.name;
    }
}

// An object allocated in the middle survives a collection in a later exit.
function build(o) {
    const pair = {l: o.a, r: [o.b, o.a]};
    const t = o.t;
    pair.l = t;
    const u = o.u;
    return pair.l + "|" + pair.r.join() + "|" + u;
}
{
    const o = {a: 1, b: 2, t: 3, u: 4};
    check("build", warm(() => build(o)));
    check("build exit", build({a: {toString: () => "A"}, b: "B", get t() { collect(); return "T"; }, get u() { collect(); return "U"; }}));
}

const o = {a: 1, b: 2, c: {v: 3}};
(async () => {
    for (let i = 0; i < 300; ++i) await later(o);
    check("async", await later(o), await later({a: 1, b: 2, c: null}), await later({a: "x", b: Promise.reject(new TypeError()), c: 0}));
    print(out.join("\n"));
})();

// A recursive builder called after an ordinary call. A missed branch must
// build the whole tree instead of retrying part of the caller.
(function () {
    const depth = 5;
    let calls = 0;
    function tree(n, tag) {
        if (n == 0) return { leaf: [n, 1, 2], text: 'key ' + tag };
        return { left: tree(n - 1, tag), right: tree(n - 1, tag) };
    }
    function size(t) { return t.leaf ? t.leaf.length : size(t.left) + size(t.right); }
    function insert(key) { calls++; return tree(depth, String(key)); }
    function shallow(key, n) { const s = String(key); const t = tree(n, s); return t; }
    let total = 0, wrong = 0, text = '';
    for (let i = 0; i < 1500; i++) {
        const t = insert(i), n = t ? size(t) : -1;
        total += n;
        if (n !== 96) wrong++;
        text = t.left.right.left.right.left.text;
        const u = shallow(i, i % 7 === 0 ? 2 : 0);
        total += u.leaf ? 1 : size(u);
    }
    print('recursive', calls, total, wrong, text);
})();
