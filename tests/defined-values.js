"use strict";
function reduceAll(values) {
    let sum = 0;
    for (let v of values) {
        if (v !== undefined) sum = ((sum ^ v) + 3) | 0;
    }
    return sum;
}
function count(values) {
    let n=0;
    for(let v of values) if(v != undefined)n++;
    return n;
}
function hash(values) {
    let n = 7;
    for(let v of values) n=(n*23+v)|0;
    return n;
}
function hidden(values,undefined) {
    let sum = 0;
    for (const item of values) if (item !== undefined) sum = (sum + item) | 0;
    return sum;
}
function show(a) {
    print(reduceAll(a), count(a), hash(a), hidden(a, 1));
}
let base=[1,2,4,8,16,32,64,128,256,512,1024];
for (let i=0;i<700;++i) {
    reduceAll(base);
    count(base);
    hash(base);
    hidden(base, 1);
}
for (const value of [undefined,null,true,"7",{},NaN,1.4,4294967297,-0,1/0,-1/0]) {
    const a=base.slice();
    a[5]=value;
    show(a);
}
for (const a of [[],[1,2,,4], new Float64Array(base), new Uint32Array(base), base, new Set(base), "123"])show(a);
let hits=0;
const changed=base.slice();
Object.defineProperty(changed,"3",{get(){hits++;return 87;}});
show(changed);
print(hits);
const it=base.values();
it.next();
const str={ [Symbol.iterator](){return it;} };
print(reduceAll(str),it.next().done);
const result=[];
function* stream() {try { yield 1;yield 2;yield 3n; yield 4;} finally {result.push(88);} }
try { reduceAll(stream()); } catch(e) {result.push(e.name);}
print(result.join());
const a = base.slice();
a[5]={valueOf(){hits++;a[6]=1100;return 98;}};
print(reduceAll(a),hits);
const b = base.slice();
b[2] = {valueOf(){hits++;b.length=3;return 1;}};
print(reduceAll(b),hits);
const big = Array.from({length:1025},(_,i)=>i%41);
big[1001]=undefined;
show(big);
