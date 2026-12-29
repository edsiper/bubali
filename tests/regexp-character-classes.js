// Cross the ASCII boundary in both directions, with nested flags, ranges,
// string alternatives and Unicode set operations in the general matcher.
(function () {
    const chars = Array.from({length: 128}, (_, c) => String.fromCharCode(c)).join("") +
        "é\u00a0\u017f\u212A\u2028\u2029\ufeff\u{1f602}\ud800x\udc00";
    const classes = [
        ["[a-eg-z0-9_]"], ["[^A-Mx-y5-8]"], ["[\\w\\S]"], ["[\\D\\s\\x00]", "i"],
        ["[\\s\\d_]"], ["[^\\D\\s]"], ["[\\x00-\\x7f]"], ["[\\x7f-\\xff]"],
        ["[\\x40-\\x65]", "i"], ["[\\x7e-\\u017f]", "iu"], ["[\\u212a\\u017f]", "iu"],
        ["[k-ls-t]", "i"], ["[k-ls-t]", "iu"], ["[\\W_]", "iu"],
        ["(?i:[a-f0-9])"], ["(?-i:[a-f0-9])", "i"], ["(?i:[t-v])|[A-C]"],
        ["[[a-z]--[p-y]]", "iv"], ["[[a-z]&&[A-HP-q]]", "iv"],
        ["[\\q{ab|cd|xy|A}0-9]", "v"], ["[[\\p{ASCII}]--[\\s]]", "v"],
        ["[^\\p{Letter}\\d]", "u"], ["[\\p{Number}\\p{White_Space}]", "u"],
        ["[]"], ["[^]"], ["[\\x00-\\uffff]"]
    ];
    function fingerprint(re, input) {
        let h = 7;
        for (const m of input.matchAll(re))
            h = ((h * 31 + m.index) * 31 + m[0].length) | 0;
        return h;
    }
    for (const [s, flags = ""] of classes) {
        const one = new RegExp(s, "g" + flags);
        const many = new RegExp("(?:" + s + ")+", "g" + flags);
        const before = new RegExp("(?<=" + s + ")[^]", "g" + flags);
        let total = 0;
        for (let i = 0; i < 48; ++i) {
            const text = i & 1 ? chars : chars.slice(0, 128);
            total = (total + fingerprint(one, text) + fingerprint(many, text) + fingerprint(before, text)) | 0;
        }
        print(total);
    }
})();
