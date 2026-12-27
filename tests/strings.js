"use strict";
function labels(out,k,n) {
    for(let i=0;i<n;i++)out.push("ID "+(i+k));
    return out;
}
function units(xs,n){
    const out=[];
    for(let i=0;i<n;++i)out.push(xs[i]+" °C");
    return out;
}
function histogram(n,k){
    let out=new Map();
    for(let i=0;i<n;++i)out.set(i-k,"#"+(i/2));
    return out;
}
function escaped(n){
    let out=[],s;
    for(let i=0;i<n;i++){
        s="a"+i;
        out.push(s);
    }
    return s;
}
function converted(n){
    let total=0,out=[];
    for(let i=0;i<n;++i){
        const text="2"+i;
        out.push(text);
        total+=+text;
    }
    return total;
}
for(const k of [0,1,-1,0.5,NaN,-Infinity,1e20,-1e21,1e-8,".01",1234567890123456]){
    const out=labels(["seed"],k,137);
    print(k,out.length,out[1],out[15],out.at(-1),out.join("/").length);
}
for(const len of [0,1,90,987]){
    const src=Array.from({length:len},(_,i)=>i/3);
    if(len>50){
        Object.defineProperty(src,40,{get(){print("read");return 500}});
        src[61]={valueOf(){print("value");return 1000}};
        src[70]="value ";
    }
    const out=units(src,len);
    print(out.length,out[40],out[61],out[70],out.join("~").length);
    const map=histogram(len,11);
    print(map.size,map.get(0),map.get(len-12),escaped(len),converted(len));
}
let list=labels([],2,150);
const copy=list.slice();
const calls=[];
const push=Array.prototype.push;
list.push=function(item){calls.push(item);return push.call(this,item)};
labels(list,2,100);
print(list.length,calls.length,copy.join(',').length);
const sparse=["x",,"z"], custom=Object.create(Array.prototype);
Object.setPrototypeOf(sparse,custom);
Object.defineProperty(custom,1,{get(){print("inherited");sparse[2]="q";return "y"}});
print(sparse.join("#"));
const parts=["A","B","C"];
print(parts.join({toString(){parts.length=1;return "-";}}));
const a=["a","b",null,"","z",undefined,"甲","😀","\udc00","\ud801"];
for(const sep of [""," ","🤓",undefined,3]){
    const s=a.join(sep);
    print(s.length,s.toLowerCase().length,s.toUpperCase().length,JSON.stringify(s),s.indexOf("甲"));
}
for(const x of ["abc", "ABC", "America", "a".repeat(1980), "x".repeat(128)+"î", "Iıİi", "ßﬄΣ"]){
    const u=x.toUpperCase(),l=x.toLowerCase();
    print(x.length,u.length,l.length,l.slice(0,8),u.slice(-7),x.toLocaleLowerCase("tr").slice(0,6));
}
for(let d=1;d<16;d++){
    const n=10**d;
    for(const k of [n-1,n,n+1,-n,-n-1])print(k,String(k),JSON.stringify(k),[""+k,k+"!"].join("/"));
}
