// Private fields belong to each instance. Keep them alive while ordinary
// properties grow, a different new.target supplies the prototype, or a
// base constructor substitutes a previously allocated receiver.
"use strict";
(function () {
    let calls = 0;
    class Base {
        #value;
        owner = this;
        constructor(n) {
            this.a = n;
            this.#value = {n};
            this.b = n + 1;
            this.c = new.target;
            ++calls;
        }
        static read(x) { return x.#value.n; }
    }
    class Derived extends Base {
        #value = this.b + 1;
        #get() { return this.#value; }
        d = this.#get();
        e = this.d + 1;
        constructor(n) {
            super(n);
            this.f = n - 1;
            this.g = () => this.#get();
        }
        static read(x) { return x.#get(); }
    }
    function Other() {}
    function make(n) { return new Derived(n); }
    const values = [];
    for (let i = 0; i < 512; ++i) {
        const normal = i % 2 === 0;
        const v = normal ? make(i) : Reflect.construct(Derived, [i], Other);
        if (v.c !== (normal ? Derived : Other) ||
            Object.getPrototypeOf(v) !== v.c.prototype) throw Error("target");
        values.push(v);
    }
    if (typeof gc === "function") gc();
    let total = 0;
    for (let i = 0; i < values.length; ++i) {
        const v = values[i];
        v.extra = {parent: v};
        if (i % 8 === 0) delete v.f;
        else Object.seal(v);
    }
    if (typeof gc === "function") gc({type: "minor"});
    for (let i = 0; i < values.length; ++i) {
        const row = values[i];
        if (row.extra.parent !== row || row.owner !== row || row.g() !== i + 2 ||
            Derived.read(row) !== i + 2 || Base.read(row) !== i) throw Error("brand");
        total += Base.read(row) + row.d + row.e;
    }
    class Return {
        constructor(obj) { return obj; }
    }
    class Add extends Return {
        #mark = {self: this};
        static check(obj) { return obj.#mark.self === obj; }
    }
    function pair(n) { return {a: n, b: n+1}; }
    for (let i = 0; i < 100; ++i) {
        const obj = pair(i);
        if (new Add(obj) !== obj || !Add.check(obj)) throw Error("receiver");
        let caught = false;
        try { new Add(obj); } catch (e) { caught = e instanceof TypeError; }
        if (!caught || !Add.check(obj) || Object.keys(obj).join() !== "a,b")
            throw Error("double initialization");
    }
    print(total, calls, values[511].g());
})();
