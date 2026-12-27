// A condition can discard an operand's value. A logical expression used
// as a value must still return the exact operand that decided the result.
(function () {
    function choose(mask, values) {
        let trace = "", outcome = "";
        function probe(bit) {
            trace += bit;
            return values[(mask >> bit) & 1];
        }
        if (!((probe(0) || !probe(1)) && (probe(2) || probe(3)) ||
              probe(4) && !(probe(5) && probe(6)))) outcome += "A";
        else outcome += "B";
        outcome += probe(7) && (probe(1) || probe(3) || probe(0)) ? "C" :
                   !probe(5) || !((probe(2) ?? probe(0)) && probe(6)) ? "D" : "E";
        const actual = probe(4) && (probe(0) || probe(6) || probe(2));
        return trace + "/" + outcome + (actual === values[1] ? "+" : "-");
    }
    const values = [[0, 1], [null, {}], ["", "x"], [NaN, -2], [0n, 1n],
                    [undefined, Symbol("truthy")], [false, []]];
    for (let i = 0; i < 256; ++i) print(values.map(pair => choose(i, pair)).join(" "));

    function walk(stop) {
        let n = 0, text = "";
        const obj = { get next() {
            text += "n";
            if (n === stop) throw n;
            return ++n;
        }};
        try {
            outer: for (; (n < 9 && obj.next) || (n === 9 && ++n); text += "u") {
                do {
                    if (obj.next === 3 || n > 8) continue outer;
                    text += n;
                } while (obj.next < 7 && n !== 4 && n !== 5);
            }
            while (n < 16 && (obj.next || ++n)) text += "w";
        } catch (e) { text += "e" + e; }
        finally { text += "f" + n; }
        return text;
    }
    for (let i = -1; i <= 16; ++i) print(walk(i));

    function* suspended() {
        let n = 0;
        if ((yield "a") && (eval("++n") || (yield "b")) || !(yield "c")) n += 10;
        return n;
    }
    for (const a of [false, true]) for (const b of [false, true]) {
        const g = suspended();
        print(JSON.stringify([g.next(), g.next(a), g.next(b)]));
    }
    function check(x) {
        if (typeof x === "undefined" || typeof x === "string" && !x) return "empty";
        return !x || x === true ? "simple" : "full";
    }
    for (const pair of values) print(pair.map(check).join("/"));
})();
