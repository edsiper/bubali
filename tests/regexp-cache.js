// Warm a dynamic pattern shared by independently mutable RegExp objects.
(function() {
    const source = "((?:red|blue)+)";
    const left = new RegExp(source,"dg");
    const right = new RegExp(source,"dg");
    print(left === right, left.exec("redred blue").indices[1].join(), left.lastIndex, right.lastIndex);
    let n=0;
    for (let i=0; i<300; ++i) {
        let r = new RegExp(source,"dg");
        if (r.test(i&1 ? "blue" : "RED")) n+=r.lastIndex;
    }
    print(n, left.lastIndex, right.lastIndex);
    right.compile("x","i");
    print(left.exec("redred blue").join(), left.lastIndex, right.test("X"),right.lastIndex);
    for (let i=0; i<256; ++i) new RegExp("k" + i, i&1 ? "g":"y").test("k00");
    left.lastIndex=0;
    print(left.exec("bluered").join(),left.source,left.flags,right.source,right.flags);
    const clone = new RegExp(left);
    print(left===clone,clone.lastIndex,clone.exec("red").indices[1].join());
    clone.compile(clone);
    print(clone.lastIndex,clone.exec("blue").join());
    const orig=clone.source;
    try { clone.compile("(", "u"); } catch(e) { print(e.name, clone.source===orig); }
    Object.freeze(clone);
    try { clone.compile("final","g"); } catch(e) { print(e.name,clone.source,clone.lastIndex); }
    const a = new RegExp("b","gu"), b = new RegExp("b","gu");
    a.lastIndex=4;
    print(a.test("🙂b"),b.exec("🙂b").index,a.lastIndex,b.lastIndex);
    let replaced=0;
    const y=new RegExp(source,"g");
    print("red red".replace(y, function(word) {
        ++replaced;
        y.compile("green","g");
        return new RegExp(source,"g").exec(word)[0].toUpperCase();
    }),replaced);
})();
