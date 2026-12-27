"use strict";
function make(key, form) {
    const f = form === 0 ? o => o[key]
        : form === 1 ? o => o?.[key]
        : form === 2 ? o => o == null ? 23 : o[key]
        : form === 3 ? o => o != null ? o[key] : 24
        : form === 4 ? o => o === null ? 25 : o[key]
        : o => o !== null ? o[key] : 26;
    f.change = k => { key = k; };
    return f;
}
function select(f, obj) { return f(obj); }
function emit(f,o) {
    try { print("result",select(f,o)); } catch(e) { print("throw",e.name || e); }
}
const data={red:3,green:5,blue:7};
const keys=["red","green","blue"];
for (let form=0; form<6; ++form) {
    const funcs=keys.map(k=>make(k,form));
    const invoke=Function("f","o","return f(o)");
    for (let i=0;i<200;++i) {
        const f=funcs[i%3];
        if (invoke(f,data)!==data[keys[i%3]]) throw Error("fresh cell");
        if (i%4===0) emit(f,data);
    }
    for (const f of funcs) {
        for (const o of [null,undefined,{},7,"red",{blue:-7,red:-3,green:-5},Object.create(data)]) emit(f,o);
        f.change({[Symbol.toPrimitive](hint){print("key",hint);return "blue";}});
        emit(f,null);
        emit(f,new Proxy(data,{get(t,k){print("get",k);return t[k]}}));
        f.change({toString(){throw 77;}});
        emit(f,data);
        f.change("green");
        emit(f,{get green(){print("getter");return 11;}});
    }
}
function at(o,k) {return o?.[k];}
function call(f,a,k) {return f(a,k);}
for (let i=0;i<320;i++) print(call(at,data,keys[i%3]));
const sym=Symbol("key");
print(call(at,{[sym]:7},sym));
print(call(at,"abc",2));
print(call(at,null,{toString(){throw 0;}}));
print(call((o,k)=>o[k]*2,data,"green"));
// An unrelated predicate must never be folded based on the receiver.
function different(o,k,other){return other==null ? 0 : o[k]}
function another(f,k,p){return f(data,k,p)}
for(let i=0;i<100;i++) print(another(different,keys[i%3],i%5 ? data : null));

