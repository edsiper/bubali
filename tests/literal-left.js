// Left-hand literals can precede reads, including getters and joins.
(function () {
    "use strict";
    const collect = typeof gc === "function" ? gc : () => {};
    let reads = 0, conversions = 0, hash = 0;
    const obj = {valueOf() { ++conversions; return 1; }};
    const values = [null, undefined, true, false, "", "alpha", "0123456789abcdef",
                    "\udabc", NaN, -0, 0, 1, 1.5, 1n, Symbol("key"), {}, obj];
    function check(x, y) {
        if (x !== y) throw Error(String(x) + " != " + String(y));
        hash = (Math.imul(hash, 29) + Number(x)) | 0;
    }
    function compare(o, useChild) {
        return [
            null == o.child.x, null != o.x, null !== o.x,
            false === o.x, "alpha" === o.child.x, "0123456789abcdef" !== o.x,
            "\udabc" === o.x, 1 == o.x, 0 === o.x,
            "alpha" === (useChild ? o.child.x : o.y),
            (useChild ? null : "alpha") === o.x
        ];
    }
    for (let i = 0; i < 510; ++i) {
        const v = values[i % values.length], useChild = (i & 1) === 1;
        const o = {
            y: "alpha",
            get child() { ++reads; return this; },
            get x() {
                if (++reads % 317 === 0) collect();
                return v;
            }
        };
        const actual = compare(o, useChild);
        const expected = [
            v == null, v != null, v !== null, v === false, v === "alpha",
            v !== "0123456789abcdef", v === "\udabc", v == 1, v === 0,
            !useChild || v === "alpha", v === (useChild ? null : "alpha")
        ];
        for (let j = 0; j < expected.length; ++j) check(actual[j], expected[j]);
    }
    const trap = {get child() { ++reads; throw this; }};
    try { compare(trap, true); throw 0; } catch (err) { check(err === trap, true); }
    check(reads, 510 * 13 + 1);
    check(conversions, 60);
    print(hash, reads, conversions);
}());
