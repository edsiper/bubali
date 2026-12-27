(function () {
    function inspect(cb) {
        try { return String(cb()); }
        catch (e) { return e.name; }
    }
    function test(which) {
        let output = [];
        for (let i=0; i<8; ++i) {
            try {
                if (i === which) output.push(v);
                if (i === which - 1) v = 11;
                if (i === which + 1) continue;
                let v = i + which;
                if (which & 1) v *= 3;
                output.push(v);
            } catch (e) { output.push(e.name); }
        }
        return output;
    }
    function arms(k) {
        switch (k) {
        case 0:
            let x = k + 2;
            if (k) return -1;
        case 1:
            return ++x;
        default:
            return typeof x;
        }
    }
    function skip(x,y) {
        if (x) {
            if (y) return z;
            return z=2;
            let z;
        }
        return x+y;
    }
    function defaults(a = b, b = 1) { return a+b; }
    class Parent { constructor(n) { this.n = n; } }
    class Child extends Parent {
        constructor(early,n) {
            const read = () => this.n;
            if (early === 1) read();
            if (early === 2) this.n;
            if (early === 3) eval("this.n");
            super(n);
            this.copy = read();
        }
    }
    for (let i=0;i<200;++i) {
        const k = i % 4;
        const line = [test(i%9),inspect(()=>arms(k)),inspect(()=>skip(k&1,k&2)),
            inspect(()=>defaults(i%3?i:undefined)),inspect(()=>new Child(k,i).copy)];
        if (i > 150) print(line.join(" "));
    }
    function shifts(x) {
        return [x|0, x>>>0, x>>>3, x<<37, x>>31, x^-99, x&0xffffffff,
            x|2251799813685313, x^1e80, x & 3.9, x>>>1e309];
    }
    for(const v of [1.5,-1.99,2**63+2048,-(2**83),1e68,Infinity,NaN,{},12n])
        print(inspect(()=>shifts(v)));

    function compound(a,k,f) { return a[k] += f(); }
    function select(a,k) { return a[k]; }
    function assign(a,k,v) { a[k]=v; }
    const a = new Int32Array([5,10,15,20]);
    for(let i=0;i<200;i++) {
        compound(a,i%4,()=>1);
        assign(a,i%4,select(a,i%4)+1);
    }
    const history = [];
    function key(x) { return {toString(){history.push("key" + x);return x}}; }
    function rhs() {history.push("rhs"); return 77}
    function attempt(f) {print(inspect(f),history.splice(0).join(),inspect(()=>a.join()));}
    attempt(()=>assign(a,key(1),rhs()));
    attempt(()=>select(null,key(0)));
    attempt(()=>assign(undefined,key(1),rhs()));
    attempt(()=>compound(a,3,rhs));
    attempt(()=>compound(a,2,()=>{a.buffer.transfer();return 3}));
    attempt(()=>select(a,key(0)));
})();
