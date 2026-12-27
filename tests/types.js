// String literals in either position permit a type check without creating
// a temporary string. The operand must still run and resolve in its scope.
function describe(value) {
  if (typeof value === "function") return "fn"
  if ("object" == typeof (value)) return value === null ? "nil" : "obj"
  if (typeof value !== "number") return typeof value
  return "num"
}
function isNumber(v) { return "number" === typeof v }
function isFunction(v) { return "function" == typeof v }
function isDefined(v) { return typeof v != "undefined" }
function isObject(v) { return "object" === typeof v }
function typed(v) {
  return [
    describe(v), isNumber(v), isFunction(v), isDefined(v), isObject(v),
    typeof v === "boolean", typeof v == "bigint", "string" !== typeof v,
    "symbol" != typeof v, typeof v === "null", "unknown" !== typeof v,
    typeof v < "object", typeof v === typeof v, typeof (typeof v) === "string"
  ].join()
}
const callable = Proxy.revocable(() => 1, {})
const ordinary = Proxy.revocable({}, {})
callable.revoke()
ordinary.revoke()
const input = [0, -0, NaN, 0.25, "foo", "", Symbol(), 1n, true, false, undefined, null, {},
  Object.create(null), /s/, () => 1, class C {}, Object.bind({}), new Number(1), callable.proxy, ordinary.proxy]
for (let i=0;i<150;i++) typed(input[i % input.length])
for (const v of input) print(typed(v))
print(typeof missingName === "undefined", "undefined" == typeof missingName)
let records = []
const table = {get name() { records.push("get"); return 4 }}
with (table) {
  print("number" === typeof name, typeof name, typeof missingName !== "object")
}
let n = 0
function next() { n++; return n }
print(typeof (next(), next()) == "number", typeof next() !== "nonsense", n)
try { print(typeof later === "never"); let later } catch (e) { print(e.name) }
try { print(typeof (missingName, 1) === "number") } catch (e) { print(e.name) }
const x = { get value() { throw 52 } }
try { print(typeof x.value === "foo") } catch(e) { print(e) }
print(records)

