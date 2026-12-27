"use strict";
function exercise(text, change) {
    const seen = new Set();
    function check(v) {
        if (v && typeof v === "object") {
            if (seen.has(v)) throw new Error("Parsed object escaped");
            seen.add(v);
            for (const key of Object.keys(v)) check(v[key]);
        }
    }
    const first = JSON.parse(text);
    const expected = JSON.stringify(first);
    check(first);
    for (let i=0; i<36; ++i) {
        const row = JSON.parse(i%2 ? text : ("!" + text).slice(1));
        check(row);
        if (JSON.stringify(row) !== expected) throw new Error("Mutation survived a fresh parse");
        change(row);
        Object.freeze(row);
    }
    const sources = [];
    const fresh = JSON.parse(text, function(key, value, ctx) {
        if (ctx.source !== undefined) sources.push(ctx.source);
        return value;
    });
    check(fresh);
    print(seen.size, JSON.stringify(fresh).length, sources.slice(0,6).join("|"));
}
exercise('{"id":7,"user":"bubali","list":[1,2,3],"ok":true}', v => {
    v.id += 2;
    v.list[1] = v;
    delete v.user;
});
exercise('{"id":97,"id":-0.0,"__proto__":{"unicode":"\\ud800"},"list":[[{}],[{}]],"key":"\\u0041"}', v => {
    if (!Object.is(v.id,-0) || Object.getPrototypeOf(v) !== Object.prototype || !Object.hasOwn(v,"__proto__"))
        throw new Error("Bad property semantics");
    v.__proto__.unicode = 3;
    v.list[1].pop();
    v.list[0][0].extra = null;
});
exercise(' [0,1,2,3,4,5,6,{"a":1,"b":2,"c":3,"d":4,"e":5,"f":6},-1.000e-17] ', v => {
    v[7].e = 99;
    v.splice(2,5);
});
exercise('{"1":"one","0":"zero","017":"octal","1.2":{"0":1}}', v => {
    delete v[1]; v['1.2'][0] = 4;
});
exercise('{"toJSON":false,"constructor":[],"special":"a\\\\b"}', v => {
    v.toJSON = () => "unrelated";
    v.constructor.push('extra');
});
let calls = 0;
const input = { toString() { return '{"i":' + ++calls + '}' } };
for (let i=1; i<=10; ++i) if (JSON.parse(input).i !== i) throw new Error("Coercion skipped");
print(calls);
for(const bad of ["[", "[] true", '{"x":1,"x":}', "[1,]", '{"id":7} /']) {
    for(let i=0; i<3; ++i) {
        try { JSON.parse(bad); throw new Error("Invalid input accepted") }
        catch (e) { if (!(e instanceof SyntaxError)) throw e }
    }
}
print("ok");

// A warmed single-argument call must still observe later prototype edits,
// replacement methods and calls which can execute JS.
function roundtrip(source) {
    return JSON.stringify(JSON.parse(source));
}
const base = '{"x":[2,3],"y":9}';
for (let i = 0; i < 120; i++) if (roundtrip(base) !== base) throw new Error("decode");
const events = [];
Object.defineProperty(Object.prototype, "toJSON", {
    configurable: true,
    get() {
        events.push(Array.isArray(this) ? "array" : "object");
        return undefined;
    }
});
try { print(roundtrip(base), events.join("-")); } finally { delete Object.prototype.toJSON; }
print(roundtrip(base));
Array.prototype.toJSON = function (key) { events.push(key); return this.length; };
try { print(roundtrip(base), events.join("-")); } finally { delete Array.prototype.toJSON; }
print(roundtrip(base));
const proto = Object.getPrototypeOf(Array.prototype);
Object.setPrototypeOf(Array.prototype, {toJSON() { return 42; }});
try { print(roundtrip(base)); } finally { Object.setPrototypeOf(Array.prototype, proto); }
const parse = JSON.parse, stringify = JSON.stringify;
try {
    JSON.parse = function (s) { events.push("parse"); return {get p() { events.push("get"); return s.length; }}; };
    print(roundtrip(base));
    JSON.stringify = function () { events.push("stringify"); return "changed"; };
    print(roundtrip(base));
} finally { JSON.parse = parse; JSON.stringify = stringify; }
print(roundtrip(base), events.join("-"));
print(roundtrip({toString() { return base; }}));
try { roundtrip("abc"); } catch (err) { print(err.name); }
