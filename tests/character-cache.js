// Exercise the cache on both sides of a UTF-16 decoding window, including
// split and unpaired surrogates. Compare code units even for control bytes.
function unit(s) {
    if (s === undefined) return "undefined";
    if (!s.length) return "empty";
    return s.charCodeAt(0);
}
function char(s, i) { return s.charAt(i); }
function at(s, i) { return s.at(i); }
function first(s) { return [unit(s.charAt()), unit(s.at())].join(); }
let latin = "";
for (let n = 0; n < 256; n++) latin += String.fromCharCode(n);
let all = latin + "\u0100\ud83d\ude01\ud800z\udfff" + latin;
for (let pass = 0; pass < 4; pass++) {
    for (let i = 0; i < all.length; i++) {
        let a = char(all, i), b = at(all, i - all.length);
        print(pass, i, unit(a), unit(b), a === b, a === all[i]);
    }
    if (typeof gc === "function") gc();
}
for (let s of ["abc", "", "\x00x\x7f", "\x80\xbf\xc0\xff", "\u0100", "\udbff\udfff", all]) {
    print(s.length, first(s));
    for (let n of [undefined, null, true, false, "2", [], "oops", 1e80, -1e80,
                   -Infinity, Infinity, NaN, -0, -0.9, -1.9, 1.9, -s.length,
                   -s.length - 1, s.length - 1, s.length, 4294967297]) {
        print(unit(char(s, n)), unit(at(s, n)));
    }
}
let count = 0;
let index = {valueOf() { count++; return -1; }};
print(unit(char("hello", index)), unit(at("hello", index)), count);
for (let n of [3n, Symbol()]) {
    for (let method of [char, at]) {
        try { method("abc", n); } catch (e) { print(e.name); }
    }
}
let obj = {
    get charAt() { count++; return function(i) { return i + count; }; },
    get at() { count++; return function(i) { return this === obj && i * count; }; }
};
print(char(obj, 7), at(obj, 7), count);
const old = String.prototype.at;
String.prototype.at = function(i) { count++; return "changed" + i; };
print(at("abc", -1), count);
String.prototype.at = old;
print(at("abc", -1), count);

// All four return conventions after repeated misses, followed by in-range,
// fractional and NaN positions, empty strings and a fresh GC.
function readUnit(s, i) { return s.charCodeAt(i); }
function readPoint(s, i) { return s.codePointAt(i); }
function readChar(s, i) { return s.charAt(i); }
function readAt(s, i) { return s.at(i); }
for (let i = 0; i < 500; i++) {
    let j = i >= 130 && i < 245 ? 3 : i % 3;
    readUnit("abc", j);
    readPoint("abc", j);
    readChar("abc", j);
    readAt("abc", j);
}
for (let pass = 0; pass < 2; pass++) {
    if (typeof gc === "function") gc();
    for (let s of ["abc", "", "\u0100\x80\u0000", "\udbff\udfff", all]) {
        for (let n of [1, 3, -1, -2, -0, NaN, Infinity, -Infinity, -1e19, 1e19, -0.25, 0.5, -1.5, -s.length, s.length, 4294967296, undefined, "1", index]) {
            print(unit(readChar(s, n)), unit(readAt(s, n)), readUnit(s, n), readPoint(s, n));
        }
    }
}
print(count);
