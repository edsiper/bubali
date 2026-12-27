// Typed reads into compact fields must leave exactly one value behind
// on compound code paths, including the exceptional ones.
(function () {
    "use strict";
    const inputs = [1, -1, 0, -0, 0x3fffffff, 0x40000000, 0x7fffffff,
        0x80000000, 0xffffffff, 1.25, Infinity, NaN, -Infinity];
    const views = [Uint32Array, Int32Array, Uint16Array, Int16Array,
        Uint8Array, Int8Array, Uint8ClampedArray, Float32Array, Float64Array];
    function display(x) { return Object.is(x, -0) ? "-0" : String(x); }

    for (const Type of views) {
        const offset = Type.BYTES_PER_ELEMENT * 2;
        const bytes = new ArrayBuffer(Type.BYTES_PER_ELEMENT * inputs.length + offset);
        const a = new Type(bytes, offset);
        a.set(inputs);
        // Independent code for each layout and each kind of element.
        const copy = Function("o", "v", "k", '"use strict";return o.value=v[k]');
        const compact = {value: 0};
        const larger = {a:0,b:0,c:0,d:0,e:0,f:0,g:0,h:0,value:0};
        for (let i = 0; i < 100; ++i) copy(i & 1 ? compact : larger, a, i % 3 === 0 ? 0 : 2);
        for (const k of [0, 4, 5, 6, 7, 8, 1, 2, 3, 9, 10, 11, 12, 1, -0, -1, 3.5,
                         "1", "-0", NaN, Infinity, a.length]) {
            print(Type.name, k, display(copy(compact, a, k)), display(compact.value),
                display(copy(larger, a, k)), display(larger.value));
        }
        const log = [];
        const out = {set value(x) { log.push("set", display(x)); }};
        copy(out, a, {toString() {log.push("convert"); return "7";}});
        copy(out, new Proxy({0: 12}, {get(t,k){log.push("read",k);return t[k];}}), 0);
        try { copy(Object.freeze(compact), a, 5); } catch (e) { log.push(e.name); }
        try { copy(out, a, {toString() {log.push("throw");throw 19;}}); } catch (e) { log.push(e); }
        bytes.transfer();
        copy(out, a, 0);
        print(Type.name, log.join());
    }

    const view = new Uint32Array([1, 2147483647, 2147483648, 4294967295]);
    const box = {value: 0};
    function put(i) { return box.value = view[i]; }
    for (let i = 0; i < 100; ++i) put(i & 1);
    for (let i = 0; i < 100; ++i) print(put(i & 3), box.value);
    Object.defineProperty(box, "value", {set(x){print("observe", x);throw 17;}});
    try { put(3); } catch (e) { print("caught", e); }
})();

