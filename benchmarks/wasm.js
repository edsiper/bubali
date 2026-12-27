// The runner supplies the exact checked-in binary as a hex shell argument.
// Decode and instantiate it once, outside every timed operation.
const wasmWorkload = (function(args) {
    const name = args[1], hex = args[5];
    if (!hex || hex.length % 2) throw new Error("Expected a hex WebAssembly module");
    const bytes = new Uint8Array(hex.length / 2);
    for (let i = 0; i < bytes.length; ++i)
        bytes[i] = parseInt(hex.slice(2 * i, 2 * i + 2), 16);
    const mod = new WebAssembly.Module(bytes);
    const host = { update(a, b) { return (a + b * b) | 0; } };
    const fn = new WebAssembly.Instance(mod, {host}).exports.run;
    const inputs = [1, 2, 3, 4];

    // Independent scalar references also check that repeated calls reset
    // their local state. All arithmetic agrees modulo 2^32.
    function ramp(phase, step, n) {
        let value = 0, score = 0;
        for (let i = 0; i < n; ++i) {
            phase = (phase + step) % 1024;
            const error = phase - value;
            value += Math.floor(error / 8);
            score += error * error;
        }
        return score;
    }
    function check(seed) {
        if (name === "integer") return ramp(seed, 17, 32768) | 0;
        if (name === "simd") {
            return [7, 11, 17, 23].reduce((sum, step) => sum + ramp(seed, step, 8192), 0) | 0;
        }
        if (name === "oscillator") {
            let x = seed, v = 0, sum = 0;
            for (let i = 0; i < 32768; ++i) {
                v -= 0.013 * x + 0.0002 * v;
                x += 0.01 * v;
                sum += x * x;
            }
            return Math.trunc(sum * 1000);
        }
        if (name === "stencil") {
            const a = Array.from({length: 8192}, (_, i) => (i * 4 * seed) % 65536);
            let sum = 0;
            for (let pass = 0; pass < 4; ++pass) {
                for (let i = 1; i < a.length - 1; ++i) {
                    a[i] = Math.floor((a[i-1] + 2*a[i] + a[i+1]) / 4);
                    sum += a[i];
                }
            }
            return sum;
        }
        if (name === "recursion") {
            let x = 0, y = 1;
            for (let i = 0; i < seed + 15; ++i) [x, y] = [y, x + y];
            return x;
        }
        if (name === "interop") return seed + 512 * 513 * 1025 / 6;
        throw new Error("Unknown Wasm case");
    }
    for (const seed of inputs) {
        if (fn(seed) !== check(seed)) throw new Error(name + " failed at " + seed);
    }
    return { fn, inputs };
})(arguments);
