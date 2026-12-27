"use strict";
function step(v, n) {
    if (v > n) return v - n;
    return v + n;
}
function triangular(count, seed) {
    let sum = seed;
    for (let i = 0; i < count; ++i) sum = step(sum, i);
    return sum;
}
function evaluate(x, y, z) {
    if (x === y) return -0;
    if (x < y) return !z ? x + y : x * y;
    if (z) return z > y ? z : y;
    return x - y;
}
function pick(x, a, b) { return x ? a : b; }
function sumValue(x, a, b) {
    const e = x ? a : b;
    return e + 3;
}
function isLess(x, y) { return x < y; }
function isEqual(x, y) { return x === y; }
function inverse(x) { return !x; }
function inspect(x, y, z) {
    const v = evaluate(x, y, z);
    return [v, Object.is(v, -0), pick(x, y, z), sumValue(x, y, z),
        isLess(x, y), isEqual(x, y), inverse(x)].join(" ");
}
const values = [-0, 0, 1, -1, 3.5, NaN, Infinity, -Infinity];
for (const x of values) {
    for (const y of values) for (const z of values) print(inspect(x, y, z));
    print(triangular(200, x));
}
for (const x of [true, false, "x", null, undefined, {}, 5n])
    print(inspect(x, 3, 4));
print(inspect("0", "5", "4"));
let effects = 0;
class Vector {
    constructor(x, y) { this.x = x; this.y = y; }
    add(p) { this.x += p.x; this.y += p.y; return this; }
    transfer(p) { this.x += p.x; p.x++; return this.x + p.x; }
    max() { if (this.x > this.y) return this.x; return this.y; }
    choose(n) { return n > 0 ? this.x : this.y; }
    branch(n) { if (n > 0) this.x++; else this.y++; return this.x; }
}
function mutate(a, b) { return a.add(b).max() + a.transfer(b) + a.branch(a.x); }
function read(a, i) { return a.choose(i); }
const left = new Vector(1, 2);
const right = new Vector(-3, 4);
for (let i = 0; i < 160; i++) {
    const s = mutate(left, i % 4 ? right : left);
    if (!(i % 8)) print(s, left.x, left.y, right.x, right.y);
    read(left, i - 80);
}
Object.defineProperty(left, "x", {
    get() { effects++; return 99; },
    set(value) { effects += value; }
});
for (let i = -5; i < 5; ++i) print(read(left, i), effects);
print(mutate(left, right), effects);
Object.defineProperty(right, "x", {get() { throw RangeError("skipped"); }});
print(read(right, -1));
try { print(read(right, 1)); } catch (e) { print(e.name); }
let uses = 0;
const observable = {valueOf() { ++uses; return 7; }};
for (let i = 0; i < 60; ++i) {
    print(sumValue(i & 1, observable, 4), uses);
    print(sumValue(i & 1, 4, observable), uses);
}

