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

// Use a comparison on two different branches. Its operands may have
// changed by the time the branch executes, and conversion can run JS.
(function () {
    function rank(a, b) {
        const ordered = a === a, first = a < b, equal = a === b;
        if (a > 8) return ordered && first ? -3 : 4;
        if (b > 5) return first ? -1 : 0;
        if (ordered && first) return -7;
        return equal ? 29 : 17;
    }
    function scan(rows) {
        let total = 0;
        for (let i = 0; i < rows.length; ++i) {
            const a = rows[i].a, b = rows[i].b;
            const left = rank(a, b), right = rank(b, a);
            const lower = left < right;
            if (left === 29 && lower) total += 16;
            else if (lower) total -= left;
            else if (left !== right) total += right;
        }
        return total;
    }
    const rows = [];
    for (let i = 0; i < 65; ++i) rows.push({a: i % 21 - 12, b: i % 13 - 7});
    let total = 0, conversions = 0;
    for (let i = 0; i < 200; ++i) total += scan(rows);
    const values = [-0, 0, 8, 9, NaN, Infinity, -Infinity, Number.MIN_VALUE];
    for (const a of values) for (const b of values) rows.push({a, b});
    for (let i = 0; i < 30; ++i) total += scan(rows);
    rows[3].a = {valueOf() { ++conversions; return 4; }};
    for (let i = 0; i < 8; ++i) total += scan(rows);
    print(total, conversions);
})();

// Numeric NaNs and tagged values both set the unordered flag. Only the
// latter can require JavaScript conversions or throw at the comparison.
(function () {
    let trace = "";
    const left = { valueOf() { trace += "l"; return 3; } };
    const right = { valueOf() { trace += "r"; return 9; } };
    for (const op of ["<", "<=", ">", ">=", "==", "!="]) {
        for (const invert of ["", "!"]) {
            const select = Function("a", "b",
                "if (" + invert + "(a " + op + " b)) return 1; return 0");
            for (let n = 0; n < 256; ++n) select(n % 7, n % 3);
            print(op, invert, select(-0, 0), select(NaN, 3), select(4, NaN),
                  select(NaN, NaN), select(Infinity, Infinity));
            print(select(left, right), select(left, 3), select("11", "2"),
                  select(null, undefined), select(2n, 2), trace);
            try { print(select(0, Symbol())); }
            catch (error) { print(error.name); }
        }
    }
})();
