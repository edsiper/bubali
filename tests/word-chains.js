"use strict";

// The first operation of the next iteration can discard high bits. The
// caller must see the full final result, including after a single item.
function cross(a, s) {
    let i = 1;
    for (; i < a.length; ++i) s = ((s >>> 0) ^ (a[i] >>> 0)) + (a[i] >>> 0);
    return [i, s].join(":");
}
function high(a, s) {
    for (let i = 0; i < a.length; ++i) s = ((s >>> 0) & (a[i] >>> 0)) - (a[i] >>> 0);
    return s;
}
function unsigned(a, s) {
    for (let i = 0; i < a.length; ++i) s = ((s ^ a[i]) >>> 0) + (a[i] >>> 0);
    return s;
}
function lower(a, s) {
    for (let i = 0; i < a.length; ++i) s = (s >> 31) - (a[i] >>> 0);
    return s;
}
function modulo(a, s) {
    for (let i = 0; i < a.length; ++i) s = (((s << 2) ^ (a[i] >> 11)) - (a[i] >>> 3)) | 0;
    return s;
}
function multiply(a, s) {
    for (let i = 0; i < a.length; ++i) s = Math.imul(s, 3) + (a[i] >>> 0);
    return s;
}
function nested(a, s) {
    for (let i = 0; i < a.length; ++i) s = Math.imul((s + (a[i] & 255)) >> 1, a[i] | 1) ^ a[i];
    return s;
}
// Two ordinary multiplications can round before the final word conversion.
function unbounded(a, s) {
    for (let i = 0; i < a.length; ++i) s = s * 131071 * 1048576 + a[i] | 0;
    return s;
}
function twice(a, s) {
    for (let i = 0; i < a.length; ++i) s = (s >>> 11) + (a[i] >>> 6) + (a[i] >>> 8);
    return s;
}
function check(a, s) {
    return [cross(a, s), high(a, s), unsigned(a, s), lower(a, s), modulo(a, s),
        multiply(a, s), nested(a, s), unbounded(a, s), twice(a, s)].join("/");
}
const rows = [];
for (let i = 0; i < 67; i++) rows.push(Math.imul(i, 0x77581937));
let result;
for (let i = 0; i < 70; ++i) result = check(rows, i);
print(result);
for (const a of [[1, -1], [-1], [0, 2147483647], [1, 0x80000000],
                 [-1, 0xffffffff], [1, -7.3, Infinity]]) {
    print(check(a, -1), check(a, 0));
}

// Bail out before sharing a read if lookup or conversion has side effects.
const log = [];
Object.defineProperty(rows, 44, {
    configurable: true,
    get() {
        log.push("get");
        return {valueOf() { log.push("convert"); return log.length }};
    }
});
print(check(rows, -1), log.join());
