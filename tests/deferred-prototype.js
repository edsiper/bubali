"use strict";

function make(offset) {
    return function C(x) { this.x = x + offset; };
}

// Vary the receiver layout and the first observation independently.
function inspect(C, i) {
    switch (i % 11) {
        case 1: Object.freeze(C); break;
        case 2: Object.defineProperty(C, "tag", {value:3}); break;
        case 3: C.x = 4; C.y = 5; delete C.name; break;
        case 4: Object.defineProperty(C, "prototype", {writable:false}); break;
        case 5: Object.seal(C); break;
        case 6: Object.preventExtensions(C); break;
        case 7: Reflect.setPrototypeOf(C, null); break;
        case 8: Object.defineProperty(C, "other", {get() { return 2; }}); break;
        case 9: Object.defineProperty(C, "name", {value:"renamed"}); break;
        case 10: Object.defineProperty(C, "prototype", {}); break;
    }
    const key = "pro" + "totype";
    let p;
    switch (i % 12) {
        case 0: p = C.prototype; break;
        case 1: p = C[key]; break;
        case 2: p = Reflect.get(C, key); break;
        case 3: p = Reflect.getOwnPropertyDescriptor(C, key).value; break;
        case 4: p = Object.getOwnPropertyDescriptors(C)[key].value; break;
        case 5: p = Object.getPrototypeOf(new C()); break;
        case 6: p = new Proxy(C, {}).prototype; break;
        case 7: p = Object.create(C).prototype; break;
        case 8: p = Object.getPrototypeOf((class extends C {}).prototype); break;
        case 9: p = Object.getPrototypeOf(Reflect.construct(Object, [], C)); break;
        case 10: p = Object.getPrototypeOf(new (Function.prototype.bind.call(C, null))()); break;
        case 11: p = Object.getPrototypeOf(new (new Proxy(C, {}))()); break;
    }
    const d = Object.getOwnPropertyDescriptor(C, key);
    const back = Object.getOwnPropertyDescriptor(p, "constructor");
    if (p !== C.prototype || p !== d.value || p !== Object.getPrototypeOf(new C()) ||
        d.configurable || d.enumerable || d.writable !== (i % 11 !== 1 && i % 11 !== 4) ||
        Object.getPrototypeOf(p) !== Object.prototype || back.value !== C ||
        !back.configurable || !back.writable || back.enumerable)
        throw new Error("prototype descriptor at " + i);
    return new C(9).x;
}

let sum = 0;
for (let i = 0; i < 1200; ++i) {
    sum += inspect(make(i), i);
    const C = make(i);
    const replacement = i % 2 ? null : { value:i };
    if (i % 3) C.prototype = replacement;
    else Object.defineProperty(C, "prototype", {value:replacement});
    if (Object.getPrototypeOf(new C(1)) !== (replacement || Object.prototype))
        throw new Error("prototype write at " + i);
}
print(sum, make(1).name);
