"use strict";
function forward(x,y){return x+y}
function reversed(x,y){return y+x}
function apply(fn,x,y){try{return fn(x,y)}catch(e){return e.name}}
const visits = [];
const unusual = {
    [Symbol.toPrimitive](hint) {visits.push("custom/"+hint);return 6}
};
const ordinary = {
    valueOf(){visits.push("value");return this},
    toString(){visits.push("string");return "chosen"}
};
const abrupt = {valueOf(){visits.push("throw");throw new RangeError("abrupt")}};
const values = [
    0,1,9,10,99,100,-123456789,1073741823,-1073741824,
    -0,1073741824,-1073741825,2**32,Number.MAX_SAFE_INTEGER,
    1e22,1/3,NaN,Infinity,-Infinity,1n,Symbol(),true,false,
    undefined,null,ordinary,unusual,abrupt,new String("boxed"),new Number(1)
];
let prefix="💡", suffix=">";
const records=[];
for(let i=0;i<2200;i++){
    const n=(i*899233)&0x3fffffff;
    const int=i&1?n:-1-n;
    prefix=forward(prefix,int);
    suffix=reversed(suffix,int);
    if(i%200===0)records.push([prefix,suffix]);
    if(i%19===0)print(int,forward("𐂂",int),reversed("",int),forward("a".repeat(i%29),int));
}
for (const [l,r] of records) print(l.length,r.length,l.slice(-21),r.slice(0,24));
for(const v of values)print(apply(forward,"💡",v),apply(reversed,"\udfff",v),visits.splice(0).join());
for(const x of [unusual,ordinary,abrupt])for(const y of [ordinary,unusual,abrupt]){
    print(apply(forward,x,y),visits.splice(0).join(),apply(reversed,x,y),visits.splice(0).join());
}

// Several prefixes have equal byte lengths and different UTF-16 lengths.
function both(s, n) { return [s + n, n + s]; }
let checksum = 0;
const names = ["abc", "aé", "aXY", "a💡", "b".repeat(22), "b".repeat(23)];
for (let i = 0; i < 2400; ++i) {
    const s = names[i % names.length];
    const n = (i >> 3) - 150;
    const [a,b] = both(s, n);
    if (a !== s.concat(n) || b !== String(n).concat(s)) throw Error(i);
    checksum += a.length + b.length + a.charCodeAt(s.length);
}
print(checksum);
