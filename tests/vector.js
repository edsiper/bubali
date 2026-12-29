"use strict";
const types=[Array,Float32Array,Float64Array,Int32Array,Uint32Array];
function show(xs){return Array.from(xs,x=>Object.is(x,-0)?"-0":String(x)).join(":");}
function code(what,body){
    return Function("x","y","n","k","s",'"use strict"; '+body+" /* "+what+" */");
}
function build(A,n,seed=0){
    return A.from({length:n},(_,i)=>(i+seed)%13*17-87);
}
for(const A of types){
    for(const B of types){
        const name=A.name+"-"+B.name;
        const scale=code(name,"let i=s; for(;i<n;++i)y[i]=-(x[i]*k+i)/(i+1);return i");
        const dot=code(name,"let d=k;for(let i=s;i<n;++i)d+=x[i]*y[i];return d");
        const dec=code(name,"let d=k;for(let i=s;i<n;++i)d-=x[i]+y[i];return d");
        for(const n of [20,20,20,0,1,2,3,18,19,21,22,39,40,41]){
            const a=build(A,n+1), b=build(B,n+1,3);
            const start=n>20?n%5:0;
            const end=scale(a,b,n,1.75,start);
            const plus=dot(a,b,n,0.3,start);
            const minus=dec(a,b,n,17.5,start);
            print(name,end,show(b),plus,minus);
        }
        const special=[-0,0,-0,0,1/3,-33.3,Infinity,-Infinity,NaN,Number.MIN_VALUE,
                      2**31,-(2**31),2**32-1,2**53,2**64,-(2**69),-5.25];
        const a=A.from(special),b=build(B,a.length);
        scale(a,b,a.length,1,0);
        print(name,show(b),dot(a,b,a.length,0,0));
    }
    const fill=code(A.name,"let i=s; for(;i<n;++i)x[i]=i*k+1;return [i,Object.is(i,-0)]");
    for(const k of [2,3,1.5,0,-0,1e7,2147483647,2**32,-(2**51),2**65,Infinity,NaN]){
        const a=build(A,23);
        print(fill(a,null,23,k,-0),show(a));
    }
    const count=code(A.name,"let i=s;for(;i<n;++i)x[i]=i;return Object.is(i,-0)");
    const a=build(A,10);
    print(count(a,null,0,1,-0),count(a,null,10,1,-0),show(a));
}
// The same bytes are read and written at different offsets and widths.
for(const A of [Float32Array,Float64Array,Int32Array,Uint32Array]){
    for(const B of [Float32Array,Float64Array,Int32Array,Uint32Array]){
        const transform=code(A.name+B.name,"for(let i=0;i<n;i++)y[i]=x[i]+k");
        for(const [lo,hi] of [[0,128],[0,128],[0,0],[0,Math.max(A.BYTES_PER_ELEMENT,B.BYTES_PER_ELEMENT)],[16,0],[8,16],[24,32]]){
            const buf=new ArrayBuffer(256);
            const x=new A(buf,lo,15),y=new B(buf,hi,15);
            x.set(build(A,15,5));
            transform(x,y,15,11,0);
            print(A.name,B.name,lo,hi,show(x),show(y));
        }
    }
}
// Starting values expose reordered additions. The second element of
// a pair must see the preceding rounded accumulator.
function ordered(x,y,n){let sum=1;for(let i=0;i<n;i++)sum+=x[i]*y[i];return sum;}
for(let i=0;i<32;i++){
    const x=Float64Array.from([1e30,1,-1e30,1,1e30,-1e30,1,1,1,1]);
    print(ordered(x,new Float64Array(10).fill(1),10));
}
function move(src,dst,count){
    for(let i=0;i<count;++i)dst[i]=src[i]*3+1;
}
for(let i=0;i<30;i++)move(build(Array,40),build(Array,40),40);
let effects=[];
const source=build(Array,17),output=build(Array,17);
Object.defineProperty(source,7,{get(){effects.push([output[6],output[7]]);return 8;}});
Object.defineProperty(output,11,{set(value){effects.push([output[10],value]);throw Error("stop")}});
try{move(source,output,17)}catch(e){print(e.name,e.message)}
print(show(output),effects.join());
const holes=build(Array,15);
delete holes[3];
Object.setPrototypeOf(holes,{3:144});
const ys=build(Array,15);
move(holes,ys,15);
print(show(ys));
const fresh=build(Array,20);
fresh[9]={valueOf(){effects.push(9);return 12;}};
move(fresh,fresh,20);
print(show(fresh),effects.join());
const mixed=[1,2,3,4,0,Infinity,-Infinity,NaN,undefined,null,11,12,13,14];
for(let i=0;i<60;++i){
    const xs=build(Array,67,i);
    const result=xs.map(x=>x*2+1).reduce((a,x)=>a+x,0);
    if(i%10===0)print(result);
}
print(show(mixed.map(v=>v*2-1)));


