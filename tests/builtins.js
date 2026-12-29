"use strict";
function read(m,k){return m.get(k)}
function test(m,k,v){
    const before=m.has(k);
    m.set(k,v);
    return [before,m.get(k),m.size];
}
function del(m,k){return m.delete(k)}
function check(s,k){return [s.has(k),s.add(k)===s,s.has(k),s.delete(k),s.delete(k)]}
function pop(a){return a.pop()}
function push(a,v){return a.push(v)}
function text(s,i){return [s.at(i),s.charAt(i),s.charCodeAt(i),s.codePointAt(i)]}
function math(x,y){
    return [Math.sqrt(x),Math.abs(x),Math.min(x,y),Math.max(y,x),Math.clz32(x),
        Math.fround(x),Math.ceil(y),Math.trunc(x),Math.floor(x),Math.imul(x,y),
        Math.round(y),Math.sign(x),Math.pow(x,y),Math.hypot(x,y)];
}
function normalize(x){
    if(typeof x==="number"){
        if(Object.is(x,-0))return "-0";
        if(!Number.isFinite(x))return String(x);
        if(!Number.isInteger(x))return x.toPrecision(10);
    }
    return x;
}
function show(arr){print(JSON.stringify(arr.map(normalize)))}
const m=new Map(),s=new Set(),a=[];
for(let i=0;i<100;i++){
    test(m,i,i);
    read(m,i);
    del(m,i-2);
    check(s,i);
    pop(a);
    push(a,i);
    text("abc",i);
    math(i,2);
}
for(const [x,y] of [[-0,0],[0,-0],[NaN,2],[Infinity,0],[-Infinity,-1],
    [2**60,2**31],[0.25,0.5],[-1.5,-3.5],[1e-45,1e-49],[-4,2],[4294967297,3]]){
    show(math(x,y));
}
for(const i of [0,-1,4,1.5,NaN,Infinity,1,2,3,1e9])show(text("a😅x",i));
for(const k of [null,undefined,NaN,-0,0,Infinity,"a",Symbol(),{},128n,(2n**122n)-1n]){
    show(test(m,k,40));print(read(m,k));show(check(s,k));print(del(m,k));
}
m.get=function(k){return this.size+k};
print(read(m,4));
delete m.get;
print(read(m,98));
Object.defineProperty(m,"get",{get(){return function(k){return k*2}}});
print(read(m,9));
const orig=Map.prototype.get;
Map.prototype.get=function(k){return k*3};
print(read(new Map(),4));
Map.prototype.get=orig;
try{read({get:orig},10)}catch(e){print(e.name)}
const q=[1,2,3];
print(push(q,"more"),pop(q),pop(q),q.join());
const z=Object.freeze([1,2,3]);
try{pop(z)}catch(e){print(e.name)}
try{push(z,42)}catch(e){print(e.name)}
let hits=0;
const y=[1,2,3];
Object.defineProperty(y,2,{get(){hits++;return 99},configurable:true});
print(pop(y),hits);
const r=[1,2,,];
const proto=Object.create(Array.prototype,{2:{get(){hits++;return 77}}});
Object.setPrototypeOf(r,proto);
print(pop(r),hits);
try{push(r,5)}catch(e){print(e.name)}
const sqrt=Math.sqrt;
Math.sqrt=x=>-x;
print(math(16,1)[0]);
Object.defineProperty(Math,"sqrt",{get(){hits++;return sqrt}});
print(math(16,1)[0],hits);
try{math(1n,2)}catch(e){print(e.name)}
show(math({valueOf(){hits++;return 4}},2));
print(hits);
function noKeys(m,s){m.set();s.add();return [m.has(),m.get(),s.has(),s.delete(),m.delete()]}
for(let k=0;k<100;k++)noKeys(m,s);
show(noKeys(m,s));
function through(o){return o.f(3)}
const host={f:Math.sqrt};
for(let i=0;i<100;i++)through(host);
host.f=()=>42;
print(through(host));
Object.defineProperty(host,"f",{get(){hits++;return Math.abs}});
print(through(host),hits);

// A direct String call must use the evaluated target even when an
// argument replaces the global. Only ordinary calls describe Symbols.
{
    const original = String, log = [];
    function convert(v) { return String(v) }
    function byValue(fn,v) { return fn(v) }
    function replace(v) { return String((String = () => "late", v)) }
    for (let i = 0; i < 100; ++i) {
        convert(i); byValue(original,i); replace(i); String = original;
    }
    const o = { [Symbol.toPrimitive](hint){log.push(hint);return -0} };
    for (const v of [undefined, null, true, false, -0, 1/3, 1e27, NaN, Infinity,
                     -Infinity, -3n, Symbol(), Symbol("key"), "\ud800💚".repeat(20), o]) {
        print(convert(v) === original(v), byValue(original,v) === original(v));
    }
    print(replace(42),convert(42),byValue(x => x+1,42),log.join());
    String = original;
    try { new String(Symbol("key")) } catch (error) { print(error.name) }
    try { convert({toString(){throw "stop"}}) } catch (error) { print(error) }
    print(new String("ok").valueOf(),convert(...[7]),String().length);
}
