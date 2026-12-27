"use strict";
const list=[Math.abs,Math.pow,Map.prototype.get,Set.prototype.add,String.prototype.charCodeAt,
            Object.defineProperty, Array.isArray,Function.prototype.bind, Symbol.keyFor, Date.now];
function meta(fn){return [fn.name,fn.length,Object.getOwnPropertyNames(fn)].join(":")}
function flags(fn,k){const d=Object.getOwnPropertyDescriptor(fn,k);return [!!d.get,d.enumerable,d.writable,d.configurable].join(":")}
function check(fn,k){const v=fn[k];return v===undefined?"undefined":String(v)}
for(let i=0;i<130;i++)for(const fn of list)meta(fn);
const define=Object.defineProperty;
for(const [i,fn] of list.entries()) {
    print(i,meta(fn),flags(fn,"length"),flags(fn,"name"));
    const next=list[(i+1)%list.length];
    fn.owner={i, next};
    const alias=fn;
    define(fn,"name",{get(){return "getter"+this.owner.i}});
    print(meta(fn),check(alias,"name"),flags(fn,"name"),meta(next));
    delete fn.length;
    define(fn,"length",{value:1000+i,writable:true,configurable:true});
    print(meta(fn),flags(fn,"length"));
    define(fn,"name",{value:"new"+i});
    Object.seal(fn);
    print(meta(fn),flags(fn,"name"),flags(fn,"length"));
    fn.length=i;
    print(meta(fn),Object.isFrozen(Object.freeze(fn)));
}
print(Math.abs(-3), Math.pow(2,10), "wide".charCodeAt(3));
print(list.map(f=>f.owner.next.name).join());

