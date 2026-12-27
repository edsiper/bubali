"use strict";
const saved=BigInt;
function convert(x){return BigInt(x)}
function via(f,x,y){return f(x,y)}
function from(v){return BigInt(v[0])}
function compute(fn){return BigInt(fn())}
function number(){return 42}
function checked(thunk){try{const v=thunk();return typeof v+":"+String(v)}catch(e){return e.name}}
const array=[0x3fffffff,0,-0x40000000];
for(let i=0;i<250;i++){
    if(convert(i)!==saved(i)||via(saved,i,2)!==saved(i)||from(array)!==1073741823n||compute(number)!==42n)throw Error(i);
}
const events=[];
const vals=[
    0,-0,1,-1,2**31-1,-(2**31),2**32-1,-(2**32),
    2**53,-(2**53),2**63,-(2**63),2**63-1024,-(2**63)+1024,
    2**122,Number.MAX_VALUE,Number.MIN_VALUE,Infinity,NaN,1.5,
    43n,2n**123n,true,false,undefined,null,Symbol(),"", "0x", "0xff", "0b11","-123", "   4  ", "+1", "-0x5",
    {valueOf(){events.push("value");return this},toString(){events.push("text");return "55"}},
    {[Symbol.toPrimitive](hint){events.push(hint);return -45}},
    {[Symbol.toPrimitive](hint){events.push(hint);throw new TypeError("stop")}}
];
for(const v of vals){
    print(checked(()=>convert(v)),checked(()=>via(saved,v,19)),checked(()=>from([v])),events.splice(0).join());
}
for(const v of [2**31,3.14,"a",{},undefined]){
    array[1]=v;
    print(checked(()=>from(array)),array.length);
}
for(let i=0;i<200;i++){
    const n=2**((i*53)%1020);
    print(checked(()=>convert(i%2?n:-n)),checked(()=>via(saved,n)));
}
const proxy=new Proxy(saved,{apply(f,t,args){events.push(args.length);return f(...args)}});
print(checked(()=>via(proxy,13,"extra")),events.join());
print(checked(()=>compute(()=>{BigInt=()=>123;return "7"})));
print(checked(()=>convert(10)),checked(()=>via(saved,123)),checked(()=>from(array)));
Object.defineProperty(globalThis,"BigInt",{configurable:true,get(){events.push("get");return saved}});
print(checked(()=>convert(37)),checked(()=>from(array)),events.join());
