"use strict";

// Two instances can share bytecode and have different return edges.
function pair() {
    function up(n, a, b) {
        return n <= 0 ? a + b : down(n - 1, b, a + 1);
    }
    function down(n, a, b) {
        if (n <= 0) return a - b;
        return up(n - 1, b, a - 1);
    }
    return { up, down, setDown(f) { down = f; }, setUp(f) { up = f; } };
}
function sum(n, x) {
    return n <= 0 ? x : sum(n - 1, x + n);
}
function scale(n, x) {
    if (n <= 0) return x;
    return scale(n - 1, x * -2);
}
let left = pair(), right = pair(), effects = [];
for (let i = 0; i < 160; i++) {
    left.up(25, 4, 2);
    right.down(24, 4, 2);
    sum(25, 1);
    scale(3, -4);
}
for (let n of [0, 1, 2, 35, 407]) {
    print(left.up(n, 4, 2), right.down(n, 4, 2), sum(n, 4));
}
left.setDown(right.down);
right.setUp((n, a, b) => { effects.push([n, a, b].join()); return 191; });
print(left.up(13, 4, 2), effects.join());
left.setDown((n, a, b) => { throw n + a + b; });
try { left.up(7, 2, 5); } catch (e) { print(e); }

let number = { valueOf() { effects.push("convert"); return 5; } };
print(sum(1, number), sum(number, 0), sum(2, "x"), sum(5), effects.join());
for (let x of [NaN, 0, -0, -1, 0.25, Infinity, -Infinity]) {
    print(scale(3, x), 1 / scale(3, x));
}
let saved = sum;
sum = () => 132;
print(saved(8, 1));

// Turning a data property into an accessor must run every getter.
globalThis.partner = function (n, x) {
    return n <= 0 ? x : launch(n - 1, x + 1);
};
function launch(n, x) {
    return n <= 0 ? x : partner(n - 1, x - 1);
}
for (let i = 0; i < 100; i++) launch(24, 5);
let target = partner, reads = 0;
Object.defineProperty(globalThis, "partner", {
    get() { reads++; return target; }, configurable: true
});
print(launch(10, 5), reads);
