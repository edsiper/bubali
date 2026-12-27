// Calls everything reachable from the global object with awkward arguments.
// The fuzzer puts "const SEED=n;" in front. Nothing here needs a clock.
let state = SEED >>> 0 || 1;
const rnd = n => { state ^= state << 13; state ^= state >>> 17; state ^= state << 5; return (state >>> 0) % n; };
const pick = a => a[rnd(a.length)];
const own = Reflect.ownKeys, desc = Reflect.getOwnPropertyDescriptor, apply = Reflect.apply, make = Reflect.construct;
const push = Function.prototype.call.bind(Array.prototype.push);
const fns = [], seen = new Set(), queue = [globalThis];
const skip = new Set([globalThis.print, globalThis.host, ...Object.values(console)]);
for (const f of [function* () {}, async () => {}, async function* () {}]) queue.push(f, f.prototype, Object.getPrototypeOf(f));
for (const x of [[][Symbol.iterator](), "a"[Symbol.iterator](), new Map().entries(), new Set().values(), "a".matchAll(/a/g), Iterator.from([1]).map(x => x)]) queue.push(Object.getPrototypeOf(x));
while (queue.length) {
  const o = queue.pop();
  if (o === null || (typeof o !== "object" && typeof o !== "function") || seen.has(o)) continue;
  seen.add(o);
  if (typeof o === "function" && !skip.has(o)) push(fns, o);
  let keys = [];
  try { keys = own(o); queue.push(Object.getPrototypeOf(o)); } catch {}
  for (const k of keys) try { const d = desc(o, k); queue.push(d.value, d.get, d.set); } catch {}
}
const shrink = () => { const b = new ArrayBuffer(64, { maxByteLength: 4096 }), a = new Int32Array(b); return { a, valueOf() { b.resize(rnd(80)); return rnd(20); } }; };
const pool = [
  undefined, null, true, false, 0, -0, 1, -1, 2, 7, 16, 255, 65536, 2 ** 31, -(2 ** 31), 2 ** 32, 2 ** 53, 1e21, 0.1, NaN, Infinity, -Infinity,
  0n, 1n, -1n, (1n << 64n) - 1n, -(1n << 200n), "", "a", "length", "0", "-1", "\ud800", "𝄞é", "x".repeat(300), "2020-02-30", "2024-02-29T12:00[UTC]", "en", "th-u-ca-buddhist", "\\u{1", "(?<a>.)\\k<a>",
  Symbol.iterator, Symbol("s"), [], [1, , 3], [1.5, "a", {}], [[1, 2], [3, [4]]], {}, { length: 5, 0: 1, 4: 2 }, { length: -1 }, { length: 2 ** 32 }, Object.create(null), Object.freeze([1, 2]),
  /a(b)?/g, /(?:)/y, /[^\ud800]+/gu, new Date(0), new Map([[1, 2], [NaN, {}]]), new Set([1, "a"]), new WeakMap(), new WeakSet(), new WeakRef({}), Promise.resolve(1), Promise.reject(1),
  new ArrayBuffer(16), new ArrayBuffer(8, { maxByteLength: 64 }), new Uint8Array(16), new Float64Array([1, NaN, -0]), new BigInt64Array(4), new Uint8ClampedArray(3), new DataView(new ArrayBuffer(24)),
  () => 1, function () { return this; }, function () { throw 1; }, class { }, class extends Array { }, function* () { yield 1; yield* [2]; }, async () => { await 1; }, x => pick(pool), (a, b) => a < b ? -1 : 1,
  new Proxy([], {}), new Proxy(function () {}, {}), new Proxy({}, { get: () => pick(pool), has: () => true, ownKeys: () => ["a", "a"] }), new Proxy({}, { getPrototypeOf() { return pick(pool); } }),
  { valueOf: () => pick(pool), toString: () => "3" }, { toString() { throw 2; } }, { [Symbol.toPrimitive]: () => pick(pool) }, { get length() { return rnd(9); } }, { then(r) { r(1); } },
  { [Symbol.iterator]() { return { next: () => ({ done: rnd(5) === 0, value: pick(pool) }), return: 1 }; } }, { [Symbol.species]: Array }, { groups: {}, index: 1, 0: "a" },
  (function () { return arguments; })(1, 2, 3), Object(1n), Object("str"), Object(Symbol()), globalThis, { year: 2024, month: 2, day: 30, calendar: "hebrew" }, { style: "unit", unit: "mile" }, { hours: 1e9, days: -1 },
];
let s = shrink(); push(pool, s, s.a); s = shrink(); push(pool, s, s.a);
const size = desc(Object.getPrototypeOf(Uint8Array.prototype), "byteLength").get, bytes = desc(ArrayBuffer.prototype, "byteLength").get;
const large = v => { try { return apply(size, v, []) > 1e5; } catch {} try { return apply(bytes, v, []) > 1e5; } catch {} return Array.isArray(v) && desc(v, "length")?.value > 1e4; };
const big = v => typeof v === "object" && large(v) || typeof v === "string" && v.length > 1e5 || typeof v === "bigint" && (v > 1n << 9000n || v < -(1n << 9000n));
// Nobody waits for these promises.
const quiet = Promise.prototype.catch, promise = Promise;
let calls = 0;
for (let i = 0; i < 4000; i++) {
  const f = pick(fns), args = [];
  for (let n = rnd(5); n > 0; n--) args.push(pick(pool));
  // Endless or huge inputs only test the limits, which have their own tests.
  let r;
  try { r = rnd(4) ? apply(f, pick(pool), args) : make(f, args, rnd(8) ? f : pick(fns)); calls++; } catch (e) { r = rnd(8) ? undefined : e; }
  if (typeof r === "object" && r instanceof promise) try { apply(quiet, r, [() => {}]); } catch {}
  if (r !== undefined && r !== globalThis && !big(r)) { if (pool.length < 400) push(pool, r); else pool[rnd(pool.length)] = r; }
  if (rnd(6) === 0) try { const o = pick(pool), ks = own(o), k = pick(ks); if (rnd(2)) o[k]; else if (o !== globalThis) o[k] = pick(pool); } catch {}
  if (rnd(12) === 0) try { const it = pick(pool)[Symbol.iterator](); for (let n = 0; n < 5; n++) it.next(); } catch {}
}
print("done", calls);
