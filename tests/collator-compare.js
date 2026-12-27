// Compare direct and extracted calls. Context-sensitive, numeric and
// secondary ordering must agree when two strings have equal prefixes.
(function() {
    const values = ["","abc","abd","ABC","abC","abC1","ab2","ab11","-b","b","ab-","a.b","a b","a","A",
        "C","Ch","ch","ci","Chad","CH","H","i","I","I\u0307","ı","ß","SS","Æ","Z","é","ñ","r","s","st","St","🦊"];
    function compare(c,a,b){ return c.compare(a,b); }
    function call(fn,a,b){return fn(a,b);}
    for(const id of ["en","de","sv","es-u-co-trad","cs","hu","fr-CA","tr","sr","da","zh-Hant","ja","pl","en-u-va-posix"]){
        for (const opts of [{},{numeric:true,caseFirst:"upper"},{sensitivity:"base",ignorePunctuation:true},{usage:"search"}]) {
            const c = new Intl.Collator(id,opts);
            const extracted=c.compare;
            let h=0;
            for(const a of values) for(const b of values) {
                const result = Math.sign(compare(c,a,b));
                if (result!==Math.sign(call(extracted,a,b))) throw Error("extracted compare");
                h = (h*33+result)|0;
            }
            print(id,JSON.stringify(opts),h,values.slice().sort(extracted).join(","));
        }
    }
    let c=new Intl.Collator("en"), log=[];
    let original=c.compare;
    for(let i=0;i<120;i++)call(original,"a","b");
    const a={toString(){log.push("x");return "c";}};
    const b={toString(){log.push("y");return "d";}};
    print(call(original,a,b),log.join());
    Object.defineProperty(c,"compare",{configurable:true,get(){log.push("own");return ()=>104;}});
    print(compare(c,"a","b"),call(original,"a","b"));
    delete c.compare;
    print(compare(c,"e","d"));
    Object.defineProperty(Intl.Collator.prototype,"compare",{get(){log.push("proto");return ()=>102;}});
    print(compare(c,"a","b"),call(original,"a","b"),log.join());
})();
