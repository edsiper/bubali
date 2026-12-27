// Check the first-character test, choice order and backtracking with
// repeated alternatives, sticky indices, lookarounds and empty matches.
(function () {
    const letters = "abcdefghijklmnopqrstuv".split("");
    const many = letters.map(c => c + "\\d").join("|");
    const sub = letters.map(c => c + "+[xz]?").join("|");
    const patterns = [
        new RegExp("^(" + many + ")([x-z]?)$", "id"),
        new RegExp("^(?:(q+)(" + sub + ")|q+([z]+))\\1$", "d"),
        new RegExp("^q+(" + sub + "|q*)q\\1$", "id"),
        new RegExp("(?<=q)(?:" + sub + ")x", "dy"),
        new RegExp("(?=(?:" + many + "|q))(.+)", "dgy"),
        /^(?:foo|bar)+$/id, /(?<=x)(?:foo|bar)+/dy, /^(?:foo|bar)*$/d,
        /^(?:(a*)*b|c+)+/di, /^(?:(?:ab){0}|[^a]*x)y$/d,
        /^(?!zz)(?:x\w|y.)+$/di, /^(?:a|)(?:(b)|c)+/d,
        /^(?:(?=(a))\1|b)+$/d, /^(?:(?:k|É|s)+|😀X)$/diu,
        /^(?:k|É|s)+$/di, /(?:(?:foo|bar)|.)+/duy, /(?:x|😀)+/duy,
        /^(?:(?i:ß|é|k|s)|[0-9])+$/du, /^(?:[\q{ax|bx|cx}]|z)+$/dv,
        /(?:z?)*()/dy, /^(?:\1(a)|b)*$/d, /^(?=a)|^$/d, /^abc|b+/d,
        /^(?:xyz|abc)+$/md, /^(?:x|a(?:(?:bc)?)*z)+$/d,
    ];
    const subjects = ["", "a", "aa", "abc", "q", "ax", "qvq", "v6Y", "X9z", "B1Z", "b", "bb",
        "qvvxzqq", "qaaaqq", "qqqvxx", "qzz", "qax", "qxxx", "qqqqq", "Q8T", "xfoo", "fooBar",
        "z🙂", "z", "y", "\nabc", "q\nxyz\n", "yÉ", "K", "ſ", "K", "é", "😀", "😀X", "x😀",
        "\ud83d", "\ude00", "x😀x", "\0ab", "ba", "xfoot", "BARbar", "xyyyy", "xxx", "qQ9x"];
    for (const [k,r] of patterns.entries()) {
        for (let turn=0; turn<4; turn++) {
            for (let i=0; i<subjects.length; ++i) {
                r.lastIndex = turn;
                const hit = r.exec(subjects[i]);
                print(k, turn, i, hit?.index, hit?.indices.join("/"), hit?.[0].length,
                    r.lastIndex, RegExp.lastMatch.length, RegExp.$1.length);
            }
        }
    }
})();
