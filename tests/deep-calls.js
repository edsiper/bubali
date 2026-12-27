// Every suspension must resume after the call, with this, arguments and
// catch/finally state intact even when a callee triggers collection.
(function () {
    let entered=0, exited=0, sum=0;
    function down(n,o,cb) {
        ++entered;
        let x={n:n, o:o};
        try {
            if (n===0) return cb(x);
            let v = down(n-1, x, cb);
            return v+x.n;
        } catch (e) {
            if (n===500) return e.a;
            throw e;
        } finally {
            ++exited;
            sum+=x.n;
        }
    }
    print(down(2400,null,x=>x.o.n),entered,exited,sum);
    print(down(1200,null,x=>{throw {a:x.o.n+4}}),entered,exited,sum);
    let base={
        bias: 2,
        f(n,v,...rest){
            if (n === 0) return [this.bias,v,arguments[2],arguments.length,rest.length].join();
            let x = this.g(...[n-1,v+this.bias,n]);
            return n===20 ? x+"|"+this.bias : x;
        },
        g(n,v,k) {
            if (k%100===0) this.bias++;
            return this.f(n,v,k);
        }
    };
    print(base.f(900,0,0));
    function make(k) {
        let inc = n => n > 0 ? this.m+inc(n-1) : k;
        return inc;
    }
    print(make.call({m:3},11)(800));
    function tail(n,x) {
        "use strict";
        if(n===0)return x;
        return tail(n-1,x+n);
    }
    function b(n) {
        "use strict";
        // Leave headroom for d8's own stack and variable tiering point.
        if (n===0) return tail(6000,9);
        return 2+b(n-1);
    }
    print(b(810));
    function primitive(n) {
        if (!n) return typeof this+" "+this.valueOf();
        let r = (42).recurse(n-1);
        return r;
    }
    Number.prototype.recurse=primitive;
    try { print((3).recurse(162)); }
    finally { delete Number.prototype.recurse; }
    function derived(n) {
        return n>0?1+derived(n-1):new.target===undefined?5:3;
    }
    print(derived(680));
})();
