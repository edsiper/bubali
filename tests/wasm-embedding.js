// Small controls for the JS embedding limits. Do not allocate the tables.
(function () {
    "use strict";
    const W = WebAssembly;
    const header = [0,97,115,109,1,0,0,0];
    function module(id, payload) {
        return new Uint8Array([...header, id, payload.length, ...payload]);
    }
    function u32(n) {
        const bytes = [];
        do {
            const low = n & 127;
            n >>>= 7;
            bytes.push(n ? (128 | low) : low);
        } while (n);
        return bytes;
    }
    const cases = [
        ["one memory", module(5, [1, 0, 0])],
        ["two memories", module(5, [2, 0, 0, 0, 0])],
        ["table at limit", module(4, [1, 112, 0, ...u32(10000000)])],
        ["table over limit", module(4, [1, 112, 0, ...u32(10000001)])],
        ["large table maximum", module(4, [1, 112, 1, 1, ...u32(10000001)])]
    ];
    print("Exception.length", W.Exception.length);
    const pending = [];
    for (const [name, bytes] of cases) {
        let result;
        try {
            new W.Module(bytes);
            result = "accepted";
        } catch(e) { result = e.name; }
        print(name, W.validate(bytes), result);
        pending.push(W.compile(bytes).then(() => "accepted", e => e.name));
    }
    Promise.all(pending).then(results => print("async",results.join()));
})();

