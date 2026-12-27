"use strict";
function makeClass() {
    return class One {constructor(x){this.x=x}}
}
const A=makeClass(),B=makeClass();
function C(x){this.x=x}
function D(x){this.x=x; return {x:x*10}}
function read(o){return o.x}
function write(o,x){o.x=x}
function build(C,x){return new C(x)}
const shared={v:19};
function show(x){if(Object.is(x,-0))return "-0";return x===shared?"shared":String(x)}
for(const ctor of [A,B,C,D]){
    const objects=[];
    for(let i=0;i<250;i++){
        const o=build(ctor,i);
        if(i%9===0)objects.push(o);
        write(o,i+1);
        read(o);
    }
    for(const input of [0,1,-0,11.25,NaN,2**31,-Infinity,"word",undefined,null,true,shared]){
        const o=new ctor(input);
        const old=objects.shift();
        objects.push(o);
        print(show(read(o)),show(read(old)),old instanceof ctor);
        write(old,input);
        old.y=19;
        print(show(read(old)),old.y,Object.keys(old).join());
        const clone=Object.create(old);
        print(show(read(clone)),Object.hasOwn(clone,"x"));
        write(clone,77);
        print(show(read(old)),read(clone));
        let hits=0;
        Object.defineProperty(old,"x",{get(){hits++;return input},set(x){hits+=2}});
        write(old,91);
        print(show(read(old)),hits);
    }
    print(...objects.map(x=>show(read(x))));
}
function alternate(v){if(v&1)this.x=v;else this.y=v}
function Factory(v){return v?new C(12):new B(7)}
function Strange(x){this.x=x;Object.setPrototypeOf(this,null)}
class Derived extends A{constructor(x){super(x);this.second=x+1}}
for(let i=0;i<300;i++){
    const vals=[new alternate(i),new Factory(i%2),new Strange(i),new Derived(i)];
    if(i%17===0)for(const obj of vals){
        print(read(obj),obj.y,obj.second,Object.keys(obj).join());
        write(obj,shared);
        print(show(read(obj)));
    }
}
const log=[];
function Intercept(x){this.x=x}
Object.defineProperty(Intercept.prototype,"x",{set(v){log.push(v);this.y=v},get(){return this.y}});
for(let i=0;i<80;i++)read(new Intercept(i));
print(log.length,log[0],log[79]);
