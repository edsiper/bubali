function read(item, i) {
    item.visits++;
    const values = item.values;
    return values[i + 1] + values[i] + values[i + 1] + item.data.value;
}

function twice(item, i) {
    return read(item, i) + read(item, i);
}

function run(item, n) {
    let total = 0;
    for (let i = 0; i < n; i++) total += twice(item, i & 1);
    return total;
}

const item = { visits: 0, values: [1, 2, 3], data: { value: 2 } };
print(run(item, 500), item.visits);
let firstVisit = 0;
let hits = 0;
Object.defineProperty(item.data, "value", {
    get() {
        gc();
        ++hits;
        if (hits === 2) throw new Error("second read");
        firstVisit = item.visits;
        return firstVisit;
    }
});
try {
    print(run(item, 1));
} catch (error) {
    print(error.message, firstVisit, item.visits, hits);
}
