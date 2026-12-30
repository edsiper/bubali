// Optimized stores must retain young references and resume exactly once
// when a receiver or one of its prototypes changes after warm-up.
"use strict";

function Point(n) { this.id = n }
function populate(state, n, value) {
    const point = new Point(n);
    state.count++;
    state.point = point;
    point.left = value;
    point.x = n;
    point.right = value;
    point.y = n + 1;
    return point;
}
function make(n) { return populate(state, n, {key: n}) }

const state = {count: 0, point: null};
const roots = [{}, Object.create(null), {}, Object.create(null)];
const links = roots.map(p => Object.create(p));
const prototypes = links.map(p => Object.create(p));
for (let i = 0; i < 1500; ++i) {
    Point.prototype = prototypes[i % 4];
    const point = make(i);
    if (point !== state.point || point.left !== point.right ||
        point.left.key !== i || point.x !== i || point.y !== i + 1) {
        throw Error("wrong field");
    }
}
for (let i = 0; i < 4; ++i) {
    const name = ["left", "x", "right", "y"][i];
    Point.prototype = prototypes[i];
    Object.defineProperty(roots[i], name, {
        set(value) {
            if (this !== state.point) throw Error("wrong receiver");
            print(name, typeof value === "number" ? value : value.key,
                  this.id, Object.keys(this).join(), state.count);
            if (typeof gc === "function") gc();
            throw "stop";
        },
        configurable: true
    });
    try {
        make(2000 + i);
        throw Error("setter skipped");
    } catch (e) {
        if (e !== "stop") throw e;
    }
    delete roots[i][name];
    print(make(3000 + i).right.key, state.count);
}

function replacePair(o, a, b) {
    o.left = a;
    o.right = b;
    return o.left;
}
function update(o, pair) { return replacePair(o, pair.a, pair.b) }
const old = state.point;
for (let i = 0; i < 800; ++i) update(old, {a: {n: i}, b: {n: -i}});
for (let i = 1; i <= 5; ++i) {
    if (typeof gc === "function") gc();
    update(old, {a: {n: i}, b: {n: -i}});
    if (typeof gc === "function") gc({type: "minor"});
    print(old.left.n, old.right.n);
}

function append(a, value) { return a.push(value) }
function batch(a, value) { return a.push(value, 2, value, 4) }
const items = [];
for (let i = 0; i < 700; ++i) {
    const item = {i};
    const n = append(items, item);
    if (batch(items, item) !== n + 4 || items[n] !== item || items[n + 2] !== item)
        throw Error("partial push");
}
items.length = 0;
if (typeof gc === "function") gc();
print(batch(items, {i: 99}), append(items, {i: 100}));
if (typeof gc === "function") gc({type: "minor"});
print(items.map(x => x.i || x).join());

const proto = Object.create(Array.prototype);
Object.defineProperty(proto, "2", {
    set(value) { print("setter", value, this.length); throw "stop" }
});
const interrupted = Object.setPrototypeOf([0], proto);
try { batch(interrupted, "first") } catch (e) {
    if (e !== "stop") throw e;
}
print(interrupted.length, interrupted.join());
for (const a of [Object.seal([1]), Object.freeze([]), Object.preventExtensions([2])]) {
    try { append(a, 3) } catch (e) { print(e.name, a.length) }
}
items.push = function (value) { return this === items && value };
print(batch(items, 77), append(items, 88), items.length);
