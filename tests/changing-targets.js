// Keep distinct functions live and alternate them at one call site.
(function () {
    "use strict";
    const collect = typeof gc === "function" ? gc : () => {};
    function check(actual, expected) {
        if (!Object.is(actual, expected)) throw Error(String(actual));
    }
    function call(f, x) {
        // Keep an ordinary return point in the caller.
        const result = f(x);
        return result;
    }

    const list = [];
    for (let i = 0; i < 24; ++i) {
        list.push([
            Function("x", "return x + " + i),
            Function("x", "return (x * " + i + " ^ 13) >>> 1"),
            Function("x", "return x < " + i + " ? " + i + " : x"),
            Function("x", "return x && x.value"),
            Function("x", "return x && missing; let missing"),
            Function("x", "return Math.abs(" + i + " - x)"),
            Function("x", "return String(x).length"),
            Function("x", "let s = String(x); return x ? s.length : s"),
            eval("x => i + x")
        ]);
    }

    for (let k = 0; k < 64; ++k) {
        for (let i = 0; i < list.length; ++i) {
            const a = list[i];
            check(call(a[0], k), k + i);
            check(call(a[1], k), (k * i ^ 13) >>> 1);
            check(call(a[2], k), Math.max(i, k));
            check(call(a[3], -0), -0);
            check(call(a[3], {value: i}), i);
            check(call(a[4], null), null);
            check(call(a[5], k), Math.abs(i - k));
            check(call(a[6], k + 1250), 4);
            check(call(a[7], -k - 10), 3);
            check(call(a[8], k), k + i);
        }
    }

    let count = 0;
    for (let i = 0; i < list.length; i += 5) {
        const a = list[i];
        const special = {
            valueOf() {
                ++count;
                collect();
                check(call(a[0], -i), 0);
                return i;
            },
            get value() {
                ++count;
                collect();
                throw special;
            }
        };
        check(call(a[0], special), 2 * i);
        check(call(a[0], "s"), "s" + i);
        check(call(a[1], special), (i * i ^ 13) >>> 1);
        check(call(a[2], special), special);
        check(call(a[2], NaN), NaN);
        try { call(a[3], new Proxy(special, {})); throw 0; } catch (e) { check(e, special); }
        try { call(a[4], 1); throw 0; } catch (e) { check(e instanceof ReferenceError, true); }
        try { call(a[0], 1n); throw 0; } catch (e) { check(e instanceof TypeError, true); }

        const abs = Object.getOwnPropertyDescriptor(Math, "abs");
        Object.defineProperty(Math, "abs", {
            configurable: true,
            get() { ++count; collect(); return x => x + 3; }
        });
        check(call(a[5], -1), i + 4);
        Object.defineProperty(Math, "abs", abs);
        check(call(a[5], -1), i + 1);
        const convert = String;
        String = x => ({length: x + 1});
        check(call(a[6], 5), 6);
        String = convert;
        check(call(a[6], "a🍏"), 3);
        const saved = call(a[7], NaN);
        collect();
        check(saved, "NaN");
    }

    // Replaying a visible write would apply the update twice.
    let cell = 1;
    const update = eval("x => { cell += x; return cell }");
    for (let i = 0; i < 300; ++i) check(call(update, 1), i + 2);
    print(list.length, count, cell);
}());
