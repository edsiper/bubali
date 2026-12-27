// Test inlined reads with shared bounds feedback and separate index feedback.
function code(s, i) { return s.charCodeAt(i); }
function point(s, i) { return s.codePointAt(i); }
function ch(i, s) { return s.charAt(i); }
function fromEnd(s, i) { return s.at(i); }
const first = s => s.charAt();
function third(s) { return s.charAt(2); }
function over(s) { return s.charAt(1048576); }
function caller(s, i) { return code(s, i); }
const second = (s, i) => code(s, i);
function use(s, i) {
    return [caller(s, i), second(s, i), point(s, i), ch(i, s), fromEnd(s, i), first(s), third(s), over(s)];
}
for (let i = 0; i < 200; i++) use("xyz", i % 3);
for (const i of [4, 6, -2, 0, 1, -1, 0.7, 1.75, -1.5, NaN, Infinity, -Infinity]) {
    for (let j = 0; j < 90; j++) use("xyz", i);
    if (typeof gc === "function") gc();
    for (const s of ["", "a", "abc", "\x80\x90\xff", "\ud83d\ude01x", "ø\ud800\udfff", "ab\ud800", "\ud800!!\udfff"]) {
        const v = use(s, i);
        print(String(i), String(v[0]), String(v[1]), String(v[2]), JSON.stringify(v.slice(3)));
    }
}
let effects = 0;
const index = {valueOf(){ effects++; return 1; }};
const receiver = { get charCodeAt() {
    effects++;
    return function(i) { return (this === receiver ? 42 : 0) + Number(i); };
}};
print(caller(receiver, index), second(receiver, index), effects);
for (let pos of [1n, Symbol(), index, "0", null, undefined, {}, []]) {
    try { print(second("abc", pos)); } catch (e) { print(e.name); }
}
const method = Object.getOwnPropertyDescriptor(String.prototype, "charCodeAt");
String.prototype.charCodeAt = function(x) { effects++; return 700 + x; };
print(caller("abc", 0), second("abc", 1), effects);
Object.defineProperty(String.prototype, "charCodeAt", {
    configurable: true,
    get() { effects++; return method.value; }
});
print(caller("abc", 0), second("abc", 1), effects);
Object.defineProperty(String.prototype, "charCodeAt", method);
print(caller("abc", 0), second("abc", 1), effects);
function dynamic(fn, str, n) { return fn(str, n); }
for (let i = 0; i < 200; i++) dynamic(code, "abc", i % 3);
print(dynamic(point, "😁", 0), dynamic(code, "😁", 0), dynamic((s, i) => i * 3, "abc", 4));
for (let v of [0, null, {}, [], undefined, new String("abc")]) {
    try { print(second(v, 1)); } catch (e) { print(e.name); }
}
print(effects);
