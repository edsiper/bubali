const moduleBytes = readbuffer("src/wasm/testdata/loop-conditions.wasm");
const memory = new WebAssembly.Memory({initial: 1, maximum: 2});
const {bounded, beyond, unrelated, wide, shared} =
    new WebAssembly.Instance(new WebAssembly.Module(moduleBytes), {env: {memory}}).exports;

for (let i = 0; i < 90; ++i) {
    bounded(65504 + (i % 24));
    if (shared(i) !== Math.max(i-1, 0)) throw new Error("comparison value");
    if (wide(2147483647n - BigInt(i)) !== 2147483648n) throw new Error("wide comparison");
}
for (const v of [2147483648n, 4294967296n, -2n, 0x7fffffffffffffffn]) print(String(wide(v)));
for (const f of [bounded, beyond, unrelated]) {
    for (const p of [65527, 65530, 65531, 65532, 65535, 65536, -1, 0x80000000]) {
        const tail = new Uint8Array(memory.buffer, 65526, 10);
        tail.fill(0);
        try { print(p, f(p), tail.join()); }
        catch (e) { print(p, e.name, tail.join()); }
    }
}
memory.grow(1);
print(bounded(65535), beyond(65530), unrelated(65530));
print(new Uint8Array(memory.buffer, 65526, 10).join());
