// A super lookup starts at the current prototype of the method’s home object.
(function () {
    "use strict";
    const collect = typeof gc === "function" ? gc : () => {};
    let reads = 0, writes = 0, calls = 0;
    function test(x, y) { if (!Object.is(x, y)) throw Error(String(x) + " expected " + String(y)); }
    class Base {
        f(x) { return this.id + x; }
        static f(x) { return this.id * x; }
    }
    class Child extends Base {
        get x() { return super.x; }
        set x(v) { super.x = v; }
        run(y) { return super.f(y); }
        read(y) { return super[y]; }
        static run(y) { return super.f(y); }
        inc() { return super.x += 1; }
        field() { return super["x"]; }
        next() { return super.next; }
    }
    Base.prototype.x = 1;
    // Several closures can share code while using different home objects.
    function reader(base) {
        return { __proto__: base, get() { return super.x; } };
    }
    const left = reader({x: 1}), right = reader({x: 2});
    for (let i = 0; i < 250; ++i) {
        test(left.get.call(right), 1);
        test(right.get.call(left), 2);
    }

    const a = new Child();
    a.id = 7;
    Child.id = 9;
    function warm(o, x) {
        for (let i = 0; i < 270; ++i) {
            test(o.run(i), i + 7);
            test(Child.run(i), i * 9);
            test(o.x, x);
            test(o.field(), x);
            test(o.read("x"), x);
            test(o.next(), undefined);
        }
    }
    warm(a, 1);
    Base.prototype.x = 3;
    warm(a, 3);
    Object.defineProperty(Base.prototype, "x", {
        configurable: true,
        get() { ++reads; if (!(reads % 99)) collect(); return this.id; },
        set(v) { ++writes; this.id = v; }
    });
    warm(a, 7);
    test(a.inc(), 8);
    test(a.id, 8);
    a.x = 7;
    test(a.id, 7);
    const other = {id: 11};
    test(a.run.call(other, 3), 14);
    test(a.read.call(other, "x"), 11);
    for (let k = 0; k < 12; ++k) {
        const b = Object.create(Base.prototype);
        Object.defineProperty(b, "x", {value:k});
        Object.setPrototypeOf(Child.prototype, b);
        warm(a, k);
    }
    delete Base.prototype.x;
    const scope = new Proxy(Base.prototype, {
        get(t, p, r) {
            ++calls;
            collect();
            if (p === "x") return r.id + 4;
            return Reflect.get(t, p, r);
        }
    });
    Object.setPrototypeOf(Child.prototype, scope);
    for (let i = 0; i < 60; ++i) {
        test(a.run(3), 10);
        test(a.x, 11);
        test(a.field(), 11);
    }
    Object.setPrototypeOf(Child.prototype, null);
    try { a.run(8); throw 0; } catch (e) { test(e instanceof TypeError, true); }
    Object.setPrototypeOf(Child.prototype, Base.prototype);
    Object.defineProperty(Base.prototype, "x", {get() { ++reads; throw a; }});
    try { a.x; throw 0; } catch (e) { test(e, a); }
    print(reads, writes, calls);
}());
