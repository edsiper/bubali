const wasm = name => new WebAssembly.Instance(new WebAssembly.Module(
    readbuffer("src/wasm/testdata/" + name + ".wasm"))).exports;
const {ints, fp} = wasm("registers");
const {branch, mix, down, impure, calls} = wasm("recursive");
for (const n of [1, 4, 31, 47, 63, 64, 65, 78, 512]) {
    print(ints(n, 11n, -8n, 99023n, 5000000000n, -400n, -3000n, -1234567890n).join(","));
    print(fp(n, -0, 0.25, 2, 64, -2, -1, 2.625).map(x => Object.is(x,-0) ? "-0" : x).join(","));
    print([branch(n%15), mix(n, -777777777777777n, 8000000000111n), down(n), impure(n), calls.value].join(","));
}

const {visit, widths, memory} = wasm("memory-loop");
let view = new Uint8Array(memory.buffer);
function attempt(p,n) {
    try { print(visit(p,n)); }
    catch (err) { print(err.name, view.slice(65528,65536).join(" ")); }
}
for (let i=0;i<100;i++) visit(i,12);
print(view.slice(88,111).join(" "));
for (let p of [65528,65531,65532,65535,65536,-1,-2,-16,0x80000000]) attempt(p,10);
for (let v of [-1n,0x7fffffffffffffffn,-0x8000000000000000n,0x1020304081feffacn])
    print(widths(137,101,v).join());
memory.grow(1);
view = new Uint8Array(memory.buffer);
attempt(65528,10);
print(view.slice(65528,65538).join(" "));
