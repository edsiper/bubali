// JSON errors use UTF-16 token offsets, including malformed surrogate pairs.
"use strict";
for (const input of [
    "", " ", "42\n", " true", "t1", "f-", 'n"', "n}", "[1,]", '{"x":',
    '"\\é"', '"\\Ā"', '"\\🙂"', '"\\\udffe"', "1234false", "42false",
    "1234567890xxxxxxxxxxx", "          xxxxxxxxxxx", "           xxxxxxxxxx",
    " ".repeat(12) + "🤷" + "x".repeat(20), "true", "-0", '"𐔈"', "1e2000"
]) {
    for (const method of [JSON.parse, JSON.rawJSON]) {
        try { print(method.name, JSON.stringify(input), JSON.stringify(method(input))); }
        catch (e) { print(method.name, JSON.stringify(input), e.name, JSON.stringify(e.message)); }
    }
}

class Ring {}
for (const n of [0, 1, 2, 3, 4, 5, 16]) {
    const first = new Ring();
    let tail = first;
    for (let i = 0; i < n; i++) {
        if (Array.isArray(tail)) tail = tail[0] = {};
        else tail = tail["other" + i] = [];
    }
    if (Array.isArray(tail)) tail.push(first);
    else tail.close = first;
    try { JSON.stringify({unrelated: {next: first}}); }
    catch (e) { print(e.name, JSON.stringify(e.message)); }
}
let count = 0;
const obj = Object.create({get constructor() { count++; throw new Error("unexpected getter"); }});
obj.self = obj;
try { JSON.stringify(obj); }
catch (e) { print(e.name, count); }
