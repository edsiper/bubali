"use strict";
function step(rows,dt){
    let t=0;
    for(let i=0;i<rows.length;i++){
        const p=rows[i];
        p.x+=p.vx*dt;
        p.y+=p.vy*dt;
        t+=p.x+p.y;
    }
    return t;
}
function scalar(rows){
    let t=0;
    for(let i=0;i<rows.length;i++){
        rows[i].x++;
        rows[i].x=rows[i].x+rows[i].y;
        t+=rows[i].x;
    }
    return t;
}
function store(rows) {
    for(let i=0;i<rows.length;i++)rows[i].x=i;
}
function pair(a,b,n){
    let t=0;
    for(let i=0;i<n;i++){a[i].x+=1;b[i].x*=2;t+=a[i].x}
    return t;
}
function withbase(a,p){
    let t=0;
    for(let i=0;i<a.length;i++){a[i].x+=p.x;t+=a[i].x}
    return t;
}
function iter(a){
    let t=0;
    for(const p of a){p.x+=p.y;t+=p.x}
    return t;
}
function writeThenRead(rows,out,other){
    for(let i=0;i<rows.length;i++){
        const p=rows[i];
        p.x=p.x+1;
        out[i]=p.x+other[i];
    }
}
function make(n){
    return Array.from({length:n},(_,i)=>i%2?{x:i,y:i/2,vx:3,vy:2}:{y:i/2,x:i,vx:1,vy:3});
}
const rows=make(120);
let output=Array(120).fill(0),other=output.slice();
for(let i=0;i<60;i++){
    store(rows);
    const x=step(rows,0.5);
    const y=scalar(rows);
    const z=iter(rows);
    writeThenRead(rows,output,other);
    if(i%20===0)print(x,y,z,rows[17].x,output[20]);
}
let hits=0, sample;
Object.defineProperty(rows[81],"vy",{get(){
    hits++;
    sample=[rows[80].x,rows[81].x,rows[82].x,rows[81].y];
    return 2;
}});
print(step(rows,0.5),hits,sample.join(),rows[81].x);
Object.defineProperty(other,64,{get(){hits++;sample=[rows[63].x,rows[64].x,rows[65].x,output[64]];return 5}});
writeThenRead(rows,output,other);
print(hits,sample.join(),output[64]);
rows[54]=Object.freeze(rows[54]);
try{scalar(rows)}catch(e){print(e.name,rows[53].x,rows[54].x,rows[55].x)}
try{store(rows)}catch(e){print(e.name,rows[53].x,rows[54].x,rows[55].x)}
const a=make(80),b=a.slice().reverse();
print(pair(a,b,80),a[12].x,a[52].x,withbase(a,a[4]));
const one={x:0,y:1,vx:2,vy:-2};
const repeated=Array(60).fill(one);
print(step(repeated,0.125),one.x,one.y);
print(scalar(repeated),one.x);
print(iter(repeated),one.x);
store(repeated);
print(one.x);
const reset=make(150);
reset[66].x="ok";
reset[88].x=Symbol();
store(reset);
print(reset[66].x,reset[88].x);
reset[20].x={valueOf(){hits++;return 3}};
print(scalar(reset),hits,reset[20].x);
const proxies=make(55);
proxies[22]=new Proxy(proxies[22],{get(t,k){hits++;return t[k]},set(t,k,v){hits+=5;t[k]=v;return true}});
print(step(proxies,0.5),hits,proxies[22].x);

// Adjacent reads can share a receiver only while both shape checks hold.
function sumFields(data) {
    let sum=0;
    for (const p of data) sum+=p.x+p.y;
    return sum;
}
function sumDistinct(left,right) {
    let sum=0;
    for (let i=0;i<left.length;i++) sum+=left[i].x+right[i].y;
    return sum;
}
function sumNested(data) {
    let sum=0;
    for (const p of data) sum+=p.inner.x+p.inner.y;
    return sum;
}
const primary=Array.from({length:61},(_,i)=>({x:i,y:-2*i}));
const wide=primary.map(p=>({a:0,b:1,c:2,d:3,y:p.y+2,x:p.x-5}));
const wrapped=primary.map(p=>({inner:p}));
for (let i=0;i<90;i++) {
    sumFields(primary);
    sumDistinct(primary,wide);
    sumNested(wrapped);
}
let access="";
const special=[
    {y:80,x:40}, wide[9], Object.create({x:2,y:8}),
    {get x(){access+="x";this.y+=6;return 5},y:4},
    {x:{valueOf(){access+="v";return 9}},get y(){access+="y";return 2}},
    new Proxy({x:-1,y:0},{get(t,k){access+=k;return t[k]}}),
    {get x(){access+="!";throw "stop"},get y(){access+="?";return 0}},
    null, {x:2,y:"!"}
];
for (const p of special) {
    primary[37]=p;
    wrapped[37].inner=p;
    for (const f of [sumFields,sumDistinct,sumNested]) {
        try { print(f(f===sumNested?wrapped:primary,wide),access); }
        catch(e) { print(e.name||e,access); }
    }
}
