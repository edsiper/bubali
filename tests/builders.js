function fill(n) {
    let a = new Array(n);
    for(let i=0;i<n;i++)a[i]=i+0.25;
    return a;
}
function append(first,end,dst) { for(let i=first;i<=end;i++)dst.push(i*3); return dst; }
function points(n,bias,dst) {
    for (let i=0;i<n;i++) dst.push({x:i+bias,y:i*i,z:2-i});
    return dst;
}
function convert(a,b){for(let i=0;i<a.length;i++)b.push(a[i]*2);return b;}
function project(a,b){for(const v of a)b.push({v:v.x,w:v.y});return b;}
function indexed(a,b,n){for(let i=0;i<n;i++)b[i]=a[i]+1;return b;}
function copy(a,b){for(const v of a)b.push(v+1);return b;}
function self(a,n){for(let i=0;i<n;i++)a.push(a[i]*2);return a;}
function show(x){print(x.length,x[0],x[x.length-1],JSON.stringify(x).length)}
for(let k=0;k<4;k++){
    const a=fill(128);
    show(a);
    show(append(3,200,[0,-1]));
    const p=points(100,2,[]);
    show(p);
    show(convert(a,[7,9]));
    show(indexed(a,[],120));
    show(indexed(a,a,120));
    show(indexed(a,new Float64Array(a.length),120));
    const it=p.values();
    it.next();
    show(project(it,[]));
    print(it.next().done);
    show(copy(a,[]));
    show(self([4],7));
}
let seen=[];
let src=fill(70), out=[42];
Object.defineProperty(src,38,{get(){seen.push(out.length,out[37],out[38]);out.push(8);return 10}});
show(convert(src,out));print(seen.join());
const p=points(100,5,[]);let cur=p.values();out=[0];
Object.defineProperty(p[43],"y",{get(){seen.push(out.length,out[43].v);return cur.next().value.y;}});
let q=project(cur,out);print(q[44].v,q[44].w,seen.join(),q.length,cur.next().done);
let count=0;
let altered=[];
Object.defineProperty(altered,"push",{get(){count++;return Array.prototype.push}});
show(append(4,52,altered));print(count);
let changed=[], orig=Array.prototype.push;
Array.prototype.push=function(x){count++;return orig.call(this,x*5)};
append(1,52,changed);
Array.prototype.push=orig;show(changed);print(count);
let a=[], b=fill(40);
const proto={__proto__:Array.prototype,set 18(v){this.x=v}};
Object.setPrototypeOf(a,proto);show(indexed(b,a,40));print(a.x,18 in a);
let s = fill(9);
function consuming(n) { let t=0; for (let i=0;i<n;i++) t+=s.push(i); return t; }
print(consuming(100),s.length);
for(let n of [0,-1,2.7,128,'3',NaN]) show(points(n,-1,[]));
try{append(0,90,Object.freeze([1]))}catch(e){print(e.name)}
try{append(0,100,Object.preventExtensions([]))}catch(e){print(e.name)}
function makeAgain(n){let a=[];for(let i=0;i<n;i++)a.push({p:i});return a;}
let v=makeAgain(34000);print(v.length,v[0].p,v[33999].p);
function throwAt(a,b){for(let i=0;i<a.length;i++)b.push(a[i]+5);}
let z=fill(80), result=[];Object.defineProperty(z,52,{get(){throw 1}});
try{throwAt(z,result)}catch(e){print(e,result.length,result[51])}

