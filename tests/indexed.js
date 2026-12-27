"use strict";
function sample(a, i) {
    return a[i] + a[(i + 1) & 31];
}
function every(a, count) {
    let sum = 0;
    for (let i = 0; i < count; ++i) sum += sample(a, i & 31);
    return sum;
}
function one(a, k) { return a[k]; }
function hot(a, k) { return one(a, k); }
function fill(a, input, order) {
    for (let i = 0; i < order.length; ++i) a[i] = input[order[i]];
}
function gather(a, order) {
    let sum = 0;
    for (let i = 0; i < order.length; ++i) sum += a[order[i]];
    return sum;
}
function many(a, b, c, d, e, n) {
    let sum = 0;
    for (let i = 0; i < n; ++i) {
        const k = (i * 7) & 31;
        sum += a[k] + b[k] + c[k] + d[k] + e[k];
    }
    return sum;
}

const order = Array.from({length:2048}, (_, i) => (i * 7 + (i >> 3)) & 31);
const dense = Array.from({length:32}, (_, i) => i * 3 - 48);
function trial(a) {
    for(let i = 0; i < 100; ++i) {
        if (!Object.is(hot(a, i & 31), a[i & 31])) throw new Error("load");
    }
    const out = [];
    fill(out, a, order);
    print(every(a, order.length), gather(a, order), out[0], out[1024], out.length);
    for(const k of [-0, 0.1, NaN, 31, 32, -1, -1.1, Infinity, 2**50, "2", "02", 2n, {toString(){return "3"}}]) {
        const value = hot(a, k);
        if (!Object.is(value, a[k])) throw Error(String(k));
    }
}
trial(dense);
for(const C of [Int8Array, Uint8Array, Int16Array, Uint16Array, Int32Array, Uint32Array, Float32Array, Float64Array]) {
    trial(new C(dense));
    const more = Function("a", "n", "let x = 0; for(let i=0;i<n;i++)x+=a[(i*5)&31]; return x;");
    print(C.name, more(new C(dense), 2048), more(new C(dense), 1024));
}
const raw = new BigUint64Array(32).fill(0xfffb000000001234n);
const floats = new Float64Array(raw.buffer);
print(many(dense, dense, dense, dense, dense, 10000));
print(many(dense, dense, dense, dense, floats, 10000), Number.isNaN(hot(floats, 5)));
const reads = [];
const special = dense.slice();
Object.defineProperty(special, 6, {get() {reads.push(6);return 123;}});
const short = order.slice(0, 512);
print(every(special, 177), gather(special, short), reads.length);
const holes = dense.slice();
delete holes[5];
const proto = Object.create(Array.prototype, {5: {get() {reads.push(5);return 45;}}});
Object.setPrototypeOf(holes, proto);
print(every(holes, 200), gather(holes, order), reads.length);
const shared = dense.slice();
fill(shared, shared, [7, 0, 1, 2, 0, 9, 2, 3, 4, 5]);
print(shared.join());
const resized = new Uint32Array(new ArrayBuffer(128, {maxByteLength:256}));
resized.set(dense);
for(let i=0;i<100;i++) hot(resized, i&31);
resized.buffer.resize(4);
print(hot(resized, 1), hot(resized, 0));
resized.buffer.transfer();
print(hot(resized, 0), gather(resized, order));
