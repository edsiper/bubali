"use strict";
let trace=[];
function A(a,b) {
    this.x = a;
    this.y = b;
    this.info = new.target;
    if (a === "error") throw Error("stop");
    if (a === -1) return { x:23, y:24 };
    return 22;
}
function create(x,y) { return new A(x,y) }
const Original = A;
for(let i=0;i<200;i++){
    const a=create(i,i+1);
    if(a.info!==A||a.x!==i||a.y!==i+1) throw Error("construct");
}
for(let i of [-1,"error",0,7]){
    try{
        const a=create(i,"test");
        print(a.x,a.y,a.info===A,a instanceof Original)
    }catch(e){print(e.name)}
}
A.prototype = {msg:"hello"};
print(create(2).msg);
A.prototype = 1;
print(Object.getPrototypeOf(create(1)) === Object.prototype);
A=function Changed(a){this.x=a+30;this.tag="new"};
print(create(1).tag,create(1).x);
A=Original;
print(create(1).info===Original);
function factory(k){
    return function Product(value) {
        this.tag=k;
        this.value=value;
        this.argc=arguments.length;
        this.source=new.target;
        if (typeof k === "string") this.text=k+value;
    }
}
let Product=factory(1);
function make(i){return new Product(i)}
function replace(next){Product=next}
const options=[factory(2),factory(3),factory("four"),factory("six")];
for(let i=0;i<200;i++)replace(options[i%2]);
for(let i=0;i<200;i++)make(i);
for(let i=0;i<600;i++){
    replace(options[i%4]);
    let p=make(i);
    if(i%21===0)print(i,p.source===Product,p.tag,p.argc,p.text);
}
Product=class Named { field=123; constructor(i){this.x=i} };
print(make(4).x,make(4).field);
Product=new Proxy(Product,{construct(t,args){return {x:args[0]*7}}});
print(make(5).x);
Product=()=>4;
try{make(1)}catch(e){print(e.name)}
let First=factory("a"),Second=factory("b"),Which=First;
function next(reset) {if(reset) Which=Second;return 7}
function change(m){return new Which(next(m))}
for(let i=0;i<150;i++)change(false);
print(change(true).text,change(false).text);
globalThis.External=factory("before");
function outside(n){return new External(n)}
for(let i=0;i<150;i++)outside(0);
Object.defineProperty(globalThis,"External",{configurable:true,get(){trace.push("get");return First}});
print(outside(2).text,trace.join());
delete globalThis.External;
try{outside(3)}catch(e){print(e.name)}

