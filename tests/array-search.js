// Forward and reverse SIMD searches straddle the final partial vector.
// Includes reads a hole as undefined. The index methods skip it.
function inc(a,x,p){return a.includes(x,p)}
function idx(a,x,p){return a.indexOf(x,p)}
function last(a,x,p){return a.lastIndexOf(x,p)}
function end(a,x){return a.lastIndexOf(x)}
function first(a){return a.indexOf()}
function miss(a){return a.includes()}
const obj={}, sym=Symbol("item");
const ref="π".repeat(43);
const values=[0,-0,NaN,Infinity,-Infinity,1.5,-1,null,undefined,"",ref,false,3n,4n,obj,sym,{},Symbol("item")];
const queries=values.concat(["π".repeat(40)+"πππ",BigInt("4"),true,17]);
const offsets=[undefined,0,1,3,-1,-2,-3,5,9,23,-26,1.7,-5.3,NaN,2147483647,-2147483648,2147483648,-2147483649,Infinity,-Infinity,1e15,"3",true,null];
const batch=[1,2,3,4,5,6,7,8,9];
for(let j=0;j<200;j++){inc(batch,8,0);idx(batch,3,-2);last(batch,5,3);end(batch,4);first(batch);miss(batch)}
for(let n=0;n<=43;n++) {
    const a=Array.from({length:n},(_,i)=>values[i%values.length]);
    if(n)delete a[n>>1];
    if(n>17)delete a[1];
    let check=0;
    for(const x of queries){
        check=Math.imul(check ^ (end(a,x)+1),31);
        for(const p of offsets) {
            const result=inc(a,x,p)+3*idx(a,x,p)+321*last(a,x,p);
            check=Math.imul(check ^ result,71);
        }
    }
    print(n,check,first(a),miss(a));
}
let events=[];
let a=[1,,2,,3,undefined];
function all(){print(inc(a,undefined,0),idx(a,undefined,0),last(a,undefined,3),end(a,42),miss(a))}
all();
Object.setPrototypeOf(a,{__proto__:Array.prototype,get 1(){events.push("one");return 42},3:undefined});
all();print(events.join());
Object.setPrototypeOf(a,Array.prototype);
Object.defineProperty(a,2,{get(){events.push("get");return NaN}});
print(inc(a,NaN,0),idx(a,NaN,0),end(a,NaN),events.join());
let pos={valueOf(){events.push("value");a.length=1;return -4}};
print(inc(a,undefined,pos),events.join());
let throws={valueOf(){events.push("throw");throw 19}};
for(const f of [inc,idx,last]) {
    print(f([],1,throws));
    try{f(a,1,throws)}catch(e){print(e,events.join())}
}
const proxy=new Proxy([1,,2,3],{has(t,k){events.push("h"+k);return k in t},get(t,k){events.push("g"+k);return t[k]}});
print(inc(proxy,undefined,0),idx(proxy,undefined,0),last(proxy,3,-1),events.join());
a=[4,5,6];
a.includes=()=>17;
print(inc(a,5,1));
for(let n=0;n<38;n++) {
    const key="s".repeat(n), same=("z"+key).slice(1), k=n>>1;
    const other=n===0?"notempty":key.slice(0,k)+"T"+key.slice(k+1);
    let names=[{},0,null,"prefix",other,same,other,undefined];
    print(n,names.indexOf(key),names.lastIndexOf(key),names.includes(key),names.includes(NaN));
}
for(let k=0;k<17;k++) {
    const values=[null,{},sym,obj,false,true,"hi",undefined,-1,-Infinity,3n,ref,0,8,NaN,1,Infinity];
    [values[k],values[14]]=[NaN,values[k]];
    print(k,values.includes(NaN,k),values.includes(NaN,k+1),values.indexOf(NaN));
}
