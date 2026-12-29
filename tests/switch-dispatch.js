// Exercise both the direct call and an inline copy with live values across
// the switch. A miss must reach the next label with its effects still pending.
(function () {
    "use strict";
    let calls = 0;
    function changed() { ++calls; return -1; }
    function sparse(x) {
        let n = 0;
        switch (x) {
        case 7: n = 101;
        case 1: return n + 1;
        case 0: return 17;
        case 1: return 201;
        case 3: return 3;
        case 6: return 6;
        case 10: return 10;
        case 9: return 9;
        case 11: return 11;
        case 8: return 8;
        default: return 29;
        case changed(): return 31;
        case 2: return 2;
        }
    }
    function dense(x) {
        switch (x) {
        case 7: return 71;
        case 0: return 11;
        case 3: return 31;
        case 1: return 13;
        case 9: return 97;
        case 8: return 83;
        case 6: return 67;
        case 11: return 113;
        case 5: return 53;
        case 2: return 23;
        case 4: return 43;
        case 10: return 101;
        default: return -7;
        }
    }
    function word(x) {
        switch (x) {
        case "alpha": return 11;
        case "beta": return 17;
        case "gamma": return 5;
        case "delta": return 13;
        case "": return 23;
        case "漢字": return 41;
        case "n\0l": return 37;
        case "\ud800": return 47;
        case "😀": return 59;
        case "abcd11MMMM11wxyz": return 67;
        case "abcd22MMMM22wxyz": return 71;
        case "alpha": return -101;
        case 0: return 79;
        case 3.5: return 83;
        case 7: return 89;
        case "iota": return 97;
        case "kappa": return 103;
        case "lambda": return 107;
        case "tau": return 113;
        case "sigma": return 131;
        case "rho": return 139;
        case "omega": return 151;
        default: return -3;
        }
    }
    function total(keys, obj) {
        let n = 43;
        for (let i = 0; i < keys.length; ++i) {
            const v = keys[i], before = obj.value + i;
            n = (n + dense(v)) * 3 + word(v) + before + obj.value | 0;
        }
        return n;
    }
    const bad = { valueOf() { throw "coercion"; }, toString() { throw "string"; } };
    const numbers = [0, -0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, -1, 3.5,
        0.5, -0.5, NaN, Infinity, -Infinity, 2 ** 64, 1n, null, false, bad];
    const words = ["alpha", "beta", "gamma", "delta", "", "漢字", "n\0l", "\ud800",
        "😀", "abcd11MMMM11wxyz", "abcd22MMMM22wxyz", "abcd33MMMM33wxyz",
        "iota", "kappa", "lambda", "tau", "sigma", "rho", "omega", new String("alpha"),
        undefined, Symbol("beta"), ["ga", "mma"].join(""), "zomega".slice(1)];
    const all = numbers.concat(words);
    const obj = { value: 3 };
    let sum = 0;
    for (let i = 0; i < 350; ++i) {
        sum += total(all, obj) + sparse(i % 14);
        if (i === 300) obj.extra = true;
    }
    print(sum, calls, total(all.slice().reverse(), obj));
    print(numbers.map(sparse).join(), calls);
    print(all.map(dense).join());
    print(all.map(word).join());
})();
