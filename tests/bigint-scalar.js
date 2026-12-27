// Exercise arithmetic and bitwise operations after training a BigInt site.
// All JS side effects must occur exactly once if the operands later change.
(function () {
    const cases = [0n, 1n, -1n, 7n, -13n, (1n << 31n) + 3n, -4294967297n, 1n << 63n, -(1n << 63n),
                   (1n << 64n) - 1n, 1n << 64n, -(1n << 64n) - 1n, (1n << 200n) + 121n, -(1n << 256n)];
    const shifts = [0n, 1n, 2n, 30n, 31n, 63n, 64n, 65n, -2n, -63n, -64n, -65n, 133n, -133n];
    function test(f, a, b) {
        try {return String(f(a,b))} catch (e) {return e.name}
    }
    for (const op of ["+", "-", "*", "/", "%", "&", "|", "^", "<<", ">>"]) {
        const f = Function("a", "b", "return a " + op + " b");
        for (let i=0;i<60;++i) f(19n, 3n);
        for (const a of cases) {
            const row = [];
            for (const b of (op==="<<" || op===">>" ? shifts : cases)) {
                if (b===0n && (op==="/" || op==="%")) continue;
                row.push(test(f,a,b));
            }
            print(op, a.toString(), row.join(","));
        }
        if (op==="/" || op==="%") print(test(f,42n,0n));
        let effects="";
        const x={valueOf(){effects+="x";return 5n}};
        const y={valueOf(){effects+="y";return 3n}};
        print(op,test(f,x,y),effects,test(f,3,2),test(f,3n,1),test(f,7n,2n));
    }
    function cycle(v) {
        let sum = v;
        for(let i=0;i<64;++i) sum = (sum * 123n + 47n) % 4294967291n;
        return sum;
    }
    for (const n of cases) print(cycle(n).toString());
})();
