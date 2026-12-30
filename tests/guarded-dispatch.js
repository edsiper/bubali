// Replacement getters, stores and callbacks must see the same receiver
// and arguments after the native guards stop matching.
"use strict";

function Bag(items) { this.items = items }
Bag.prototype.size = function () { return this.items.length };
function size(bag) { return bag.size() }
const bag = new Bag([]);
for (let i = 0; i < 500; ++i) {
    bag.items.push(i);
    if (size(bag) !== i + 1) throw Error("stale length");
}
let lengths = 0;
for (const items of [
    new Array(0xffffffff), "abc", new Uint8Array(3),
    {get length() { return ++lengths }},
    new Proxy([], {get(target, key) {
        if (key !== "length") throw Error(key);
        return ++lengths;
    }}),
    null
]) {
    bag.items = items;
    try { print(size(bag), size(bag)) } catch (e) { print(e.name) }
}

function names(o, edit) {
    let text = "";
    for (const key in o) {
        text += key;
        if (edit && key === "a") {
            delete o.b;
            o.d = 4;
        }
    }
    return text;
}
for (let i = 0; i < 300; ++i) {
    if (names({a: 1, b: 2, c: 3}, false) !== "abc") throw Error("bad keys");
}
print(names({a: 1, b: 2, c: 3}, true));
const bare = Object.assign(Object.create(null), {a: 1, b: 2, c: 3});
print(names(bare, true));
const shadow = Object.assign(Object.create({b: 1}), {a: 1, b: 2, c: 3});
print(names(shadow, true));

const data = Array.from({length: 33}, (_, i) => ({key: i * 19 % 7, index: i}));
let nested, recurse = false, fail = false;
function compare(a, b) {
    if (this !== undefined || arguments.length !== 2) throw Error("bad call");
    if (recurse) {
        recurse = false;
        if (typeof gc === "function") gc();
        nested = data.slice().sort(compare);
    }
    if (fail && a.key !== b.key) throw a;
    return a.key - b.key;
}
function order() { return data.slice().sort(compare).map(x => x.index).join() }
for (let i = 0; i < 80; ++i) order();
recurse = true;
print(order(), nested.map(x => x.index).join());
fail = true;
try { order() } catch (e) { print(data.includes(e)) }
fail = false;
print(order());

// Changing an inherited link must invalidate both a positive read and
// a missing-property transition, even if the receiver layout survives.
const root = {x: 1}, middle = Object.create(root), parent = Object.create(middle);
let saved;
function update(o, n) {
    o.y = n;
    return o.x + o.y;
}
for (let i = 0; i < 500; ++i) {
    if (update(Object.create(parent), i) !== i + 1) throw Error("bad transition");
}
Object.setPrototypeOf(middle, {
    x: 10,
    set y(value) { saved = this; this.z = value * 2 },
    get y() { return this.z }
});
const after = Object.create(parent);
print(update(after, 3), after === saved, Object.hasOwn(after, "y"));
Object.setPrototypeOf(middle, null);
print(update(Object.create(parent), 4));

// Check all enclosing prototypes before publishing a new nested array.
function List(values) { this.values = values }
function Slot(list, key) { this.list = list; this.key = key }
function make(key) { return new Slot(new List(new Array()), key) }
function batch(start) {
    let result;
    for (let i = 0; i < 10; ++i) result = make(i + start);
    return result;
}
for (let i = 0; i < 100; ++i) batch(i);
const old = batch(100);
old.list.values.push(1);
print(old.list.values.length, batch(101).list.values.length);
const writes = [];
Object.defineProperty(Slot.prototype, "key", {
    set(value) { writes.push([this, this.list.values, value]) }
});
const fresh = batch(200);
print(writes.length, writes[9][0] === fresh, writes[9][2],
      writes[0][1] !== writes[1][1], writes[9][1] === fresh.list.values);
