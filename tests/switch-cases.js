// A switch keeps one discriminant and one lexical environment. Test both
// across consecutive literal labels, computed labels and fallthrough.
(function () {
    "use strict";
    let log = "";
    function label(x) { log += "L"; return x; }
    function choose(x) {
        switch (x) {
        case 0: return 1;
        case 1: return 2;
        case 2.5: return 3;
        case 1: return 4;
        case "": return 5;
        case "a": return 6;
        case "ab": return 7;
        case "a\0b": return 8;
        case "abcd": return 9;
        case "漢字": return 10;
        case "\ud800": return 11;
        case "a😀": return 12;
        case "abcdefgh": return 13;
        case "123456789": return 14;
        case "123456789abcdefg": return 15;
        case "a": return 16;
        case "123456789abcdefgh": return 17;
        default: return 18;
        case label("hit"): return 19;
        case "x": return 20;
        case "hit": return 21;
        case NaN: return 22;
        case Infinity: return 23;
        case -0: return 24;
        }
    }
    let sum = 0;
    for (let i = 0; i < 500; i++) sum += choose(i % 2 ? "abcd" : 1);
    const obj = { valueOf() { throw "conversion"; }, toString() { throw "conversion"; } };
    const cases = [0, -0, 1, 2.5, -1, "", "a", "ab", "a\0b", "a\0c", "abcd",
        "漢字", "\ud800", "a😀", "abcdefgh", "123456789", "123456789abcdefg",
        "123456789abcdefh", "123456789abcdefgh", "hit", "x", NaN, Infinity,
        -Infinity, Symbol(), 1n, obj, new String("abcd"), null, undefined, false];
    print(sum, cases.map(choose).join(","), log);

    function scope(x) {
        let f;
        try {
            switch (x) {
            case 1:
                let local = x + 3;
                f = () => local;
            case 2:
                local += 7;
                var a = x + 1, b = a * 2, c = b + a;
                if (c === 6) local += c;
                else local--;
            case 3:
                return f ? f() : local;
            case label(4):
                return { [label("p")]: x, ...{ b: 2 }, get c() { return x; } }.c;
            case { get y() { log += "G"; throw "error"; } }.y:
                return 0;
            }
        } catch (e) {
            return e instanceof ReferenceError ? "tdz" : e;
        } finally {
            log += "F";
        }
    }
    for (let i = 0; i < 200; i++) sum += scope(1);
    log = "";
    print(sum, [1, 2, 3, 4, 5].map(scope).join(","), log);

    function* select(x) {
        switch (x) {
        case 1: return "first";
        case yield 2: return "resume";
        case 3: return "third";
        case 4: return "last";
        }
    }
    for (const x of [2, 3, 4]) {
        const gen = select(x);
        print(gen.next().value, gen.next(2).value);
    }
})();
