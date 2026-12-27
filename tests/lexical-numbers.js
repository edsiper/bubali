"use strict";
let a=13, b=-0, c=1/0;
const d=NaN;
function read(x){return [x+a,a*x,Object.is(b,-0),c+x,Number.isNaN(d)].join()}
function write(x){a=x}
function mutate(fn,x){const first=a;fn(x);return [first,a,a+1].join()}
function pass(x){}
function* gen(n){for(let i=0;i<n;i++)yield a+i}
for(let i=0;i<120;i++)write(13);
for(let i=0;i<150;i++){
    read(i);mutate(pass,i);[...gen(4)];
}
const iterators=Array.from({length:5},()=>gen(22));
for(let n=0;n<5;n++){
    print(n,read(n),mutate(pass,n));
    for(let i=0;i<=n;i++)print(iterators[i].next().value);
}
write(13);
for(const next of [-0,0,2**31,NaN,Infinity,1.5,"word",true,null,undefined,{valueOf(){return 7}},-51]){
    print("change",mutate(write,next));
    for(let i=0;i<6;i++)print(read(i));
    for(const it of iterators)print(it.next().value);
    b=-b;c=100;
}
let l=77;
function mix(call,x){let prior=l;call(x);return [prior,l,l+1].join()}
function update(x){eval("l=x")}
for(let i=0;i<200;i++)mix(pass,i);
print(mix(update,"changed"));
function thrower(v){l=v;throw l}
function follow(fn,n){
    const old=l;
    try{fn(n)}catch(e){return [old,l,l+1,e].join()}
    return old;
}
for(let i=0;i<100;i++)follow(pass,i);
print(follow(thrower,2));
let p=28;
async function delayed(){const first=p;await 3;return [first,p,p+1].join()}
const batch=[];
for(let i=0;i<131;i++)batch.push(delayed());
p="queued";
Promise.all(batch).then(items=>print(items.length,items[0],items[130]));
