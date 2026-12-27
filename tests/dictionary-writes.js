"use strict";
function put(o,k,v) {o[k]=v;return o[k]}
function current(o){return o.run()}
function has(c,k){return c.has(k)}
for(const C of [Map,WeakMap]){
    function construct(key) {
        let calls=0;
        const orig=C.prototype.set;
        const input=[{get 0(){C.prototype.set=()=>calls++;return key},1:43}];
        try {
            const a=new C(input), b=new C(input);
            return [has(a,key),has(b,key),a.get(key),calls].join()
        } finally {C.prototype.set=orig}
    }
    for(let i=0;i<270;i++){
        const s=construct({});
        if(i%15===0)print(C.name,i,s);
    }
}
const keys=["x","y","51","-0","0","name","valueOf","",Symbol("a")];
for(let i=0;i<50;i++){
    const d=Object.create(null);
    for(let j=0;j<keys.length;j++)Object.defineProperty(d,keys[j],{
        configurable:true,enumerable:j%2===0,writable:true,value:j
    });
    for(let k=0;k<100;k++){
        const key=keys[k%keys.length];
        if(k%11===7)delete d[key];
        if(put(d,key,k)!==k)throw Error("wrong key");
    }
    const key=keys[i%keys.length];
    let count=0;
    Object.defineProperty(d,key,{get(){return count+3},set(v){count+=v}});
    print(put(d,key,16),count,Object.keys(d).join());
    const plain=keys[(i+1)%keys.length];
    Object.seal(d);
    print(put(d,plain,{} )===d[plain]);
    Object.freeze(d);
    try{put(d,plain,19)}catch(e){print(e.name)}
}
const owner=Object.defineProperty({},"run",{writable:true,configurable:true,value:()=>5});
const obj=Object.create(owner);
for(let i=0;i<250;i++){
    if(i%15===0)put(owner,"run",()=>i);
    if(i%7===0)print(i,current(obj));
}
let getterCalls=0;
Object.defineProperty(owner,"run",{get(){getterCalls++;return ()=>11}});
print(current(obj),getterCalls);
const proxy=new Proxy(owner,{set(t,k,v){print("set",k,v);return false}});
try{put(proxy,"run",8)}catch(e){print(e.name)}
const dest=Object.create(null);
Object.defineProperty(dest,"__proto__",{writable:true,value:0});
print(put(dest,"__proto__",7),Object.getPrototypeOf(dest));
