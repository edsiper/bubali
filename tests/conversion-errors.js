// A diagnostic must not evaluate the offending object a second time.
function errorOf(thunk) {
    try { thunk(); print("ok"); }
    catch (e) { print(JSON.stringify([e.name, e.message])); }
}
let invoked = 0;
const trap = () => { invoked++; throw new Error("unexpected conversion"); };
const bad = Object.defineProperties({}, {
    valueOf: {get:trap}, toString: {get:trap}, [Symbol.toStringTag]: {get:trap}
});
class Shape {}
for (const x of [bad, new Shape(), new Map(), new Date(0), Object.create(null),
    Object(1), Symbol("x"), 13n, new Int32Array(1), new TypeError("cause")]) {
    errorOf(() => Map.prototype.get.call(x, 1));
    errorOf(() => Object.defineProperty({}, "test", {set:x}));
    errorOf(() => new Promise(x));
}
print(invoked);
for (const x of ["\udace", "\udfff", "e".repeat(999)+"\ud800\udc00", "z".repeat(1000)+"\u6f22"]) {
    try { BigInt(x); } catch (e) {
        print(e.name, e.message.length, JSON.stringify(e.message.slice(-17)));
    }
}
const view = new Uint16Array(8);
const buffer = view.buffer;
buffer.transfer();
for (const method of ["reduce", "keys", "join", "toSorted", "findLastIndex", "set"]) {
    errorOf(() => view[method]([2]));
}
errorOf(() => new Int16Array(view));
errorOf(() => new DataView(new ArrayBuffer(4), 2, 4));
errorOf(() => new RegExp("a(?:b", "i"));
errorOf(() => Function("return /b(?=c/g"));
errorOf(() => Reflect.apply(null, {}, []));
errorOf(() => String.prototype.trimEnd.call(undefined));
errorOf(() => "foo".repeat(-2.5));
errorOf(() => Object.defineProperty({}, "p", {get(){},writable:false}));
print(invoked);
