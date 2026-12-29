const runs = [
    [/^((?:.|\n(?!x))+?)\n(x)/d, "p".repeat(200) + "\nword\nx"],
    [/^((?:.|\n(?!x)){2,5}?)\nx/d, "12345\nx"],
    [/^((?:.|\n(?!x)){2,5}?)\nx/d, "123456\nx"],
    [/((?:a|aX)+?)bc/d, "aaaaXbc"],
    [/((?:a|b(c))+?)d/d, "abcaad"],
    [/((?:.|x+)*?)!/du, "abcdé🌻xx!"],
    [/(a+?)ba\1/d, "aaabaaaa"],
    [/(?<=((?:a|bc)+?)x)y/d, "abcbaxy"],
    [/(?:a|[\q{aa|}])*?b/dv, "aaab"],
    [/(ab)|(a(?=cd))/gd, "aa" + "z".repeat(32) + "acd"],
    [/(ab)|(a(?=cd))/yd, "aa" + "z".repeat(32) + "acd"],
    [/\r\n|\r/gd, "a".repeat(100) + "\r\ntext\r"],
    [/x|$/gd, "a".repeat(100)],
    [/^(?:a|a?b)+$/d, "babaab"],
    [/^(?:a|ab?)c$/d, "abc"],
    [/^(?:a|(a)?b)c$/d, "abc"],
    [/^(?:a|a(b)?)c$/d, "abc"],
    [/^(?:b|a{0,0}b)$/d, "ab"],
    [/^(?:b|a{0,2}b)$/d, "aab"],
    [/^(?:a|(?i:a)b?)$/d, "A"],
    [/^(?:(?-i:s)|b?s)$/di, "S"],
    [/(?<=^(?:a|b?a))c/d, "bac"],
    [/(?<=^(?:a|ab?))c/d, "abc"],
    [/^(?:(?-i:k)|b?k)$/diu, "K"],
    [/[a-z]+/dgi, "KaſB\x60@z"],
    [/[a-z]+/dgiu, "KaſB$\u0000z"],
    [/[ſ-ſK]+/div, "SkſK"],
    [/[^A-Z]+[A-Z]/dg, "a@\x60[Z"],
    [/^(?:x|a?[\q{y|x}])$/dv, "y"],
];
for (const [re, text] of runs) {
    for (const start of [0, 1, text.length]) {
        let answer;
        for (let i = 0; i < 40; ++i) {
            re.lastIndex = start;
            const match = re.exec(text);
            const record = JSON.stringify([match, match && match.indices, re.lastIndex]);
            if (i !== 0 && record !== answer) throw new Error(String(re));
            answer = record;
        }
        print(answer);
    }
}

// An empty b? would repeat the same continuation for each z.
for (const [re, text] of [
    [/a|((?:[^c]|b?z)+?)$/du, "z".repeat(24) + "ca"],
    [/(?<!a)((?:.|b?z)*?)(?=c)/dgi, "Z".repeat(24) + "\nc"],
]) {
    const match = re.exec(text);
    print(JSON.stringify([match, match.indices, re.lastIndex]));
}
