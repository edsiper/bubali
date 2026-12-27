// Keep numeric conversion local to the expression. The same missing
// argument stays undefined when it is returned or compared.
"use strict";
function result(v) {
    return typeof v + "/" + (Object.is(v, -0) ? "-0" : String(v));
}
const log = [];
function calculate(n,k) {
    if (n < 0) return k;
    if (n === 0) return n + k;
    if (n === 1) return (k|13) + n;
    if (n === 2) return (k>>>1) + n;
    if (n === 3) return (k^42) * n;
    if (n === 4) return ~k;
    if (n === 5) return -k;
    return k===undefined ? n*2 : k;
}
function run(x) { return calculate(x); }
function richer(x) { return calculate(x, true, 3, 5); }
function partial(x) { return calculate(x, null); }
function shifted(x) { return calculate(x, false); }
const cases=[-1,-0,0,1,2,3,4,5,6,NaN,Infinity,"1","q",null,true,false,{},Symbol("s"),9n,
    {valueOf(){log.push("convert");return 4}}];
for (let i=0;i<120;++i) {
    run(i%7);richer(i%7);partial(i%7);shifted(i%7);
}
for (const x of cases) {
    for (const f of [run,richer,partial,shifted]) {
        try { print(result(f(x))); } catch(e) { print(e.name); }
    }
}
function fold(v,extra) {
    if(v) return (null * 5) / (extra|7) + (true << 2) + (9 ^ false);
    return ((~extra) - 1) * (-null);
}
function apply(n) {return fold(n);}
for(let i=0;i<300;i++) print(result(apply(i&1)));
print(log.join());

