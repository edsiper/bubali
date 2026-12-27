"use strict";
function length(v){return v.length}
function bytes(v){return v.byteLength}
function offset(v){return v.byteOffset}
function storage(v){return v.buffer}
function observe(v,b){
    for(const f of [length,bytes,offset,storage]){
        try{const x=f(v);print(f.name,f===storage?x===b:x)}
        catch(e){print(f.name,e.name||e)}
    }
}
function warm(v,buf){
    for(let i=0;i<100;i++){
        if(length(v)<0||bytes(v)<0||offset(v)<0||storage(v)!==buf)throw Error("bad initial view");
    }
}
const kinds=[Int8Array,Uint8Array,Uint8ClampedArray,Int16Array,Uint16Array,Int32Array,Uint32Array,
             Float16Array,Float32Array,Float64Array,BigInt64Array,BigUint64Array];
const b=new ArrayBuffer(416);
for(const C of kinds){
    for(const size of [0,1,31,50]){
        const v=new C(b,8,size);
        warm(v,b);
        print(C.name,size);
        observe(v,b);
    }
}
const views=kinds.map(C=>new C(b,8));
b.transfer();
for(const v of views)observe(v,b);
for(const C of kinds){
    const buf=new ArrayBuffer(48,{maxByteLength:128});
    const fixed=new C(buf,8,5), track=new C(buf,8);
    warm(fixed,buf);
    for(const n of [48,63,1,16,120]){
        buf.resize(n);
        observe(fixed,buf);
        observe(track,buf);
    }
}
for(const key of ["length","byteOffset","byteLength","buffer"]){
    const buf=new ArrayBuffer(128), v=new Uint32Array(buf,12,7);
    const proto=Uint32Array.prototype,base=Object.getPrototypeOf(proto);
    for(const obj of [v,proto,base]){
        const desc=Object.getOwnPropertyDescriptor(obj,key);
        warm(v,buf);
        let count=0;
        try{
            Object.defineProperty(obj,key,{get(){count++;return 123},configurable:true});
            observe(v,buf);
            Object.defineProperty(obj,key,{get(){count++;throw RangeError()},configurable:true});
            observe(v,buf);
            print(count);
        }finally{
            if(desc)Object.defineProperty(obj,key,desc);
            else delete obj[key];
        }
        observe(v,buf);
    }
}
observe(new DataView(new ArrayBuffer(16)),null);
observe({length:8},null);
observe(null,null);
observe(new Proxy(new Int8Array(8),{}),null);
