// The entry checks must preserve the full number, even when conversion
// would yield a plausible 32-bit integer. Change the view after warmup.
function sub(view, x, n) {
    do { x -= view[--n] } while (n !== 0);
    return x;
}
const v = new Int32Array(80).subarray(16);
for (let i = 0; i < 200; i++) sub(v, i, 32);
let calls = 0;
const boxed = {valueOf() { calls++; return 1.25 }};
for (const x of [0, -0, -2147483648, 2147483647, 2147483648, -2147483649,
                 0.5, -1.125, NaN, Infinity, -Infinity, undefined, boxed]) {
    const y = sub(v, x, 32);
    print(y, 1 / y, calls);
}
v[1] = 2;
print(sub(v, -2147483648, 32), sub(v.subarray(0, 31), 32, 32));
const moved = v.buffer.transfer();
print(sub(v, 5, 2), sub(new Uint8Array(moved), 17, 80));

// A second operand is evaluated only if the first allows it. An update
// there must stay on its original path, including when it calls JS.
function scan(a, b, n, log) {
    let i = 0, j = 0;
    do {
        if (a[i] || b[j++] !== 1) continue;
        log.push(i);
    } while (++i < n);
    return j;
}
const a = new Uint8Array(40), b = new Int16Array(48).subarray(8);
const log = [];
for (let i = 0; i < 200; i++) scan(a, b, 40, log);
for (let i = 0; i < 40; i += 2) a[i] = 1;
for (let i = 0; i < 40; i += 3) b[i] = 1;
print(scan(a, b, 40, log), log);
const getters = {get 0() { log.push("first"); a[3] = 1; return 1 },
                 get 1() { log.push("second"); return 0 }};
print(scan(a, getters, 8, log), log);
