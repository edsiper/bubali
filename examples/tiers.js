// The loop becomes hot, then add sees a string in place of a number.
let calls = 0;
function add(x, y) {
    calls++;
    return x + y;
}

let total = 0;
for (let i = 1; i <= 1000; i++) total = add(total, i);
console.log(add("sum = ", total));
console.log("calls =", calls);
