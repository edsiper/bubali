"use strict";
const expressions=[
    "(a+)\\1$", "(?<a>a+)\\k<a>$", "(.+)\\1$", "(?=(.+?)\\1$)", "a(?=b)", "a(?!b)", "(?<=a)b","(?<!a)b", "(?<=a+)b", "(?<=a{1,3})b",
    "(?<=a{0,3}?)b", "(?<=([a-z]+)([a-z]+))!", "(?<=([a-z]+?)([a-z]+?))!",
    "(?=(a+))a*b\\1", "(?!(a+))b\\1","(?=(a|b))\\1", "(?=(?:ab|c))..", "a(?!b(?=c))",
    "(?=([a-z]+))\\1", "(?<=([a-z]+))!\\1", "(?<=(\\w+)\\1)!", "(?<=\\1(\\w+))!",
    "(?<!([α-ω]+))!\\1", "(?<=([α-ω]+))!\\1", "(?<=^(.*?))a", "(?<!^a).*?$", "(?<=(?=b)a)b",
    "(\\w+) (!?\\1)","(a)(?:a|(b))\\2\\1", "(a|ab)\\1", "(\\1a)", "(?<word>.+?)=\\k<word>",
    "(?<x>Σ+)\\k<x>", "(.{2})\\1", "(.{0,2}?)\\1", "(.*)\\1", "(.*?)a","(a+?)aa", "a{0,3}?ab",
    "(a{0,0}?)(b??)", "(?<a>.+?)(?<b>.+?)\\k<a>", "(.+?)\\1", "(.)\\1", "(?<!(a))\\1", "(?<=(.))\\1",
    "((?=a)a)|(?!a)b", "(?:(?<=a)b|(?=c)c)", "(?=\\b)(\\w+?)\\b", "(?<=\\b)a",
];
const inputs=["","a","aaa","aabc","aba","abb","ababc","aaba","aaaaaaabaa","baabac","baabac!","aa b",
 "aa!aa","Ab !ab","abc!aBC","Abc=abc","abAB","aAα","Σςσσ","αβαβ!ΑΒ","β!Β","😀😀","😀🌷😀",
 "𐐀ā=𐐨Ā", "kK", "ssſſ", "ÀÀÀ", "\ud800\ud800", "xx\udc00a", "a\nab", "b\u2028a"];
for(const flags of ["gd","gdi","gdm","yd","gdu","ydiu","gdimv"])for(const source of expressions){
    const re=new RegExp(source,flags);
    for(const s of inputs)for(const index of [0,1,s.length>>1,s.length]){
        re.lastIndex=index;
        const m=re.exec(s);
        print(JSON.stringify([source,flags,s,index,m,m&&m.index,m&&m.indices,m&&m.groups,re.lastIndex]));
    }
}

