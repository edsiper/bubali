"use strict";
// Run with a short collection interval to exercise the first write to
// promoted objects in native and generic code, plus references outside
// ordinary properties. No assertion depends on when a weak key is freed.
const holder={v:null}, array=[0], dst=[], receiver={};
const weak=new WeakMap(), key={}, strong=new Map(), set=new Set();
let payload, nested, it, closed;
class Box{
    #v;
    put(v){this.#v=v}
    get(){return this.#v;}
}
const box=new Box();
const buffer=new Uint8Array(8);
const dict=Object.defineProperty({},"data",{value:null,writable:true});
const setter=(o,v)=>o.v=v;
function poison(k){
    const o={value:k,text:"payload:"+k};
    setter(holder,o);
    array[0]={v:k};
    box.put({v:k});
    dict.data={v:k};
    Object.setPrototypeOf(receiver,{p:{v:k}});
    buffer.user={v:k};
    Array.prototype.user={v:k};
    Array.user={v:k};
    weak.set(key,{v:k});
    strong.set(k,{v:k});
    set.add({v:k});
    dst.push({v:k});
    payload={v:k};
    nested=[{v:k}];
    function* gen(){const value={v:k};yield null;yield value;}
    it=gen();
    it.next();
    const v={v:k};
    closed=()=>v;
}
let garbage;
function churn(n){
    let t=0;
    for(let i=0;i<n;i++){
        garbage={i,children:[i,i+1],s:"element:"+i};
        t+=garbage.children[0];
    }
    return t;
}
for(let k=0;k<72;k++){
    poison(k);
    const checksum=churn(160);
    const values=[holder.v.value,array[0].v,box.get().v,dict.data.v,receiver.p.v,
                  buffer.user.v,Array.prototype.user.v,Array.user.v,weak.get(key).v,
                  strong.get(k).v,dst[k].v,payload.v,nested[0].v,it.next().value.v,closed().v];
    if(!values.every(x=>x===k) || holder.v.text!=="payload:"+k)throw Error("lost object "+k);
    if(k%10===0)print(k,checksum,values.join(":"));
}
delete Array.user;
delete Array.prototype.user;
let keys=strong.keys();
print(keys.next().value);
for(let k=0;k<64;k++)strong.delete(k);
churn(1000);
strong.set(99,{v:99});
print(Array.from(keys).join(),Array.from(set,o=>o.v).join());
const promises=Array.from({length:100},(_,i)=>Promise.resolve(i).then(v=>({value:v})));
Promise.all(promises).then(all=>print(all.reduce((s,p)=>s+p.value,0)));

