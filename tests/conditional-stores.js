function update(o, n) {
    o.x += n;
    if (o.x > 500) o.x -= 500;
    else if (o.x < 10) o.x += 30;
    return o.x;
}
function move(a, b, n) {
    if (n < 0) a.x = b.x;
    else b.x = a.x + 3;
    return a.x - b.x;
}
function rotate(a, b, c, flag) {
    const old = a.value;
    if (flag === 1) {
        a.value = b.value;
        b.value = c.value;
    } else {
        a.value = c.value;
        if (flag > 1) b.value = old;
    }
    return b.value;
}
function choose(o, n, v) {
    if (n) o.x = v;
    return o.x;
}
function test(x, y) {
    return (x > y && x !== 2) || (x <= 4 && y === 2);
}
let reads = 0, writes = 0;
const watched = {
    z: 2,
    get x() { reads++; return this.z; },
    set x(n) { writes++; this.z = n; }
};
const other = Object.create(watched);
const a = { x: 1 }, b = { x: 500 };
const u = { value: "some" }, v = { value: false }, w = { value: true };
const p = { x: null };
const values = ["test", -0, NaN, undefined, null, true, 23n, Infinity, "🍐", ""];
for (let i = 0; i < 8000; ++i) {
    const n = i % 83 === 0 ? NaN : i % 7;
    const x = update(i % 60 ? a : watched, n === n ? n : 5);
    const y = move(a, i % 41 ? b : a, n - 3);
    const z = rotate(u, v, i % 9 ? w : v, n % 3);
    const f = choose(i % 12 ? p : other, n, values[i % values.length]);
    print(x, y, z, f, test(n, i % 4), reads, writes, a.x, b.x, u.value, v.value);
    w.value = values[i % values.length];
}
function step(o, flag, m) {
    o.sum += 1;
    if (flag < 0) o.sum += m;
    return o.sum;
}
const q = { sum: 0 };
for (let i = 0; i < 200; ++i) {
    const side = { valueOf() { reads++; return 4; } };
    print(step(q, i % 3 - 1, i < 100 ? 4 : side), reads);
}
