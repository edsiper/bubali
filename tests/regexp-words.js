// A complete anchored literal set may be checked by length. Alternatives
// with captures, flags or only one anchor need general matching semantics.
(function() {
    const words = ["", "\u0000", "a", "aa", "aba", "abb", "0000", "00001",
        "003001", "word_07", "word_008", "word_0009", "word_00010", "word_000011",
        "word_0000012", "hi", "yes", "Yes", "see", "Sea", "we", "our", "to", "on",
        "z".repeat(127), "q".repeat(128), "we"];
    const mix = new RegExp("^(?:" + words.join("|") + ")$", "dgy");
    const list = [];
    for (const word of words) {
        list.push(word, word + "x", word.slice(1), "é" + word, "🙂" + word);
        for (let i=0; i<word.length; i++) list.push(word.slice(0,i) + "b" + word.slice(i+1));
    }
    for (let n=0; n<4; n++) {
        for (const word of list) {
            mix.lastIndex = n % 2;
            const result = mix.exec(word);
            print(n,word.length,result?.[0].length,result?.index,result?.indices[0].join(),mix.lastIndex,RegExp.lastMatch.length);
        }
    }
    for (const re of [/^(?:ab|cd)(?:ef|g|)$/, /^x$|^y$/, /^(?:\x61|\u0062|\0|\|)$/,
            /^z|b$/, /^ab$/m, /^(a|b)$/, /^(?:a|b|cd)$/i, /^(?:k|y)$/iu, /^(?:|x|y)$/u,
            /^a(?:b|c$)/, /^(?:(?:abc|def)|ghi)(?:j|k)$/, /^x$y/, /^(?:a|a+)$/]) {
        for (let n=0; n<8; n++) {
            for (const word of ["ab","abc","abcdef","abef","cdg","cdef","x","y","za","az","bb","a","a\n","b","A","ab\n","\0","|","k","K","ghij","defk","abcj","xy","aa",""]) {
                const result = re.exec(word);
                if (n===0 || n===7) print(re.source, word.length, result?.join("/"), result?.index);
            }
        }
    }
})();

(function () {
    // A compiled anchored list can contain duplicates and prefix words.
    const names = ["t", "to", "ton", "tone", "ton", "t", "tone", "ten", "tap"];
    for (let i = 0; i < 117; ++i) names.push("tag" + (i * 17 % 113));
    const words = new RegExp("^(?:" + names.join("|") + ")$");
    let hits = 0;
    for (let j = 0; j < 16; ++j) for (const s of names) {
        if (!words.test(s) || words.test(s + "!")) throw Error("regex");
        hits++;
    }
    print(hits);
})();
