// This script needs sloppy functions to exercise legacy stack inspection.
function attempt(f) { try {return String(f())} catch(e) {return e.name+":"+e.message} }
function ordinary(a){if(a)return [a,ordinary.caller===caller,ordinary.arguments.length].join(":")}
function caller(){return ordinary(5)}
function strict(){"use strict"}
function* iterator(){}
async function asyncFn(){}
function params(a=0){}
const method=({m(){}}).m;
const arrow=()=>1;
class C{}
const proto=Function.prototype;
print(caller());
print(Object.getOwnPropertyNames(proto));
for(const k of ["caller","arguments"]) {
    const d=Object.getOwnPropertyDescriptor(proto,k);
    print(k,d.enumerable,d.configurable,d.get===d.set,d.get.name,d.set.name,d.get.length,d.set.length,Object.isExtensible(d.get));
    print(String(d.get),String(d.set));
    for(const o of [ordinary,params,strict,method,iterator,asyncFn,arrow,proto,C,ordinary.bind(null),new Proxy(ordinary,{}),{},false,null]) {
        print(o?.name,attempt(()=>Object.hasOwn(o,k)),attempt(()=>o[k]),attempt(()=>d.get.call(o)),attempt(()=>d.set.call(o,3)),attempt(()=>Reflect.set(o,k,42)));
    }
    const test=function(){};
    print("public",Object.getOwnPropertyNames(test),Reflect.set(test,k,55),attempt(()=>test[k]),Object.hasOwn(test,k));
    // The default shell exposes fixed own properties on sloppy functions.
    // d8 exposes inherited accessors. Exercise the definition in both cases.
    const ownDesc=Object.getOwnPropertyDescriptor(test,k);
    const fixed=ownDesc && !ownDesc.configurable && !ownDesc.writable && ownDesc.value===null;
    try {
        Object.defineProperty(test,k,{value:33,writable:true});
        if(fixed) throw new Error("Replaced a fixed function property");
    } catch(e) {
        if(!fixed || !(e instanceof TypeError) || test[k]!==null) throw e;
        print("fixed",k,e.name);
    }
    print("define",attempt(()=>test[k]),attempt(()=>d.get.call(test)));
    print("deleted",attempt(()=>delete ordinary[k]),attempt(()=>ordinary[k]));
    const read = fn => fn[k];
    for(let i=0;i<100;i++) read(ordinary);
    Object.defineProperty(proto,k,{value:701,writable:true,configurable:true});
    print(read(ordinary),read(test));
    delete proto[k];
    print(read(ordinary),read(test));
    Object.defineProperty(proto,k,d);
    print(read(ordinary),read(test));
}
function factory(i) {
    let a={i}, b=2, c=3, d=4, j=5, k=6;
    return [() => ++a.i+b+c+d, x => a.i+b+c+d+j+k+x];
}
const table=Array.from({length:512},(_,i)=>factory(i));
const own = f => Object.getOwnPropertyNames(f).join(",");
for(let i=0;i<table.length;i++) {
    const [small,large]=table[i];
    if((i%4)===0) Object.defineProperty(small,"name",{value:"fn"+i});
    if((i%4)===1) {delete large.length;large.length=7}
    if((i%4)===2) Object.defineProperty(large,"name",{get(){return "value"+i}});
    if((i%4)===3) Object.freeze(small);
    print(i,small(),large(2),small.name,large.name,large.length,own(small),own(large));
}
for(let i=0;i<table.length;i+=3) print(i,table[i][1](8),table[i][0]());

