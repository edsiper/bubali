"use strict";
var visible=7;
let localSum=4;
const threshold=500;
function accumulate(v){
    localSum+=v;
    visible+=1;
    return localSum+visible+threshold;
}
function readSlot(){return ephemeral}
function setSlot(v){ephemeral=v;return ephemeral}
function update(cb){ephemeral=cb();return ephemeral}
function constantFail(){threshold=10}
function referenceFail(){unresolvable=2}
function warm(){
    let total=0;
    for(let i=0;i<100;++i)total+=accumulate(i);
    return total;
}
globalThis.ephemeral=12;
for(let k=0;k<5;++k){
    print("warm",warm(),localSum,visible,readSlot());
    print("set",setSlot(k+2),readSlot());
    for(let i=0;i<1000;++i)globalThis["key_"+i]=k*1000+i;
    print(readSlot(),setSlot(k+1),warm(),readSlot());
    for(let i=0;i<600;i+=2)delete globalThis["key_"+i];
    print(readSlot(),setSlot(k),readSlot());
    let get=0, set=0;
    Object.defineProperty(globalThis,"ephemeral",{
        get(){get++;return set*10+k},
        set(v){set+=v},
        configurable:true
    });
    print("accessor",readSlot(),setSlot(19),readSlot(),get,set);
    delete globalThis.ephemeral;
    try{readSlot()}catch(e){print(e.name)}
    try{setSlot(4)}catch(e){print(e.name)}
    Object.defineProperty(globalThis,"ephemeral",{configurable:true,value:15,writable:false});
    try{setSlot(1)}catch(e){print(e.name)}
    print("locked",readSlot(),warm());
    delete globalThis.ephemeral;
    globalThis.ephemeral=110+k;
    print(readSlot(),update(()=>{delete globalThis.ephemeral;globalThis.ephemeral=22;return 14}));
    try {update(()=>{Object.defineProperty(globalThis,"ephemeral",{value:0,writable:false});return 8})}catch(e){print(e.name)}
    print(readSlot());
    Object.defineProperty(globalThis,"ephemeral",{value:-1,writable:true,configurable:true});
    print("updated",setSlot(5));
    try{constantFail()}catch(e){print(e.name)}
    delete globalThis.unresolvable;
    try{referenceFail()}catch(e){print(e.name)}
    print(globalThis.unresolvable);
    delete globalThis.unresolvable;
}
delete globalThis.ephemeral;
Object.defineProperty(Object.prototype,"ephemeral",{value:99,writable:true,configurable:true});
print(readSlot());
Object.defineProperty(globalThis,"ephemeral",{value:41,writable:true,configurable:true});
print(setSlot(55),readSlot());
delete Object.prototype.ephemeral;
delete globalThis.ephemeral;
for(let i=0;i<100;i++){
    globalThis.ephemeral=i;
    const out=setSlot(i*2);
    if(out!==i*2||readSlot()!==i*2)throw Error("moved global");
    delete globalThis.ephemeral;
}
print("done",typeof ephemeral);
