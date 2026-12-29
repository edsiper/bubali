// A sort can use a view into the middle of a buffer. Check both sentinel
// elements and check the original view again after sorting a copy.
"use strict";
(function () {
    const types = [Int8Array, Uint8Array, Uint8ClampedArray, Int16Array, Uint16Array, Int32Array,
        Uint32Array, BigInt64Array, BigUint64Array, Float16Array, Float32Array, Float64Array];
    let state = 73;
    function hash(a) {
        let h = 1;
        for (let x of a) {
            if (typeof x === "bigint") {
                h = Math.imul(h, 7) ^ Number(BigInt.asIntN(32, x >> 32n));
                x = Number(BigInt.asIntN(32, x));
            }
            h = Math.imul(h, 13) ^ (Object.is(x, -0) ? 323 : x !== x ? 773 : x | 0);
        }
        return h;
    }
    for (const C of types) {
        const big = C === BigInt64Array || C === BigUint64Array;
        const float = C.name.startsWith("Float");
        const width = C.BYTES_PER_ELEMENT;
        for (const n of [24, 63, 256, 513, 4097]) {
            const bytes = (n + 2) * width;
            const buffer = n === 256 ? new SharedArrayBuffer(bytes) :
                n === 513 ? new ArrayBuffer(bytes, {maxByteLength: bytes + width}) : new ArrayBuffer(bytes);
            const full = new C(buffer), items = new C(buffer, width, n);
            full[0] = big ? 71n : 71;
            full[n + 1] = big ? 43n : 43;
            for (let i = 0; i < n; i++) {
                state = Math.imul(state, 1664525) + 1013904223 | 0;
                items[i] = big ? BigInt(state) * 4294967299n : float ? state / 65536 : state;
            }
            if (float) {
                items.set([0, -0, Infinity, -Infinity, -0, 0]);
                if (n === 513) items[7] = NaN;
            }
            const before = hash(items);
            const copy = items.toSorted();
            if (hash(items) !== before || copy.buffer === buffer) throw new Error("copy");
            if (items.sort() !== items || hash(copy) !== hash(items)) throw new Error("mutating sort");
            print(C.name, n, hash(copy), Number(full[0]), Number(full[n + 1]));
        }
    }
})();
