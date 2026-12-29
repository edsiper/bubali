// An expression may read the same view more than once. Different
// references can still share storage, including across loop iterations.
(function () {
    function scale(src, dst, n) {
        let sum = 0;
        for (let i = 0; i < n; ++i) {
            const j = i & 3;
            dst[j] = (src[j] + src[(j + 1) & 3]) * 2;
            sum += dst[j];
        }
        return sum;
    }
    const input = new Uint16Array([1, 2, 3, 4, 5]);
    const output = new Uint16Array(4);
    print(scale(input, output, 600), output.join());
    print(scale(input.subarray(0, 4), input.subarray(1), 12), input.join());
    print(scale(input, input, 8), input.join());
    const log = [];
    const proxy = new Proxy([0, 0, 0, 0], {
        set(target, key, value) {
            log.push("set", key, value);
            if (key === "2") throw "stop";
            target[key] = value;
            return true;
        }
    });
    try { scale(input, proxy, 4); } catch (e) { print(e, log.join()); }
})();

(function () {
    function make(state) {
        return function (keys, n) {
            let sum = 0;
            for (let i = 0; i < n; ++i) {
                const j = keys[i & 3];
                const t = state.a[j] + state.bias;
                state.out[j] = t * t;
                sum += state.out[j];
            }
            return sum;
        };
    }
    const state = {a: [2, 3, 4, 5], bias: 1, out: [0, 0, 0, 0]};
    const calc = make(state);
    const keys = new Float64Array([-0, 1, 2, 3]);
    print(calc(keys, 700), state.out.join());
    print(make({a: state.a, bias: -1, out: []})(keys, 4));
    let conversions = 0;
    state.a[1] = {
        valueOf() {
            ++conversions;
            state.bias = 3;
            return 4;
        }
    };
    print(calc(keys, 8), conversions, state.out.join());
    keys[1] = 1.5;
    keys[2] = NaN;
    keys[3] = -1;
    Object.defineProperty(state.a, "1.5", {get() { ++conversions; return 6; }});
    print(calc(keys, 4), state.out[1.5], state.out.NaN, conversions);
})();

(function () {
    // Keep both loop-carried locals and reflected parameters visible.
    function step(a, i, n) {
        let previous = 0;
        for (let j = 0; j < n; ++j) {
            previous = i;
            i = (i + a[j & 3]) & 255;
        }
        return [i, previous, arguments[1]].join();
    }
    const v = new Uint8Array([6, 7, 8, 9]);
    print(step(v, 1, 500));
    const a = [6, 7, 8, 9];
    Object.defineProperty(a, 2, {get() { a[3] = 99; return 10; }});
    print(step(a, 4, 8));
})();
