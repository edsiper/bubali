// A primitive locale tag and an absent options object have no observable
// property reads. All other values must preserve coercion and lookup order.
(function () {
    function cmp(a, b, locale, opts) { return Math.sign(a.localeCompare(b, locale, opts)); }
    function number(n, locale, opts) { return n.toLocaleString(locale, opts); }
    const tags = [undefined, "en", "sv", "de-u-co-phonebk", "en-u-kn", "es-u-co-trad", "zh-Hant", "tr"];
    const letters = ["a","aa","A","a1","a2","a10","z","Å","ä","ö","ae","ß","ss","i","ı","I","é","Ch","D","č"];
    for (let repeat = 0; repeat < 2; repeat++) {
        for (const id of tags) {
            const ref = new Intl.Collator(id);
            const numerals = new Intl.NumberFormat(id);
            let h = 0;
            for (const a of letters) for (const b of letters) {
                const lang = id === undefined ? undefined : ("x" + id).slice(1);
                const v = cmp(a, b, lang);
                if (v !== Math.sign(ref.compare(a,b))) throw Error("wrong collation " + lang);
                h = (h * 37 + v) | 0;
            }
            for(let n=10;n<=50;n++) if (number(n/3,id)!==numerals.format(n/3)) throw Error("wrong numbering");
            print(id,h);
        }
    }
    const trace = [];
    const locales = { get length() {trace.push("length");return 1;}, get 0(){trace.push("tag");return "en";} };
    const options = { get numeric() { trace.push("numeric"); return true; } };
    const b = {toString(){trace.push("other");return "a10";}};
    for(let k=0;k<3;k++){
        print(cmp("a2",b,locales,options),cmp("a2","a10","en"),cmp("a2","a10","en",options));
        print(number(4000,locales,{get useGrouping(){trace.push("grouping");return false;}}));
    }
    print(trace.join());
    for (const id of ["en","","en-","sv",null,Symbol(),["en"],["bad!"]]) {
        try { print(cmp("ä","z",id)); } catch (e) { print(e.name); }
    }
    const original = String.prototype.localeCompare;
    String.prototype.localeCompare = function(){return 12;};
    print(cmp("a","z","en"));
    String.prototype.localeCompare = original;
    print(cmp("a","z","en"));
    const d = new Date(Date.UTC(2021,0,19,8,10,4));
    for(const id of ["en-US","de-DE","en-US"]) {
        const reference = new Intl.DateTimeFormat(id);
        for(let i=0;i<50;i++) if(d.toLocaleDateString(id)!==reference.format(d))throw Error("wrong date");
        print(id, d.toLocaleDateString(id));
    }
})();
