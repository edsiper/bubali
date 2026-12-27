// The same layout can occur on unrelated arguments and nested receivers.
// Reorder fields after warmup and let getters mutate the second receiver.
"use strict";
function blend(p, q) { return p.z * 2 + q.x + p.x - q.y + p.y; }
function mix(p, q) { return blend(p, q); }
function pick(p) { return p.ok ? p.left.x + p.right.y + p.left.y + p.right.x : -1; }
function read(p) { return pick(p); }
function store(p, x, y) { p.x = x; p.y = y; return p.z; }
function put(p, x, y) { return store(p, x, y); }
function keyOrder(value, fields) {
    const p = {};
    for (const k of fields) p[k] = value + k.charCodeAt(0);
    return p;
}
function show(value) {
    return Object.is(value, -0) ? "-0" : String(value);
}
function report(p, q) {
    const pair = {ok:true, left:p, right:q};
    try { print("mix", show(mix(p, q)), show(mix(q, p)), show(read(pair))); }
    catch (e) { print("read", e.name); }
    try { print("put", show(put(p, 77, -0)), show(p.x), show(p.y)); }
    catch (e) { print("write", e.name, show(p.x), show(p.y)); }
}
const a = { x:3, y:5, z:7 }, b = { x:13, y:17, z:19 };
const base = {ok:true, left:a, right:b};
for (let i=0; i<420; ++i) {
    if (mix(a,b) !== 18 || read(base) !== 38 || put(a,3,5) !== 7) throw Error("training");
}
for (const keys of ["xyz","zyx","xzy","x","abxyzc","zabcxy","yabczx","abc","xyzabcdefgh"]) {
    for (const other of ["xyz","zyx","yz","zxyab","xyzabcdefgh"]) {
        const p = keyOrder(1, keys), q = keyOrder(11, other);
        report(p,q);
        report(q,q);
        delete p.y;
        p.y = -21;
        report(p,q);
        report(Object.seal(p),q);
        report(Object.freeze(p),q);
    }
}
for (const v of [undefined,null,NaN,Infinity,"6",{},1n,Symbol("k")]) {
    const p = {x:3,y:v,z:7};
    report(p,b);
}
let log = [];
const g = {get z(){ log.push("z"); b.x=47; return 7; },
    get x(){log.push("x");return 3;},set x(v){log.push("sx"+v);},
    get y(){log.push("y");return 5;},set y(v){log.push("sy"+v);}};
report(g,b);
print(log.join(","),b.x);
log = [];
const proxy = new Proxy({x:1,y:2,z:3}, {
    get(t,k){log.push("get"+k);return t[k];},
    set(t,k,v){log.push("set"+k); t[k]=v; return true;}
});
report(proxy,b);
print(log.join(","));
const old = {x:0,y:1,z:2};
for (let i=0; i<500; ++i) {
    put(old,{i},[i+1]);
    if (old.x.i!==i || old.y[0]!==i+1) throw Error("stale field");
}
print(old.x.i,old.y[0],read({ok:false,left:null,right:undefined}));
