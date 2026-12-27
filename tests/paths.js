// Exercise changing prototype chains, presence, extensibility and receivers.
function assign(o, x) { o.x = x; return o.x; }
function intern(o, x) { "use strict"; o.x = x; return o.x; }
function read(o) { return o.x; }
function start(o, x) {
    o.a = x; o.b = x + 1; o.c = x + 2; o.d = x + 3; o.e = x + 4;
    o.f = x + 5; o.x = x; o.g = x + 7; o.h = x + 8; o.i = x + 9;
    return o;
}
function attempt(f, o, value) {
    try { return [f(o, value), Object.hasOwn(o,"x")].join(";"); }
    catch (err) { return err.name; }
}
let g = 0, s = 0;
const plain = { x: 13 }, alternate = { x: 26 };
const getter = { get x() { g++; return this.marker; } };
const both = { get x() { g++; return this.marker; }, set x(val) { s++; this.marker = val + 1; } };
const fixed = Object.defineProperty({}, "x", { value: 39, writable: false });
const watched = new Proxy({ x: 52 }, {
    get(o, k) { g++; return o[k]; },
    set(o, k, v) { s++; o[k] = v; return true; }
});
const parents = [plain, alternate, getter, both, fixed, watched, null];
const root = Object.create(plain);
const middle = Object.create(root);
function make() {
    const o = Object.create(middle);
    o.marker = 6;
    return o;
}
for (let round = 0; round < 1000; ++round) {
    if (round % 9 === 0) Object.setPrototypeOf(root, parents[(round / 9) % parents.length]);
    if (round % 23 === 0) middle.x = round;
    if (round % 23 === 8) delete middle.x;
    if (round % 17 === 0) Object.defineProperty(root, "x", { configurable: true, get() { return round; } });
    if (round % 17 === 3) delete root.x;
    if (round % 7 === 0) plain["z" + round] = round;
    if (round % 11 === 0) alternate.x++;
    const value = make();
    const other = make();
    if (round % 6 === 0) Object.preventExtensions(other);
    if (round % 12 === 0) Object.freeze(value);
    print(read(value), attempt(assign, value, round), attempt(intern, other, -round),
          read(value), read(other), g, s);
    const bulk = start({}, round);
    print(Object.keys(bulk).join(""), bulk.b + bulk.e + bulk.i + bulk.x);
}
// Reuse the same call site while changing its holder from a dictionary
// object to an inherited data property, then back to an accessor.
function method(obj) { return obj.run(); }
class A { run() { return this.n; } }
class B extends A {}
class C extends B {}
for (let i = 0; i < 800; i++) {
    if (i % 50 === 5) B.prototype.run = function () { return this.n * 7; };
    if (i % 50 === 12) Object.defineProperty(B.prototype, "run", {
        configurable: true, get() { g++; return () => i; }
    });
    if (i % 50 === 32) delete B.prototype.run;
    const obj = new C();
    obj.n = i;
    print(method(obj), g);
}
