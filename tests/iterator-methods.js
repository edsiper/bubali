// Cache ordinary iterator lookups until JS replaces the protocol.
(function () {
    "use strict";
    const collect = typeof gc === "function" ? gc : () => {};
    let reads = 0, calls = 0;
    function test(x, y) { if (!Object.is(x, y)) throw Error(String(x)); }
    function iterate(v) { const it = v[Symbol.iterator](); return it.next().value; }
    for (let i = 0; i < 300; ++i) test(iterate([i]), i);
    const proto = Object.getPrototypeOf([][Symbol.iterator]());
    const saved = Object.getOwnPropertyDescriptor(proto, "next");
    Object.defineProperty(proto, "next", {configurable:true,get() {
        ++reads;
        const it = this;
        return function () { test(it, this); return { value: 23 }; };
    }});
    test(iterate([]), 23);
    Object.defineProperty(proto, "next", saved);
    const array = [2];
    Object.defineProperty(array, Symbol.iterator, {get() {
        ++reads; collect(); test(this, array); return () => ({ next() { ++calls; return {value: 31}; } });
    }});
    test(iterate(array), 31);
    const iter = [42].values();
    function method(i) { return i.next; }
    for (let i = 0; i < 250; ++i) test(method(iter), saved.value);
    const replacement = () => ({ value: 12 });
    iter.next = replacement;
    test(method(iter), replacement);
    delete iter.next;
    test(method(iter), saved.value);
    const parent = Object.create(proto, {next: {get() {
        ++reads;
        collect();
        test(this, iter);
        return replacement;
    }}});
    Object.setPrototypeOf(iter, parent);
    test(method(iter), replacement);
    print(reads, calls);
}());
