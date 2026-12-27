"use strict";
// Failure must precede user conversion of the key. Warm up the computed
// operations first, then change the shape and the base type.
function read(v,k){return v[k]}
function set(v,k){return v[k]=22}
function remove(v,k){return delete v[k]}
function update(v,k){return v[k]++}
function getName(v){return v.name}
function setName(v){return v.name=55}
function deleteName(v){return delete v.name}
for(let i=0;i<150;i++){
    let x={name:10};read(x,"name");set(x,"name");update(x,"name");remove(x,"name");
    setName(x);getName(x);deleteName(x)
}
let count=0;
for(const v of [null,undefined]) {
    let caught=[];
    for(const f of [getName,setName,deleteName])try{f(v)}catch(e){caught.push(e.message)}
    print(caught.join(" | "));
    for(const k of ["test","",0,17,null,true,undefined,1n,-1.2,Symbol("x"),Symbol(),Symbol.iterator,Symbol.asyncIterator,
        {[Symbol.toPrimitive](){count++;return "hit"}},{get toString(){count++}},Object.create(null),[],new Map(),
        new Proxy({}, {get(){count++},getPrototypeOf(){count++}})]){
        const result=[];
        for(const f of [read,set,remove,update])try{f(v,k)}catch(e){result.push(e.message)}
        print(result.join(" | "));
    }
    print(count);
}
