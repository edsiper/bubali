// The same named site visits records with inline storage, backing arrays,
// indexed elements, exotic internal slots and dictionary properties.
(function () {
    function read(r){return r.a + r.b + r.c + r.d;}
    function write(r,n){r.a=n;r.b=n+1;r.c=n+2;r.d=n+3;return read(r);}
    function grow(r,n) {
        for(let k=0;k<n;k++) r["extra"+k]=k;
        return r;
    }
    function stable(n){return {a:n,b:n+1,c:n+2,d:n+3};}
    const entries = [stable(1),stable(2),stable(3),stable(4)];
    let h=0;
    for(let k=0;k<500;k++) h=(31*h+write(entries[k&3],k))|0;
    print(h);
    entries.push(grow(stable(7),1),grow(stable(8),15),grow(stable(9),53));
    entries.push([],new Map(),new Set(),new Date(0),new WeakMap(),new WeakSet(),Object.create(null));
    entries.push(Object.create(stable(7)),new Proxy(stable(7),{}));
    for(let k=0;k<70;k++) for(const entry of entries){
        const result=write(entry,k);
        if(result!==4*k+6) throw new Error("field mismatch");
        h=(31*h+read(entry))|0;
    }
    print(h,entries[7].length,entries[8].size,entries[10].getTime());
    const o=stable(3), fallback=stable(100);
    for(let i=0;i<20;i++){print(read(o));o["x"+i]=i;}
    Object.setPrototypeOf(o,fallback);
    delete o.a;
    print(read(o),write(o,17),read(fallback));
    let trace=[];
    Object.defineProperty(o,"c",{get(){trace.push("r");return 20},set(v){trace.push(v)}});
    print(write(o,8),read(o),trace.join());
    const target=stable(20);
    for(let i=0;i<145;i++) write(target,i);
    Object.freeze(target);
    print(write(target,12),read(target));
    for(let k=0;k<50;k++) {
        const t=stable(k);
        grow(t,k%13);
        t.d={name:"payload"+k};
        for(let j=0;j<32;j++)grow({},j%3);
        if(t.d.name!=="payload"+k)throw Error("lost value");
    }
})();
