
function calc(n,a,b){for(let i=0;i<n;i++){a.x=a.x+b.x; b.x=b.x+1} return a.x+":"+b.x}
function move(n,a,b){for(let i=0;i<n;i++){a.x=b.x; b.x=a.y;a.y=a.x;}return a.x+":"+b.x+":"+a.y}
function sum(a,v,n){for(let i=0;i<n;i++)a.x+=v[i];return a.x}
function read(a){let s=0;for(let i=0;i<a.limit;i++)s+=a.step;return s}
function change(a){for(let i=0;i<a.limit;i++)a.limit--;return a.limit}
function coercion(n,a){for(let i=0;i<n;i++){+a;a.x++}return a.x}
function strictStep(n,a){'use strict';for(let i=0;i<n;i++)a.x++;return a.x}
for(let j=0;j<4;j++){
 let o={x:1,y:3}, p={x:7};
 console.log(calc(11,o,p),calc(13,o,o),move(3,o,p),move(2,o,o),read({limit:120,step:2}),change({limit:100}));
 console.log(sum({x:0},[10,20,1,4],4),sum({x:1},new Uint32Array([2,3,4,5]),4));
 let idx=0, calls=0;
 const a={get x(){calls++;return idx},set x(v){calls++;idx=v}};
 console.log(calc(3,a,p),calls);
 let trace="";
 const proxy=new Proxy(o,{get(t,k){trace+="r";return t[k]},set(t,k,v){trace+="w";t[k]=v;return true}});
 console.log(calc(6,proxy,p),trace);
 console.log(calc(10,Object.freeze(o),p));
 try { console.log(strictStep(2,o)); }catch(e){console.log(e.name)}
 let v={x:3}, data=[1,2,3,4,5,6],seen;
 Object.defineProperty(data,3,{get(){seen=v.x;v.x=100;return 8}});
 console.log(sum(v,data,6),seen);
 let coercions=0;
 console.log(coercion(5,{x:1,valueOf(){coercions++;return 4}}),coercions);
}

function choose(n,a,b){
    let sum=0;
    for(let i=0;i<n;i++){
        const p = i%3===1 ? a : b;
        p.x+=p.y;
        sum+=p.x;
    }
    return [sum,a.x,b.x];
}
function selectUpdate(n,a,b){
    let sum=0;
    for(let i=0;i<n;i++){
        let p;
        if((i&1)===0)p=a;
        else p=b;
        p.y=p.x*2;
        p.x=p.y-i;
        sum+=p.x+a.y+b.x;
    }
    return [sum,a.x,b.x,a.y,b.y];
}
function alternate(n,x,y,k){
    let total=0;
    for(let i=0;i<n;i++){
        const obj=i<k?x:y;
        obj.x+=1;
        total+=x.x-y.x+obj.x;
    }
    return [total,x.x,y.x];
}
function captured(a,b){
    return n=>{
        let sum=0;
        for(let i=0;i<n;i++){
            const p=i&1?b:a;
            sum+=p.x;
            p.x++;
        }
        return [sum,a.x,b.x];
    }
}
function numericUse(n,a,b){
    let total=0;
    for(let i=0;i<n;i++){
        const p=i&1?a:b;
        total+=p.x;
        total+=+p;
    }
    return total;
}
function maybe(n,a,b){
    let total=0;
    for(let i=0;i<n;i++){
        const p=i&1?a:b;
        total+=p.x;
        total+=+a;
    }
    return total;
}
for(const n of [0,1,2,37,90,131]){
    const a={x:1,y:2}, b={y:5,x:3};
    print(choose(n,a,b),choose(n,a,a),selectUpdate(n,a,b),selectUpdate(n,b,b));
    for(const k of [-0,30,NaN,Infinity,-Infinity])print(alternate(n,a,b,k));
    print(captured(a,b)(n),captured(b,b)(n));
    const frozen=Object.freeze({x:4,y:2});
    print(choose(n,a,frozen),alternate(n,frozen,a,2));
    let hits=0;
    const o={y:3,get x(){++hits;return hits},set x(v){hits=v},valueOf(){hits++;return 4}};
    const p=new Proxy(b,{get(t,k){hits++;return t[k]},set(t,k,v){hits++;t[k]=v;return true}});
    print(choose(n,a,o),hits,selectUpdate(n,o,p),hits);
    print(numericUse(n,o,o),maybe(n,o,b),hits);
    const f={x:4,y:1,valueOf(){hits++;return 3}};
    print(numericUse(n,f,f),maybe(n,f,a),hits);
}

