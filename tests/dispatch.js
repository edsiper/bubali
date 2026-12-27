// One hot call site accepts many different callable objects and closures.
function receiver(x, y) { "use strict"; return [typeof this, this.n, x, y].join(":"); }
function getter({ value = 5 } = {}) { return value; }
function maybe(x) {
    if (typeof x !== "number") return x + 7;
    if (x % 7 === 0) throw new RangeError(String(x));
    try { if (x % 3 === 0) throw x * 7; }
    catch (e) { return e * 2; }
    finally { if (x === 127) return "finally"; }
    return x - 1;
}
function make(tag) { return (a, b) => tag + a + b; }
function* seq(x) { yield x + 1; }
class Box { m(x, y) { return this.n + x + y; } }
const holder = {
    n: 3, m: receiver,
    apply(x) {
        let a = x;
        const result = this.m(a, 9);
        if (result && typeof result.next === "function") return result.next().value;
        return result;
    }
};
const methods = [
    receiver, make("one"), make("two"), Box.prototype.m, maybe, seq, Box,
    receiver.bind({ n: 99 }, 7), Math.max,
    new Proxy(receiver, { apply(fn, that, args) { return fn.apply(that, args) + "!"; }}),
    null, typeof Boolean === "function" && Boolean
];
for (let i = 0; i < 2000; ++i) {
    holder.m = i < 100 ? receiver : methods[i % methods.length];
    try { print(holder.apply(i)); } catch (err) { print(err.name); }
}
function bridge(fn, v) {
    try { return fn(v); } catch (e) { return e.name + ":" + e.message; }
}
for (let i = 0; i < 600; ++i) {
    const x = i < 100 ? i : { valueOf() { return i * 3; } };
    print(bridge(maybe, x), bridge(getter, { get value() { return i; } }));
}
function nest(f, n, a) { if (n < 1) return a; return 1 + f(f, n - 1, a); }
for (let i = 0; i < 100; i++) print(nest(nest, (i * 7) % 120, 42));
function through(fn, n) { return fn(n); }
async function later(n) { return n + 1; }
for (let i = 0; i < 100; ++i) through(later, i).then(x => print(x));
