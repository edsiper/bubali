(function () {
    "use strict";
    function tag(parts, ...values) {
        return [parts.join("|"), parts.raw.join("|"), values.join(",")].join("/");
    }
    function nested(a, b) {
        return tag`first\t${a}mid\x41${`last ${b}`}end`;
    }
    print(nested("😀", 7), tag`\xJ${3}\u{1234567}`);
    class Item {
        #π = 3;
        get() { return this.#π; }
    }
    print(new Item().get());
    for (const fn of [() => /a/i, x => /=x{2,3}/gu, () => /b/]) {
        print(Function.prototype.toString.call(fn), fn().source);
    }
    for (const code of ["class C { # name }", "'use strict';'\\111';",
                        "const \\u{61} = 1; \\u0061", "1/*\n*/+\u2028 4"]) {
        try {
            print(eval(code));
        } catch (error) {
            print(error.name);
        }
    }
})();
