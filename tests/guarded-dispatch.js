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

// A sort wrapper may keep its target and captures until a guard misses.
// Resume with the original arguments, then observe new captures even
// when the change occurs in a getter or during result conversion.
(function () {
    const rows = Array.from({length: 79}, (_, id) => ({keys: [id * 31 % 13, id], id}));
    function byKey(a, b, signs) {
        const x = a.keys, y = b.keys;
        for (let i = 0; i < x.length; ++i) {
            if (x[i] < y[i]) return -signs[i];
            if (x[i] > y[i]) return signs[i];
        }
        return 0;
    }
    const ascending = [1, 1];
    const reference = rows.slice().sort((a, b) => byKey(a, b, ascending));
    function exercise(mode) {
        let fn = byKey, direction = ascending, changed = false, resumed = false;
        function wrapper(a, b) { return fn(a, b, direction) }
        function sorted(values) {
            const out = values.sort(wrapper);
            if (!out.every((x, i) => x.id === reference[i].id)) throw Error("bad order");
        }
        for (let i = 0; i < 40; ++i) sorted(rows.slice());
        function change() {
            if (changed) return;
            changed = true;
            direction = [1, 1];
            fn = function (a, b, signs) {
                if (signs !== direction || arguments.length !== 3) throw Error("stale arguments");
                resumed = true;
                return byKey(a, b, signs);
            };
            if (typeof gc === "function") gc();
            if (mode === "throw") throw rows;
        }
        const input = rows.slice();
        if (mode === "convert") {
            fn = (a, b, signs) => ({valueOf() { change(); return byKey(a, b, signs) }});
        } else {
            input[17] = {id: 17, get keys() { change(); return rows[17].keys }};
        }
        try {
            sorted(input);
            if (mode === "throw" || !resumed) throw Error("expected callback");
        } catch (e) {
            if (mode !== "throw" || e !== rows) throw e;
        }
        sorted(rows.slice());
        print(mode, changed, resumed);
    }
    for (const mode of ["get", "throw", "convert"]) exercise(mode);
})();

// A missing key takes the array creation branch. Replaying an earlier
// counter update, trap or conversion would change the totals.
(function () {
    const has = Object.prototype.hasOwnProperty;
    let reads = 0, writes = 0, probes = 0, updates = 0, conversions = 0;
    function add(bag, key, item) {
        if (has.call(bag, key)) bag[key].push(item);
        else bag[key] = [item];
    }
    function counted(bag, key, item) {
        updates++;
        if (Object.hasOwn(bag, key)) bag[key].push(item);
        else bag[key] = [item];
    }
    function group(insert, bag, key, count) {
        for (let i = 0; i < count; i++) insert(bag, key, i);
    }
    const bag = {x: []};
    group(add, bag, "x", 1200);
    delete bag.x;
    Object.setPrototypeOf(bag, {x: [17]});
    group(add, bag, "x", 2);
    print(bag.x.join(), Object.getPrototypeOf(bag).x.join());

    const proxy = new Proxy(bag, {
        getOwnPropertyDescriptor(o, k) { probes++; return Reflect.getOwnPropertyDescriptor(o, k); },
        get(o, k) { reads++; return o[k]; },
        set(o, k, v) { writes++; o[k] = v; return true; }
    });
    group(add, proxy, "y", 4);
    group(counted, bag, "x", 1200);
    delete bag.x;
    group(counted, proxy, "x", 3);
    const key = { toString() { conversions++; return "y"; } };
    add(bag, key, 12);
    print(bag.x.join(), bag.y.join(), probes, reads, writes, updates, conversions);
})();

// Keep the receiver layout while changing the holder, its descriptors
// and the constructor's own prototype slot.
(function () {
    function Item() {}
    function read(o) { return o.cost; }
    function proto(fn) { return fn.prototype; }
    const first = Item.prototype;
    first.cost = 7;
    const item = new Item();
    let total = 0, hits = 0;
    for (let i = 0; i < 600; i++) {
        total += read(item);
        if (proto(Item) !== first) throw new Error("wrong initial prototype");
    }
    Item.prototype = {cost: 31};
    first.cost = 11;
    total += read(item);
    Object.setPrototypeOf(item, proto(Item));
    total += read(item);
    Object.defineProperty(first, "cost", {
        get() { hits++; return this === item ? 17 : 0; }
    });
    Object.setPrototypeOf(item, first);
    total += read(item);
    delete first.cost;
    print(total, hits, read(item), read(new Item()));
})();

// An unexpected branch can publish the callback that was passed into
// this call. Repeated successful calls must not change saved closures.
(function () {
    const saved = [];
    function apply(n, callback) {
        if (n < 0) {
            saved.push(callback);
            return 0;
        }
        return callback(n);
    }
    function use(x, n) {
        return apply(n, function (v) { return x + v; });
    }
    let sum = 0;
    for (let i = 0; i < 8; ++i) {
        for (let j = 0; j < 500; ++j) sum += use(i + j, j);
        use(i, -1);
        if (globalThis.gc) gc();
    }
    if (new Set(saved).size !== 8 || !saved.every((fn, i) => fn(3) === i + 3))
        throw Error("escaped callback");
    print(sum, saved.map(fn => fn(9)).join());
})();
