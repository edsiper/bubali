"use strict";
function read(o,k){return o[k]}
function write(o,k,v){o[k]=v;return o[k]}
function add(o,k,v){return o[k]+=v}
function call(o,k){return o[k]()}
function trans(o,k){return delete o[k]}
const log=[];
const names=Array.from({length:144},(_,i)=>"field_"+i);
const a={},b={},c={},d=Object.create(null),e={};
for(let i=0;i<names.length;i++){
    const k=names[i];
    if(i<78){a[k]=i;b[k]=i+1}
    if(i<33)c[names[32-i]]=i+2;
    d[k]=i+3;
}
for(let i=0;i<720;i++){
    const k=names[i%74];
    const v=write(a,k,i);
    if(v!==i||read(a,k)!==v||add(a,k,1)!==i+1)throw Error("compact field");
    if(i%31===0)print(i,k,read(b,k),read(c,k),read(d,k));
}
const proxy=new Proxy(a,{
    get(o,k,r){log.push("get",String(k));return Reflect.get(o,k,r)},
    set(o,k,v,r){log.push("set",String(k));return Reflect.set(o,k,v,r)}
});
const k=names[4];
const key={[Symbol.toPrimitive](h){log.push(h);return k}};
Object.defineProperty(b,k,{get(){log.push("getter");return 35},set(v){log.push("setter",v)}});
Object.freeze(c);
Object.setPrototypeOf(e,b);
for(const receiver of [a,b,c,d,e,proxy]){
    for(const entry of [k,key,0,-0,"0","00","",Symbol("s"),"💡"]){
        try{print(String(entry),read(receiver,entry),write(receiver,entry,6),add(receiver,entry,7))}
        catch(e){print(e.name)}
        print(log.splice(0).join());
    }
}
for(const i of [0,1,3,7,16,63,64,90,120]){
    const obj={};
    for(let j=0;j<i;j++)obj[names[j]]=j;
    for(let n=0;n<300;n++) {
        const index=(n*11)%names.length,k=names[index];
        const v=write(obj,k,index+n);
        if(n%17===0)print(i,n,k,v,trans(obj,k),read(obj,k));
        if(n%39===0)Object.defineProperty(obj,k,{value:n-1,writable:true,configurable:true,enumerable:n%2===0});
    }
}
const targets={};
for(let i=0;i<80;i++)targets[names[i]]=function(){return this===targets?i:-1};
for(let n=0;n<160;n++)print(call(targets,names[n%80]));
for(let i=0;i<1300;i++){
    const k1=("fresh:"+i).slice(1);
    const x={[k1]:i};
    if(i%113===0)print(k1,read(x,k1),write(x,k1,7));
}

(function () {
    const log = [];
    const token = Symbol("secret");
    function walk(obj) {
        for (const k in obj) {
            log.push(k, obj[k]);
            if (k === "first") {
                delete obj.pending;
                obj.added = 7;
            }
        }
        log.push("|");
    }
    walk({first:1, pending:2, last:3});
    const dict = {first:1, [token]:2, pending:3, last:4};
    Object.defineProperty(dict, "hidden", {get(){throw 1}});
    walk(dict);
    walk({__proto__:null, first:2, last:3, 17:4, 5:6});
    Object.defineProperty(Object.prototype, "pending", {configurable:true, enumerable:true, value:9});
    try {
        walk({first:11, pending:12, last:13});
        walk({own:1});
    } finally {
        delete Object.prototype.pending;
    }
    print(log.join());
})();
