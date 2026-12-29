"use strict";

// Keep only a few records from each group. Some dead siblings own
// storage outside their original page by the time the collector runs.
function rows(n,seed) {
    const a=[];
    for (let i=0;i<n;i++) a.push({x:i+seed,y:2*i});
    return a;
}

const retained=[], references=new WeakMap();
let calls=0;
function produce(i) {
    const a=rows(400+i%41*9,i);
    const key=a[11], child=a[a.length-1];
    child[8]=i;
    key.link=child;
    references.set(key,a[73]);
    retained[i%13]=key;
    for (let j=41;j<a.length-10;j+=167) {
        const v=a[j];
        v.a=i; v.b=i+1; v.c=child;
        Object.freeze(a[j+1]);
        delete a[j+2].x;
        Object.defineProperty(a[j+3],"x",{get(){calls++;return child.y}});
        Object.setPrototypeOf(a[j+4],child);
    }
    return a[44].x;
}
let digest=0;
for (let i=0;i<210;i++) {
    digest=(digest*31+produce(i))|0;
    if (i%17===0 && typeof gc==="function") {
        if (i%51===0) gc();
        else gc({type:"minor"});
    }
    for (const ref of retained) {
        const seed=ref.x-11, child=ref.link;
        if (child[8]!==seed || references.get(ref).x!==seed+73) throw Error("lost record");
        digest=(digest*33+child.y+ref.x)|0;
    }
}
print(calls,digest);
