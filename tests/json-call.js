// Train one call site with changing documents, then change the input
// grammar, conversion hooks and the method itself.
"use strict";
function read(text) {
    return JSON.parse(text);
}
let total = 0;
for (let i = 0; i < 200; i++) {
    const row = read('{"a":' + i + ',"b":[0,1,9],"c":true}');
    total += row.a + row.b[2];
    row.b[2] = -1;
}
print(total);
for (const text of [
    '{"a":-0,"b":[10,0.1,3e2],"c":false}', '{"a":1,"a":2,"b":[]}',
    '  {"a": 7, "b" : [ 2 , 0 ],"\\u0063":"🙂"}\t', '{"__proto__":9}',
    '[01]', '[2.]', '[1e-]', '[1,]', '{"a":4,}', '[1}', '3]', '1,2'
]) {
    try {
        const result = read(text);
        print(JSON.stringify(result), Object.is(result.a, -0));
    } catch (e) {
        print(e.name);
    }
}
let calls = 0;
print(read({toString() { calls++; return "42"; }}), calls);
try {
    read({toString() { calls++; throw "conversion"; }});
} catch (e) {
    print(e, calls);
}
const original = JSON.parse;
JSON.parse = function (x) { calls++; return this === JSON ? "+" + x : "-"; };
print(read("3"), calls);
JSON.parse = original;
print(read("[3]")[0], calls);
const sources = [];
JSON.parse('[0,2,9,-0,1e2]', (key, v, context) => {
    if (key !== "") sources.push(context.source);
    return v;
});
print(sources.join("/"));
