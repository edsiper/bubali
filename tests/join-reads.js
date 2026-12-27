"use strict";
// Compare numeric projections with full string construction. Warm each
// site before changing the prototype, the input signs and the input types.
function width(a,n){return (a+n).length}
function first(a,n){return (a+n).charCodeAt()}
function second(a,n){return (a+n).codePointAt(1)}
function fixed(a,n){return (a+n).charCodeAt(5)}
function last(a,n){const s=a+n;return s.charCodeAt(s.length-1)}
function pair(a,n){const s=a+n;return s.codePointAt(s.length-2)}
function outside(a,n){const s=a+n;return s.codePointAt(s.length+1)}
function before(a,n){const s=a+n;return s.charCodeAt(s.length-10)}
function walk(a,n){let total=0;for(let i=0;i<n;i++){
    const t=a+i;total+=t.charCodeAt(t.length-1)*(i+1);
}return total}
function revert(a,n){let total=0;for(let i=0;i<n;i++){
    const t=i+a;total+=t.codePointAt(t.length-2);
}return total}
function branch(a,n,use){const t=a+n;const v=t.length;return use?t:v}
function keep(a,n){const t=a+n;const v=t.charCodeAt(0);return () => [t,v].join("/")}
function scope(a,n){const t=a+n;const v=t.length;return eval("t + v")}
function read(a,n){const t=a+n;const v=t.charCodeAt(0);return v+t}
function method(a,n){const t=a+n;return t.charCodeAt((side++,t.length-1))}
function uninitialized(a,n){const t=a+n;return j+t.charCodeAt(0);let j}
function harness(f,a,n){try{return String(f(a,n))}catch(e){return e.name}}
let side=0;
const fs=[width,first,second,fixed,last,pair,outside,before];
for(let i=0;i<180;i++) {
    for(const f of fs)f("T",i);
    branch("A",i,false);keep("B",i)();scope("C",i);read("D",i);method("E",i);
}
const numbers=[-1073741824,-100000,-99,-1,0,3,64,7000,123456789,1073741823];
const texts=["","a","π","🎻","x🎻", "\ud812", "\udce0", "\ud812\udce0", "a".repeat(66)+"中", "👩‍💻".repeat(25).slice(3,-2)];
for(let repeat=0;repeat<3;repeat++)for(const a of texts)for(const n of numbers){
    print(fs.map(f=>String(f(a,n))).join("|"));
    print(fs.map(f=>String(f(n,a))).join("|"));
}
for(const s of texts) print(walk(s,1039),revert(s,927));
print(branch("A",42,true),keep("B",43)(),scope("C",44),read("D",45),method("E",46),side);
print(harness(uninitialized,"A",9));
const seen=[];
const desc=Object.getOwnPropertyDescriptor(String.prototype,"charCodeAt");
const saved=desc.value;
String.prototype.charCodeAt=function(i){seen.push(String(this),i);return -71};
print(first("method",1),last("method",2),walk("method",4));
Object.defineProperty(String.prototype,"charCodeAt",{configurable:true,get(){
    seen.push("get",String(this));
    return function(i){seen.push("call",String(this),i);return saved.call(this,i)+1};
}});
print(fixed("getter",0),last("getter",100),walk("getter",4));
Object.defineProperty(String.prototype,"charCodeAt",desc);
print(seen.join("/"));
print(last("restored",195),walk("restored",128));
const change={ [Symbol.toPrimitive](hint){seen.push(hint);String.prototype.charCodeAt=()=>112;return 66} };
print(first("effect",change),last("effect",change));
Object.defineProperty(String.prototype,"charCodeAt",desc);
for(const n of [-0,Infinity,-Infinity,NaN,1.5,1073741824,12n,Symbol("x"),true,null,undefined,new Number(27),
    {valueOf(){seen.push("value");return 610}}, {toString(){seen.push("string");return "str"}},
    {[Symbol.toPrimitive](h){seen.push(h);throw new TypeError()}}]) {
    print(fs.map(f=>harness(f,"X",n)).join("|"));
    print(fs.map(f=>harness(f,n,"X")).join("|"));
}
print(seen.join("/"));
