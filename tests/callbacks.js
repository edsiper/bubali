"use strict";
function points(start) {
  const a = [1,-5,0,-0,2,3,NaN,7,Infinity,-Infinity,9,7,22,4,6,14];
  const callbacks = [
    x=>x+start, x=>x*x, x=>1/x, x=>!x, x=> x!==x, x=>x==0, x=>x<1, x=>x>=-2,
    x=>x%3, x=>x|0, x=>x>>>2, (x,i)=>i*x+start, x=>x**2, (x,i)=>x+i,
    x=>{let v=x+2;v*=3;return v}, x=>x, x=>-x, x=>~x
  ];
  for(let cb of callbacks) print(a.map(cb).join(' '),a.filter(cb).join(' '));
  print(a.reduce((x,y,i)=> (x|0)+(y|0)+i),a.reduce((x,y)=>x*y,4));
  print(a.reduce((x,y)=>y), a.slice(0,8).reduce((x,y)=>(x+y)|0,5));
  let n=0;
  const o={valueOf(){n++;return 102}};
  a[11]=o;
  print(a.map(x=>x+start).join(' '),n);
  delete a[11];Object.defineProperty(Array.prototype,11,{get(){n++;return 1000},configurable:true});
  const annotated=a.map(x=>x+start);delete Array.prototype[11];print(annotated.join(' '),n);
  function plus(y){return x=>x+y}
  for(const arg of [3,4,"foo",o,6])print(a.map(plus(arg)).join(' '),n);
}
points(1);points(2);points("abc");
let n=0;
const numbers=Array.from({length:32},(_,i)=>i);
Object.defineProperty(globalThis,"changed",{get(){ n++;return n; }});
const r = numbers.map(x=>x + changed);print(r.join(' '),n);
const arr=[0,1,2,3,4,5,6,7,8,9];
arr.constructor={[Symbol.species]:class{constructor(n){return new Proxy(new Array(n), {defineProperty(t,k,d){n++; print(k);return Reflect.defineProperty(t,k,d)}})}}};
print(arr.map(x=>x+2).join(' '));
