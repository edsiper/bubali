// Test full, partial and over-supplied argument lists after warm-up.
const mark = {toString(){return "object"}};
let seen = 0;
for (const n of [0,1,2,3,4,5,7,8,15,16,17,64]) {
    const params = Array.from({length:n},(_,i)=>"arg"+i).join(",");
    const f = Function(params, "var a,b,c; return ["+params+"].join('|')");
    const g = Function(params, '"use strict";return ['+params+'].join("|")+"@"+arguments.length');
    const args = Array.from({length:n+2}, (_,i)=>[i,mark,undefined,NaN,1n,null,false,3.75][i%8]);
    for(let i=0;i<96;i++) {
        seen += f(...args).length + g(...args).length;
    }
    for(let i=n+1;i>=0;i--) {
        const values=args.slice(0,i);
        print(n,i,f(...values),g(...values));
    }
}
print(seen);
function mapped(a,b){ arguments[0] = 77; b=23; return [a,b,arguments[1]].join() }
function duplicate(a,b,a){return [a,b,arguments[0]].join()}
function capture(x,y,z){return () => [x,y,z].join()}
function defaults(a,b=a+1,c=b+1){return [a,b,c].join()}
function rest(a,...more){return [a,more.length].join()}
function* suspended(a,b){yield a;yield b}
const arrow=(a,b,c,d)=>[a,b,c,d].join();
const object={method(a,b,c){return [this===object,a,b,c].join()}};
for(let i=0;i<150;i++) {
    mapped(1,2); duplicate(4,5,6); capture(mark,8,9)(); defaults(4); rest(1,2,3);
    arrow(1,2,3,4); object.method(1,2,3); Array.from(suspended(4,8));
}
for(const values of [[],[2],[mark,3],[1,2,3,4]]) {
    print(mapped(...values),duplicate(...values),capture(...values)(),defaults(...values),rest(...values));
    print(arrow(...values),object.method(...values),Array.from(suspended(...values)).join());
}

// Body variables can reuse the temporary slots used by parameter setup.
function fresh(a, b, c, d) {
    var x, y;
    const result = [a, b, c, d, x, y];
    x = a;
    y = b;
    return result.join("|");
}
const named = function self(a, b = () => self) {
    var x;
    return [a, b() === named, x].join("|");
};
function split(a, b = () => a, {c = b} = {}) {
    var a = "body";
    return [a, b(), c()].join("|");
}
function evalScopes(a, read = () => eval("a")) {
    var a = 91;
    return [read(), eval("a")].join("|");
}
function boxed(a, [b, c = () => b] = [a], ...rest) {
    var x;
    return () => [x, c(), rest.length, rest[0]].join("|");
}
function tdz(a = b, b = 7) { return [a, b].join("|"); }
for (let i = 0; i < 150; i++) {
    fresh(i, 2, 3, 4);
    named(i);
    split(i);
    evalScopes(i);
    boxed(i, [i + 1], i, 2)();
    tdz(i);
}
const saved = boxed(mark, [3], 8);
print(fresh(1, 2, 3, 4, 5), fresh(mark), fresh());
print(named(7), split(9), evalScopes(13), saved(), boxed(6)());
try { print(tdz()); } catch (e) { print(e.name); }

// A private callback may read its caller's first parameter after the
// inlined call. A replacement can keep that callback even when it throws.
(function () {
    function take(x, f) { return f(x); }
    let invoke = take, input = 2, sequence = 0;
    function record(item, unused) {
        var value = invoke(input, function (x) { return item + x; });
        return {value, sequence: sequence++, item};
    }
    function batch(base) {
        let sum = 0;
        for (let i = 0; i < 200; ++i) {
            const r = record(base + i);
            if (r.item !== base + i || r.value !== r.item + input) throw Error("binding");
            sum += r.value;
        }
        return sum;
    }
    for (let i = 0; i < 12; ++i) batch(i);
    // Re-enter while the outer invocation still needs its binding.
    sequence = {valueOf() {
        sequence = 90;
        if (record(71).item !== 71) throw Error("nested call");
        return 5;
    }};
    const outer = record(33);
    const saved = [];
    invoke = function (x, f) {
        saved.push(f);
        if (saved.length % 3 === 0) throw saved.length;
        return f(x);
    };
    let failed = 0;
    for (let i = 0; i < 120; ++i) {
        try { record(i); } catch (e) { failed += e; }
    }
    invoke = take;
    const total = batch(123);
    if (typeof gc === "function") gc();
    print(outer.item, outer.sequence, failed, total, new Set(saved).size,
        saved.every((f, i) => f(8) === i + 8), record("x").value);
})();
