// Keep the same native comparison sites while changing both operand types.
// No trap, coercion, or user code may run during a strict comparison.
function equal(a, b) { return a === b }
function different(a, b) { return a !== b }
function select(a, b) { if (a !== b) return 17; return 3 }
const pair = Proxy.revocable({}, {})
pair.revoke()
let calls = 0
const trap = { [Symbol.toPrimitive]() { calls++; throw "unexpected conversion" } }
const values = [
  0, -0, NaN, 1, -1, Infinity, -Infinity, Number.MIN_VALUE, Number.MAX_VALUE,
  undefined, null, false, true, "", "a", "0", "s".repeat(150), "ss".repeat(75),
  "🍂", "\ud83c" + "\udf42", "\ud800", {}, [], new Boolean(true), new Number(1),
  new String("a"), trap, trap, pair.proxy, pair.proxy, Symbol("s"), Symbol("s"),
  Symbol.for("s"), Symbol.for("s"), 0n, 1n, -1n, 5n ** 100n, BigInt((5n ** 100n).toString())
]
for (let i = 0; i < 100; i++) { equal(i, i); different(i, 1); select(i, i + 1) }
let signature = 0
for (let row = 0; row < values.length; row++) {
  let hits = ""
  for (let col = 0; col < values.length; col++) {
    const a = values[row], b = values[col]
    const ok = (Object.is(a, b) && !Number.isNaN(a)) ||
      ((Object.is(a, 0) || Object.is(a, -0)) && (Object.is(b, -0) || Object.is(b, 0)))
    if (!Object.is(equal(a, b), ok) || !Object.is(different(a, b), !ok)) throw [row, col]
    hits += select(a, b) === 3 ? "1" : "0"
    signature = (signature * 33 + select(a, b)) >>> 0
  }
  print(hits)
}
print(signature, calls)


// Exercise every width of the inline literal comparison. Perturb each
// code unit, including the overlap between the first and last loads.
const strings = ["\0", "hi\0", "é", "\ud800", "ab🍂\0", "💚💚π"]
for (let n = 0; n <= 17; ++n) strings.push("0123456789abcdefg".slice(0, n))
let checks = 0
for (const s of strings) {
  const lit = JSON.stringify(s)
  const same = Function("x", "return x === " + lit)
  const different = Function("x", "return " + lit + " !== x")
  const choose = Function("x", "if (x !== " + lit + ") return 5; return 7")
  const inline = Function("const test = x => " + lit + " === x; return x => test(x)")()
  const copy = ("_" + s).slice(1)
  for (let i = 0; i < 80; ++i) {
    const x = i & 1 ? copy : s + "!"
    if (same(x) !== !!(i & 1) || different(x) === same(x) ||
        choose(x) !== (i & 1 ? 7 : 5) || inline(x) !== same(x)) throw "warmup"
  }
  const changes = [s, copy, new String(s), null, undefined, 0, NaN, 1n, Symbol(s), trap, pair.proxy]
  for (let k = 0; k < s.length; ++k)
    changes.push(s.slice(0, k) + String.fromCharCode(s.charCodeAt(k) ^ 1) + s.slice(k + 1))
  for (const x of changes) {
    const expected = Object.is(x, s)
    if (same(x) !== expected || different(x) === expected ||
        choose(x) !== (expected ? 7 : 5) || inline(x) !== expected) throw "literal equality"
    ++checks
  }
}
print(checks, calls)
