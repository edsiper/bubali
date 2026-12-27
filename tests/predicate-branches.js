// A call with a dead result can branch directly. A returned logical
// expression must preserve its exact value on both outgoing edges.
(function(){
    "use strict";
    function has(x,m) { return (x & m) !== 0 || x === -1; }
    function clear(x,m) { return (x & m) === 0 && x > -3; }
    function inRange(x,m) { return x >= 0 && x < m; }
    let calls = 0;
    function next(x) { ++calls; return x; }
    function choose(fn,x,m) {
        const out = [];
        if (fn(next(x),m)) out.push("yes");
        if (!fn(next(x),m)) out.push("no");
        if (fn(next(x),m) && !clear(next(x),m)) out.push("both");
        if (fn(next(x),m) || inRange(next(x),m)) out.push("either");
        out.push(fn(next(x),m) && 41, fn(next(x),m) || 21);
        return out.join();
    }
    function nested(x,m) {
        if (has(x,m)) {
            if (inRange(x,m)) return x;
            return x + 1;
        }
        if (!clear(x,m)) return m;
        return 2;
    }
    function loop(start,mask){
        let n = 0;
        for (let i=start; inRange(i,200); ++i) {
            if (has(i,mask)) continue;
            if (!clear(i,64)) break;
            n+=i;
        }
        return n;
    }
    function report(fn,x,m) {
        calls=0;
        try { print(choose(fn,x,m),calls); } catch(e) { print("throw",e.name,calls); }
    }
    for (let i=0;i<512;++i) {
        report(has, (i&31)-4, 3);
        print(nested(i&15,7),loop(i&15,i&7));
    }
    const special = [NaN, Infinity, -Infinity, 0, -0, -1, 2.75, -3.5, 2**31, 2**32+1, 2**64+8192, 8192];
    for (const x of special) {
        for (const m of special) {
            for (const fn of [has,clear,inRange]) report(fn,x,m);
            print(nested(x,m));
        }
    }
    for (const value of [null,true,"","4",{},undefined, Symbol(),3n]) report(has,value,7);
    let count = 0;
    report(has,{ valueOf(){ if(++count === 4) throw new Error("stop");return count; }},1);
    print(count);
    for (const fn of [()=>"tail",()=>null,()=>0,()=>-1,()=>undefined,()=>({})]) report(fn,4,1);
    report(new Proxy(has,{apply(fn,recv,args){ ++calls; return Reflect.apply(fn,recv,args); }}),7,3);
})();
