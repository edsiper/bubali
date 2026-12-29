// Equal keys can start in different allocation sizes. Alternate the
// receivers at a single load and store site as they outgrow those slots.
"use strict";
(function () {
    function Pair(a, b) { this.a = a; this.b = b; }
    function grow(o, value) {
        o.c = value;
        o.d = o.a + o.b;
        return o.c;
    }
    function read(o) {
        return o.a + o.b + o.c.i + o.d;
    }
    function collect(minor) {
        if (typeof gc !== "function") return;
        if (minor) gc({type: "minor"});
        else gc();
    }
    const records = [];
    for (let i = 0; i < 1024; ++i) {
        const a = i, b = i + 1;
        switch (i % 8) {
            case 0: records.push({a, b}); break;
            case 1: records.push(new Pair(a, b)); break;
            case 2: records.push(JSON.parse('{"a":' + a + ',"b":' + b + '}')); break;
            case 3: records.push({a, b, c: null}); break;
            case 4: records.push({a, b, c: null, d: 0}); break;
            case 5: records.push({...{a, b}}); break;
            case 6: records.push(Object.assign({}, {a, b})); break;
            case 7: records.push({a, b, c: null, d: 0, e: -1}); break;
        }
    }
    collect(false);
    let hash = 0, gets = 0;
    for (let round = 0; round < 3; ++round) {
        for (let j = 0; j < records.length; ++j) {
            const value = {i: j + round, owner: records[j]};
            if (grow(records[j], value) !== value) throw Error("write");
        }
        collect(true);
        for (let j = 0; j < records.length; ++j) {
            const o = records[j];
            if (o.c.owner !== o || read(o) !== 5 * j + round + 2) throw Error("load");
            hash = Math.imul(hash, 31) + read(o) | 0;
        }
    }
    for (let j = 0; j < 80; ++j) {
        const o = records[j];
        const old = o.c;
        delete o.c;
        Object.defineProperty(o, "c", {get() { ++gets; return old; }, enumerable: true});
        for (let k = 0; k < 130; ++k) o["key" + k] = k === 129 ? old : k;
        Object.freeze(o);
    }
    collect(false);
    for (const o of records.slice(0, 80)) {
        if (o.c !== o.key129 || o.c.owner !== o || o.key128 !== 128) throw Error("growth");
        hash = Math.imul(hash, 31) + read(o) | 0;
    }
    print(hash, gets, Object.keys(records[0]).length);
})();
