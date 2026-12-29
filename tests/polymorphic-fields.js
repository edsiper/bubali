// Exercise the same literal key with inline slots, larger objects and
// enough layouts to evict previous entries. Each read has a known result.
"use strict";
(function () {
    function make(i) {
        const obj = {};
        for (let j = 0; j < i % 6; j++) obj["p" + j] = i + j;
        obj["key" + i] = 9000 + i;
        obj.value = i * 7 + 1;
        obj.end = i + 10;
        return obj;
    }
    function value(obj) { return obj.value; }
    function total(obj) { return obj.value + obj.end; }
    function span(obj) { return obj.length; }
    function dynamic(obj, key) { return obj[key]; }
    const objects = Array.from({length: 513}, (_, i) => make(i));
    let result = 0;
    for (let k = 0; k < 30000; k++) {
        const i = (k * 37) % objects.length, obj = objects[i];
        if (value(obj) !== i * 7 + 1 || total(obj) !== i * 8 + 11) throw Error("layout " + i);
        if (k % 499 === 0 && typeof gc === "function") gc();
        result += dynamic(obj, k % 2 ? "end" : "value");
        obj.length = i + 2;
        if (span(obj) !== i + 2 || value(obj) !== i * 7 + 1) throw Error("transition");
    }
    print(result, span([]), span("xyz"), span(new Int32Array(11)));
    const target = objects[3], other = objects[9];
    target.value = 25;
    print(value(target), value(other));
    delete target.value;
    Object.setPrototypeOf(target, {value: -1});
    print(value(target), total(target));
    Object.defineProperty(target, "value", {
        get() {
            if (typeof gc === "function") gc();
            return this.end;
        }
    });
    print(value(target), total(target));
    print(value(new Proxy(other, {get(t, k) { return -t[k]; }})), total(other));
    Object.freeze(other);
    print(value(other), total(other));
    print(value("ok"), value(77), value(false), value({}), value({value:undefined}));
    try { value(null); } catch (e) { print(e.name); }
})();
