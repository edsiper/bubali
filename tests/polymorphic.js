// Inlining multiple guarded callees must preserve target identity, receiver
// shape checks, argument conversion and callee-specific captures.
function apply(op, x) { return op(x); }
function transform(o, x) { return o.run(x); }
let reads = 0, writes = 0, conversions = 0;
const a = { x: 12, run(v) { return this.x + v; } };
const b = { y: 24, run(v) { return this.y - v; } };
const c = { x: 36, y: 48, run(v) { this.x += v; return this.x; } };
const d = { y: 42, run(v) { return this.y * v; } };
const e = {
    get x() { reads++; return reads; },
    set x(v) { writes++; },
    run(v) { this.x = v; return this.x; }
};
function hold(n) { return x => n + x; }
const ops = [x => x * 3, x => x + 2, x => x - 1, hold(51), hold(11), Math.floor,
             new Proxy(x => x, { apply(f, t, args) { return 2 * args[0]; } })];
const receivers = [a, b, c, d, e];
function typeChange(x) {
    return { valueOf() { conversions++; return x; } };
}
for (let i = 0; i < 4000; ++i) {
    const arg = i % 37 === 0 ? typeChange(i) : i;
    const m = i < 40 ? 1 : i < 100 ? 2 : i < 170 ? 3 : i < 260 ? 4 : 5;
    print(apply(ops[i % (i < 500 ? m : ops.length)], arg),
          transform(receivers[i % m], arg), conversions, reads, writes);
}
let expected = 0;
const bodies = [];
for (let i = 0; i < 8; i++) bodies.push(Function("v", "return v + " + i));
for (let i = 0; i < 2000; ++i) {
    let op = bodies[i % 8];
    expected += op(i);
    if (i % 100 === 98) bodies[i % 8] = Function("v", "return v + " + i);
}
print(expected);
