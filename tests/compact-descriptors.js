"use strict";
// Exercise mixed symbol and string descriptors across materialization,
// deletion, sealing and changes to the callable's own properties.
function get(holder, key) { return holder[key]; }
function put(holder, key, v) { holder[key] = v; }
const tag=Symbol("tag"), alt=Symbol("tag"), key=Symbol("payload");
function make() { return 5; }
const holders=[{}, [], {a:3,b:4,c:5,d:6,e:7}, make, Object(5), new Map(), Object.create(null)];
function describe(o) {
    return Reflect.ownKeys(o).map(k=>{
        let d=Object.getOwnPropertyDescriptor(o,k);
        return (typeof k==="symbol"?"@"+k.description:k) + "/" + [!!d.writable,!!d.get,d.configurable,d.enumerable].map(Number).join("");
    }).join("|");
}
for (const holder of holders) {
    let seen=0;
    holder[tag]={n:1};
    holder[alt]={n:2};
    Object.defineProperty(holder,key,{
        get(){++seen;return this[tag].n+this[alt].n;},
        set(n){++seen;this[tag].n=n;},
        enumerable:true,configurable:true
    });
    for(let i=0;i<120;i++){
        put(holder,key,i);
        if(get(holder,key)!==i+2)throw Error("accessor");
    }
    Object.defineProperty(holder,"count",{get(){return this[key]},enumerable:true,configurable:true});
    print(get(holder,key),holder.count,seen,describe(holder));
    let copy={...holder};
    print(copy.count,copy[key],copy[tag].n,describe(copy));
    const names=[];
    for(let i=0;i<26;i++){
        const s=Symbol("n"+i);
        names.push(s);
        holder[s]=i;
        if(get(holder,key)!==121)throw Error("growth");
    }
    delete holder[names[7]];
    holder[names[7]]=42;
    print(holder[names[7]],Object.getOwnPropertySymbols(holder).map(s=>s.description).join(","));
    Object.defineProperty(holder,tag,{value:{n:100},writable:false,configurable:true});
    print(get(holder,key),get(holder,tag).n,seen);
    Object.freeze(holder);
    holder[key]=200;
    print(get(holder,key),Object.isFrozen(holder),Reflect.set(holder,tag,1),seen);
}
function holder(v){
    return {v,get twice(){return this.v*2},set twice(n){this.v=n/2}};
}
let o=holder(13);
const child=Object.create(o);
for(let i=0;i<125;++i) put(child,"twice",i);
Object.seal(o);
print(o.twice,child.twice,Object.isSealed(o),Object.isFrozen(o));
Object.freeze(o);
put(child,"twice",90);
print(o.twice,child.twice,describe(o),Object.isFrozen(o));
const errors=[];
for (const a of [[1,2],[1,,3],Object.freeze([1]),new Proxy([1,2],{deleteProperty(t,k){errors.push(k);return false;}})]) {
    try {print(a.pop(),a.length)} catch(e) {errors.push(e.name)}
}
print(errors.join());
