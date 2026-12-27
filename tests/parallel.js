// Each destination must see the same prefix when a guard exits mid-loop.
function fill(n, src, a, b, c) {
    for (let i = 0; i < n; i++) {
        a[i] = src[i] + 1;
        b[i] = src[i] - 1;
        c[i] = src[i] * 2;
    }
}
const input = Array.from({length:128}, (_, i) => i - 9);
function check(a, b, c, s) {
    try { fill(input.length, s || input, a, b, c); } catch (e) { print("caught", e); }
    print(a.length, b.length, c.length, a[3], b[3], c[3], a[63], b[63], c[63],
          a[127], b[127], c[127]);
}
const sparse = input.slice();
for (let i = 0; i < 100; ++i) fill(input.length, input, [], [], []);
check([], new Array(128), []);
check(sparse, [], [], sparse);
check([], sparse, sparse);
const d = [], e = [], f = [];
const access = input.slice();
Object.defineProperty(access, 63, {get() {
    print(d.length, e.length, f.length, d[62], e[62], f[62]);
    throw "stop";
}});
check(d, e, f, access);
const frozenLength = new Array(100);
Object.defineProperty(frozenLength, "length", {writable:false});
check([], frozenLength, Object.preventExtensions(new Array(128)));
const inherited = new Array(128);
const proto = Object.create(Array.prototype);
Object.defineProperty(proto, 3, {set(x){ print("setter", this === inherited, x); }});
Object.setPrototypeOf(inherited, proto);
check(inherited, [], []);
Object.defineProperty(Array.prototype, "63", {set(x){ print("proto", x); }, configurable:true});
try { check(new Array(128), [], new Array(2)); } finally { delete Array.prototype[63]; }
const hole = [1,2,3,,5];
check(hole, Object.freeze([]), Object.seal(new Array(128)));
