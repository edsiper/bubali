// Dynamic name feedback must survive polymorphism, re-entry and key coercion.
function read(o, k) { return o[k] }
function field(o, k) { return o[k] }
function modify(o, k) { return o[k] += 1 }
function capture(f) { try { return String(f()) } catch (e) { return e.name } }
const first = Symbol("id"), second = Symbol("id"), registry = Symbol.for("id");
const own = {id: 8, label: 13}, sym = {[first]: 21, [second]: 34, [registry]: 55};
let total = 0;
for (let i=0; i<300; ++i) {
    total += read(sym, first) + field(own, "id") + modify(own, "label");
}
print(total, own.label);
const log = [];
const k = { [Symbol.toPrimitive](hint) { log.push("to " + hint); return first } };
const fault = { toString() { log.push("throw"); throw new RangeError() } };
const inherited = Object.create(sym);
const proxy = new Proxy(sym, {get(o, key, receiver) {
    log.push(key===first ? "first" : String(key));
    return Reflect.get(o, key, receiver);
}});
for (const obj of [sym, own, inherited, proxy, [88], null]) {
    for (const key of [first, second, registry, "id", "label", "i"+"d", 0, "0", k, fault]) {
        print(capture(()=>read(obj,key)),capture(()=>field(obj,key)));
    }
}
Object.defineProperty(sym, first, {get() {
    log.push(this === inherited ? "inherited" : "own");
    return read(this,second);
}});
print(read(sym,k), read(inherited,first), read(proxy,k), read(sym,registry));
delete sym[first];
print(read(sym,first),read(inherited,k));
Object.defineProperty(inherited, first, {value: 89, writable:true});
print(modify(inherited,k),inherited[first],modify(own,"id"),modify(own,"label"));
for (let i=0;i<250;i++) {
    const fresh=Symbol("id"), o={ [fresh]:i, id: 100+i };
    if (read(o,fresh)!==i || read(o,first)!==undefined || field(o,"id")!==100+i) throw Error("alias");
}
print(log.join("|"));
