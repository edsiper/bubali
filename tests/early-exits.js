// First differences can occur in any lane of the first or last group.
(function () {
    function compare(a,b) {
        for (let i=0; i<a.length; ++i) if (a[i] !== b[i]) return i;
        return -1;
    }
    function prefix(a,b,i,end) {
        for (; i<=end; ++i) if (a[i] != b[i]) break;
        return i;
    }
    function check(a,b,start,end,report) {
        for (let i=start; i<end; ++i)
            if (a[i] !== b[i]) throw report(i, a[i], b[i]);
        return "ok";
    }
    function sumUntil(a, n) {
        let index=0, sum=0;
        for (; index<n; ++index) {
            sum += a[index];
            if (a[index] >= 29) return [sum,index];
            sum += 1;
        }
        return [sum,index];
    }
    function withEffect(a, n) {
        let i=0;
        for (; i<n; ++i) {
            a[i] += 1;
            if (a[i] === 6) break;
        }
        return i;
    }
    let reports = 0;
    function report(i, x, y) { reports++; return [i,x,y].join("/"); }
    function run(a,b,i,n) {
        try { return check(a,b,i,n,report); } catch (e) { return e; }
    }
    for (let T of [Uint8Array,Int8Array,Uint16Array,Int16Array,Uint32Array,
                   Int32Array,Float32Array,Float64Array]) {
        // Distinct sites exercise monomorphic vector and mixed scalar reads.
        const first = Function("a","b","for (let i=0;i<a.length;++i) if(a[i]!==b[i]) return i;return -1;");
        const a = new T(104).subarray(1,102), b = new T(106).subarray(3,104);
        a.fill(17); b.fill(17);
        for(let k=0;k<16;k++) {
            compare(a,b); prefix(a,b,2,90); run(a,b,0,a.length); first(a,b);
        }
        print(T.name, first(a,b), compare(a,b), sumUntil(a,101), prefix(a,b,5,3));
        for(let i=0;i<a.length;i++) {
            b[i] = i&1 ? -1 : 0;
            print(i,first(a,b),compare(a,b),prefix(a,b,1,100),run(a,b,0,101));
            b[i] = 17;
        }
        for(let len=0;len<=34;len++) {
            let left=a.subarray(0,len), right=b.subarray(0,len);
            print(first(left,right),first(left,b),first(a,right),run(a,right,0,len+1));
        }
        b[0] = 19;
        print(Object.is(prefix(a,b,-0,100),-0),first(b,a),prefix(a,b,.5,3));
        b[0] = 17; b[60] = 31;
        print(sumUntil(b,101),first(b,a),prefix(a,b,7,60));
        if(T===Float32Array || T===Float64Array) {
            b[60] = 17;
            a[13] = -0; b[13] = +0; a[23] = b[23] = Infinity;
            print(first(a,b),compare(a,b),prefix(a,b,0,100));
            a[47] = b[47] = NaN;
            print(first(a,b),compare(a,b),prefix(a,b,0,100),run(a,b,0,101));
        }
        let x=new T(53); x[42]=1;
        print(first(x.subarray(0,51),x.subarray(1,52)),first(x,x));
        const unsigned = new Uint8Array(65).fill(255);
        print(first(unsigned,new Int8Array(unsigned.buffer)));
    }
    let a=new Array(99).fill(3), b=a.slice();
    for(let k=0;k<50;k++) { compare(a,b); prefix(a,b,1,95); sumUntil(a,a.length); }
    let events=[];
    delete a[34];
    print(compare(a,b), prefix(a,b,2,98), sumUntil(a,a.length));
    Object.setPrototypeOf(a,{get 34() {events.push("get"); b[62]=4; return 3;}});
    print(compare(a,b),prefix(a,b,1,98),run(a,b,0,a.length),events);
    Object.defineProperty(b, 37, {get(){events.push("throw");throw 57;}});
    print(run(a,b,0,98),events);
    let view = new Uint8Array(101), other = new Uint8Array(101);
    other[80]=1;
    for(let j=0;j<40;j++)compare(view,other);
    let reads=0;
    Object.defineProperty(view,"length",{get(){++reads; return 40;}});
    print(compare(view,other),reads);
    let x=new Array(50).fill(0);
    for(let j=0;j<25;j++){x.fill(0);x[27]=5;withEffect(x,50);}
    print(x.join(),reports);
    let v = new Uint16Array(101);
    const origin = v.buffer.transfer();
    print(compare(v,new Uint16Array(origin)),compare(new Uint16Array(origin),v));
})();
