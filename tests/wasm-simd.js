// Build small loops with register-resident operands. Return every byte
// through extract_lane so a lost upper lane changes the reference output.
(function () {
    const leb = v => v < 128 ? [v] : [(v & 127) | 128, ...leb(v >>> 7)];
    const simd = op => [0xfd, ...leb(op)];
    const get = i => [0x20, i];
    const set = i => [0x21, i];
    const section = (id, bytes) => [id, ...leb(bytes.length), ...bytes];
    const literal = bytes => [...simd(12), ...bytes];
    function make(op, right, pattern, other) {
        // The live vectors rotate after each update. Locals 3 and 4 make
        // parallel moves and the loop's final exit observable.
        const code = [
            1, 4, 0x7b, ...literal(pattern), ...set(1), ...literal(other), ...set(2),
            ...literal(pattern.slice().reverse()), ...set(3),
            3, 0x40,
            ...get(1), ...right, ...simd(op), ...set(4),
            ...get(2), ...set(1), ...get(3), ...set(2), ...get(4), ...set(3),
            ...get(0), 0x41, 1, 0x6b, 0x22, 0, 0x0d, 0, 0x0b
        ];
        for (let local of [1,2,3]) for (let lane of [0,1,2,3])
            code.push(...get(local), ...simd(0x1b), lane);
        code.push(0x0b);
        const bytes = [0,97,115,109,1,0,0,0,
            ...section(1, [1,0x60,1,0x7f,12,...Array(12).fill(0x7f)]),
            ...section(3, [1,0]),
            ...section(7, [1,1,102,0,0]),
            ...section(10, [1,...leb(code.length),...code])];
        return new WebAssembly.Instance(new WebAssembly.Module(new Uint8Array(bytes))).exports.f;
    }
    const a = Array.from({length:16}, (_,i) => i*119+17 & 255);
    const b = Array.from({length:16}, (_,i) => i*73+65 & 255);
    function run(op,right,x=a,y=b) {
        const f = make(op,right,x,y);
        for (const n of [1,2,3,40,101]) print(op,n,f(n).join(","));
    }
    for (const op of [0x4e,0x4f,0x50,0x51,0x6e,0x6f,0x70,0x71,0x72,0x73,0x8e,0x8f,0x90,0x91,0x92,0x93,0x95,0xae,0xb1,0xb5,0xce,0xd1]) {
        run(op,get(2));
        run(op,literal(b));
    }
    for (const start of [0x6b,0x8b,0xab,0xcb]) {
        for (let op=start; op<start+3; op++) {
            run(op,get(0));
            run(op,[0x41,0x7f]);
            run(op,[0x41,3]);
            run(op,[0x41,0]);
        }
    }
    // Byte-palindromic constants give finite values in both directions.
    for (const base of [0xe4,0xf0]) {
        const x = base === 0xe4 ? Array(4).fill([63,0,0,63]).flat() : Array(2).fill([63,240,0,0,0,0,240,63]).flat();
        for(let op=base;op<base+4;op++) run(op,literal(x),x,x);
    }
})();
