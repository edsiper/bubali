"use strict";
function walk(a, cb) {return a.forEach(cb)}
function noop(){}
function warm(f) {
    for (let i=0; i<140; ++i) f([1,2,3,4],noop);
}
warm(walk);
const seen=[];
const x=Array.from({length:130},(_,i)=>i);
print(walk(x,function(v,i,a) {
    if(a!==x||this!==undefined||arguments.length!==3||v!==i)throw Error("arguments");
    seen.push(v);
    if(i===0)for(let j=0;j<180;++j)x.push(j+1000);
}),seen.length,seen[129],x.length);
const ops = [
    function named(a,cb){return a.forEach(cb)},
    function getter(a,cb){return a.forEach(cb)},
    function inherit(a,cb){return a.forEach(cb)},
    function shrink(a,cb){return a.forEach(cb)},
    function skip(a,cb){return a.forEach(cb)},
    function extend(a,cb){return a.forEach(cb)},
    function throwing(a,cb){return a.forEach(cb)},
    function value(a,cb){return a.forEach(cb)},
    function recursive(a,cb){return a.forEach(cb)}
];
for(const f of ops) {
    warm(f);
    for(let k=0;k<4;k++){
        const a=[7,8,9,10,11,12], log=[];
        try{
            log.push(f(a,(v,i,arr)=>{
                if(a!==arr)throw Error("receiver");
                log.push(i,v);
                if(i===1)switch(f.name){
                case "named":a.extra=1;break;
                case "getter": Object.defineProperty(a,3,{get(){log.push("read");return 57}});break;
                case "inherit":
                    delete a[2];delete a[3];
                    Object.setPrototypeOf(a,{__proto__:Array.prototype,get 3(){log.push("proto");return 88}});
                    break;
                case "shrink":a.length=2;break;
                case "skip":delete a[4];break;
                case "extend":a[3]=32;a.push(4,5,6,7);break;
                case "throwing":a.changed=true;break;
                case "value": a[2]=undefined;a[4]=null;break;
                case "recursive": f([0,1],(x)=>log.push("nested",x));break;
                }
                if(i===3&&f.name==="throwing")throw RangeError("bad");
            }));
        }catch(e){log.push(e.name)}
        print(f.name,log.join(),a.length);
    }
}
for(const a of [[,1,,2,3],["a",undefined],[],new Uint8Array([3,4]),{0:4,2:7,length:3,forEach:Array.prototype.forEach}]){
    let log=[]; print(walk(a,(v,i)=>log.push(i,v)),log.join());
}
warm(walk);
print(walk({forEach(f){return f(1)+3}},x=>x*5));

