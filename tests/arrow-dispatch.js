// Each arrow below gets a new closure even when the code is shared.
// Alternate direct, method and polymorphic calls through the same site.
(function () {
    function init(seed) {
        this.seed = seed;
        return (n) => {
            try {
                if (n < 0) throw this;
                return this.seed + n + arguments[0] + (new.target === init ? 100 : 0);
            } catch (obj) {
                return [obj === this, obj.seed, new.target && new.target.name].join();
            }
        };
    }
    function Other() {}
    const a = new init(17);
    const b = init.call({}, 36);
    const c = Reflect.construct(init, [33], Other);
    const d = init.bind({}, 6)();
    function call(f, n) { return f(n); }
    function method(o, n) { return o.run(n); }
    function mixed(o, n) { return o.run(n); }
    let total = 0, called = 0;
    const out = { seed:-1, run:null };
    const obj = { seed: 32, run(n) { if (n < 0) throw this; return this.seed + n; } };
    for (let i=0; i<500; ++i) {
        out.run = [a,b,c,d][i&3];
        total += call(out.run, i) + method(out, i) + mixed(i%3 ? obj : out, i);
    }
    print(total);
    for (const f of [a, b, c, d]) {
        out.run = f;
        print(call(f,-1),method(out,-1),mixed(out,-1),method(out,4),call(f,2));
    }
    const viaProxy = new Proxy(c, {
        apply(target, receiver, args) {
            ++called;
            return target.apply(receiver,args);
        }
    });
    print(call(viaProxy, 7), called, call(a.bind(null, -1), 99));
    class A { constructor(n) { this.seed=n; } id(n){return this.seed+n;} }
    class B extends A {
        constructor(n) {
            const f = x => { try {return super.id(x)} catch (e) {return e.name} };
            const g = x => this.seed+x;
            let s = 0;
            for(let i=0;i<70;i++) {
                if (call(f,i)==="ReferenceError") ++s;
                try { call(g,i); } catch(e) { if(e.name==="ReferenceError") ++s; }
            }
            super(n);
            for(let i=0;i<70;i++) s+=call(f,i)+call(g,i);
            print(s);
            this.run=f;
        }
    }
    const fn=new B(42).run;
    print(call(fn,1), call(a,3));
    function makeStrict(){
        "use strict";
        return n=>[String(this),typeof this,n,arguments.length].join();
    }
    for (const value of [null,undefined,67,true,"ok",Symbol("z")]) {
        const f=makeStrict.call(value,1,2);
        out.run=f;
        for(let i=0;i<100;++i) method(out,i);
        print(method(out,37),call(f,11));
    }
    call(async x=>2*await x,9).then(print);
    print(call(a,4),call(b,2));
})();
