// Warm shortcuts before changing each lookup. Compare all observable
// calls and results with the reference shell, including inherited hooks.
(function () {
    "use strict";
    const trace = [];
    function show(label, value) {
        print(label, String(value), trace.join("|"));
        trace.length = 0;
    }
    function read(xs) {
        let sum = "";
        for (const x of xs) sum += x;
        return sum;
    }
    function map(a) { return a.map(Math.abs); }
    function fold(a) { return [].concat(a).join(","); }
    function add(x) { return "a" + x; }
    function clone(a) { return a.slice(1); }
    const s = new String("old");
    for (let i=0; i<100; ++i) {
        read([1,2,3]); read("abc");
        read(new Map([[1,2]]).values()); read(new Set([3,4]));
        fold([1,2,3]); map([-2, 7]); add(s);
        clone(new Int16Array([3,4,5]));
    }

    // Constructor and @@species are two separate lookups. Changing the
    // constructor must also work on a packed array in optimized code.
    const a = [-3, -6];
    const species = {get [Symbol.species]() {
        trace.push("species");
        return class Result extends Array {
            constructor(n) { trace.push("new " + n); super(n); }
        };
    }};
    Object.defineProperty(a, "constructor", {
        configurable: true, get() { trace.push("constructor"); return species; }
    });
    const result = map(a);
    show(result.constructor.name, result);
    delete a.constructor;
    show("deleted", map(a));
    const ctor = Array.prototype.constructor;
    Array.prototype.constructor = species;
    try { show("inherited", map([1,-2])); }
    finally { Array.prototype.constructor = ctor; }

    const proxy = new Proxy([1,2], {get(o,k,r) {
        trace.push(String(k)); return Reflect.get(o,k,r);
    }});
    show("proxy", fold(proxy));
    const custom = Object.create(Array.prototype, {
        [Symbol.isConcatSpreadable]: {get() { trace.push("spread"); return false; }}
    });
    const values = [3,4];
    Object.setPrototypeOf(values,custom);
    show("inherited spread", [].concat(values).length);
    show("standard spread", [].concat([4,5]).length);
    Object.defineProperty(Array.prototype, Symbol.isConcatSpreadable, {
        configurable: true, get() { trace.push("concat"); return false; }
    });
    try { show("override", [].concat([6,7]).length); }
    finally { delete Array.prototype[Symbol.isConcatSpreadable]; }

    const it = a.values();
    const next = it.next;
    Object.setPrototypeOf(it, {
        [Symbol.iterator]() { return this; },
        get next() { trace.push("get next"); return next; }
    });
    show("custom iterator prototype", read(it));
    for (const item of [[2, 3], "abc", new Map([[1, 4]]), new Set([5, 6])]) {
        const proto = Object.getPrototypeOf(item[Symbol.iterator]());
        const descriptor = Object.getOwnPropertyDescriptor(proto, "next");
        Object.defineProperty(proto, "next", {
            configurable: true, get() {
                trace.push("next getter");
                return function () {
                    trace.push("step");
                    return descriptor.value.call(this);
                };
            }
        });
        try { show("iterator", read(item)); }
        finally { Object.defineProperty(proto, "next", descriptor); }
        show("restored", read(item));
    }
    Object.defineProperty(a,Symbol.iterator, {
        get() { trace.push("iterator getter"); return function* () { yield 63; }; }
    });
    show("custom method", read(a));

    s.toString = () => { trace.push("toString"); return "text"; };
    show("default", add(s));
    show("hint", String(s));
    s[Symbol.toPrimitive] = hint => { trace.push(hint); return "primitive"; };
    show("hook", add(s));
    delete s[Symbol.toPrimitive];
    Object.defineProperty(String.prototype, "valueOf", {
        get() { trace.push("valueOf"); return () => "changed"; }
    });
    show("changed prototype", add(new String("other")));

    // A clean change to the abstract constructor has its own specification
    // test in src/root.zig because the reference shell skips that getter.
    const pristine = clone(new Int16Array([42,-3,260]));
    show(pristine.constructor.name,pristine);

    const input = new Int16Array([41,-4,261]);
    input.constructor = { get [Symbol.species]() { trace.push("concrete"); return Int32Array; } };
    const copy = clone(input);
    show(copy.constructor.name,copy);

    const re = /b/g;
    Object.defineProperty(re, "constructor", {get() {
        trace.push("re");
        return {get [Symbol.species]() { trace.push("regex species"); return RegExp; }};
    }});
    show("split", "abc".split(re));
    const promise = Promise.resolve("ok");
    promise.constructor = {get [Symbol.species]() { trace.push("promise species"); return Promise; }};
    promise.then(value => show("then",value));
    show("reaction", "queued");
})();
