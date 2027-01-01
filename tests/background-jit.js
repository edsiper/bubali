// Functions change while the optimizer may be compiling a copy of them.
// The result cannot depend on when an image is installed.
function leaf(o, i) {
  o.n++;
  if (i % 97 === 0) throw new RangeError('leaf ' + i);
  return o.a[i & 3] + o.x;
}
function middle(o, i) {
  try { return leaf(o, i); } finally { o.f++; }
}
function top(o, i) {
  try { return middle(o, i) + 1; } catch (e) { return e instanceof RangeError ? -1 : e; }
}
{
  const o = { n: 0, f: 0, x: 1, a: [1, 2, 3, 4] };
  let sum = 0;
  for (let i = 0; i < 4000; i++) {
    // Two names for one array, then a hole, an accessor and a string.
    if (i === 1500) { const alias = o.a; alias[2] = 0.5; }
    if (i === 2500) Object.defineProperty(o, 'x', { get() { return this.n & 1; }, configurable: true });
    if (i === 3500) Object.defineProperty(o, 'x', { value: 2, writable: true });
    sum += top(o, i);
  }
  print(sum, o.n, o.f);
}

// Programs come and go while their functions are hot.
let total = 0;
for (let i = 0; i < 150; i++) {
  const f = (0, eval)(`(function f${i}(o) { let t = 0; for (let j = 0; j < 60; j++) t += o.v + ${i}; return t; })`);
  for (let j = 0; j < 12; j++) total += f({ v: j });
}
print(total);

// Warm many functions at once to fill the queue, then change each target.
const makers = [];
for (let i = 0; i < 40; i++) makers.push(new Function('o', `return o.k${i % 5} * ${i} + o.step(${i});`));
class Base { constructor() { for (let i = 0; i < 5; i++) this['k' + i] = i; } step(i) { return i; } }
class Other extends Base { step(i) { return super.step(i) * 2; } }
let mixed = 0;
for (let round = 0; round < 200; round++) {
  const o = round % 50 === 49 ? new Other() : new Base();
  for (const f of makers) mixed += f(o);
  if (round === 120) Base.prototype.step = function (i) { return -i; };
}
print(mixed);

// Dependencies that an installed image does not test by itself.
let factor = 2;
var written = 0;
const bytes = new Uint8Array(new ArrayBuffer(16)).fill(3);
function scaled(n) { return n * factor; }
function put(n) { written = n; }
function outer(n) { put(n); return scaled(n) + written; }
function at(i) { return bytes[i & 15]; }
let last = 0;
for (let i = 0; i < 600; i++) last += outer(i) + at(i);
factor = 3;
Object.defineProperty(globalThis, 'written', { writable: false });
bytes.buffer.transfer();
for (let i = 0; i < 600; i++) { last += outer(i); if (at(i) !== undefined) print('detached'); }
print(last, written);
