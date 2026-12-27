// The decrement is post-tested. After a side exit the active counter,
// index and accumulators must all describe the same completed prefix.
(function () {
    function total(n) {
        let s=0;
        do { s+=n; } while (--n);
        return [s,n];
    }
    function checksum(data,p,n) {
        let a=1, b=0;
        do { a=(a+data[p++])|0; b=(b+a)|0; } while (--n);
        return [a,b,p,n];
    }
    function copy(out,src,i,j,n) {
        let sum=0;
        do { const v=src[i++];out[j++]=v+n;sum+=v; } while (--n);
        return [i,j,n,sum];
    }
    function add(data,i,n) {
        let s=0;
        try {
            do { s+=data[i++]; } while (--n);
        } catch(e) { return [s,i,n,e.name]; }
        return [s,i,n];
    }
    function down(n) {
        let k=0;
        do { k++; } while (--n);
        return [k,String(n)];
    }
    const bytes=Uint8Array.from({length:2049},(_,i)=>(i*13+7)&255);
    const words=new Float64Array(4096);
    const dense=Array.from(bytes);
    for(let j=0;j<160;j++) {
        checksum(bytes,3,257);
        total(200);
        copy(words,bytes,5,13,231);
        add(dense,7,345);
        down(215);
    }
    for(const n of [1,2,3,4,5,7,8,10,31,32,33,127,128,129,1023,1024,1025,2047]) {
        print(n,total(n),checksum(bytes,1,n),copy(words,bytes,2,7,n),words[n+6],add(dense,2,n),down(n));
    }
    print(down(NaN),down("3"),down(28n),total(NaN));
    print(checksum(bytes,2046,6),copy(words,bytes,2046,0,7));
    const near=Array.from(bytes).slice(0,80);
    near[23]=1.125;
    print(add(near,0,49));
    delete near[8];
    print(add(near,0,49));
    near[8]=9;
    near[29]="q";
    print(add(near,0,34));
    near[29]=30;
    const log=[];
    Object.defineProperty(near,31,{get(){log.push(31);throw new TypeError();}});
    print(add(near,4,57),log.join());
    print(add(near,31,0),add(near,31,-1),add(near,31,0.5),add(near,31,NaN),log.join());
    const overlap = new Uint16Array(128).fill(7);
    print(copy(overlap,overlap,0,1,61), overlap[60],overlap[61]);
    function modify(n){let k=0;do{k++;if(k===1)n+=2;}while(--n);return k;}
    for(let j=0;j<95;j++)if(modify(8)!==10)throw Error("also mutated");
    const observed = down({valueOf(){log.push("count");return 3;}});
    print(observed,log.join());
})();
