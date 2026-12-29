// Compute a running value independently within each row. The next row
// can depend on the previous output through a second read of dst.
"use strict";
function prefix(dst,src,h,w,pitch) {
    var sum,index,row,col;
    for(row=0; row<h; ++row) {
        index=row*pitch;
        sum=0;
        for(col=0; col<w; ++col) {
            sum=dst[index]=sum+src[index];
            ++index;
        }
    }
    return [row,col,index,sum].join("/");
}
function sweep(dst,src,h,w,pitch,scale,final) {
    var row,col,low,high,center,carry;
    for(row=1;row<=h;row++){
        low=(row-1)*pitch;
        center=row*pitch;
        high=(row+1)*pitch;
        carry=dst[center];
        ++center;
        for(col=1;col<=w;col++){
            carry=dst[center]=(src[center]+scale*(carry+dst[++center]+dst[++low]+dst[++high]))*final;
        }
    }
    return [row,col,low,high,center,carry].join("/");
}
function reverse(dst,src,h,w,pitch,x) {
    var row,col,k,acc;
    for(row=0;row<h;row++){
        k=row*pitch;
        acc=x;
        for(col=0;col<w;col++){
            acc=dst[k]=src[k]-(7/(acc+2));
            ++k;
        }
    }
    return [row,col,k,acc].join("/");
}
function samples(h,pitch) {
    return Array.from({length:(h+2)*pitch},(_,i)=>(i*7919%355-131)*0.125);
}
function sumHash(a){
    var hash=7;
    var buf=new ArrayBuffer(8);
    var num=new Float64Array(buf);
    var words=new Uint32Array(buf);
    for(let v of a){
        num[0]=v;
        hash=Math.imul(hash,31)+(num[0]!==num[0]?-1:words[0]^words[1])|0;
    }
    return hash;
}
let x=samples(20,49),y=samples(20,49);
for(let i=0;i<80;++i) {
    sweep(x,y,20,47,49,0.25,0.75);
    prefix(x,y,20,47,49);
    reverse(x,y,20,47,49,33.75);
}
for(const h of [0,1,3,4,5,7,11,16,29])for(const w of [1,15,16,17,37,64,129]){
    const pitch=w+2;
    const src=samples(h,pitch);
    const a=samples(h,pitch);
    print(h,w,prefix(a,src,h,w,pitch),sumHash(a));
    print(sweep(a,src,h,w,pitch,0.25,0.75),sumHash(a));
    print(sweep(a,a,h,w,pitch,-1,0.125),sumHash(a));
    print(reverse(a,src,h,w,pitch,1.75),sumHash(a));
}
for(const pitch of [0,1,10,31,32,33,34,128]){
    const a=samples(10,pitch),b=samples(10,pitch);
    print(sweep(a,b,9,32,pitch,1.0,0.25),sumHash(a));
    print(prefix(b,a,9,32,pitch),sumHash(b));
}
for(const v of [NaN,Infinity,-Infinity,-0,1/3,true,"2",null,undefined,{},1e200,1e-300]) {
    let dst=samples(12,34),src=samples(12,34);
    src[110]=v;
    print(sweep(dst,src,12,32,34,1,0.25),sumHash(dst));
    print(reverse(dst,src,12,32,34,v),sumHash(dst));
}
let reads=0;
let src=samples(20,35),dst=samples(20,35);
Object.defineProperty(src,"280",{get(){reads++;dst[289]=91;return 2;}});
print(prefix(dst,src,20,33,35),sumHash(dst),reads);
const shadow=Object.create(Array.prototype,{300:{get(){reads++;return 10;}}});
delete src[300];Object.setPrototypeOf(src,shadow);
print(sweep(dst,src,20,33,35,0.125,1),sumHash(dst),reads);
Object.defineProperty(dst,"411",{set(n){reads++;src[331]=n;},get(){return 85;}});
print(prefix(dst,src,20,33,35),sumHash(dst),reads);
const a=samples(11,35),b=samples(11,35);
Object.freeze(a);
try {prefix(a,b,11,33,35);} catch(e){print(e.name,sumHash(a));}
let wrapped=new Proxy(a,{get(t,k){reads++;return t[k];}});
print(prefix(b,wrapped,11,33,35),reads,sumHash(b));
let out=new Float64Array(a);
print(prefix(out,a,11,33,35),sumHash(out));

// An invariant base plus the running column. Reinstate the last row's
// lexical bindings before resuming a group with fewer than four rows.
function offset(output, input, height, width, stride, scale) {
    for(let row=0; row<height; row++){
        let place=row*stride;
        let acc=0;
        for(let i=0;i<width;i++){
            acc=output[place+i]=scale*(acc+input[place+i]);
        }
    }
}
const z=samples(20,35), extra=samples(20,35);
for(let n=0;n<80;n++) offset(z,extra,17,33,35,n&1?1:0.75);
print(sumHash(z));
offset(z,z,17,33,35,0.5);
print(sumHash(z));

// Discarding an index calculation must still call valueOf on each row.
function overwrite(output,input,stride,initial) {
    for(let row=0; row<8; row++){
        let k=row*initial;
        k=row*stride;
        let acc=0;
        for(let i=0;i<32;++i) {
            acc=output[k]=acc+input[k];
            ++k;
        }
    }
}
for(let n=0;n<36;n++) overwrite(z,b,35,34);
let hits=0;
overwrite(z,b,35,{valueOf(){++hits;return 35;}});
print(hits,sumHash(z));

// A read in another row and another column can see a recent store.
function cross(output) {
    var row, pos, i, acc;
    for(row=1;row<=12;row++){
        pos=row*35;
        acc=output[pos-5];
        for(i=0;i<32;i++){
            acc=output[pos]=acc+output[pos-30];
            ++pos;
        }
    }
}
for(let n=0;n<45;n++) cross(z);
print(sumHash(z));
