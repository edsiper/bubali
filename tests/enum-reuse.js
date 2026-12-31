// Exhausted for-in records can be reused. Unfinished ones must stay intact.
"use strict";
const collect = globalThis.gc || (() => {});
const log = [];
function keys(o) { let s = ""; for (const k in o) s += k + "=" + o[k] + ";"; return s; }
function nested(a, b) {
    let s = "";
    for (const x in a) { s += x; for (const y in b) s += y + b[y]; for (const z in b) { s += z; if (z === "q") break; } }
    return s;
}
function tree(o, d) {
    let s = "";
    for (const k in o) { s += "(" + k; if (d) s += tree(o, d - 1) + tree({z: d}, d - 1); s += ")"; }
    return s;
}
function* walk(o) { for (const k in o) { yield k; keys({a: 1, b: 2}); } }
function interleave(a, b) {
    let s = ""; const p = walk(a), q = walk(b);
    for (;;) { const m = p.next(), n = q.next(); if (m.done && n.done) return s; s += m.value + "/" + n.value + ","; }
}
function mutate(i) {
    const o = {a: 1, b: 2, c: 3, d: 4}; let s = "";
    for (const k in o) {
        s += k;
        if (k === "a" && i % 3 === 0) delete o.c;
        if (k === "b" && i % 4 === 0) o.e = 5;
        if (k === "b" && i % 5 === 0) Object.setPrototypeOf(o, {c: 9, w: 1});
        s += keys(o).length;
    }
    return s;
}
function thrown(o, stop) {
    let s = "";
    try { for (const k in o) { s += k; keys(o); if (k === stop) throw k; } } catch (e) { s += "!" + e; }
    return s + keys(o);
}
function labelled(a, b) {
    let s = "";
    outer: for (const x in a) { for (const y in b) { s += x + y; if (y === "p") continue outer; } }
    return s;
}
const one = {a: 1, b: 2, c: 3}, two = {p: 1, q: 2, r: 3}, bare = Object.assign(Object.create(null), {n: 1, m: 2});
let h = 0;
const mix = s => { for (let i = 0; i < s.length; i++) h = (h * 31 + s.charCodeAt(i)) | 0; };
for (let i = 0; i < 4000; i++) {
    const r = [keys(i % 7 ? one : bare), nested(one, two), tree(one, 2), interleave(one, two), mutate(i),
        thrown(two, i % 2 ? "q" : "none"), labelled(one, two), keys({}), keys([5, 6]), keys("xy")];
    r.forEach(mix);
    if (i % 500 === 0) { collect(); log.push(r.join("|")); }
}
const big = {}; for (let i = 0; i < 90; i++) big["k" + i] = i;
print(log.join("\n")); print(h); print(keys(big).length, keys(one), keys(bare));
const child = {own: 1, __proto__: {up: 2}}; print(keys(child), nested(child, one));
