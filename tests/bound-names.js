// Binding must snapshot name and arity even if the original is renamed,
// queried through a proxy or collected before the next property read.
(function () {
    function log(name) {
        const d = Object.getOwnPropertyDescriptor(name, "name");
        print(d.value.length, d.value.slice(-18), d.writable, d.configurable, d.enumerable,
            name.name === d.value, name["name"] === d.value, name.length);
    }
    const seen = [];
    function abc(a, b, c, d) { return a + b + c + d; }
    const proxy = new Proxy(abc, {
        get(t, k, r) {
            seen.push("read " + k);
            return Reflect.get(t, k, r);
        },
        getOwnPropertyDescriptor(t, k) {
            seen.push("own " + k);
            return Reflect.getOwnPropertyDescriptor(t, k);
        }
    });
    let f = Function.prototype.bind.call(proxy, null, 2);
    const previous = f;
    f = f.bind(null, 1);
    Object.defineProperty(previous, "name", {value: "edited"});
    Object.defineProperty(abc, "name", {get() {seen.push("getter"); return "after";}});
    print(f(4, 5), seen.join(","));
    log(f);
    log(previous);
    log(abc.bind(null));
    print(seen.join(","));

    for (let i = 1; i <= 8192; i++) {
        f = f.bind(i);
        if ((i & (i-1)) === 0) {
            if (typeof gc === "function") gc();
            log(f);
        }
    }
    for (let i = 0; i < 128; i++) {
        const layer = f.bind(i);
        if (i % 4 === 0) {
            Object.defineProperty(layer, "name", {value:"\u03c0" + i});
        } else if (i % 4 === 1) {
            Object.freeze(layer);
        } else if (i % 4 === 2) {
            delete layer.name;
            Object.defineProperty(layer, "name", {get() { return 42; }});
        }
        log(layer.bind(null));
    }
})();
