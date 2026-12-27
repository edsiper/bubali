function collect() {
    return [this ? this.name : undefined, arguments.length, arguments[0], arguments[1], arguments[2]].join(",");
}
function forward() { return this.fn.apply(this, arguments); }
function reflect() { return Reflect.apply(this.fn, this, arguments); }
function construct() { return Reflect.construct(this.fn, arguments); }
function mapped(x) { x++; return collect.apply(this, arguments); }
function strict(x) { "use strict"; x++; return collect.apply(this, arguments); }
function mutate() { arguments[1] = 91; return collect.apply(this, arguments); }
function escape() {
    const first = this.fn.apply(this, arguments);
    arguments[0] = first;
    return collect.apply(this, arguments);
}
function conditional(flag) {
    "use strict";
    return this.fn.apply(this, flag ? [42] : arguments);
}
function readAfter() {
    const answer = this.fn.apply(this, arguments);
    return [arguments[0], answer].join("=");
}
function repeated() {
    let result = [];
    for (let i = 0; i < 3; ++i) result.push(this.fn.apply(this, arguments));
    return result.join("/");
}
function escapedOnce() {
    const fn = this.fn;
    const original = fn.apply;
    let calls = 0;
    let previous;
    fn.apply = function (receiver, list) {
        print("same", !previous || list === previous, list.length, list[0]);
        list[0] *= 2;
        previous = list;
        if (++calls === 2) fn.apply = original;
        return list[0];
    };
    const r = repeated.call(this, 4, 5, 6);
    delete fn.apply;
    return r;
}
const item = { name: "a", fn: collect, forward, reflect, mapped, strict, mutate, escape, conditional, readAfter, repeated, escapedOnce };
const ctr = { fn: class C { constructor(x, y, z) { this.sum = x + y + z; this.kind = new.target.name; } }, construct };
const oldValues = Array.prototype.values;
for (let i = 0; i < 160; i++) {
    print(item.forward(i, 2), item.reflect(i, 3, 4), item.mapped(i), item.strict(i));
    print(item.forward(), item.mutate(i), item.escape(i, 2), item.conditional(i & 1), item.readAfter(i));
    print(item.repeated(i, 4, 9), item.escapedOnce());
    const obj = ctr.construct(i, 11, 3);
    print(obj.sum, obj.kind);
}
const proxy = new Proxy(collect, {
    apply(target, self, args) {
        return "proxy:" + Reflect.apply(target, self, args);
    }
});
item.fn = proxy;
print(item.forward(1, 2), item.reflect(4, 5));
Object.defineProperty(item.fn, "apply", {
    configurable: true,
    get() { print("apply read"); return function (that, list) { return list[1] * 7; }; }
});
print(item.forward(3, 9), item.reflect(5, 6));
delete item.fn.apply;
item.fn = collect;
const apply = Reflect.apply;
Reflect.apply = function (fn, recv, list) { return list[2]; };
print(item.reflect(71, 72, 73));
Reflect.apply = apply;
print(item.reflect(1, 2, 3));
Object.defineProperty(Array.prototype, "values", {
    configurable: true, get() { throw Error("values getter"); }
});
function ordinary() { return arguments[Symbol.iterator] === oldValues; }
print(ordinary(42), item.forward("x", "y"), item.reflect(70, 71));
