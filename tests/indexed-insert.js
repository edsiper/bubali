"use strict";
function write(a,k,v){a[k]=v}
function digest(a) {
    const keys=Object.keys(a);
    let total=0;
    keys.forEach(k=>{if(typeof a[k]==="number")total+=a[k]});
    return [a.length,keys.length,keys.slice(-6).join("/"),total].join();
}
for(const seed of [[],[1,,2],Array(32768),[,,,]]){
    const b=seed.slice();
    for(let i=0;i<300;i++) {
        write(b,i*5,i);
        write(b,String(i*4+1),i+100);
        if(i%9===0)delete b[i*4+1];
        if(i%31===0)print(digest(b));
    }
    for(const delta of [4096,4097,0,5,342,-1,65535,1]) {
        write(b,b.length+delta,delta);
        print(digest(b));
    }
    const n=b.length;
    Object.defineProperty(b,"length",{writable:false});
    for(const i of [n,4,n-3])try{write(b,i,42)}catch(e){print(i,e.name)}
    print(digest(b));
    Object.preventExtensions(b);
    for(const i of [n,0,2,4,n-6])try{write(b,i,46)}catch(e){print(i,e.name)}
    print(digest(b));
}
for(let i=0;i<24;i++){
    const a=Array(24), proto=[], log=[];
    Object.setPrototypeOf(a,proto);
    for(let j=0;j<90;j++)write(a,i,j);
    delete a[i];
    const holder=Object.create(Array.prototype);
    Object.defineProperty(holder,i,{
        set(v){log.push("set",v,this===a)},
        get(){log.push("get");return 321}
    });
    Object.setPrototypeOf(proto,holder);
    write(a,i,-1);
    write(a,String(i),-2);
    const k={[Symbol.toPrimitive](hint){log.push(hint);return i}};
    write(a,k,9);
    print(i,a[i],log.join(),Object.hasOwn(a,i));
    Object.setPrototypeOf(proto,Array.prototype);
    write(a,k,172);
    print(i,a[i],log.join(),Object.hasOwn(a,i));
}
const view=[];
for(let i=0;i<32;i++) {
    const proxy=new Proxy([],{
        getOwnPropertyDescriptor(t,k){view.push("desc");return undefined},
        set(t,k,v,r){view.push("set",v);return true}
    });
    const x=new Array(8);
    Object.setPrototypeOf(x,proxy);
    write(x,i,33);
    print(Object.hasOwn(x,i),view.splice(0).join());
}
const a=[];
write(a,4294967294,11);
write(a,4294967295,22);
print(a.length,a[4294967294],a[4294967295]);

// Train the same store on initialized holes, append at capacity boundaries
// and fill an existing logical length. Preserve the observable property key.
function fill(a, k, v) { return a[k] = v; }
for (const n of [0, 1, 2, 3, 5, 8, 16, 31, 32, 64, 127, 193, 513, 2049]) {
    const empty = [], holes = new Array(n);
    const values = [undefined, null, "value", {x: n}, -0, NaN, 3.25];
    let total = 0;
    for (const target of [empty, holes]) {
        for (let i = 0; i < n; ++i) {
            const value = values[i % values.length];
            if (!Object.is(fill(target, i, value), value) ||
                !Object.is(target[i], value) || !Object.hasOwn(target, i)) throw Error("lost element");
        }
        for (let i = 0; i < n; i += 3) delete target[i];
        for (let i = 0; i < n; i += 3) total += fill(target, i, i + 1);
        for (const key of [-0, -1, 1.5, Infinity, NaN, "-0", "01", 4294967295]) fill(target, key, 9);
        print(n, target.length, Object.keys(target).length, total);
    }
}
let hits = 0;
const receiver = [0, 1, 2];
Object.defineProperty(Array.prototype, 3, {
    configurable: true,
    set(v) { if (this === receiver) hits += v; }
});
try { fill(receiver, 3, 17); } finally { delete Array.prototype[3]; }
print(hits, receiver.length, Object.hasOwn(receiver, 3));
