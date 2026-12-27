// Pure branches can return in the caller. Reaching an observable operation
// must enter the original JS function once with the original arguments.
let calls = 0, gets = 0, changes = 0
function slow(v) { calls++; return "other" }
function classify(n) {
  if (n < -1) return n === -10
  if (n <= 1) return "small"
  if (n < 10) return n
  if (n === 20) return null
  if (n >= 30) return undefined
  return slow(n)
}
function select(o, v) {
  if (o.tag === v) return 1
  if (o.value) return o.value
  return slow(o)
}
function when(a, b) {
  if (a !== b) return false
  if (!b) return a
  return slow(b)
}
function packed(v) {
  if (v === 1 || v === 2 || v === 7 || v === 8) return true
  return slow(v)
}
function run(f, a, b) { return f(a, b) }
function asText(v) { return typeof v + ":" + String(v) }
const key = Symbol(), obj = {}
const values = [-100, -10, -1, 0, -0, 1, 2, 6, 7, 8, 11, 20, 26, 30, NaN, Infinity, -Infinity,
  undefined, true, false, null, "2", "", 8n, 3n, new Number(6), [5], {}, key]
for (let i = 0; i < 60; i++) {
  run(classify, i)
  run(select, {tag: i, value: i}, i + 1)
  run(when, i, i + 1)
  run(packed, i & 7)
}
for (const value of values) {
  const results = []
  for (const [f, a, b] of [[classify,value], [select,{tag:value,value:4},value],
      [select,{tag:obj,value},key], [when,value,value], [when,value,1], [packed,value]]) {
    try { results.push(asText(run(f,a,b))) } catch(e) { results.push(e.name) }
  }
  print(results.join("/"))
}
let args = 0
const method = {
  type: obj,
  eat(v) { if (this.type === v) { changes++; this.type = null; return true } return false }
}
function probe(m, v) { return m.eat((args++, v)) }
for (let i = 0; i < 100; i++) probe(method,key)
print(probe(method,obj),probe(method,obj),args,changes)
Object.defineProperty(method,"type",{configurable:true,get() { gets++; return obj }})
print(probe(method,key),gets)
method.eat = function(v) { return v === key ? "new" : "fallback" }
print(probe(method,key),args)
let reads = 0
const accessor = Object.defineProperty({tag:4},"value",{get(){ reads++; return 9 }})
print(run(select,accessor,4),reads)
print(run(select,accessor,2),reads)
const receiver = new Proxy({tag:1,value:14},{get(o,k){gets++;return o[k]}})
print(run(select,receiver,2), gets)
const number = {valueOf(){changes++;return 9}}
print(run(classify,number)===number,changes)
const poison = {valueOf(){changes++;throw "ouch"}}
try { run(classify,poison) } catch (e) { print(e,changes) }
print(calls,args,gets,changes)