// Each function sees one stable element kind. Move a rounding boundary
// through every lane after an exact prefix and include an odd tail.
for (const A of [Array, Float64Array]) {
    const sum = code(A.name+"-sum","for(let i=s;i<n;i++) k+=x[i]; return k");
    const product = code(A.name+"-product","for(let i=s;i<n;i++) k+=y[i]*x[i]; return k");
    const x = build(A,137), y = build(A,137,3);
    for (let i=0; i<80; i++) {
        sum(x,y,137,i,3);
        product(x,y,137,i,3);
    }
    for (const bias of [0, -0, 2**52-1, -(2**52), 0.25]) {
        const values = [];
        for (let i=65; i<82; i++) {
            const saved = x.slice(i,i+3);
            x[i]=1e30; x[i+1]=1; x[i+2]=-1e30;
            values.push(sum(x,y,137,bias,3), product(x,y,137,bias,3));
            x[i]=saved[0]; x[i+1]=saved[1]; x[i+2]=saved[2];
        }
        print(A.name,show(values));
    }
    for (const edge of [NaN,Infinity,-Infinity,2**32-1,2**32,-(2**32),0.1,0.25]) {
        x[103]=edge;
        print(sum(x,y,137,1,0),product(x,y,137,1,0));
    }
    x.fill(-0); y.fill(1);
    for (const init of [-0,0]) print(1/sum(x,y,137,init,0),1/product(x,y,137,init,0));
}

// Regions with separate counters and offsets must fall back before
// reading a changed representation or crossing a shortened array.
function shifted(a,b,c,n,j,k) {
    let result=0;
    for (let i=0;i<n;i++) {
        result+=a[j]+b[k+1]+c[j+2];
        ++j; ++k;
    }
    return [result,j,k];
}
{
    const a=build(Array,100), b=build(Array,100,1), c=build(Array,100,2);
    for (let i=0;i<130;i++) shifted(a,b,c,92,3,2);
    for (const start of [-0,-1,0.5,96,NaN,Infinity,2**32-1,2**32,"2",null]) {
        print(show(shifted(a,b,c,7,start,1)),show(shifted(a,b,c,7,2,start)));
    }
    const reads=[];
    delete b[4];
    Object.setPrototypeOf(b,{get 4(){reads.push(4);return 42}});
    Object.defineProperty(c,9,{get(){reads.push(9);a.length=15;return 11}});
    print(show(shifted(a,b,c,25,1,1)),reads.join());
    for (const T of [Uint8Array,Float64Array,Array]) {
        const x=build(T,100,4),y=build(T,100,7);
        for (let i=0;i<70;i++) shifted(x,y,x,90,3,2);
        print(T.name,show(shifted(x,y,x,96,2,1)));
    }
}

// A pair can fail after writing only the first scratch column. Only
// fully initialized records should be visible to a getter or a catch.
(function () {
    function append(a,rows,lo,hi,m) {
        for (let i=lo;i<hi;i++) rows.push({x:i+2,y:a[i]*m});
    }
    function three(n,m) {
        const rows=[];
        for (let i=0;i<n;i++) rows.push({a:i,b:i*m,c:i/m});
        return rows;
    }
    function pairs(n,m) {
        const rows=new Map();
        for (let i=0;i<n;i++) rows.set(i,{x:i+m,y:m*i});
        return rows;
    }
    function digest(rows) {
        if (new Set(rows).size!==rows.length) throw Error("duplicate record");
        let h=0;
        for (const r of rows) for (const x of Object.values(r)) {
            const v=Object.is(x,-0)?13:Number.isNaN(x)?17:x===Infinity?19:x===-Infinity?23:x*31;
            h=(h*37+v)|0;
        }
        return h;
    }
    const a=Array.from({length:73},(_,i)=>2*i);
    for (let i=0;i<90;i++) {
        append(a,[],0,a.length,1);
        three(a.length,1);
        pairs(a.length,1);
    }
    for (const m of [0,-0,2.5,Infinity,NaN]) {
        for (const n of [1,2,67,68,73]) {
            const output=[];
            append(a,output,1,n,m);
            print(digest(output),digest(three(n,m)),digest(Array.from(pairs(n,m).values())));
        }
    }
    for (const k of [29,30]) {
        const input=a.slice(),rows=[];
        Object.defineProperty(input,k,{get(){
            print(k,rows.length,rows.at(-1).y);
            throw "stop";
        }});
        try { append(input,rows,0,input.length,2); }
        catch(e) { print(e,rows.length,digest(rows)); }
    }
})();
