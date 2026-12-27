// A failed typed-array condition must not increment a counter twice.
// Getter, conversion, detachment and bounds failures all use the original
// expression, including its normal order of evaluation.
(function () {
    let entries = 0;
    function compare(a, b, i, j) {
        entries++;
        let result = "!";
        if (a[++i] === b[++j]) result = "=";
        else if (a[i] < b[j]) result = "<";
        else if (a[i] > b[j]) result = ">";
        return result + i + "/" + j;
    }
    function inspect(a, i, x, scale) {
        entries++;
        let code = 0;
        if (a[i + 2] !== x || a[i + 1] === x) code += 1;
        if (a[i] + a[i + 1] * scale >= x) code += 2;
        if (a[i++ + 1] != x && a[i++] != x) code += 4;
        if (a[--i] === a[--i]) code += 8;
        if (a[i] / scale <= -x) code += 16;
        return code + "/" + i;
    }
    const list = [Uint8Array, Int8Array, Uint16Array, Int16Array,
                  Uint32Array, Int32Array, Float32Array, Float64Array];
    for (const C of list) {
        // Compile fresh sites with a single observed element width.
        const check = eval("(" + compare.toString() + ")");
        const match = eval("(" + inspect.toString() + ")");
        const a = new C([8, 8, -1, -0, 0, Infinity, -Infinity, NaN, 1.5, 65535, 4294967295]);
        const b = new C(a.buffer, C.BYTES_PER_ELEMENT, 9);
        let sum = 0;
        for (let k = 0; k < 160; ++k) {
            const i = k % 6;
            sum += check(a, b, i, i + 1).charCodeAt(0);
            sum += match(a, i, b[i], (k % 5) - 2).charCodeAt(1);
        }
        print(C.name, sum);
        for (const n of [0, 1, -1, -3, 4, 5, 7, 9, 10, -0, 2.25, NaN, Infinity, 2**32, 2**53]) {
            print(check(a, b, n, n), match(a, n, b[n], 3));
        }
        print(check(a, [1, 8, 9], -1, 0), check(a, b, 1, "2"));
        const shifted = a.buffer.transfer();
        print(check(a, b, 0, 2), match(a, 1, 4, 1), shifted.byteLength);
    }

    const a = new Uint8Array([1, 2, 3, 4, 5]);
    const b = new Uint8Array([1, 2, 3, 4, 5]);
    for (let i = 0; i < 100; i++) compare(a, b, 0, 1);
    let trace = "";
    const left = {valueOf() { trace += "L"; return 0; }};
    const right = {valueOf() { trace += "R"; return 1; }};
    const proxy = new Proxy({}, {get(_, p) { trace += p; return +p; }});
    print(compare(a, proxy, 0, right), trace);
    print(compare(proxy, b, left, right), trace);
    const throwing = {valueOf() { trace += "X"; throw "oops"; }};
    try { compare(a, b, left, throwing); } catch (e) { print(e, trace); }
    print(compare(a, {get 1() { trace += "T"; if (a.buffer.byteLength) a.buffer.transfer(); return 3; }}, 0, 0), trace);
    print(entries);
})();
