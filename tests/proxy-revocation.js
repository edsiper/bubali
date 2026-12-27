// Revocation preserves callability, construction and already resolved traps.
// The next operation gets a TypeError with the name of its internal method.
(function () {
    const {proxy: p, revoke} = Proxy.revocable(function () {}, {});
    const bound = p.bind({});
    const wrapper = new Proxy(p, {});
    revoke();
    print(typeof p, typeof wrapper, typeof bound);
    const probes = [
        () => p(), () => new p(), () => bound(), () => new bound(),
        () => p.x, () => p.x = 2, () => 'x' in p, () => delete p.x,
        () => Object.getOwnPropertyDescriptor(p, "x"),
        () => Object.defineProperty(p, "x", {}),
        () => Object.isExtensible(p), () => Object.preventExtensions(p),
        () => Object.getPrototypeOf(p), () => Object.setPrototypeOf(p, null),
        () => Reflect.ownKeys(p), () => Array.isArray(p),
        () => Object.prototype.toString.call(p),
        () => Object.prototype.toString.call(wrapper),
        () => Function.prototype.toString.call(p), () => wrapper(), () => new wrapper()
    ];
    for (const probe of probes) {
        try { print(probe()); } catch (e) { print(e); }
    }
    let r;
    const handler = {get apply() {
        r.revoke();
        return function (f, receiver, args) {
            return this === handler && f.apply(receiver, args);
        };
    }};
    r = Proxy.revocable(function(n) { return this.x + n; }, handler);
    print(Reflect.apply(r.proxy, {x: 42}, [8]));
    try { r.proxy(); } catch (e) { print(e); }
})();
