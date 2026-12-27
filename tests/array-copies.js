(function () {
    "use strict";
    const trace = [];
    function shape(a) {
        let pieces = [];
        for (let i=0; i<a.length; ++i) {
            let v = a[i];
            pieces.push(!Object.hasOwn(a,i) ? "_" : Object.is(v,-0) ? "-0" :
                v === undefined ? "u" : JSON.stringify(v));
        }
        return a.length + ":" + pieces.join(".");
    }
    function check(label, fn) {
        let out;
        try { out = shape(fn()); } catch (e) { out = e.name; }
        print(label, out, trace.join("|"));
        trace.length = 0;
    }
    function slice(a,x,y) { return a.slice(x,y); }
    function copy(a) { return a.slice(); }
    function concat(a,b,c) { return a.concat(b,c); }
    function from(a,f) { return Array.from(a,f); }
    const fixed = Object.freeze([-0,1,"two",3,4,5,6,7,,undefined]);
    const cases = [[], [1], [,,], [0,,undefined,4,,6], fixed, new Array(9),
        Object.seal([1,,3,4]), [true,null,{name:"obj"}, [1,2]]];
    for (let i=0;i<150;i++) {
        slice(fixed,1,-1); copy(fixed); concat(fixed,[7,9],i); from(fixed);
    }
    for (const a of cases) {
        check("copy",()=>copy(a));
        check("from",()=>from(a));
        check("mapped",()=>from(a,(x,i)=>i + typeof x));
        for (const b of cases) check("concat",()=>concat(a,b,{index:5}));
        for (const s of [undefined, -Infinity, -30, -1.3, -0, 0, 1.5, 2, 5, Infinity, NaN, "4", false])
            for (const e of [0, undefined, 1, -1, -2.9, 8, Infinity]) check("slice",()=>slice(a,s,e));
    }
    const a = [10,11,12,13,14];
    check("shrink",()=>slice(a,{valueOf(){trace.push("start");a.length=2;return 1;}},undefined));
    check("grow",()=>slice(a,0,{valueOf(){trace.push("end");a[4]=123;return 9;}}));
    check("throw",()=>slice(a,{valueOf(){trace.push("throw");throw new RangeError();}},0));
    const b = [1,2,3];
    Object.defineProperty(b,0,{get(){trace.push("get 0");b[1]+=1;return -1;}});
    check("element",()=>copy(b));
    check("element",()=>concat(b,b,b));
    const h = Object.create(Array.prototype, {1:{get(){trace.push("inherited");return 77;}}});
    const holes = Object.setPrototypeOf([4,,6],h);
    check("holes",()=>copy(holes));
    check("holes",()=>from(holes));
    check("holes",()=>concat([1,2],holes,3));
    const target = [7,8];
    const p = new Proxy(target, {
        has(t,k) { trace.push("has " + String(k)); return Reflect.has(t,k); },
        get(t,k,r) { trace.push("get "+String(k)); return Reflect.get(t,k,r); }
    });
    check("proxy",()=>concat([1],p,3));
    check("proxy",()=>copy(p));
    check("proxy",()=>from(p));
    const spread = {[Symbol.isConcatSpreadable]:true,length:3,0:"s",get 2(){
        trace.push("last");target.length=1;return 4;
    }};
    check("spread",()=>concat([0],spread,target));
    const keep = [1,2];
    keep[Symbol.isConcatSpreadable] = false;
    check("keep",()=>concat([0],keep,undefined));
    const custom = [8,9];
    Object.defineProperty(custom, "constructor", {get(){
        trace.push("constructor");
        return {get [Symbol.species]() {
            trace.push("species");
            return function(n) {trace.push("new " + n); return {};};
        }};
    }});
    check("species",()=>copy(custom));
    check("species",()=>concat(custom,[4,5],6));
    const changed = [6,7];
    changed[Symbol.iterator] = function*(){trace.push("iterator");yield 11;yield 22;};
    check("replacement",()=>from(changed));
    const original = Array.prototype.slice;
    Array.prototype.slice = function(){trace.push("method");return [42];};
    try { check("method",()=>copy([6])); }
    finally { Array.prototype.slice = original; }
    check("restored",()=>copy(fixed));
})();
