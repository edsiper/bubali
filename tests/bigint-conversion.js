// Already representable operands need no padding allocation at wide bit widths.
(function () {
    const max = Number.MAX_SAFE_INTEGER;
    const samples = [0n, 1n, -1n, -(1n << 127n), (1n << 129n) + 3n];
    for (const bits of [0,1,7,8,31,32,63,64,127,128,129,130,16777217,2**32,max]) {
        const row = [];
        for (const n of samples) {
            row.push(BigInt.asIntN(bits,n));
            if (n >= 0n || bits <= 130) row.push(BigInt.asUintN(bits,n));
        }
        print(bits, row.join(","));
    }
    const calls = [];
    const x = {[Symbol.toPrimitive](hint) {calls.push(hint); return 9007199254740995n}};
    for (const f of [v=>Number(v),v=>new Number(v).valueOf(),v=>+v,
                     v=>Number(Object(v)),v=>BigInt.asIntN(max,v),v=>BigInt.asUintN(max,v)]) {
        try {print(f(x))} catch(e) {print(e.name)}
    }
    print(calls.join(","));
    for (const bits of [-1,max+1,Infinity]) {
        try { BigInt.asIntN(bits, x); } catch (e) { print(e.name,calls.length); }
    }
})();
