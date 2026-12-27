const patterns = [
    "", ".", "^", "$", "^a$", "a+", "a*b", "a?b+", "a.*a", "[a-z]+", "[^a-z]{0,3}",
    "a+(a|b)", "(a+)(a+)(a)", "(a|ab)(a|b)", "((a*)b)|((b+)(a+))", "(aaa|a|aa)(b|a*)",
    "a{2,7}aa", ".{1,4}$", "([a-z]+)=([0-9]+)", "(?:a|b)\\b", "\\B\\w+\\b", "\\bcat\\b",
    "(\\w+) (\\1)", "((?:ab|[a-z]+))+", "[A-Fa-f\\d]{2,4}", "(.*)([ab].*|a)", "aa?|b.*",
    "(a*)|b", "[\\s\\S]+\\n", "(a*)\\B([a-z]{0,2})", "\\b", "\\B", "(|a)aa", "(A|a)\\d+",
    "[a-z]*[a-b]*a$", "(foo)|(bar)|(abc)", "(.+)(.*)$", "(a{0,3})a", "(?<p>\\d+)|(?<q>[a-z]+)",
    "a*$", "(?:^|\\s+)(\\w+)", "(a|ba)b*c", "(?:x|y|z)$", "a{0}a","a{1,1}a", "(?:a+)(?:a|b)",
    "\\d+\\.\\d+","\\S+","[\\x00-\\x7f]+","\\u0061", "(?:ba|b)a+?", "(?:a+)?", "a(?=b)"
];
const cases=["", "\n", "aa", "AaA", "a a a!", "aab", "aaba","aaaaaaaaaX","_a!", "11.22","abc=22 foo=5",
             "foo \n bar", "AAAB", "\r\n", " !cat#abc", "ababa", "a\0b", "1_2\t1","FOO", "abcd", "aabc\n","\tbacXYYz\n"];
let n=3813;
const chars="abac\0Aa0=b7. \t\r\n_!z";
for(let i=0;i<12;i++){
    let t="";
    for(let j=0;j<24;j++){n=(n*16807)%2147483647;t+=chars[n%chars.length];}
    cases.push(t);
}
for (const pattern of patterns) for (const flags of ["d","gd","yd","gdim","gsd","gdu","gdiu","yidm"]){
    const re=new RegExp(pattern,flags);
    for(const s of cases) for(const k of [0, 1, s.length>>1,s.length]) {
        re.lastIndex=k;
        const m=re.exec(s);
        print(JSON.stringify([pattern,flags,s,k,m,m&&m.index,m&&m.indices,m&&m.groups,re.lastIndex]));
    }
}
