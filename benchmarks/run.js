// Use the same script unchanged in any command-line engine. Each case
// checks both inputs before timing and validates the output of every batch.
// The timed region excludes setup, warmup, calibration and printing.
"use strict";
(function (selection) {
    const now = typeof performance === "object" && typeof performance.now === "function"
        ? () => performance.now() : () => Date.now();
    const samples = 5;
    const minimumMs = 40;
    function bench(name, size, run, data) {
        if (selection) {
            if (selection === name) globalThis.chosenCase = seed => run(size, data, seed);
            return;
        }
        const a = run(size, data, 0);
        const b = run(size, data, 1);
        if (!Number.isSafeInteger(a) || !Number.isSafeInteger(b)) {
            throw new Error(name + " did not return integer checksums");
        }
        function batch(count) {
            let sum = 0;
            const start = now();
            for (let i = 0; i < count; i++) sum += run(size, data, i & 1);
            const duration = now() - start;
            if (sum !== (a + b) * (count / 2)) throw new Error(name + " changed its result");
            return duration;
        }
        let count = 2;
        // Keep the accumulated checksum exactly representable in a Number.
        const maxBatch = Number.MAX_SAFE_INTEGER / Math.max(1, Math.abs(a), Math.abs(b));
        while (batch(count) < minimumMs && count < 32768 && 2 * count <= maxBatch) count *= 2;
        const times = [];
        for (let i = 0; i < samples; i++) times.push(batch(count) * 1e6 / (size * count));
        times.sort((a, b) => a - b);
        console.log(name + " " + a + ":" + b + " " + times[2].toFixed(3));
    }

    function sum(n, _, bias) {
        let total = bias;
        for (let i = 0; i < n; i++) total += i;
        return total;
    }
    function polynomial(x) { return (x + 1) * (x - 1) + 3 * x; }
    function calls(n, fn, bias) {
        let total = 0;
        for (let i = bias; i < n; i++) total += fn(i);
        return total;
    }
    function bitwise(n, _, bias) {
        let acc = bias;
        for (let i = 0; i < n; ++i) acc = ((acc << 5) - acc + i) | 0;
        return acc;
    }
    function branch(n, _, bias) {
        let total = bias;
        for (let i = 0; i < n; i++) {
            if (i % 3 === 0) total += i;
            else total -= i;
        }
        return total;
    }
    function object(n, p, bias) {
        p.x = bias;
        for (let i = 0; i < n; i++) p.x = p.x + p.step;
        return p.x;
    }
    function denseSum(n, array, bias) {
        let total = bias;
        for (let i = 0; i < n; i++) total += array[i];
        return total;
    }
    function dot(n, xy, bias) {
        const x = xy.x, y = xy.y;
        let total = bias;
        for (let i = 0; i < n; i++) total += x[i] * y[i];
        return total;
    }
    function mapNumbers(n, a, bias) {
        for (let i = 0; i < n; i++) a[i] = i * 5 + bias;
        return a[0] + a[n >> 1] + a[n - 1];
    }
    function makePoints(n, _, bias) {
        const points = [];
        for (let i = 0; i < n; i++) points.push({ x: i + bias, y: 2 * i });
        let total = 0;
        for (const p of points) total += p.x + p.y;
        return total;
    }
    function fib(n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); }
    function recursive(n, _, bias) {
        let total = bias;
        for (let i = 0; i < n; ++i) total += fib(12 + (i & 1));
        return total;
    }
    function mapping(n, _, bias) {
        const m = new Map();
        for (let i = 0; i < n; i++) m.set(i, i + bias);
        let total = 0;
        for (let i = 0; i < n; i++) total += m.get(i);
        return total;
    }
    function mixedMap(n, keys, bias) {
        const m = new Map();
        for (let i = 0; i < n; i++) m.set(keys[i], i + bias);
        for (let i = 0; i < n; i += 5) m.delete(keys[i]);
        let total = m.size;
        for (let i = 0; i < n; i++) total += m.get(keys[(i * 73) % n]) || 0;
        return total;
    }
    function text(n, s, bias) {
        let total = bias;
        for (let i = 0; i < n; i++) total += s.charCodeAt(i);
        return total;
    }
    function matching(n, s, bias) {
        let total = bias;
        const re = /([a-z]+)=([0-9]+)/g;
        for (let i = 0; i < n; i++) {
            let m;
            while ((m = re.exec(s))) total += m[1].length + Number(m[2]);
        }
        return total;
    }
    function json(n, s, bias) {
        let count = 0;
        for (let i = 0; i < n; i++) {
            const v = JSON.parse(s);
            v.id += i + bias;
            count += JSON.stringify(v).length;
        }
        return count;
    }

    const length = 16384;
    const dense = [], left = new Float64Array(length), right = new Float64Array(length);
    for (let i = 0; i < length; i++) {
        dense.push(i & 255);
        left[i] = i & 127;
        right[i] = (i * 3) & 63;
    }
    bench("sum", 131072, sum);
    bench("calls", 32768, calls, polynomial);
    bench("bitwise", 32768, bitwise);
    bench("branch", 32768, branch);
    bench("properties", 32768, object, { x: 0, step: 3 });
    bench("dense-read", length, denseSum, dense);
    bench("f64-dot", length, dot, { x: left, y: right });
    bench("i32-write", length, mapNumbers, new Int32Array(length));
    bench("allocation", 512, makePoints);
    bench("recursive", 16, recursive);
    bench("map", 1024, mapping);
    const keys = [];
    for (let i = 0; i < 1024; i++) {
        const k = i % 4;
        keys.push(k === 0 ? "key-" + i : k === 1 ? { id: i } : k === 2 ? i + 0.5 : -i);
    }
    bench("map-mixed", 1024, mixedMap, keys);
    bench("string", 2048, text, "JavaScript engine ".repeat(128));
    bench("regexp", 100, matching, "one=17;two=809;three=14;four=93");
    bench("json", 100, json, '{"id":7,"user":"bump","list":[1,2,3],"ok":true}');
})(typeof arguments !== "undefined" && arguments[0] === "zig" ? arguments[1] : null);
