(function () {
    const examples = [
        ["(^one)|(^two)", "g"], ["(?=^a)", "g"], ["(?:^a)+", "gu"],
        ["(?:^a|^b){1,3}", "g"], ["(^a|b)", "g"], ["(^a|^b)", "gm"],
        ["(?m:^a|^b)", "g"], ["(?-m:^a|^b)", "gm"], ["^a|(?m:^b)", "g"],
        ["(?<=^a)b", "g"], ["(?<!^a)b", "g"], ["(?!^)b", "g"],
        ["(?:^a)?b", "g"], ["(?:^a){0,2}b", "g"], ["^x|", "g"],
        ["(?=^(a|b))\\1", "gu"], ["^(?=b)|(a)", "gu"], ["^(?:😀)+", "gu"],
        ["(?<=^😀)b", "gu"], ["(^)x|(^)a", "gy"], ["^(\\w)\\1", "g"]
    ];
    const texts = ["one", "two", "abc", "aab", "aa\nbb", " xxx b", "", "😀b", "😀😀a", "x\u2028b", "\na"];
    for (const [pattern,flags] of examples) {
        const re = new RegExp(pattern,flags);
        for (let warm=0;warm<60;warm++) {
            re.lastIndex = warm%2;
            re.exec(texts[warm%texts.length]);
        }
        const matches = [];
        for (const input of texts) for (let i=0;i<=input.length;i++) {
            re.lastIndex = i;
            const hit = re.exec(input);
            if (hit) matches.push([input,i,hit.index,re.lastIndex,...hit]);
            else if (re.lastIndex !== 0) throw new Error("lastIndex");
        }
        print(pattern, flags, JSON.stringify(matches));
    }
})();
