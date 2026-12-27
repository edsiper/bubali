// The same keyed access sites see different holders and descriptor kinds.
// Force dictionary storage before adding any dynamic keys.
(function () {
    "use strict";
    function record() {
        const obj = Object.create(null);
        Object.defineProperty(obj, "tag", {value: 1});
        return obj;
    }
    function put(o,k,v) { o[k] = v; }
    function read(o,k) { return o[k]; }
    function add(o,k,n) { return o[k] += n(); }
    function replace(o,k,fn) { return o[k] = fn(); }
    function increment(o,k) { return o[k]++; }
    function check(fn) {
        try { print("return", fn()); } catch (e) { print("throw", e.name); }
    }
    const keys = Array.from({length: 541}, (_,i) => "field_" + i);
    const a = record(), b = record(), proto = record();
    const trace = [];
    for (const k of keys) a[k] = 0;
    for (let i = keys.length - 1; i >= 0; i--) b[keys[i]] = -i;
    const plus = () => 1;
    for (let i = 0; i < 1200; i++) {
        const k = keys[i & 63];
        put(a,k,i);
        print(read(a,k), increment(a,k), read(a,k), read(b,k));
        add(a,k,plus);
        replace(a,k,plus);
    }
    for (let i = 0; i < keys.length * 3; i++) {
        const k = keys[(i * 113) % keys.length];
        const o = i % 4 === 1 ? a : b;
        if (i % 19 === 11) delete o[k];
        const old = read(o,k);
        put(o,k,i);
        print(old, read(a,k), read(b,k));
    }
    const k = keys[42];
    function accessor(o) {
        Object.defineProperty(o,k,{
            configurable: true, enumerable: true,
            get() { trace.push("get",this===a); return 31; },
            set(x) { trace.push("set",this===a,x); }
        });
    }
    put(a,k,3);
    print(read(a,k));
    const conversion = { [Symbol.toPrimitive](hint) { trace.push(hint); return k; } };
    check(() => add(a,conversion,() => { trace.push("rhs"); accessor(a); return 8; }));
    check(() => increment(a,conversion));
    delete a[k];
    accessor(proto);
    Object.setPrototypeOf(a,proto);
    check(() => replace(a,conversion,() => { trace.push("rhs2"); return 17; }));
    check(() => read(a,conversion));
    Object.defineProperty(a,k,{value: 99, writable: false, configurable: true});
    check(() => read(a,k));
    check(() => put(a,k,4));
    Object.defineProperty(a,k,{writable: true});
    check(() => put(a,k,5));
    print(read(a,k), trace.join());
    const proxy = new Proxy(a,{
        get(o,name) { trace.push("proxy.get"); return o[name]; },
        set(o,name,x) { trace.push("proxy.set"); o[name] = x+1; return true; }
    });
    check(() => put(proxy,k,6));
    check(() => read(proxy,k));
    check(() => add(proxy,k,() => 5));
    const symbol = Symbol(k);
    put(a,symbol,7);
    print(read(a,symbol),read(a,k),read(b,k),trace.join());
    const view = new Uint8Array([17,44,55]);
    put(view,k,6);
    print(read(view,k),read(view,""+1),read(view,0));
    Object.preventExtensions(a);
    put(a,k,-0);
    print(Object.is(read(a,k),-0));
    Object.seal(a);
    put(a,k,{name: "sealed"});
    print(read(a,k).name);
    Object.freeze(a);
    check(() => put(a,k,991));
    check(() => increment(a,k));
    print(read(a,k).name, Object.keys(a).length);
})();
