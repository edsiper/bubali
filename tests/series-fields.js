// Repeated updates to ordinary fields and hostile changes of representation.
function ascending(a,b,n,step) {
    let y=0,i=0;
    for(;i<n;i+=step) {
        a.value+=a.stride;
        b.value+=a.value;
        y+=b.value-i;
    }
    return [a.value,b.value,y,i].map(x=>Object.is(x,-0)?"-0":String(x)).join(",")
}
function descending(a,n,initial) {
    let result=initial;
    for(let i=n;i>=0;i-=2) {
        a.value-=a.stride;
        result+=a.value*i;
    }
    return [a.value,result].join(",")
}
for(let i=0;i<150;i++) {
    ascending({value:2,stride:3},{value:-7},100,1);
    descending({value:4,stride:9},130,7);
}
for (const n of [-2,0,1,3,31,32,33,63,64,65,96,137,260,543]) {
    for (const x of [-0,0,1,-1,3,-7,.25,2**47,2**53,NaN,Infinity]) {
        const a={value:x,stride:x-3};
        const b={extra:4,value:1-x};
        print(n,x,ascending(a,b,n,1),ascending(a,b,n,3),descending(a,n,17));
        Object.seal(a);
        Object.preventExtensions(b);
        print(ascending(a,b,n,1),descending(a,n,x));
    }
}
for(const n of [2,30,31,32,33,67,111,132]) {
    const obj={value:1,stride:1};
    print(n,ascending(obj,obj,n,1));
}
const log=[];
const bad={value:0,get stride(){log.push("stride");if(log.length===45)throw Error("short");return 2}};
const sink={value:0};
try{ascending(bad,sink,95,1)}catch(e){print(e.message,log.length,bad.value,sink.value)}
const updates={value:10,stride:1};
let written=0;
const trap=new Proxy({value:3},{set(obj,k,v){
    if(++written===4)Object.defineProperty(updates,"value",{value:6,writable:false});
    obj[k]=v;return true;
}});
print(ascending(updates,trap,117,1),written);
let hits=0;
let bound={valueOf(){hits++;return 156}};
print(ascending({value:2,stride:2},sink,bound,2),hits);
const readOnly=Object.freeze({value:1,stride:3});
print(descending(readOnly,100,7),readOnly.value);
const f={value:2,stride:{valueOf(){hits++;return 5}}};
print(descending(f,120,8),hits);

function make(c) {
    return function(n,x){
        for(let i=0;i<n;i++)x+=c*i;
        return x;
    }
}
const first=make(3),second=make(-5),third=make({valueOf(){hits++;return 4}});
for (let i=0;i<140;i++)first(64,1);
print(first(768,3),second(643,19),third(79,-8),hits);

