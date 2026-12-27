// Require exact narrowings, offsets, bounds and the order of the two sums.
"use strict";
function signed(v,p,n,a,b){
    do { a=(a+v[p++])|0; b=(b+a)|0; } while(--n);
    return [a,b,p,n].join(",");
}
function unsigned(v,p,n,a,b){
    do { a=(v[p++]+a)>>>0; b=(a+b)>>>0; } while(--n);
    return [a,b,p,n].join(",");
}
function mixed(v,p,n,a,b){
    do { a=(a+v[p++])^0; b=(a+b)>>>0; } while(--n);
    return [a,b,p,n].join(",");
}
function oldValue(v,p,n,a,b){
    do { b=(a+b)|0; a=(a+v[p++])|0; } while(--n);
    return [a,b,p,n].join(",");
}
function fractions(v,p,n,a,b){
    do { a=a+v[p++]; b=(b+a)|0; } while(--n);
    return [a,b,p,n].join(",");
}
function extra(v,p,n,a,b,other){
    do { a=(a+v[p++])|0; other-1; b=(a+b)|0; } while(--n);
    return [a,b,p,n].join(",");
}
function run(v,p,n,a,b) {
    print(signed(v,p,n,a,b), unsigned(v,p,n,a,b), mixed(v,p,n,a,b),
          oldValue(v,p,n,a,b), fractions(v,p,n,a,b));
}
const kinds=[Uint8Array,Int8Array,Uint16Array,Int16Array,Uint32Array,Int32Array,
             Uint8ClampedArray,Float32Array,Float64Array];
for (const C of kinds) {
    const data = new C(1207);
    for(let i=0; i<data.length; i++) data[i]=Math.imul(513937217,i+5)-0.25;
    const v = data.subarray(7,1197);
    for(let i=0; i<130; i++) {
        signed(v,i,1039,2147483340,-234570);
        unsigned(v,i,1039,2147483340,-234570);
        mixed(v,i,1039,2147483340,-234570);
    }
    for (const n of [1,2,3,4,7,8,9,15,16,17,23,24,31,32,63,64,79,112,231,807,1189,1190,1191]) {
        for (const p of [0,1,7,-1]) run(v,p,n,4294967295,2147483647);
    }
    for (const seed of [NaN,0.25,Infinity,-0, -2147483649,4294967297,2**54]) {
        run(v,9,114,seed,seed);
    }
    run(v,1.5,124,33,77);
    run(v,-0,35,33,77);
    run(new C(new SharedArrayBuffer(128)),0,11,-1,55);
    const buffer=new ArrayBuffer(256,{maxByteLength:512});
    const dynamic = new C(buffer);
    dynamic.fill(5);
    run(dynamic,0,19,100,0);
    buffer.resize(32);
    run(dynamic,0,37,41,0);
    const detached = new C(96);
    detached.buffer.transfer();
    run(detached,3,5,7,11);
}
let calls = "";
const observed={get 0(){ calls+="a"; return 3; },get 1(){ calls+="b"; return 4; }};
run(observed,0,2,0,0);
const side={valueOf(){ calls+="c"; return 7; }};
const small=new Int16Array([7,33,44,55,66]);
for (let i=0;i<120;i++) extra(small,0,4,12,19,2);
print(extra(small,0,4,12,19,side),signed(small,0,5,side,543),calls);
for (const obj of [new BigInt64Array(3), {get 2(){throw 11;}}, new Proxy(small,{})]) {
    try { print(signed(obj,0,3,33,42)); } catch(e){print(e.name || e);}
}

function toEnd(v,i,k) {
    let a=0x7fffffff,b=0xfedcba98;
    while(i<k) { a=(a+v[i++])|0; b=(b+a)>>>0; }
    return [i,a,b].join(",");
}
function inclusive(v,i,k) {
    let a=618,b=-1;
    for(;i<=k;++i) { a=(a+v[i])>>>0; b=(b+a)|0; }
    return [i,a,b].join(",");
}
function all(v,i) {
    let a=-803,b=0x7fffffff;
    while(i<v.length) { a=(a+v[i++])|0; b=(a+b)|0; }
    return [i,a,b].join(",");
}
for (const C of kinds) {
    const v=new C(563);
    for (let i=0;i<563;i++) v[i]=Math.imul(332471597,i+7);
    for(let i=0;i<130;i++) {
        toEnd(v,i,510); inclusive(v,i,519); all(v,i);
    }
    for(const k of [-1,0,1,7,8,9,31,255,256,399,520,562,563,564,565,0.5,12.25,NaN,"36",null]) {
        for(const i of [-1,0,1,23,562]) print(toEnd(v,i,k),inclusive(v,i,k));
    }
    for(const i of [0,1,17,555,562,563,564]) print(all(v,i));
    let gets=0;
    Object.defineProperty(v,"length",{get() {
        if (++gets===4) v[5]=99;
        return 7;
    }});
    print(all(v,0),gets);
}
let limitReads=0;
const late={valueOf(){++limitReads;return 3}};
print(toEnd(small,0,late),inclusive(small,1,late),limitReads);
const original = Object.getPrototypeOf(Uint16Array.prototype);
const saved = Object.getOwnPropertyDescriptor(original,"length");
let reads=0;
try {
    Object.defineProperty(original,"length",{configurable:true,get(){++reads;return 4}});
    print(all(new Int32Array([7,8,9,10,11]),0),reads);
} finally {Object.defineProperty(original,"length",saved);}

