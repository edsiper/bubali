// Every result and every entry pair is independently mutable. Alternate
// array and view lengths across the small decimal string boundary.
"use strict";
const saved = [];
function inspect(seq) {
    const keys = Object.keys(seq);
    const values = Object.values(seq);
    const pairs = Object.entries(seq);
    const n = keys.length;
    if (n) {
        keys[n - 1] = "edited";
        values[0] = "value";
        pairs[0][0] = "key";
        pairs[0][1] = "item";
    }
    const next = Object.keys(seq);
    print(n, next[0], next[511], next[512], next[n - 1],
          Object.values(seq)[0], JSON.stringify(Object.entries(seq)[0]));
    saved.push(keys);
}
for (const n of [0, 2, 8, 511, 513, 20, 1024, 512, 65]) {
    const a = Array.from({length:n}, (_, i) => i + 7);
    inspect(a);
    inspect(new Uint16Array(a));
    if (n >= 8) {
        delete a[1];
        Object.defineProperty(a, 3, {enumerable:false});
        a[n * 2] = 61;
        a.label = 4;
        inspect(a);
    }
}
print(saved.every(a => !a.length || a[a.length - 1] === "edited"));
inspect(Object.freeze([8, 9, 10]));
inspect({a:1, b:4, c:3, d:9, e:7, f:5});
inspect({a:1, 22:9, b:3, 1:4, "01":5, [Symbol()]:99});
inspect({4294967295:9, 4294967294:8, 0:1, 512:2});

// A getter can remove or hide later entries. Keys never invokes it.
for (const operation of [Object.keys, Object.values, Object.entries]) {
    const log = [];
    const a = [5, 6, 7, 8];
    Object.defineProperty(a, 0, {get() {
        log.push("get");
        delete a[1];
        Object.defineProperty(a, 2, {enumerable:false});
        return 55;
    }});
    print(JSON.stringify(operation(a)), log);
}

// A proxy can have a descriptor trap without an ownKeys trap.
const events = [];
const proxy = new Proxy([10, 20, 30], {
    getOwnPropertyDescriptor(o, k) {
        events.push("d" + k);
        const d = Reflect.getOwnPropertyDescriptor(o, k);
        if (k === "1") d.enumerable = false;
        return d;
    },
    get(o, k) { events.push("g" + k); return o[k]; }
});
print(Object.keys(proxy), Object.values(proxy), events);

// Retain callback keys after temporary formatting storage is reset.
const seen = [];
const text = JSON.stringify(new Array(515).fill(1), (k, v) => { seen.push(k); return v; });
const parsed = JSON.parse(text, (k, v) => { seen.push(k); return v; });
print(seen.length, seen[512], seen[513], seen[1030], parsed.length);

// A name outside the retained prefix must still be independent of
// subsequent calls and of any change to the source array.
const large = new Array(33004).fill(0);
const oldNames = Object.keys(large);
const viewNames = Object.keys(new Uint8Array(large.length));
large.length = 7;
oldNames[32768] = "edited";
const decimal = [510, 511, 512, 999, 1000, 9999, 10000, 32767, 32768, 33003];
print(decimal.map(i => oldNames[i]).join(), decimal.map(i => viewNames[i]).join());
