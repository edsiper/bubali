// A speculative read of a dense array must leave conversions and holes for
// the ordinary loop. Include nonzero starts and an observable final index.
"use strict";
function add(a, start, s) {
    let i = start;
    for (; i < a.length; ++i) s = (s + a[i]) | 0;
    return [i, s, Object.is(s, -0)].join(",");
}
function subtract(a, s) {
    for (let i = 1; i < a.length; ++i) s = (s - a[i]) & 127;
    return s;
}
function scale(a, s) {
    for (let i = 0; i < a.length; ++i) s = (s * 31 + a[i]) >>> 0;
    return s;
}
function masked(a, s) {
    for (let i = 0; i < a.length; ++i) s = ((a[i] & 65535) + s) | 0;
    return s;
}
function sign(a, s) {
    for (let i = 0; i < a.length; ++i) s = (s + (a[i] >> 54)) ^ 173;
    return s;
}
function shift(a, s) {
    for (let i = 0; i < a.length; ++i) s = (s - (a[i] >>> 16)) << 3;
    return s;
}
function product(a, s) {
    for (let i = 0; i < a.length; ++i) s = Math.imul(a[i] | 1, s) >>> 5;
    return s;
}
function check(a, s) {
    return [add(a, 1, s), subtract(a, s), scale(a, s), masked(a, s),
            sign(a, s), shift(a, s), product(a, s)].join("/");
}
const a = [];
for (let i = 0; i < 97; ++i) a.push(Math.imul(37790221, i + 1));
for (let i = 0; i < 80; ++i) check(a, 7);
print(check(a, 7), add(a, a.length, -0));
for (const n of [-0, -1.25, 3.75, -2147483648, 4294967295, 2 ** 53 + 2,
                 -(2 ** 63), 2 ** 63, -Infinity, Infinity, NaN, undefined, null, "23"]) {
    a[89] = n;
    print(check(a, 33));
}
a[89] = 13;
print(check(a, 3.5), check(new Int32Array(a), -1));
const trace = [];
a[89] = { valueOf() { trace.push("convert"); return -3.5; } };
print(check(a, 17), trace.join());
delete a[89];
const parent = Object.create(Array.prototype);
Object.defineProperty(parent, 89, { get() { trace.push("get"); return 15; } });
Object.setPrototypeOf(a, parent);
print(check(a, 10), trace.join());
Object.defineProperty(a, 89, { get() { trace.push("throw"); throw 73; } });
try { add(a, 1, 5); } catch (e) { print(e, trace.join()); }
