// A replacement loop can start partway through a string. Both cursors and
// the last literal are observable, including when no case matched.
(function () {
    "use strict";
    function encode(input, start) {
        let result = "", piece, from = 0, i;
        for (i = start; i < input.length; ++i) {
            switch (input.charCodeAt(i)) {
                case 10: piece = "~"; break;
                case 35: piece = "Ω"; break;
                case 60: piece = "😀"; break;
                case 62: piece = ""; break;
                default: continue;
            }
            if (from !== i) result += input.substring(from, i);
            from = i + 1;
            result += piece;
        }
        return [result + input.substring(from, i), piece, from, i];
    }

    function simple(a, i, mark) {
        var out = "📤", literal;
        for (; i < a.length; i++) {
            switch (a.charCodeAt(i)) {
                case 47: case 92: literal = "%"; break;
                case 0: literal = "\0"; break;
                default: continue;
            }
            mark !== i && (out += a.slice(mark, i));
            mark = i + 1;
            out += literal;
        }
        return [out + a.slice(mark, i), mark, i, literal];
    }

    function show(a, b) {
        print(JSON.stringify(a), JSON.stringify(b));
    }

    for (let i = 0; i < 250; ++i) {
        encode("18a<#>\n", 3);
        simple("ABC\\/", 0, 0);
    }
    const inputs = [
        "", "0", "/\\", "x#\n<>", "a\0//\0b", "#>>#\n\n", ">>>",
        "x\ud800#☃/\\<y", "a>😀/b\nc#z", "#\ud800\ude00",
        ("prefix" + "Ω/☃><#java\n".repeat(25)).slice(6, -3)
    ];
    for (const s of inputs) {
        for (let i = 0; i <= Math.min(16, s.length + 1); ++i) {
            show(encode(s, i), simple(s, i, i >>> 1));
        }
    }
    for (const k of [-1, -0, 0.1, 1.25, 4, Infinity, NaN, "0", null, true, undefined]) {
        show(encode("a#\n#", k), simple("////", k, 2));
    }

    const events = [];
    for (const key of ["substring", "slice", "charCodeAt"]) {
        const descriptor = Object.getOwnPropertyDescriptor(String.prototype, key);
        let a, b;
        try {
            Object.defineProperty(String.prototype, key, {
                configurable: true,
                get() {
                    events.push(key);
                    return function (...args) {
                        events.push(args.join(","));
                        return key === "charCodeAt" ? 35 : "custom";
                    };
                }
            });
            a = encode("ab#cd", 0);
            b = simple("ab/cd", 0, 0);
        } finally {
            Object.defineProperty(String.prototype, key, descriptor);
        }
        show(a, b);
        print(events.join("|"));
        events.length = 0;
    }
    const box = {
        length: 4,
        charCodeAt(i) { events.push(i); return 35; },
        substring() { return "box"; }
    };
    show(encode(box, 0), events);
})();
