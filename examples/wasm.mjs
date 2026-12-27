// The same binary can be linked as a module or instantiated from its bytes.
import { run } from "../benchmarks/wasm/recursion.wasm";
import source compiled from "../benchmarks/wasm/recursion.wasm";

const instance = new WebAssembly.Instance(compiled);
for (let seed = 0; seed < 5; ++seed) {
    const value = run(seed);
    if (value !== instance.exports.run(seed)) throw new Error("Different results");
    print("fib(" + (15 + seed) + ") =", value);
}
