// A short recurrence can be reduced if every intermediate stays exact.
// Pass unrelated large inputs, descending ranges and fractional coefficients.
function repr(x) { return Object.is(x,-0)?"-0":String(x) }
function byStep(a,n,d,x,k) {
    let i=a;
    for(;i<n;i+=d) x+=k;
    return repr(x)+":"+repr(i)
}
function oddDown(a,n,d,x,k) {
    let i=a;
    for(;n<=i;i-=d) x-=k*i-11;
    return repr(x)+":"+repr(i)
}
function polynomial(a,n,d,x,k) {
    let i=a;
    for(;n>=i;i+=d)x=x+(k*i-3)*(i+7);
    return repr(x)+":"+repr(i)
}
function updated(a,n,d,x,k) {
    let i=a;
    for(;i<n;){
        i+=d;
        x+=i*(k+i);
    }
    return repr(x)+":"+repr(i)
}
function cubic(a,n,d,x,k) {
    let i=a;
    for(;i<n;i+=d)x+=i*(k+i*i);
    return repr(x)+":"+repr(i)
}
function point(o,a,n,d,k) {
    let i=a;
    for(;i<n;i+=d)o.value+=k*i+o.stride;
    return repr(o.value)+":"+repr(i);
}
function batch(a,n,d,x,k) {
    const obj={stride:x,value:x};
    print([a,n,d,repr(x),repr(k),byStep(a,n,d,x,k),oddDown(n,a,d,x,k),
        polynomial(a,n,d,x,k),updated(a,n,d,x,k),cubic(a,n,d,x,k),point(obj,a,n,d,k)].join(","));
}
for(let i=0;i<80;i++)batch(i,200+i,2,34+i,3);
for(const n of [0,1,30,31,32,33,64,65,101,257,1229]) {
    for(const d of [1,3,9]) {
        for(const v of [0,-0,1,0.5,-1,2**15,2**17,2**37,2**52,2**53-1,2**53,1e308,NaN,Infinity]) {
            const a=-Math.floor(n/2);
            batch(a,n+a,d,v,5);
            batch(a,n+a,d,-4,v);
        }
    }
}
for(const n of [16383,16384,16385,32767,32768,32769,65535,65536,65537,
                99999,131071,131072,131073,196608,210000]) {
    for(const k of [-1,0,1,2]) print(n,k,polynomial(1,n,1,0,k),updated(-21,n,2,-254,k));
}
let seed=3245;
function rnd() {
    seed=(Math.imul(seed,1664525)+1013904223)>>>0;
    return seed;
}
for(let i=0;i<512;i++) {
    const a=rnd()%4001-2000;
    batch(a,a+rnd()%3200,1+rnd()%19,rnd()%31-15,rnd()%201-100);
}
