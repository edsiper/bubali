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

