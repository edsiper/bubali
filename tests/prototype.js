"use strict";
function inherited(o,key){return o[key]}
function call(o){return o.f(3)}
function total(o) {
    let result=0;
    for(let k=0;k<80;k++)result+=call(o)+inherited(o,"x");
    return result;
}
function make(value){return {f(i){return this.n+i},x:value}}
function visit(p,a){
    a.n=4;
    print("warm",total(a));
    p.x=7;
    p.f=function(i){return this.n-i};
    print("rewrite",total(a));
    for(let i=0;i<180;i++)p["field"+i]=i;
    print("resize",total(a));
    a.x=2;
    a.f=v=>v+1;
    print("own",total(a));
    delete a.f;
    delete a.x;
    print("revealed",total(a));
    Object.setPrototypeOf(a,make(19));
    print("swap",total(a));
    Object.setPrototypeOf(a,null);
    print("null",inherited(a,"x"),inherited(a,"f"));
    Object.setPrototypeOf(a,p);
    let n=0;
    Object.defineProperty(p,"x",{get(){n++;return this.n+1},configurable:true});
    Object.defineProperty(p,"f",{get(){n++;return i=>this.n+i}});
    print("get",total(a),n);
    delete p.x;
    print("delete",inherited(a,"x"));
    Object.defineProperty(p,"x",{value:10});
    Object.freeze(p);
    print("frozen",total(a),n);
    try{a.x=0}catch(e){print(e.name)}
    print("still",inherited(a,"x"));
}
let p=make(1);
visit(p,Object.create(p));
p=make(1);
visit(p,Object.setPrototypeOf([],p));
const a={n:10};
let sum=0;
for(let i=0;i<3000;i++){
    const proto=i%2?make(i):Object.assign(Object.create(null),make(i));
    Object.setPrototypeOf(a,proto);
    sum+=inherited(a,"x")+call(a);
    Object.setPrototypeOf(a,null);
    if(typeof gc==="function"&&i%100===0)gc();
}
print(sum);
class C {
    constructor(i){this.n=i}
    f(i){return i*this.n}
}
C.prototype.x=6;
const c=new C(15);
print("class",total(c));
Object.defineProperty(C.prototype,"f",{get(){return i=>this.n+i}});
print("changed",total(c));
let traps=0;
Object.setPrototypeOf(c,new Proxy({x:2,f(n){return n}},{
    get(t,k,r){traps++;return Reflect.get(t,k,r)}
}));
print("proxy",total(c),traps);
