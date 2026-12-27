"use strict";
class Vec {
    constructor(x,y){this.x=x;this.y=y}
    getX(){return this.x}
    setX(x){this.x=x;return this}
    take(k){let temp=this.x;this.x=k;return temp}
    mul(v){this.x*=v;this.y*=v}
    dot(o){return this.x*o.x+this.y*o.y}
    add(o){this.x+=o.x;this.y+=o.y;return this}
    advance(dt){this.x+=this.y*dt;return this.x}
    transfer(o){o.x=this.x+2;this.x=o.x*2;return o.x}
    next(o){this.x++;return o.y+1}
    inject(v){this.x=v;return this.x}
    clear(){this.x=null;this.y=undefined;return "done"}
}
function step(o,v,i){
    const a=o.advance(i%5);
    o.mul(i%2?-1:1);
    return o.add(v).dot(v)+a;
}
function read(o){return o.getX()}
function take(o,k){return o.take(k)}
function next(o,v){return o.next(v)}
function move(o,v){return o.transfer(v)}
function replace(o,v){return o.setX(v)===o&&o.getX()===v}
function reset(o){return o.clear()}
function round(o,v){return o.inject(v)}
function test(x,y){
    let o=new Vec(x,y), v=new Vec(y,x), t=0;
    for(let i=0;i<240;i++){
        t+=step(o,v,i)+read(o);
        const old=take(o,i);
        if(typeof old!=="number"||read(o)!==i)throw Error("tagged");
        t+=move(o,i%3?v:o);
        v.x%=19;
        t+=next(o,v);
        if(!replace(o,old%41))throw Error("this");
    }
    print(t, o.x,o.y,v.x,v.y);
    for(let i=0;i<48;i++){
        const k=[null,void 0,false,true,-0,1n,Symbol("k"),"str",{},[],function(){}][i%11];
        if(!Object.is(round(o,k),k)||!Object.is(read(o),k)||take(o,1)!==k)throw Error("same");
        if(reset(o)!=="done"||o.x!==null||o.y!==undefined)throw Error("reset");
    }
}
test(2,3); test(42,1); test(-3,-5);
const p=new Vec(1,2);
let calls=0;
const v={get y(){calls++;return p.x}};
print(next(p,v),p.x,calls);
print(next(p,{y:{valueOf(){calls++;return p.x++}}}),p.x,calls);
try{next(p,{y:3n})}catch(e){print(e.name,p.x)}
p.x=4;
Object.defineProperty(p,"x",{get(){calls++;return 3},set(a){calls+=a}});
print(take(p,1),read(p),round(p,7),calls);
const proxy=new Proxy(new Vec(1,2),{
    get(t,k,r){calls++;return Reflect.get(t,k,r)},
    set(t,k,v,r){calls+=2;return Reflect.set(t,k,v,r)}
});
print(step(proxy,new Vec(3,4),2),calls);
Object.freeze(proxy);
try{print(round(proxy,5))}catch(e){print(e.name)}
const f=new Vec(1,5);
print(move(f,f),read(f));
Vec.prototype.getX=function(){return "replaced"};
print(read(f));
function unused(x){x+1;return 2}
function id(x){return x}
function missing(x,y){return y}
function tagged(x){return [id(x),missing(x),unused(x)]}
for(let i=0;i<80;i++)tagged(i);
print(tagged({valueOf(){calls++;return 1}})[2],calls);
try{tagged(3n)}catch(e){print(e.name)}
try{tagged(Symbol())}catch(e){print(e.name)}
