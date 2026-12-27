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
