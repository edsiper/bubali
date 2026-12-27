// Exercise widening sums, their scalar tails, and cases in which the
// order of floating point additions must be preserved.
(function () {
    function number(x) { return Object.is(x, -0) ? "-0" : String(x); }
    function exercise(fn, data) {
        let checksum = 0;
        for (let k = 0; k < 135; ++k) checksum += fn(data, k%6, 117 - k%5, k - 47)[0];
        print(number(checksum));
        for (const seed of [0, -0, 0.25, 1.1, -11, 2**52-1, -(2**52-1), 2**52+1,
                            -(2**53), 2**53, 2**57-16, Infinity, NaN, "2"]) {
            const row = [];
            for (const n of [0, 3, 4, 7, 8, 15, 16, 17, 32, 65, 100, 117]) {
                const [sum,i] = fn(data, n%4, n, seed);
                row.push(number(sum) + "/" + number(i));
            }
            print(row.join(" "));
        }
        for (const [i,n] of [[-0,0],[0,1],[0,119],[2,31.5],[3.5,34],[-1,18],[32,7],[1,141]]) {
            print(fn(data,i,n,-0).map(number).join(":"));
        }
    }
    function make(value) {
        return new Function("x","start","n","total",
            "let i=start; for (;i<n;++i) total += " + value + "; return [total,i]");
    }
    for (const T of [Uint8Array,Int8Array,Uint16Array,Int16Array,Uint32Array,Int32Array]) {
        const arr = new T(126);
        const data = arr.subarray(3,122);
        for (let i = 0; i < data.length; i++) {
            data[i] = [-1,0,1,255,-128,-3,32767,32768,65535,2**31,-7,2**32-33,i*78179][i%13];
        }
        print(T.name);
        const sum = make("x[i]");
        exercise(sum, data);
        for (const fill of [0, -1, -(2**31), 2**32-1, 32768, 255, -128, 65103]) {
            data.fill(fill);
            print(sum(data,0,119,-0).map(number).join());
        }
        const other = Array.from(data);
        let reads = "";
        Object.defineProperty(other, 37, { get() { reads += "x"; return 17; } });
        print(sum(other,0,119,12).join(), reads);
        arr.buffer.transfer();
        print(sum(data,0,119,0).join());
    }
    for (const method of ["charCodeAt", "codePointAt"]) {
        const sum = make("x." + method + "(i)");
        print(method);
        for (const s of ["abcd 1234".repeat(16), "a☃🎻⚡Ω中文".repeat(18), "\ud800a\udfff".repeat(50)]) exercise(sum, s);
        const text = "abc".repeat(45);
        const old = String.prototype[method];
        let called = 0;
        try {
            String.prototype[method] = function(i) { called++; return 17 - i; };
            print(sum(text,2,129,1).join(), called);
        } finally { String.prototype[method] = old; }
        print(sum(text,1,131,0).join());
    }
})();
