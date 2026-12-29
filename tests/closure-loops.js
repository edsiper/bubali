"use strict";

// The guard must follow the current closure even if its code never changes.
function scale(factor) {
    return function scaleBy(x) { return x * factor; };
}
function sequence(start) {
    let f = scale(start);
    function project(x) { return f(x) + 1; }
    function sum(values, n) {
        let total = 0;
        for (let i = 0; i < n; ++i) {
            const x = values[i];
            if (x !== null) total += project(x);
        }
        return total;
    }
    return {sum, replace(g) { f = g; }};
}
const pipeline = sequence(2);
const data = [1, 2, 3, 4];
function batch(values, n) { return pipeline.sum(values, n); }
for (let i = 0; i < 500; ++i) batch(data, data.length);
pipeline.replace(scale(-5));
print(batch(data, data.length));
pipeline.replace(null);
print(batch(data, 0), batch([null, null], 2));
try { batch(data, 1); } catch (e) { print(e.name); }

let reads = 0;
pipeline.replace(scale(3));
Object.defineProperty(data, 1, {get() {
    ++reads;
    pipeline.replace(scale(9));
    if (typeof gc === "function") gc();
    return 2;
}});
print(batch(data, data.length), reads);

// Each write to a captured cell is visible to the next trip.
function counter(step) {
    let count = 0;
    function advance(x) { count += step; return count + x; }
    function next(x) { return advance(x); }
    return function sum(n) {
        let value = 0;
        for (let i = 0; i < n; ++i) value += next(i);
        return value;
    };
}
const accumulate = counter(2);
function repeat(n) { return accumulate(n); }
for (let i = 0; i < 500; ++i) repeat(8);
print(repeat(0), repeat(4), repeat(4));

// A speculative load cannot expose an uninitialized binding on a skipped arm.
function beforeInit(n) {
    function read() { return later; }
    function value() { return read(); }
    function sum() {
        let total = 0;
        for (let i = 0; i < n; ++i) total += value();
        return total;
    }
    const result = sum();
    let later = 9;
    return result;
}
for (let i = 0; i < 500; ++i) beforeInit(0);
try { beforeInit(1); } catch (e) { print(e.name); }
print(beforeInit(0));
