// The value from a getter must be passed to the next lookup or method
// call, even when the getter changes the source of the property.
(function () {
    function read(x) { return x.inner.node.value; }
    function invoke(x) { return x.inner.node.method(); }
    function twice(x) { return x.inner.node.value + x.inner.node.value; }
    function optional(x) { return x.inner?.node?.value; }
    function length(x) { return x.inner.length.toString(); }
    function step(x) { return x.inner.node.count++; }
    function tag(x) { return x.inner.node.method(x.inner = other); }

    const proto = {
        method() {
            if (this.fail) throw new RangeError("method");
            return [this.value, arguments.length].join("/");
        }
    };
    function create(value) {
        return {__proto__: proto, value, count: 0};
    }
    const first = create(11), second = create(22);
    const normal = {node:first}, other = {node:second};
    const box = {inner: normal};
    for (let i=0; i<100; i++) {
        print(read(box), invoke(box), twice(box), optional(box), step(box));
        print(length({inner:[1,2,3]}));
        print(tag(box), box.inner.node.value);
        box.inner=normal;
    }
    const log = [];
    const getter = {get inner() {
        log.push("inner");
        Object.defineProperty(this, "inner", {value:other});
        return normal;
    }};
    print(twice(getter), read(getter), log.join());
    const replacement = {node:create(33)};
    Object.defineProperty(replacement.node, "method", {get() {
        log.push("method");
        replacement.node = second;
        return proto.method;
    }});
    print(invoke({inner:replacement}), log.join());
    const proxy = new Proxy(normal, {
        get(object, key, receiver) {
            log.push(key);
            return Reflect.get(object, key, receiver);
        }
    });
    for (const inner of [normal, other, proxy, Object.create(normal), null, 0, "text", undefined, {}, {node:null}, {node:{method:1}}, {node:{value:3,fail:true,__proto__:proto}}]) {
        for (const fn of [read, invoke, optional, length, twice, step]) {
            try { print(fn({inner})); } catch (e) { print(e.name); }
        }
    }
    for (let i=0;i<12;i++) {
        const target = {node:create(i)};
        const obj = Object.create({inner:target});
        print(read(obj), invoke(obj));
        Object.defineProperty(target.node,"value", {get(){log.push(i); return i+100}});
        print(read(obj), invoke(obj));
        delete target.node;
        try {read(obj)} catch (e) {print(e.name)}
    }
    print(log.join());
    for (const value of [0, 3.5, {}, new Number(1), null]) {
        try {print(length({inner:{length:value}}))} catch(e) {print(e.name)}
    }
})();
