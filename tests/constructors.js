"use strict";
class P {
    constructor(x,y,tag){this.x=x;this.y=y;this.prod=this.x*this.y;this.tag=tag}
}
class Q {
    constructor(p){this.x=p.x;this.y=p.y;this.s=this.x+this.y}
}
function Multi(i,j,k){
    this.a=i;this.b=j;this.c=k;this.d=1;this.e=i+j;this.f=1/0;
    this.g=i*2+j;this.h=this.e+i;
}
function Self(){this.self=this}
function Nothing(){return 7}
function Missing(x,y){this.x=x;this.y=y;this.x=x+1}
function WithFields(x){this.a=x}
class Fields extends P {custom=7}
class Blob {a=2;constructor(v){this.v=v}}
function make(x,y,t){return new P(x,y,t)}
function copy(p){return new Q(p)}
function multi(i){return new Multi(i,i+1,null)}
function other(i){return new Missing(i)}
function empty(){return new Nothing()}
function run(){
    let points=[],n=0;
    for(let i=0;i<6000;i++){
        let tag=i%3?"ok":{i};
        const p=make(i,i+1,tag);
        if(p.tag!==tag||!(p instanceof P)||p.prod!==i*(i+1))throw Error();
        const q=copy(p);
        if(q.s!==2*i+1)throw Error();
        points.push(q);
        n+=multi(i).h;
        if(!(empty() instanceof Nothing))throw Error();
        if(!Object.hasOwn(other(i),"y"))throw Error();
        const self=new Self();
        if(self!==self.self)throw Error();
        const blob=new Blob(i);
        if(blob.a!==2||blob.v!==i)throw Error();
        const fields=new Fields(2,3,4);
        if(fields.custom!==7||fields.prod!==6)throw Error();
    }
    print(n,points.length,JSON.stringify(points[4000]),JSON.stringify(multi(3)));
}
run();
let seen=[];
Object.defineProperty(P.prototype,"x",{set(v){seen.push(this.y,v);this.k=v*2},get(){return this.k},configurable:true});
print(JSON.stringify(make(5,6,null)),seen.join(","));
delete P.prototype.x;
print(JSON.stringify(make(5,6,null)));
Object.defineProperty(Object.prototype,"x",{value:99,configurable:true});
try{make(2,3,"str")}catch(e){print(e.name)}
delete Object.prototype.x;
Object.setPrototypeOf(P.prototype,{set x(v){this.z=v+1}});
print(JSON.stringify(make(5,6,"str")));
Object.setPrototypeOf(P.prototype,new Proxy({},{
    set(obj,key,value,recv){
        seen.push(key);
        return Reflect.set(obj,key,value,recv);
    }}));
print(JSON.stringify(make(2,4,5)),seen.join());
Object.setPrototypeOf(P.prototype,null);
print(JSON.stringify(make(2,4,5)));
print(JSON.stringify(copy({get x(){seen.push("getter");return 7},y:1})),seen.join());
try{make(2,1n,0)}catch(e){print(e.name)}
function cons(v){return new WithFields(v)}
for(let i=0;i<100;i++)cons(i);
WithFields.prototype={r:12};
print(cons(15).r,cons("s").a);
WithFields.prototype=15;
print(Object.getPrototypeOf(cons("m"))===Object.prototype,cons("z").a);
function declare(){return function Other(v){this.x=v}}
const C=declare(), D=declare();
D.prototype={x:4};
function makeOne(t,v){return new t(v)}
for(let i=0;i<60;i++)makeOne(C,i);
print(makeOne(D,8) instanceof D);
Object.freeze(D.prototype);
try{makeOne(D,9)}catch(e){print(e.name)}
print(makeOne(C,11).x);
