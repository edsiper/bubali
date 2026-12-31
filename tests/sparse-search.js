"use strict";
// Exercise both native search paths before introducing descriptors, changes
// to the input length, and getters that modify the remainder of the search.
function forward(a,v,i){return a.indexOf(v,i)}
function reverse(a,v,i){return a.lastIndexOf(v,i)}
function includes(a,v,i){return a.includes(v,i)}
const token={},symbol=Symbol("needle");
let a=[token,-0,1,2,3,undefined,NaN,Infinity];
for(let i=0;i<180;++i){forward(a,token,0);reverse(a,0,4);includes(a,NaN,0)}
a[12512]=token;
a[5800]=symbol;
a[3400]=NaN;
a[11021]=-0;
a[7123]=undefined;
a[5863]=12345678901234567890n;
a[5595]="ab".repeat(17);
a.length=13333;
Object.defineProperty(a,5,{value:17,enumerable:false});
Object.defineProperty(a,2,{value:3,writable:false});
a["04"]=null;
Object.defineProperty(a, "4294967295", {get(){throw Error("non-index")}});
for(const i of [undefined,-Infinity,-18000,-12300,-1,0,1,3,4,4000,5800,7133,12511,14000,Infinity]){
    for(const v of [NaN,0,undefined,null,23,token,symbol,[],17,3n,BigInt("12345678901234567890"),"abab".repeat(8)+"ab"]){
        print(String(i),forward(a,v,i),reverse(a,v,i),includes(a,v,i));
    }
}
function getterCase(backwards) {
    const a=[],log=[];
    a[20000]=token;
    a[0]=token;
    const seen=backwards?16000:10000;
    const next=backwards?15555:10666;
    Object.defineProperty(a,seen,{get(){
        log.push("at",seen);
        a[next]=token;
        return 3;
    }});
    Object.defineProperty(a,backwards?18000:2000,{get(){log.push("first");return 2}});
    print(backwards?reverse(a,token,-2):forward(a,token,1),log.join());
}
getterCase(true);
getterCase(false);
for(const n of [1,2,3]){
    const b=[1,2,3,4];
    let hits=0;
    Object.defineProperty(b,1,{value:8,writable:false});
    Object.defineProperty(b,2,{get(){hits++;return 7}});
    if(n===1)delete b[0];
    if(n===2)b.length=6000;
    print(n,includes(b,undefined,0),hits,includes(b,undefined,1),hits);
}
const grow=[2,3,4];
print(forward(grow,7,{valueOf(){grow[3]=7;return 0}}));
print(reverse(grow,7,{valueOf(){grow[4]=7;return Infinity}}));
print(includes(grow,undefined,{valueOf(){grow.length=0;return 1}}));
for (const method of ["indexOf","lastIndexOf","includes"]) {
    const b=new Array(15),seen=[];
    const first=method==="lastIndexOf"?13:1;
    Object.defineProperty(b,first,{get(){
        seen.push(first);
        Object.setPrototypeOf(b,{__proto__:Array.prototype,get 6(){seen.push(6);return "hit"}});
        return 5
    }});
    print(method,b[method]("hit"),seen.join());
    let log=[];
    const proxy=new Proxy(b,{
        has(o,k){log.push("h"+k);return Reflect.has(o,k)},
        get(o,k){log.push("g"+k);return Reflect.get(o,k)}
    });
    print(proxy[method]("hit"),log.join());
}

// Sparse integer keys are sorted numerically even when they came
// from different levels of a prototype chain.
(function () {
    const a = [], inherited = [], list = [];
    for (let i = 0; i < 263; ++i) {
        const key = 29 + (i * 131 % 263) * 127;
        list.push(key);
        a[key] = "own:" + key;
        inherited[key] = "hidden:" + key;
        inherited[key + 5] = "parent:" + key;
    }
    list.sort((x, y) => x - y);
    a.length = list[list.length - 1] + 9;
    Object.setPrototypeOf(a, inherited);
    const seen = Object.keys(a);
    if (seen.join() !== list.join()) throw Error("integer order");
    let count = 0;
    for (let k in a) count++;
    if (count !== list.length * 2) throw Error("prototype order");
    const own = {};
    for (let i = list.length; i--; ) own[list[i]] = true;
    if (Reflect.ownKeys(own).join() !== list.join()) throw Error("own keys");
    const text = a.join("/");
    if (text.includes("hidden")) throw Error("shadowed element");
    const copy = a.concat([]);
    for (const i of list) {
        if (copy[i] !== "own:" + i || copy[i + 5] !== "parent:" + i) throw Error("copy");
    }
    const tail = a.splice(0, a.length);
    for (const i of list) if (tail[i] !== copy[i] || tail[i + 5] !== copy[i + 5]) throw Error("splice");
    print(count, text.length, tail.length);
})();
