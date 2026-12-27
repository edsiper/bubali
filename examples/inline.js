function score(x) {
    return x * x + 2 * x - 1;
}

function accumulate(f, n) {
    let sum = 0;
    for (let i = 1; i <= n; i++) sum += f(i);
    return sum;
}

console.log(accumulate(score, 100000));
let calls = 0;
console.log(accumulate(x => { calls++; return x; }, 10), calls);
