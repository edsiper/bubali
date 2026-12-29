function consume(a,n) {
    let t=n;
    for (const x of a) t+=x;
    return t;
}
function weighted(a) {
    let t=0,i=1;
    for(const p of a) { const z = p.x*2+p.y; t += z*i; i++; }
    return t;
}
function output(a,y){
    let n=0;
    for(const v of a){y[n]=v+1;n++;}
    return n;
}
const a=Array.from({length:100},(_,i)=>i*0.5), b=a.map(x=>({x,y:x+1}));
for(let i=0;i<5;i++)print(consume(a,1),weighted(b));
let t=0;
for(let i=0;i<16;i++){const it=a.values();it.next();print(consume(it,i),it.next().done)}
for (const C of [Float64Array, Float32Array, Uint8Array,Uint16Array,Uint32Array,Int8Array,Int16Array,Int32Array]) {
    let typed=new C(a);
    for(let i=0;i<2;i++)print(C.name,consume(typed.values(),-i));
}
let hits=0;
let cur=b.values();
Object.defineProperty(b[35],"x",{get(){hits++;return cur.next().value.x;}});
print(weighted(cur),hits,cur.next().done);
cur=b.values();print(weighted(cur),hits);
let log=[];
const sparse=a.slice();
delete sparse[55];
Object.defineProperty(sparse,72,{get(){sparse.length=77;log.push(72);return 1;}});
const proto={get 55(){log.push(55);return 0.75;},__proto__:Array.prototype};
Object.setPrototypeOf(sparse,proto);
print(consume(sparse,0),log.join(),sparse.length);
print(consume([1,2,'x',4,5],0),consume("abc",2));
const custom=Object.assign(a.slice(),{[Symbol.iterator](){return [12,34].values()}});
print(consume(custom,0));
const target=new Float64Array(100);
print(output(a,target),target[99]);
let target2=a.slice(); print(output(target2,target2),target2[99]);
const short=[1,2];
const it=short.values();
print(consume(it,0),it.next().done);
short.push(42);
print(consume(it,0),it.next().done);
const err=a.slice(), iter=err.values();
Object.defineProperty(err,32,{get(){throw 2}});
iter.return=function(){print("return");return {}};
try{consume(iter,0)}catch(e){print(e,iter.next().value)}
const fail=a.slice(), x=fail.values();
fail[41]={valueOf(){throw 3}};
x.return=function(){print("return");return {}};
try{consume(x,0)}catch(e){print(e,x.next().value)}
function last(arr){var x=-1;for(var x of arr){} return x;}
print(last(a),last([]));


// A failed numeric conversion closes the iterator after the throwing
// element. The iterator saved by return can outlive the loop.
(function () {
    function fold(array) {
        let n = 0;
        for (const x of array) n += x;
        return n;
    }
    const data = [3, 4, 5, 6, 7, 8, 9, 10];
    for (let i = 0; i < 120; ++i) fold(data);
    const proto = Object.getPrototypeOf(data.values());
    let saved;
    proto.return = function () { saved = this; return {}; };
    data[4] = {valueOf() { throw 37; }};
    try { fold(data); } catch (e) { print(e, saved.next().value); }
    delete proto.return;
    print(fold(saved), saved.next().done);
    data[4] = 7;
    Object.defineProperty(data, 5, {get() { data.length = 6; return 99; }});
    print(fold(data), data.length);
})();
