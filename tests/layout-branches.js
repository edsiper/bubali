"use strict";
// A non-integer first value widens the layout before the next property
// is created. Revisit the earlier edge after evicting its one-entry cache.
const rows = [{days:1.5,hours:2}, {days:1.5,minutes:1}, {days:1.5,hours:3}];
print(JSON.stringify(rows));

function make(v, field, count) {
    const result = {elapsed:v};
    result[field] = count;
    result.label = "r" + count;
    return result;
}
function read(r) { return [r.elapsed, r.hours, r.minutes, r.seconds, r.label].join("|"); }
const fields = ["hours", "seconds", "minutes", "seconds", "hours"];
const values = [0.25, -0, 4, 104249991374, "later", undefined, Infinity, 2.75];
const keep = [];
for (let i = 0; i < 600; i++) {
    const v = values[i%values.length], name = fields[i%fields.length];
    const row = make(v, name, i);
    if (!Object.is(v, row.elapsed) || row[name] !== i) throw Error("field mismatch");
    if (Object.keys(row).join() !== "elapsed," + name + ",label") throw Error("key order");
    if ((i % 31) === 0) keep.push(row);
    read(row);
}
for (const row of keep) print(read(row));
const parsed = JSON.parse('[{"elapsed":2.25,"hours":1},{"elapsed":1,"minutes":2},{"elapsed":-2.5,"hours":3}]');
print(JSON.stringify(parsed));
