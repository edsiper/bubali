"use strict";

function make(i, f) {
    return {id:i, items:[1, 2, -0, , "five", 6], other:f(i)};
}
function project(i) { return {items:[1,2,3,4,5], id:i}.items; }
function read(o, k) { return o[k]; }
function identity(x) { return x; }
function Base(x) { return x; }
class WithPrivate extends Base {
    #id = 31;
    static get(x) { return x.#id; }
}

const rows = [];
for (let i = 0; i < 800; i++) rows.push(make(i, identity));
// A later operand can use a previous result from the same literal site.
const reentrant = make(rows.length, i => {
    rows[1].items[0] = 8;
    return make(i, identity).id;
});
rows.push(reentrant);
if (typeof gc === "function") gc();

let sum = 0;
for (let i = 0; i < rows.length; i++) {
    const x = rows[i];
    switch (i % 13) {
        case 0: x.extra = i; break;
        case 1: Object.freeze(x); break;
        case 2: Object.seal(x); break;
        case 3: Object.preventExtensions(x); break;
        case 4: Object.defineProperty(x, "extra", {value:i}); break;
        case 5: if ({...x}.items !== x.items) throw Error("spread"); break;
        case 6: if (Object.assign({}, x).items !== x.items) throw Error("copy"); break;
        case 7: if (Object.create(x).items !== x.items) throw Error("inherit"); break;
        case 8: if (new Proxy(x, {}).items !== x.items) throw Error("proxy"); break;
        case 9: if (WithPrivate.get(new WithPrivate(x)) !== 31) throw Error("field"); break;
        case 10: if (Object.values(x)[1] !== x.items) throw Error("values"); break;
        case 11: if (!JSON.stringify(x).includes('[1,2,0,null,"five",6]')) throw Error("json"); break;
        case 12:
            delete x.items;
            if ("items" in x) throw Error("delete");
            x.items = [1, 2, -0, , "five", 6];
            break;
    }
    const d = Object.getOwnPropertyDescriptor(x, "items");
    const a = read(x, "it" + "ems");
    if (d.value !== a || a !== x.items || !Array.isArray(a) || a[0] !== (i === 1 ? 8 : 1) ||
        !Object.is(a[2], -0) || 3 in a || a[4] !== "five" || x.id !== i || x.other !== i)
        throw Error("array field " + i);
    a[0] = 100;
    const fresh = project(i);
    if (fresh[0] !== 1) throw Error("projection");
    fresh[0] = 0;
    sum += a.pop() + x.other;
}
print(sum, rows[1].items.join(), reentrant.items.length);
