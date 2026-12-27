// Bounded read-only calls with dense arrays. Every failed guard must run
// observable getters and key conversions exactly once and in source order.
class Box {
    constructor(items) { this.items = items; }
    read(i) { return this.items[i]; }
    size() { return this.items.length; }
}
class List {
    constructor(items) { this.box = new Box(items); }
    at(i) { return this.box.read(i); }
    size() { return this.box.size(); }
}
class Wrap {
    constructor(list) { this.list = list; }
    read(i) { return this.list.at(i); }
    size() { return this.list.size(); }
}
const data = [1,"z",-0,undefined,null,true,{},17n,NaN];
const list = new List(data);
const wrap = new Wrap(list);
function read(wrapper, i) { return wrapper.read(i); }
function length(wrapper) { return wrapper.size(); }
function single(box, i) { return box.read(i); }
function pair(wrapper, i) { return wrapper.at(i); }
function check(i) {
    const expected = data[i];
    print(String(i), Object.is(read(wrap, i), expected), Object.is(pair(list, i), expected),
          Object.is(single(list.box, i), expected), length(wrap), data.length);
}
for (let j = 0; j < 500; ++j) {
    const i = j % data.length;
    if (!Object.is(read(wrap, i), data[i]) || !Object.is(single(list.box, i), data[i]) ||
        !Object.is(pair(list, i), data[i]) || length(wrap) !== data.length) throw Error("warm");
}
for (const i of [0,1,2,3,4,5,6,7,8,-0,9,10,-1,1.5,-0.5,"5",null,undefined,NaN,Infinity,-Infinity,4294967296,2n]) check(i);
let effects = [];
const key = {[Symbol.toPrimitive](hint){ effects.push(hint); return 2; }};
print(Object.is(read(wrap, key), -0), effects.join());
const other = new Proxy(data, { get(target, prop) { effects.push("array-" + prop); return target[prop]; } });
list.box.items = other;
print(read(wrap, 1), length(wrap), effects.join());
list.box.items = data;
const original = Object.getOwnPropertyDescriptor(Box.prototype, "read");
Box.prototype.read = function(i) { effects.push("changed"); return i + 70; };
print(read(wrap, 1), effects.join());
Object.defineProperty(Box.prototype, "read", {
    configurable:true, get() { effects.push("getter"); return original.value; }
});
print(read(wrap, key), effects.join());
Object.defineProperty(Box.prototype, "read", original);
const oldProto = Object.getPrototypeOf(list.box);
Object.setPrototypeOf(list.box, { read(i) { return i - 11; } });
print(read(wrap, 1));
Object.setPrototypeOf(list.box, oldProto);
Object.defineProperty(data, "2", {get(){effects.push("element");return 12;}, configurable:true});
print(read(wrap, 2), effects.join());
delete data[2];
const custom = Object.create(Array.prototype, {2:{get(){effects.push("inherited");return 13;}}});
Object.setPrototypeOf(data, custom);
print(read(wrap, 2), effects.join());
data.length = 1;
print(read(wrap, 6), length(wrap));
if (typeof gc === "function") gc();
list.box.items = new Uint16Array([100,101,102]);
print(read(wrap, 1), length(wrap));
Object.defineProperty(list, "box", {get(){effects.push("outer");throw new RangeError("stop");}});
try { read(wrap, key); } catch (e) { print(e.name, effects.join()); }

// Own method slots can change without affecting layout. Reject wrappers
// whose calls hide effects, even on a path that was hot during warmup.
let n = 0;
const obj = {
    slot: { values:[2,3,5], get(i) { return this.values[i]; } },
    run(i) { return this.slot.get(i); },
};
function indexed(o, i) { return o.run(i); }
for (let j = 0; j < 500; ++j) indexed(obj, 0);
obj.slot.get = function(i){ n++; return this.values[i] * 3; };
print(indexed(obj, 2), n);
obj.slot.get = 0;
try { indexed(obj, 2); } catch (e) { print(e.name); }
obj.run = function(i){ this.slot.values.push(11); return this.slot.values[i]; };
print(indexed(obj, 3), obj.slot.values.length);
