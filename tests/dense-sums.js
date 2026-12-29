// A numeric reduction may run inside a caller. A failed guard restarts
// the real call before any conversion, getter, or iterator method.
"use strict";
function walk(row, scale, start) {
    let total = start;
    for (const x of row) total += x * (scale + 1);
    return total;
}
function norm(row) {
    let total = 0;
    for (let i = 0; i < row.length; i++) total += row[i] * row[i];
    return total;
}
function sum(row) {
    let total = -0;
    for (const x of row) total += x;
    return total;
}
function effects(row, extra) {
    let total = 0;
    for (const x of row) {
        +extra;
        total += x;
    }
    return total;
}
function test(row, scale, start) {
    return [walk(row, scale, start), norm(row), sum(row), Object.is(sum(row), -0)].join();
}

const a = [1, 2, 3, 4, 5, 6, 7, 8, 9];
for (let i = 0; i < 120; i++) {
    test(a, i, 0);
    effects(a, i);
}
for (let n = 0; n <= a.length; n++) print(test(a.slice(0, n), 2, 1));
print(test([1e20, 3, -1e20, 5, 6, 7, 8, 9], -2, 7));
print(test([-0, -0, -0, -0, -0], -1, -0));
print(test([1, 2, Infinity, -Infinity], 1, 3));
let count = 0;
const number = {valueOf() { count++; return 2; }};
print(effects(a, number), count);
print(test([1, 2, 3, 4, number, "6"], "0", 1), count);
const hole = [1, 2, 3, , 5];
const proto = Object.create(Array.prototype);
Object.defineProperty(proto, 3, {get() { count++; return 11; }});
Object.setPrototypeOf(hole, proto);
print(test(hole, 1, 4), count);
const log = [];
const row = a.slice();
Object.defineProperty(row, 6, {get() { log.push("get"); row[7] = -3; return 0; }});
print(test(row, 1, 4), log.join());
const changed = a.slice();
changed[5] = {valueOf() { log.push("convert"); throw 17; }};
try { test(changed, 1, 4); } catch (e) { print(e, log.join()); }
const custom = a.slice();
custom[Symbol.iterator] = function* () {
    try { yield 1; yield changed[5]; }
    finally { log.push("closed"); }
};
try { test(custom, 2, 0); } catch (e) { print(e, log.join()); }
