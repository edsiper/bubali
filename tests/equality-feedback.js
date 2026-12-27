// Specialize each site independently, then cross the operand type boundary.
function strict(a,b) { return a === b; }
function identity(a,b) { return a == b; }
function different(a,b) { if (a != b) return 17; return 11; }
function symbols(a,b) { return a == b; }
function number(a,b) { return a == b; }
function boolean(a,b) { return a != b; }
function nullable(a,b) { return a == b; }
function tagged(a,b) { if (a === b) return 2; return 3; }
function names(a,b) { return a == b; }
const left = {}, right = {}, u = Symbol(), v = Symbol();
for (let i=0; i<320; ++i) {
    let even = (i & 1) === 0;
    const other = even ? left : right;
    if (strict(left, other) !== even || identity(left, other) !== even ||
        different(left, other) !== (even ? 11 : 17) || symbols(u, even ? u : v) !== even ||
        number(1, even) !== even || boolean(even, 1) === even ||
        nullable(other, even ? left : null) !== even ||
        tagged(u, even ? u : v) !== (even ? 2 : 3) ||
        names("x".repeat(92), "xx".repeat(46)) !== true) throw Error("bad comparison");
}
let events = [];
const convert = {[Symbol.toPrimitive](hint){ events.push(hint); return 42; }};
const fail = {valueOf() {events.push("throw");throw new RangeError("test");}};
for (const [fn, a, b] of [[strict,left,42],[identity,convert,42],[different,fail,true],
    [symbols,u,"string"],[number,1,null],[boolean,null,0],[nullable,convert,42],
    [tagged,u,undefined],[names,13,"13"]]) {
    try { print(fn(a,b),events.join()); } catch (e) { print(e.name,events.join()); }
}
const proxy = Proxy.revocable({}, {});
proxy.revoke();
const all = [undefined, null, true, false, 0, -0, Infinity, NaN, 7n, "7", "x", left, right, u, v, convert, proxy.proxy];
for (let fn of [strict,identity,different,symbols,number,boolean,nullable,tagged,names]) {
    for(let a of all) {
        let result = [];
        for(let b of all) {
            try { result.push(fn(a,b)); } catch(e) { result.push(e.name); }
        }
        print(result.join());
    }
}
print(events.join());
function freshA(a) { const b = {x:1}; return b === a; }
function freshB(a) { const b = {x:1}; return a === b; }
function match(c, a, b) { if (!c) return false; return a === b; }
function compare(c,b) { return match(c, 42, b); }
function like(v) { return v != null && typeof v === "object"; }
function maybe(v) { return v == null ? "empty" : "full"; }
for (let i=0; i<200; ++i) {
    match(true,left,right); compare(false,left); freshA(left); freshB(right); like(right); maybe(left);
}
for(let x of all.concat([42])) print(compare(true,x),freshA(x),freshB(x),like(x),maybe(x));
