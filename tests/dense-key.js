// A fused index conversion must preserve the observable key on every exit.
function read(a,k) {return a[k]}
function write(a,k,v) {"use strict";a[k]=v}
function compound(a,k,v) {a[k]+=v}
function post(a,k) {return a[k]++}
function pre(a,k) {return ++a[k]}
function attempt(fn){try{return String(fn())}catch(e){return e.name}}
const a=[1,2,3,4];
for(let i=0;i<350;i++){
    write(a,1,read(a,1));compound(a,-0,1);post(a,2);pre(a,3);
}
print(a.join(),read(a,"2"),read(a,1));
let events=[];
const key={ [Symbol.toPrimitive](hint){events.push(hint);return "2"} };
const value={valueOf(){events.push("value");return 4}};
compound(a,key,value);
print(events.join(),a.join(),post(a,"2"),pre(a,"2"));
for (const o of [a,{},new Float64Array([2,3,4]),new DataView(new ArrayBuffer(32)),new String("abc")]) {
    for(const k of ["0","-0","00"," 0","1","2.0","1e0","+1","02","3","10","4294967295","999999999999","NaN","Infinity",1.5,NaN,-0,Infinity,-Infinity,1n,Symbol()]){
        print(String(k),attempt(()=>write(o,k,7)),attempt(()=>read(o,k)),attempt(()=>post(o,k)),attempt(()=>read(o,k)));
    }
}
events.length=0;
const b=new Proxy([0,1],{
    get(t,k){events.push("get",typeof k,String(k));return t[k]},
    set(t,k,v){events.push("set",typeof k,String(k));t[k]=v;return true}
});
compound(b,key,value);
print(events.join(),read(b,2));
let watched=[];
const c=[3,4,5,6];
function at(v,n){return v[n]}
function put(v,n,k){v[n]=k}
for(let i=0;i<180;i++)put(c,1,at(c,1));
delete c[1];
let p=Object.create(Array.prototype);
Object.setPrototypeOf(c,p);
print(at(c,1));
Object.defineProperty(p,1,{get(){watched.push("read");return 72},set(x){watched.push(x)}});
put(c,1,71);
print(at(c,1),watched.join(),Object.hasOwn(c,"1"));
Object.freeze(c);
print(attempt(()=>write(c,"0",8)),read(c,"0"));

