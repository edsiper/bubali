const bytes = readbuffer("src/wasm/testdata/memo.wasm");
const {stride, wide, depth, change} = new WebAssembly.Instance(new WebAssembly.Module(bytes)).exports;
for (let i = 0; i < 80; ++i) {
    const n = i % 15;
    print(stride(16 * n + (i & 15)), wide(n).toString(), change(n));
}
print(stride(-2147483648), wide(-1).toString(), wide(-2147483648).toString());
for (const i of [100, 63, 64, 65, 0, 100]) print(depth(i));
