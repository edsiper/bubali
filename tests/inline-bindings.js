// Shared function code with independent lexical cells and changing inputs.
let multiplier = 3;
function factory(offset) {
    const config = { inner: { n: 2 } };
    return {
        set(x) { offset = x; },
        change(x) { config.inner = x; },
        op(x) { return x * multiplier + offset + config.inner.n; },
        label() { return offset; }
    };
}
const first = factory(11), second = factory(-5);
function read(fn, x) { return fn(x); }
function sample(s) { return s.list.length + s.item.value; }
function lookup(p) { return p.n.x; }
function aliases(p, q) { p.x = 99; return q.n.x; }
const simple = { list: [1,2], item: { value: 3 } };
const g = {};
let hits = 0;
Object.defineProperty(g, "x", { get() { return 13 + ++hits; } });
let shared = { x: 51 };
const nested = { n: shared };
const arr = [simple, { list: "Z😀", item: { value: 8 } }, { list: { length: 13 }, item: { value: 11 } }];
for (let i = 0; i < 1000; ++i) {
    const f = i % 2 ? first : second;
    multiplier = i % 7 + 1;
    if (i % 37 === 17) f.change({ n: i });
    if (i % 37 === 23) f.change({ get n() { hits++; return i; } });
    if (i % 31 === 3) f.set(i);
    const o = i % 23 === 2 ? { n: g } : nested;
    const a = arr[i % 3];
    print(f.op(i), read(f.op, -i), sample(a), lookup(o), aliases(shared, o), f.label(), hits);
    shared.x = i;
}
let side = 0;
Object.defineProperty(globalThis, "bonus", { configurable: true, writable: true, value: 9 });
function use(x) { return x + bonus; }
for (let i = 0; i < 240; ++i) {
    if (i === 55) Object.defineProperty(globalThis, "bonus", { get() { return ++side; } });
    if (i === 140) Object.defineProperty(globalThis, "bonus", { value: 11, writable: true });
    if (i === 190) delete globalThis.bonus;
    try { print(use(i), side); } catch (e) { print(e.name); }
}
// Don't elide access to an uninitialized binding when the inlined
// closure has the same code as another, already initialized closure.
function capture(tdz) {
    const f = () => value;
    if (tdz) return f;
    let value = 8;
    return f;
}
const ok = capture(false), bad = capture(true);
for (let i = 0; i < 100; i++) {
    const get = i % 7 ? ok : bad;
    try { print(get()); } catch (e) { print(e.name); }
}
for (const v of ["value", 0n, true, null, undefined, {x: 5}]) {
    first.set(v);
    print(first.label() === v);
}

// Switching between globals and separate closure cells must preserve
// the actual closure, even when the global slot table moves.
let scaleA = 4, scaleB = 6;
function kernel(p, q) {
    return function(x) {
        return x * scaleA + p - scaleB * q;
    };
}
function decision(p, q) {
    return function(x) {
        const z = scaleB + p - scaleA + q;
        if (z > x) return z + q;
        return x + p;
    };
}
const k1 = kernel(10, 4), k2 = kernel(-4, 7);
const d1 = decision(12, 1), d2 = decision(8, 3);
function compute(fn, n) { return fn(n); }
function choose(fn, n) { return fn(n); }
for(let j = 0; j < 320; j++) {
    scaleA = j%7;
    scaleB = j%19;
    if (j === 188) for (let i=0; i<180; ++i) globalThis["new_slot_"+i]=i;
    print(compute(j&1 ? k1 : k2,j), choose(j&2 ? d1 : d2,j%16));
}
scaleB = {valueOf(){hits++;return 100;}};
print(compute(k1,1),choose(d2,3),hits);
