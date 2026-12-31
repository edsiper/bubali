"use strict";
function down(a, v, i) { while (i--) { if (a[i] === v) break; } return i; }
function pre(a, v, i) { while (--i >= 0) if (v === a[i]) return i; return i; }
function rev(a, v, i) { for (; i >= 0; --i) if (a[i] === v) break; return i; }
function first(a, v, i) { for (; i < a.length; i++) if (a[i] === v) break; return i; }
function capped(a, v, i, n) { for (; i < n; ++i) if (v === a[i]) return i; return i; }
function uniq(a) {
    const seen = [];
    outer: for (const v of a) {
        let i = seen.length;
        while (i--) if (seen[i] === v) continue outer;
        seen.push(v);
    }
    return seen;
}
function index(x) { return Object.is(x, -0) ? "-0" : typeof x === "bigint" ? x+"n" : x; }
function exercise(a, v, start) {
    print(index(down(a,v,a.length)), index(pre(a,v,a.length)),
        index(rev(a,v,a.length-1)), index(first(a,v,start)), index(capped(a,v,start,a.length)));
}
const token = {}, symbol = Symbol("s"), big = 10n ** 30n;
const values = [0, -0, 2.5, NaN, undefined, null, true, "abc", "ä".repeat(67),
    "雪", 5n, big, token, symbol, 1/0, -1/0];
const dense = Array.from({length: 311}, (_,i)=>values[i%values.length]);
for(let i = 0; i < 100; ++i) {
    if (down(dense,NaN,dense.length) !== -1 || first(dense,NaN,0) !== dense.length)
        throw Error("NaN is never strictly equal");
    rev(dense,token,dense.length-1);
    capped(dense,symbol,0,dense.length);
    pre(dense,null,dense.length);
}
for (const v of values.concat([{},Symbol("s"),"ä".repeat(67),BigInt(String(big)), -9n])) {
    exercise(dense, v, -0);
    exercise(dense, v, 170);
}
print(uniq(dense).map(x=>String(x)).join("|"));
for (let n = 0; n < 39; ++n) {
    const a = Array.from({length:n},(_,i)=>i);
    if(n) delete a[(n / 2)|0];
    exercise(a,undefined,0);
    exercise(a,-1,0);
    exercise(a,0,-0);
    exercise(a,n-1,0);
}
const log = [];
const sparse = [1,2,3,4];
sparse[7012] = 9;
Object.defineProperty(sparse,78,{get(){log.push("g");sparse[4000]=8;return 1}});
exercise(sparse,8,0);
print(log.join());
const proto = Object.create(Array.prototype);
Object.defineProperty(proto,1,{get(){log.push("p");return 22}});
const holes = [0,,4,6];
Object.setPrototypeOf(holes,proto);
exercise(holes,22,0);
exercise(holes,undefined,0);
const proxy = new Proxy([1,2,3],{get(t,k){log.push(k);return t[k]}});
exercise(proxy,2,0);
print(log.join());
exercise(Uint8Array.of(1,2,3,4),3,0);
exercise("123456","4",0);
exercise({length:5, 0:"first", 3:"last"},"last",0);
const special = [1,2,3];
special[-1] = -2;
special[1.5] = 19;
print(first(special,-2,-1),rev(special,19,2.5),down(special,2,3n).toString());
print(index(rev(special,1,-0)),index(first(special,1,-0)),capped(special,undefined,2,5));
const from = {valueOf(){log.push("v");return 3}};
print(down(special,2,from),pre(special,2,from),log.join());
function changing(a,v) {
    const found=[];
    for (let i=0; i<a.length; ++i) {
        if (a[i] === v) {
            found.push(i);
            if (i === 2) { v = 4; a.push(4); }
            else if (i === 4) a[6] = 4;
        }
    }
    return found;
}
print(changing([0,1,2,3,4,5,6,7],2).join());
function withEffects(a,v,n){
    let count=0;
    while(n--){ if(a[n]===v)break; count++; }
    return [count,n].join();
}
print(withEffects(dense,token,dense.length),withEffects(dense,{},dense.length));
function later(a,n){while(n--){if(a[n]===unavailable)break}let unavailable=1}
try { later(dense,4); } catch(e) { print(e.name); }
function fixed(a,v){const n=a.length;while(n--){if(a[n]===v)return n}}
try { fixed(dense,"abc"); } catch(e) { print(e.name); }

// A negative result for a growing list is only valid while every
// element of the old prefix is unchanged. Equal text can have new storage.
(function () {
    function find(a, key) {
        for (let i = a.length; i--; ) if (a[i] === key) return i;
        return -1;
    }
    let hits = 0, reads = 0;
    for (let round = 0; round < 16; ++round) {
        const a = [];
        for (let j = 0; j < 105; ++j) {
            const key = "property:" + round + ":" + j;
            if (find(a, key) !== -1) throw Error("unexpected hit");
            a.push(key);
            if (j < 7) continue;
            const at = (17 * j + round) % j, old = a[at];
            const other = key + "-other";
            if (find(a, other) !== -1) throw Error("stale result");
            a[at] = ("##" + other + "!").slice(2, -1);
            if (find(a, other) !== at) throw Error("changed prefix");
            hits += at;
            a[at] = old;
            if (j === 55 && typeof gc === "function") gc();
        }
        Object.defineProperty(a, 18, {get() { ++reads; return "other"; }});
        if (find(a, "other") !== 18) throw Error("getter");
    }
    print(hits, reads);
})();
