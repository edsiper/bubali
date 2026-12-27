// This file runs unchanged in each shell, after the selected workload.
// One operation is one whole function call. Both project suites use the
// same batching, calibration, timer and checksum rules.
"use strict";
(function (args) {
    const [suite, name] = args;
    const warmMs = +args[2], sampleMs = +args[3], samples = +args[4];
    let fn, inputs, finish, fixed, minWarm = 64;
    if (suite === "zig") {
        fn = chosenCase;
        inputs = [0, 1];
    } else if (suite === "rust") {
        fn = workloads[name];
        inputs = [1, 2, 3, 4, 5, 6, 7, 8];
    } else if (suite === "wasm") {
        ({fn, inputs} = wasmWorkload);
        minWarm = 16;
    } else if (suite === "libraries") {
        ({fn, inputs, finish} = libraryWorkload);
        minWarm = 4;
        fixed = suite === "libraries" ? [4, 3] : name === "richards" ? [64, 32] : name === "raytrace" ? [8, 6] : [48, 26];
    } else if (suite === "octane") {
        BenchmarkSuite.ResetRNG();
        const test = BenchmarkSuite.suites[0].benchmarks[0];
        test.Setup();
        minWarm = 4;
        fixed = suite === "libraries" ? [4, 3] : name === "richards" ? [64, 32] : name === "raytrace" ? [8, 6] : [48, 26];
        // Use equal numbers of updates for the stateful programs. One
        // initial check call is included in the totals before warmup.
        if (name === "navier-stokes") fixed = [14, 8];
        if (name === "splay") fixed = [31, 32];
        inputs = [0];
        fn = () => { test.run(); return name === "raytrace" ? checkNumber : 1; };
        finish = () => {
            let signature = test.name;
            if (name === "navier-stokes") {
                const density = solver.getDens();
                let sum = 0;
                for (let i = 0; i < density.length; i++) sum += density[i];
                signature += ":" + nsFrameCounter + ":" + Math.round(sum * 1000);
            } else if (name === "splay") {
                const keys = splayTree.exportKeys();
                let sum = 0;
                for (let i = 0; i < keys.length; i++) sum += keys[i];
                signature += ":" + keys.length + ":" + Math.round(sum * 1000);
            }
            test.TearDown(); // Runs the upstream consistency checks.
            return signature;
        };
    } else {
        throw new Error("Unknown benchmark suite");
    }

    const expected = inputs.map(x => fn(x));
    if (!expected.every(Number.isSafeInteger)) throw new Error("Non-integer result");
    const checksum = expected.reduce((a, b) => (a + (b | 0)) | 0, 0);
    function batch(rounds) {
        let total = 0;
        const start = performance.now();
        for (let r = 0; r < rounds; r++) {
            for (let i = 0; i < inputs.length; ++i) {
                total = (total + (fn(inputs[i]) | 0)) | 0;
            }
        }
        const ms = performance.now() - start;
        if (total !== Math.imul(rounds, checksum)) throw new Error("Wrong batch result");
        return { ms, calls: rounds * inputs.length };
    }

    let warmCalls = 0, warmed = 0, rounds = fixed ? fixed[0] : 1;
    function adjust(ms) {
        const ratio = Math.max(0.125, Math.min(8, sampleMs / Math.max(ms, 0.001)));
        rounds = Math.min(1e7, Math.max(1, Math.round(rounds * ratio)));
    }
    do {
        const point = batch(rounds);
        warmCalls += point.calls;
        warmed += point.ms;
        if (fixed) break;
        adjust(point.ms);
    } while (warmCalls < minWarm || warmed < warmMs);

    if (fixed) rounds = fixed[1];
    const times = [];
    for (let i = 0; i < samples; ++i) {
        const point = batch(rounds);
        times.push(point);
        if (!fixed) adjust(point.ms);
    }
    const signature = finish ? finish() : expected.join(":");
    print(JSON.stringify({signature, warmed, warmCalls, times}));
})(arguments);
