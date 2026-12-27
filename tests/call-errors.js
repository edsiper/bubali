"use strict";
// Error formatting must avoid user conversions, including proxy traps.
let touched=0;
const traced={toString(){touched++;return "user"},valueOf(){touched++;return 42}};
function fail(name,receiver) {
    try{ Reflect.apply(Function.prototype[name],receiver,[]); }
    catch(e){ return e.name+" "+e.message }
    throw Error("unexpected call");
}
for (const name of ["call","apply","toString","bind"]) {
    for (const x of [null,undefined,true,123.25,-0,2n,"a",Symbol("s"),Symbol.iterator,[],{},new Date(0),
                     new Map(),new Int8Array(),Object.create(null),traced,new Proxy({}, {get(){touched++}})]) {
        print(fail(name,x));
    }
}
print(touched);

