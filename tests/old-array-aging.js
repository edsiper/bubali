// A large old array stays reachable from a heap with few other objects.
// Stores into it must keep young values alive across minor collections,
// whether survivors are promoted at once or after another cycle.
const big = Array.from({length: 20000}, (_, i) => i);
const small = {};
for (let i = 0; i < 20000; i++) small.last = {i};
let sum = 0;
for (let r = 0; r < 40; r++) {
  big[r] = {r, next: {value: r * 2}};
  big[19999 - r] = () => r;
  small["k" + r] = {r};
  for (let i = 0; i < 20000; i++) { const o = {a: i, b: r}; sum += o.a & 1; }
  if (r % 7 === 3) big[r - 1].next = {value: -1, from: big[r]};
}
print(sum, small.last.i);
print(big.slice(0, 40).map(o => o.r + ":" + o.next.value).join());
print(big.slice(-40).map(f => f()).join());
print(Object.keys(small).filter(k => k !== "last").map(k => small[k].r).join());
print(big[9].next.from === big[10], big[9].next.from.next.value, big.length, big[100]);
