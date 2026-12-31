"use strict";
const rows=Array.from({length:173},(_,i)=>i%2 ? {x:i, y:i/3} : {p:i, y:i/2, x:i+2});
let n=0;
function sum(a) {
 let s=0;
 for(let i=0;i<a.length;i++) {
  const p=a[i];
  let x=p.x;
  const y=p.y;
  if(x>30)x+=y;
  s+=x*x+y*y;
 }
 return s;
}
function loose(a) {
 let s=0;
 for(let i=0;i<a.length;i++) s+=a[i].x+a[i].x;
 return s;
}
function store(a,out){
 for(let i=0;i<a.length;i++){ const k=a[i]; out[i]=k.x+k.y; }
 return out.join(" ");
}
function cb(a){
 const values=a.map(o=>o.x*3+o.y);
 const selected=a.filter(o=>o.x>80);
 return [values.join(" ").length,selected.length,a.reduce((s,o)=>s+o.x,0)].join("/")
}
const out=Array.from({length:173},()=>0);
function report(){for(let i=0;i<3;i++)print(sum(rows),loose(rows),cb(rows),store(rows,out).length,n)}
report();
rows[13]={y:6,x:7};
rows[67]={p:1,q:3,x:2,y:0};
report();
rows[75]={get x(){n++;return n;},y:4};
report();
rows[45].x="z";report();
delete rows[12].y;report();
Object.setPrototypeOf(rows[12],{y:8});report();
delete rows[21];Array.prototype[21]={x:11,y:7};report();delete Array.prototype[21];
try{sum(rows)}catch(e){print(e.name)}
function test(a){
 let s=0;
 for(let i=0;i<a.length;i++){let x=a[i];let y=x*3; if(y>3){y-=2;} else {y+=1;}s+=x+y;}
 return s;
}
print(test([1,2,3,4]),test([1,2,"3",4]),test([1,2,3,4]));
function bad(a){
 let sum=0;
 for(let i=0;i<a.length;i++){sum+=x; let x=a[i];}
 return sum;
}
try{bad([1,2,3])}catch(e){print(e.name)}

// A literal site can switch from integer to double to general fields.
// Keep both short and wide objects alive while other slots are recycled.
(function () {
    function row(value) {
        const tag = {};
        return {value, short: {value, tag}, name: "row", tag, more: [1, 2]};
    }
    const values = [-0, 1.25, 1073741824, NaN, -Infinity, false, null, {}, "value", 9n];
    const keep = [];
    for (let i = 0; i < 4600; ++i) {
        const v = i < 2100 ? i : values[i % values.length];
        const r = row(v);
        if (i % 7 === 0) keep.push([v, r]);
        if (i % 11 === 0) r.tag.next = r.short;
        if (i % 419 === 0 && typeof gc === "function") gc();
    }
    const tags = new Set();
    for (const [v, r] of keep) {
        tags.add(r.tag);
        if (!Object.is(v, r.value) || !Object.is(v, r.short.value) ||
            r.tag !== r.short.tag || Object.getPrototypeOf(r.tag) !== Object.prototype ||
            r.name !== "row" || r.more.pop() !== 2) throw Error("record");
    }
    print(keep.length, tags.size);
})();
