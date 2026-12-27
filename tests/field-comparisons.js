// A shape hit may use a loaded field in the comparison. A side exit
// still needs the value from the correct getter for each individual use.
function absent(p) { if (p.item == null) return "empty"; return "value"; }
function defined(p) { return p.item !== undefined; }
function strict(p) { return p.item === null; }
function select(p,n) { return (p.item !== true ? -n : n) + (p.item === false ? 7 : 1); }
function less(p) { return p.item == false; }
function inherited(p) { return p.item != null; }
function inverted(p) { return false === p.item; }
function repeated(p) { return p.item == null ? null : p.item; }
function nested(p) { return p.record.item == null || p.more.item === true; }
const values = [0, -0, "", false, true, null, undefined, 1, "0", 33n, NaN, Infinity, {}, [], Symbol("item")];
let point = {item:0};
let proto = Object.create(point);
const couple = {record:point,more:proto};
function sample(p, n) {
  return [absent(p),defined(p),strict(p),select(p,n),less(p),inverted(p),repeated(p)===null].join(":");
}
for (let i=0;i<240;i++) {
  point.item = values[i % values.length];
  const text = sample(point,i);
  if (i < values.length || i >= 220) print(text,inherited(proto),nested(couple));
}
let log = [];
const side = {
  get item() {
    log.push("get");
    return log.length%2 ? false : null;
  }
};
const proxy = new Proxy(point,{get(o,k){log.push(k);return log.length%2===0?undefined:true}});
print(sample(side,13),log.join());
log=[];
print(sample(proxy,19),log.join());
let coercions=0;
const obj={valueOf(){coercions++;return 0}};
print(sample({item:obj},23),coercions);
const stop={get item(){throw "stop"}};
for (const call of [absent,defined,strict,select,less,inherited,inverted,repeated]) {
    try { call(stop,1); } catch(e) { print(call.name,e); }
}
delete point.item;
Object.setPrototypeOf(point,side);
log=[];
print(sample(point,5),inherited(proto),log.join());
log=[];
print(nested({record:side,more:side}),log.join());
print(nested({record:{item:null},more:stop}));
for (const v of [null,undefined]) {
  try { print(strict(v)); } catch(e) { print(e.name); }
}
