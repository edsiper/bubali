// Shell formatting runs before output. Conversions may call user code,
// recursively consume specifiers and fail before any bytes are written.
let trace = [];
function token(label, value) {
    return { [Symbol.toPrimitive](hint) { trace.push(label + "/" + hint); return value; } };
}
const nested = console.context("test");
nested.log("%s %i", token("outer", "%d%s"), token("first", "041.8"),
    token("inner", "%f"), token("frac", "3.75px"), token("tail", "-1.5"));
print(trace.join());
for (const prefix of ["%s", "%d", "%i", "%f", "%o", "%O", "%c", "%_", "%x", "%%", "%%%s"]) {
    nested.log(prefix + " %d", "12.4px", "0x14");
}
for (const v of [undefined, null, Symbol(), Symbol("q"), 99n, 1e-10, -1.2, "0x1d"]) {
    console.log("%s %d %i %f", v, v, v, v);
}
console.log(new String("%d"), "12px");
trace = [];
console.group("%o %s", token("ignored", 5), token("group", "nested %d"), token("integer", "4p"));
console.groupCollapsed("%% %f", token("float", "1e4"));
console.groupEnd();
console.groupEnd();
console.assert(true, "%s", token("skipped", 7));
print(trace.join());
let saved = [String, parseFloat, parseInt, Number.parseInt, Number.parseFloat];
try {
    globalThis.String = globalThis.parseFloat = globalThis.parseInt = Number.parseInt = Number.parseFloat =
        () => { throw Error("wrong parser"); };
    console.log("%s %i %f", 4, "32q", "1e1");
} finally {
    [globalThis.String, globalThis.parseFloat, globalThis.parseInt, Number.parseInt, Number.parseFloat] = saved;
}
const bad = { toString() { throw Error("coercion"); } };
for (const spec of ["%s", "%f", "%i"]) {
    try { nested.log(spec, bad); }
    catch (e) { print(e.message, e.stack.split("\n").slice(2, 4).map(x => x.trim()).join("/")); }
}
console.log("before", { toString() { print("inside"); return "after"; } });
try { print("partial", bad); } catch (e) { print("caught", e.name); }
