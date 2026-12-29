// A native group can finish on its first greedy path. A later failure can
// require another alternative, a shorter run or an unmatched capture.
"use strict";
const expressions = [
    /^(?:ab|a)+z$/d, /^((?:ab|a)+)b$/d, /^(?:ab|c){2,4}(d)$/d,
    /^(?:a?)+b$/d, /^(?:aa|a)*(x)?$/d, /^(?:a(?:bc|b)+d)*(x)$/d,
    /^prefix:([ab])+c/d, /(?:ab|a)+b/dg, /(?:a|ab)*?b/dy,
    /((?:ab|a)+)\1/d, /([ab])(?:\1|b)+z/d, /(a(b)?)?(c)?b\2/d,
    /(?=a)(a(?=b|c))?b/d, /(?<=(a)?b)c/d, /(?<!(a)?b)c/d,
    /^(?!(a)?x)(a?)?b/d, /(?<v>a|ab)?\k<v>b/d, /^(?:a(b)?c)+b/d,
    /(aa|a)??a(b)/d, /(?:a(b){0})?b/d, /(a?){1}b/d, /((é|😀)b)?\1c/du,
    /([\q{}])?/dv, /^(?:([\q{a|}]))?b/dv, /([\q{}])??/dv,
    /^(?:([\q{b|}])){1}b/dv, /(?:([\q{a|}])?b)+/dv
];
const subjects = [
    "", "a", "b", "x", "ab", "bb", "abb", "abab", "aab", "ababc", "abcb",
    "aabz", "abba", "z", "cabd", "aaax", "abcbdx", "prefix:abc", "abcab",
    "aaab", "abc", "babc", "xxab", "aabb", "aé", "ébc", "😀b😀bc"
];
for (const re of expressions) {
    let result=7;
    for (let i=0;i<4;i++) for (const s of subjects) {
        re.lastIndex=i%3;
        const m=re.exec(s);
        const str=JSON.stringify([m,m?.indices,m?.index,m?.groups,re.lastIndex]);
        for (let j=0;j<str.length;j++) result=(Math.imul(result,31)+str.charCodeAt(j))|0;
    }
    print(re.source,result);
}
