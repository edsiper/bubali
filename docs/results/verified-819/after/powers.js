// Exercise Math.pow and ** through a warmed call, then change the last load.
function power(row, x, y) {
    row.calls++;
    row.value = Math.pow(x, y);
    row.other = x ** y;
    return row.marker;
}
function wrapper(row, x, y) {
    return power(row, x, y);
}
function show(x) {
    return Object.is(x, -0) ? "-0" : String(x);
}

const row = { calls: 0, value: 0, other: 0, marker: 1 };
for (let i = 0; i < 500; ++i) wrapper(row, -2, 3);
let reads = 0;
Object.defineProperty(row, "marker", {
    get() {
        ++reads;
        return row.calls;
    }
});

const bases = [-0, 0, -Infinity, Infinity, -1, 1, -2, 2, NaN];
const exponents = [-Infinity, -9007199254740992, -9007199254740991,
    -1075, -1074, -1025, -33, -3, -2, -1, -0.5, -0, 0, 0.5, 1, 2, 3, 31, 32,
    33, 1023, 1024, 1025, 9007199254740991, 9007199254740992, Infinity, NaN];
for (const x of bases) {
    for (const y of exponents) {
        const marker = wrapper(row, x, y);
        if (marker !== row.calls || marker !== reads + 500 ||
            !Object.is(row.value, row.other)) throw Error("power or resume");
        print([x, y, row.value, row.other].map(show).join(" "));
    }
}
print(row.calls, reads);
