"use strict";
const trace=[];
const native=Object.getPrototypeOf, original=Function.prototype.bind;
let target=native, current={key:7}, input=Object.create(current);
let invoke=function(f){return f()};
function proto(){return invoke(target.bind(null,input))}
function inline(){return target.bind(undefined,input)()}
function fresh(fn,x){return fn.bind(null,x)()}
function through(fn,x,run){return run(fn.bind(null,x))}
function direct(f){return f()}
function report(f){
    try{
        const y=f();
        if(typeof y==="function")return [y.name,y.length,y()===current].join("/");
        return y===current?"current":y===null?"null":String(y);
    }catch(e){return e.name}
}
function verify(){print(report(proto),report(inline),trace.splice(0).join())}
for(let i=0;i<110;i++){
    proto();inline();fresh(native,input);through(native,input,direct);
}
verify();
for(let i=0;i<125;i++){
    input["k"+i]=i;
    if(i%4===0)verify();
}
Object.setPrototypeOf(input,null);verify();
Object.setPrototypeOf(input,current);verify();
const p=new Proxy(input,{getPrototypeOf(){trace.push("proxy");return current}});
for(const v of [input,{},p,3,"abc",Symbol(),false,null,undefined,[]]){
    print(report(()=>fresh(native,v)),report(()=>through(Reflect.getPrototypeOf,v,direct)),trace.splice(0).join());
}
for(const consumer of [f=>f, f=>[f(),f()].length, direct, f=>{throw new TypeError("stop")}]){
    invoke=consumer;verify()
}
invoke=direct;
target=new Proxy(native,{apply(t,r,args){trace.push("apply");return Reflect.apply(t,r,args)}});verify();
target=native;
const descriptors=Object.getOwnPropertyDescriptors(target);
Object.defineProperties(target,{
    name:{configurable:true,get(){trace.push("name");return "getter"}},
    length:{configurable:true,get(){trace.push("length");return 12}}
});
verify();
Object.defineProperty(target,"name",{configurable:true,get(){trace.push("throw");throw new RangeError("stop")}});
verify();
Object.defineProperties(target,descriptors);
for(let i=0;i<120;i++){proto();inline()}
Object.defineProperty(target,"bind",{get(){trace.push("bind");return function(receiver,x){
    trace.push("replace",receiver===null,x===input);return ()=>current;
}}});
verify();
