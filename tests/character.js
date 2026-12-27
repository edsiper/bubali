// Exercise both halves of pairs, including boundaries of the decoded
// window, immutable prefixes with a shared append buffer, and lone units.
function codes(s, i) {
  return s.charCodeAt(i) * 0x200000 + s.codePointAt(i)
}
function scan(s, start, end) {
  let sum = 0
  for (let i = start; i < end; i++)
    sum = (sum * 7 + codes(s, i)) % 0x100000000
  return sum
}
const prefix = "λ".repeat(255) + "\ud83e"
const joined = prefix + "\uddf6" + "a".repeat(254) + "\ud842\udfb7" + "Z\udbff"
const inputs = [
  prefix, joined, joined + "\udfff", prefix + "z", "λ", "\ud800", "ab",
  "😂".repeat(512), "\u0000a\udc00Ω".repeat(267), "中Аがß".repeat(250)
]
for (let j = 0; j < 40; j++) scan(joined, 0, joined.length)
for (const s of inputs) {
  print(s.length, scan(s, 0, s.length), scan(s, 0, s.length))
  for (const n of [0, 1, 254, 255, 256, 257, 511, 512, s.length - 1]) {
    for (let j = 0; j < 4; j++) codes(s,n)
    print(n, codes(s, n))
  }
}
for (const i of [-Infinity, -1, -0.4, NaN, 1.7, 255.99, 256.4, 2**32, Infinity])
  print(i, codes(joined, i))
for (let j = 0; j < 120; j++) {
  const s = String.fromCharCode(256+j).repeat(300)
  const c = codes(s, 75)
  if (codes(s,75)!==c || c!==(256+j)*0x200001) throw Error("stale window")
}
const initial = String.prototype.charCodeAt
let calls = 0
function load(s, index) { return s.charCodeAt((index(), 255)) }
for (let i = 0; i < 100; i++) load(joined, () => {})
print(load(joined, () => {
  String.prototype.charCodeAt = () => { calls++; return 42 }
}), load(joined, () => {}), calls)
String.prototype.charCodeAt = initial
print(load(joined, () => {}))


function loopCodes(s) {
  let checksum = 0
  for (let i=0; i<s.length; i++)
    checksum = (checksum + s.charCodeAt(i) + s.codePointAt(i)) | 0
  return checksum
}
function offsetCodes(s, delta, n) {
  let checksum = 0
  for (let i=0; i<n; i++)
    checksum += s.charCodeAt(i) + s.codePointAt(i + delta)
  return checksum
}
function transcode(s, out) {
  for (let i=0; i<s.length; i++)
    out[i] = s.codePointAt(i)
  return out
}
for (let i=0; i<50; i++) {
  const value = inputs[i%inputs.length]
  print(loopCodes(value),offsetCodes(value,1,value.length-1),
    String(transcode(value, new Uint32Array(value.length)).slice(0,8)))
}
const multiBlock = "α\udabc\udf09😃z".repeat(533)
print(loopCodes(multiBlock),offsetCodes(multiBlock,7,multiBlock.length-7))
print(offsetCodes("😃" + "a".repeat(530000), 1, 200))
print(loopCodes("abπ"),loopCodes(""),offsetCodes("Σ", 3, 4))
let getters = 0
const originalPoint = String.prototype.codePointAt
Object.defineProperty(String.prototype,"codePointAt", {
  configurable:true,
  get() { getters++; return originalPoint }
})
print(loopCodes("紫🙂"),getters)
Object.defineProperty(String.prototype,"codePointAt",{
  value:originalPoint,writable:true,configurable:true
})

