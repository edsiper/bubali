// Compare callback order, stable duplicates, and the snapshots seen by
// callbacks even when a merge changes direction or ends on a long run.
"use strict";
let state = 73;
function next() {
    state = (Math.imul(state, 1103515245) + 12345) >>> 0;
    return state >>> 12;
}
function check(length, type, copy, mode) {
    const values = Array.from({length}, (_, i) => {
        if (mode === 0) return next() % 729;
        if (mode === 1) return length - i + 4 * (i % 57);
        if (mode === 2) return next() % 9;
        if (mode === 3) return i % 103;
        return i;
    });
    const a = type ? type.from(values) : values;
    let hash = 1703, count = 0;
    function compare(x, y) {
        count++;
        hash = Math.imul(hash, 1693) ^ (x * 63 + y);
        if (mode === 4) return count % 9 === 0 ? -1 : NaN;
        return mode === 0 ? x % 31 - y % 31 : x - y;
    }
    const result = copy ? a.toSorted(compare) : a.sort(compare);
    let digest = 0;
    for (const v of result) digest = Math.imul(digest, 107) + v | 0;
    print(length, type && type.name, mode, count, hash, digest);
}
for (const n of [0, 2, 7, 16, 17, 33, 61, 64, 65, 104, 130, 186, 239, 275, 344, 433, 612, 1027]) {
    for (let kind = 0; kind < 5; ++kind) check(n, null, !!(kind & 1), kind);
    check(n, Float64Array, !!(n & 1), 0);
}
for (const method of ["sort", "toSorted"]) {
    for (const array of [[4, 1, 3, 2], [4, , 1, undefined, 3, 2], new Uint8Array([4, 1, 3, 2])]) {
        let log = [];
        const result = array[method]((a, b) => {
            log.push([a, b].join(">"));
            array[1] = 0;
            return a - b;
        });
        print(method, array.join(), result.join(), log.join(), 5 in result);
    }
    const events = [];
    const array = [17, 19, 5, 80, 33].map(n => ({ toString() {
        events.push(n);
        if (events.length === 7) throw new Error("stop");
        return String(n);
    }, n }));
    try { array[method](); } catch (e) { print(e.message, events.join(), array.map(x => x.n).join()); }
}
const mixed = Array.from({length:1199}, (_, i) => ({key: (i % 9 ? next() % 6 : 0), id:i}));
const answer = mixed.toSorted((x, y) => x.key - y.key);
for (let i = 1; i < answer.length; i++) {
    const x = answer[i - 1], y = answer[i];
    if (x.key > y.key || x.key === y.key && x.id >= y.id) throw Error("unstable");
}
print(answer[5].id,answer[199].id,answer[1007].id);
