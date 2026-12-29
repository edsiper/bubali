"use strict";

function Pair(x, y) { this.x = x; this.y = y; }
function scale(p, k) {
    const r = new Pair(0, 0);
    r.x = p.x * k;
    r.y = p.y * k;
    return r;
}
function sum(a, b) {
    const r = new Pair(0, 0);
    r.x = a.x + b.x;
    r.y = a.y + b.y;
    return r;
}
function mix(a, b) { return sum(scale(a, 2), scale(b, 3)); }
function run(a, b, n) {
    let v;
    for (let i = 0; i < n; i++) v = mix(a, b);
    return v;
}

// The second input changes the prototype between construction and the
// final write. Only the result of sum should see the new setter.
const a = {x: 5, y: 9}, b = {x: 8, y: 3}, original = Pair.prototype;
const first = run(a, b, 700);
const written = [];
let gets = 0, saved;
const changed = {
    set y(v) { saved = this; this.raw = v + 1; written.push(v); },
    get y() { return this.raw; }
};
Object.defineProperty(b, "y", {get() {
    gets++;
    Pair.prototype = changed;
    if (typeof gc === "function") gc();
    return 7;
}});
const last = run(a, b, 1);
print(first.x, first.y, last.x, last.y, gets, written.join(), saved === last);

// A write through a different argument may change the constructor on
// each trip. Never run a setter for a loop with no iterations.
function project(box, p, n) {
    let total = 0;
    for (let i = 0; i < n; i++) {
        box.prototype = i & 1 ? changed : original;
        total += scale(p, i).y;
    }
    return total;
}
function repeat(box, n) { return project(box, a, n); }
Pair.prototype = original;
const box = {prototype: null};
for (let i = 0; i < 500; i++) repeat(box, 6);
written.length = 0;
print(repeat(Pair, 0), written.length, repeat(Pair, 4), written.join());
Pair.prototype = original;

// An initialized local following the temporary can be read from its
// original slot. A TDZ error must occur after the first argument.
function take(p, k) { return p.x + p.y + k; }
function batch(n, k) {
    let v = 0;
    for (let i = 0; i < n; i++) v += take(scale(a, i), k);
    return v;
}
function late(n, fail) {
    let v = 0;
    for (let i = 0; i < n; i++) {
        if (fail && i === n - 1) return take(scale(a, i), k);
        const k = 5;
        v += take(scale(a, i), k);
    }
    return v;
}
print(batch(720, 3), late(750, false));
written.length = 0;
Pair.prototype = changed;
try { late(2, true); } catch (e) { print(e.name, written.join()); }
Pair.prototype = original;

// A read of src.x can move before the first iteration only while the
// two inputs are distinct. On a miss, a getter sees the preceding store.
function accumulate(dst, src, n) {
    let t = 0;
    for (let i = 0; i < n; i++) {
        dst.x = i;
        t += src.x * 4 + src.y / 2;
    }
    return t;
}
function add(dst, src, n) { return accumulate(dst, src, n); }
const dst = {x: 0, y: 4}, src = {x: 10, y: 4}, seen = [];
for (let i = 0; i < 600; i++) add(dst, src, 11);
print(add(dst, dst, 11), add(src, src, 8), add(dst, src, 11));
Object.defineProperty(src, "x", {get() { seen.push(dst.x); return dst.x; }});
print(add(dst, src, 0), seen.length, add(dst, src, 4), seen.join());

// The bias read accepts both layouts. The conditional write only trained
// on the first. A late store must leave the unrelated q slot intact.
function update(row, extra, value) {
    let total = 0;
    for (let i = 0; i < 4; i++) {
        if (extra) row.y = value;
        row.x = i;
        total += row.bias;
    }
    return total;
}
function fill(row, extra, value) { return update(row, extra, value); }
const one = {x: 0, y: null, bias: 2}, two = {x: 0, q: 7, bias: 3};
for (let i = 0; i < 500; i++) fill(i % 2 ? one : two, i % 2 === 1, null);
print(fill(two, true, {id: 11}), two.x, two.q, two.y.id);
