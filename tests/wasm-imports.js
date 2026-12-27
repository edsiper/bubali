// An import binding belongs to the instance. The same module can warm up
// with one callback, lose that instance to GC and run with another.
(function () {
    const bytes = readbuffer("src/wasm/testdata/imports.wasm");
    function create(module, op) {
        return new WebAssembly.Instance(module, {env: {op}}).exports;
    }
    const edge = [-2147483648, -2147483647, -65537, -17, 0, 1, 65537, 0x7ffffffe, 0x7fffffff];
    const captures = 72;
    const make = t => (x, y) => x * y + t;
    const callbacks = [
        (a, b) => (a + b * b) | 0,
        (a, b) => a * b - 0.125,
        (x, y) => ((x >>> 0) + (y >>> 0)) * 0.5,
        (x, y) => ((x >>> y) * 3 + (y >> 7)) ^ (x << y),
        (x, y) => -(x - 0.75) * (y & 127),
        (x, y) => { const z = x + y; return z - z * 0.2; },
        (x, y) => (x - y) * (x + y), // the magnitude can exceed signed i64
        (x, y) => x * y * y + captures,
        make(22), make(99),
        function (x, y, unused) { return (x - y) + unused; },
        ((x, y) => x * y).bind(null, 0),
        (x, y) => 0.0,
        (x, y) => -4294967297.75,
        (x, y) => NaN
    ];
    let shared;
    for (const op of callbacks) {
        const mod = new WebAssembly.Module(bytes);
        if (!shared) shared = mod;
        const a = create(mod, op);
        const b = create(shared, op);
        for (let i = 0; i < 80; i++) {
            a.pair(i, -i);
            a.constant();
            b.fold(i, 6);
        }
        for (const x of edge) {
            const line = edge.map(y => a.pair(x,y));
            for (const [i, y] of edge.entries())
                if (line[i] !== (op(x,y) | 0) || line[i] !== b.pair(x,y)) throw Error("wrong result");
            print(line.join(), a.fold(x, 64), b.fold(x, 64));
        }
        op.changed = true;
        print(a.constant(), b.constant(), a.pair(6, -7), b.fold(9,15));
    }
    let visited = [];
    const special = create(shared, (a, b) => {
        visited.push(b);
        if (b === 3) throw new RangeError("three");
        return a + b;
    });
    try { special.fold(0,9); } catch (e) { print(e.name, e.message, visited.join()); }
    const receiver = create(shared, new Proxy((x, y) => x - y, {
        apply(f, t, args) { return f(...args) + 2; }
    }));
    print(receiver.pair(-10,33), receiver.constant(), receiver.fold(12,8));
})();
