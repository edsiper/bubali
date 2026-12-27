"use strict";
const ascii = ["^", "$", ".*", "^(.*)$", "\\b", "\\B", "(\\w+)", "(\\w+)(\\W+)",
 "(\\d+):(.*)", "(.{0,3})(.+)", "(.+)a", "(.+)(.)(.*)", "[^a]{1,4}a*", "[🍎]+",
 "a|(б+)|(🌟)", "(İ*)|(ж+)", "Σ+σ", "ä+Ä", "^[^\\r\\n]+$", "[©Σ]+", "(?<a>.+)|(?<b>.)",
 "[^💫]*💫", "\\bK+\\b", "x{1,5}x", "🙂|a", "�+", "[^\\s]+", "(?i:ß+)(?-i:Ä)", "\\ud83d", "\\ude00"];
const full = ["\\p{Letter}+", "([^\\p{Script=Greek}]+)|(\\p{Script=Greek}+)",
 "(\\p{Emoji}+)", "([\\p{L}\\d]+)\\s*", "^[\\u{1F600}-\\u{1F64F}]+$",
 "(\\P{ASCII}*)a", "([\\p{Lowercase}]+)[\\p{Letter}]+", "(\\P{Letter}+)\\b",
 "^(\\p{Mark}*\\p{L}*)$", "(.)+\\u{1F33F}"];
const sets = ["[\\p{Letter}&&\\p{Script=Greek}]+","[\\p{Letter}--[Α-Ω]]+","[\\p{ASCII}&&\\p{Letter}]+",
 "[\\q{one|🌿a|two}Ω]+","[\\p{Letter}--\\p{ASCII}]+"];
const subjects = ["è","K", "ſk_K 0", "😀✨🌿", "😊🌟 ©äAÄ", "áa\u2028бБ\u2029Ω", "ė\n🌟🌟\n🍎", "İıÍ","Σςσ",
 "ßÄ ΣΔ", "0:テスト", "김🌿a", "𠮷a𐐀", "a𐐀💫b", "A\u0308\u2029C", "\ud800x\udc00", "\ud83d\ude00\ud83d\ude00",
 "x\ud83d\ude00🙂", "a\u0000ěß", "🇩🇪🇿🇦", "⏰١٣", "ສະບາຍດີ", "abcc", "Әәabc"];
for(const flags of ["gd","ydi","gdm","gdu","ydu","gdiu","gdimv","gdsv"]){
    const patterns=ascii.concat(/[uv]/.test(flags)?full:[],flags.includes("v")?sets:[]);
    for(const source of patterns){
        const re=new RegExp(source,flags);
        for(const s of subjects)for(let k=0;k<=s.length;k++){
            re.lastIndex=k;
            const m=re.exec(s);
            print(JSON.stringify([source,flags,s,k,m,m&&m.index,m&&m.indices,m&&m.groups,re.lastIndex]));
        }
    }
}
const input="café 𝄞א𐐀K".repeat(10);
const re=/./gu;
for(const pattern of ["\\p{Letter}+","\\P{Letter}+","(..)","[\\u{10000}-\\u{10ffff}]+","\\b\\w+\\b"]){
    re.compile(pattern,"gu");
    for(let k=0;k<40;k++){
        const m=re.exec(input);
        print(m&&m[0],m&&m.index,re.lastIndex);
    }
}

