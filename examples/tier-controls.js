// Run with --allow-natives-syntax --trace-jit --jit-stats.
function scale(x) {
    return x * 3 + 1;
}
%PrepareFunctionForOptimization(scale);
print("baseline", scale(4));
%OptimizeFunctionOnNextCall(scale);
print("optimized", scale(5));
print("active optimized code", !!(%GetOptimizationStatus(scale) & 8));

let effects = [];
function record(x) {
    effects.push(x);
    if (x === 2) %DeoptimizeFunction(run);
    return x * 2;
}
function run(x) {
    const y = record(x);
    effects.push(y);
    return y + 1;
}
%PrepareFunctionForOptimization(run);
run(1);
%OptimizeFunctionOnNextCall(run);
print("resumed", run(2), effects.join(","));

function sum(n) {
    let result = 0;
    for (let i = 0; i < n; ++i) {
        if (i === 2) %OptimizeOsr();
        result += i;
    }
    return result;
}
%PrepareFunctionForOptimization(sum);
print("on-stack replacement", sum(10));
