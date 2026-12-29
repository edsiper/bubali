(function() {
    "use strict";
    let calls = 0, escaped;
    function missing() { return arguments[6]; }
    function pick(k) { return arguments[k]; }
    function read(i) { return pick((i & 7) + 1, 1, 2, 3, 4, 5); }
    function pair() { const value = arguments[6]; return [value, arguments.length, arguments[0]]; }
    function bounded() {
        let sum=0;
        for(let i=0;i<64;i++) sum += read(i) ?? 11;
        return sum;
    }
    let ok=0;
    for (let i=0; i<1300; ++i) {
        ok += (missing(7)===undefined) + (pair(7)[0]===undefined) + (read(i)??10) + bounded();
    }
    print(ok);
    Object.defineProperty(Object.prototype, "6", {
        configurable:true,
        get() {
            calls++;
            this.length = 17;
            this[0] = 42;
            escaped = this;
            if (typeof gc==="function") gc();
            return 23;
        }
    });
    let a,b,c,d,e;
    try {
        a=missing(9);
        b=read(5);
        c=pair(7).join();
        d=bounded();
        e=pick(6);
    } finally {
        delete Object.prototype[6];
    }
    print(a,b,c,d,e,escaped.length,escaped[0],calls);
    print(missing(9), read(5), pair(7).join(), bounded(), calls);
    Object.defineProperty(Object.prototype,"6", {configurable:true, get(){throw new Error("missing")}});
    try { print(missing(7)); } catch(e) { print(e.message); }
    finally { delete Object.prototype[6]; }
    const args=[["0001",1],["-0",2],[4294967295,3],[-1,4],[0.25,5]];
    for(const [k,val] of args) {
        Object.defineProperty(Object.prototype,k, {configurable:true, value:val});
        try {print(pick(k));} finally {delete Object.prototype[k];}
    }
})();
