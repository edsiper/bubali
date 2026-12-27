function get(a, i) { return a[i]; }
const second = a => a[1];
function reverse(a, n) { return a[a.length - n]; }
function hiddenLength(a) { const n = a.length; a[n - 1]; return n; }
function holderLast(o) { return o.items[o.items.length - 1]; }
function ofBox(o, i) { return o.items[i]; }
class Record {
    constructor(items) { this.items = items; }
    last() { return this.items[this.items.length - 1]; }
}
function use(o, n) {
    const a = o.items;
    return [get(a, n), second(a), reverse(a, n), holderLast(o), ofBox(o, n), o.last(), hiddenLength(a)];
}
const a = [17,22,39];
const box = new Record(a);
for (let j = 0; j < 500; j++) use(box, j % 3);
for (let n of [NaN,1,-0,0,1.1,2.5,-1,3,4,Infinity,-Infinity,4294967296,-1e30,1e30,"2",null,true,undefined]) print(use(box,n).join());
for (let n = 4; n >= 0; n--) { a.length = n; print(use(box,1).join()); }
let count = 0;
Object.defineProperty(a, "1", {get() {count++; return 111;}});
a[-1] = 42;
print(use(box,1).join(),count);
box.items = [1,2,3];
let calls = [];
Object.defineProperty(box, "items", {
    get(){ calls.push("i"); return calls.length % 2 ? ["a","b","c","d"] : ["x","y"]; }
});
print(box.last(), calls.join());
calls = [];
print(holderLast(box), calls.join());
const keys = { valueOf() { calls.push("k"); return 1; } };
print(reverse([1,2,3], keys), calls.join());
// A repeated field read must never turn an unrelated offset into the key.
function both(x) { return x.a[x.b.length - 1]; }
function skip(o) { o.values[o.values.length - 2]; return o.values.length; }
const obj = {a:[1,2,3,4], b:[5,6], values:["foo","bar","baz"]};
for (let i=0; i<500; ++i) { both(obj); skip(obj); }
print(both(obj), skip(obj));
obj.b.length = 4;
print(both(obj));
print(reverse("abc", 2), second(new Int32Array([42, 17])));
