// A pure numeric branch can be inlined even when another arm calls JS.
// Values may come from actual captured cells, global bindings or fields.
let maskForTag = 7;
let side = 0;
function other(x) { ++side; return String(x); }
function choose(a, cb) {
    const x = a.nested.tag;
    const v = ((x & maskForTag) * 2 + 1) / 4;
    if (v >= 1) return v;
    if (x === -1) return -v;
    return cb(x);
}
function make(off) {
    return {
        f(i, cb) {
            let x = i + off;
            if ((x >>> 1) === 0) return cb(i);
            let v = -((x << 2) | off);
            if (v & 2) return v;
            if (typeof i === "number") return ~v;
            return cb(i);
        },
        set(x){off = x;}
    };
}
function test(g,x) { return g(x,other); }
function nested(o) { return choose(o, other); }
function check(num,cb) {
    let a=+num;
    if ((a-1) !== 0) return a*2;
    return cb(a);
}
function last(x) { return check(x,other); }
let obj={nested:{tag:5}}, a=make(1),b=make(-9);
for(let n=0;n<400;++n) {
    obj.nested.tag=n%37;
    if(n%29===0) a.set(n-600);
    if(n%39===0) maskForTag=n%15;
    print(n,nested(obj),test(n%2?a.f:b.f,n),last(n),side);
}
let gets=0;
let changing = {
    get nested() { ++gets; return {get tag(){++gets; return 7;}}; }
};
let convert = {valueOf() {++gets;return 3;}};
for (let arg of [-0,0,.5,-1,-7,0xFFFFFFFF,2**40+1,2**62,2**77,NaN,
                 Infinity,-Infinity,convert,null,undefined,true,"32"]) {
    print(String(arg),test(a.f,arg),last(arg),Object.is(last(arg),-0),
          nested({nested:{tag:arg}}),nested(changing),side,gets);
}
try { test(a.f,1n); } catch(e) { print(e.name); }
try { nested({nested:null}); } catch(e) { print(e.name); }
maskForTag = {valueOf(){++gets;return 7;}};
print(nested(obj),side,gets);
function lazy(x, cb) {
    if (x === 0) return 42;
    if (hidden > x) return hidden+2;
    return cb(x);
}
for (let i=0; i<100; ++i) print(lazy(0, other));
try { lazy(1, other); } catch(e){print(e.name);}
let hidden = 32;
print(lazy(1,other),lazy(78,other),side);
