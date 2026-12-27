"use strict";
// Different directions, trip counts, dependencies, strides and live-outs.
function sum(a,b,q,step){
    let i=a;
    for(;i<b;i+=step)q+=i;
    return [i,q,Object.is(i,-0),Object.is(q,-0)];
}
function quadratic(a,b,x){
    let i=a;
    for(;b>=i;i+=3)x-=i*i-2*i+5;
    return [i,x];
}
function falling(a,b,x,inc){
    let i=a;
    for(;i>=b;i-=inc)x+=(i+2)*(i-2);
    return [i,x];
}
function nested(n,a,b,c){
    let i=0,t=2;
    for(;i<n+7;i++){
        a+=5;
        b+=a;
        c+=b+i*i;
        t-=c;
    }
    return [a,b,c,t,i];
}
function fourth(n,seed){
    let i=1, total=seed;
    for(;i<=n;i++)total+=i*i*i*i;
    return [i,total];
}
function fifth(n,seed){
    let total=seed;
    for(let i=1;i<n;i++)total+=i*i*i*i*i;
    return total;
}
function sign(n,x,step){
    for(let i=0;i<n;i++)x+=step;
    return [x,Object.is(x,-0)];
}
function negative(n,seed){
    let total=0;
    for(let i=0;i<n;i++)total+=(-i+seed)*i;
    return total;
}
function nonlinear(n,x){
    for(let i=0;i<n;i++)x+=x+1;
    return x;
}
function prefixes(xs){
    for(let k=0;k<xs.length;++k){
        let t=0;
        for(let i=0;i<xs[k];++i)t+=i;
        print(k,t);
    }
}
for(let k=0;k<80;k++){
    const n=31*k;
    print(sum(-k,n,1,2),quadratic(-25,n,-100),falling(n,4,123,3));
    print(nested(n,1,2,3),fourth(k*2,4),negative(n,k),fifth(k,0),nonlinear(k,1));
}
for(const n of [0,1,2,31,32,33,500,1500,5000,10000,13000,100000,1000000]){
    print(sum(0,n,20,1),sum(-0,n,0,1),quadratic(1,n,0));
    print(falling(n,2,2,2),nested(n,0,0,0),fourth(n,0),negative(n,300));
}
print(sum(0,123,3,0.125),sum(0,100.25,0,2),sum(0,Infinity,1,Infinity));
print(sum(-0,-1,-0,1),sum(2,80,"1",1),sum(0,100,NaN,1),sum(10,100,Infinity,2));
print(sum(9007199254740851,9007199254740984,0,1));
print(sum(-9007199254740980,-9007199254740851,0,1));
print(sum(0,100,9007199254740988,1));
for(const v of [-0,0,1,-1,Number.MIN_VALUE,Math.PI,1e7,1e20]){
    print(sign(55,-0,v),sign(56,0,v),sign(57,v,-0));
}
let calls=0;
const obj={valueOf(){++calls;return 0}};
print(sum(1,100,obj,1),calls);
print(sum(1,100,0,{valueOf(){++calls;return 2}}),calls);
try{sum(0,60,0n,1)}catch(e){print(e.name)}
prefixes([0,2,20,22,33,44,300,500,800,1200]);

