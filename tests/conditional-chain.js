(function () {
    // The default expression binds more tightly than the comma. Every
    // alternative may still contain an assignment or another conditional.
    function make(n) {
        const parts=[];
        for(let i=0;i<n;++i) {
            parts.push("(check(" + i + ") === x) ? record(" + (i + 100) + ") : ");
        }
        return Function("x","check","record","let y = 0; const f = (" + parts.join("") +
            "y = -1); return [f, y];");
    }
    const f = make(1024);
    for(let k of [0,1,2,250,511,512,1023,1024,-1,33,38,4,1022]) {
        let seen=0, result=[];
        let v=f(k, i=>{++seen;return i}, x=>{result.push(x);return x+1});
        print(k,v,seen,result);
    }
    const log=[];
    function outer(x) {
        let k=2;
        const value=(x===0 ? (log.push("a"),5)
                     : x===1 ? k = 3
                     : x===2 ? k = 4
                     : x===3 ? x===4 ? 10 : 12
                     : k = 15);
        return [k,value];
    }
    for (let k=0;k<5;k++) print(outer(k));
    const fn=(x=1?0:1?2:3)=>x;
    function choice(x) {return x===1? y=>y+1 : x===2 ? y=>x*y : y=>x+y;}
    for(let j=0;j<4;++j) print(choice(j)(6),fn(),(j===0?11:j===1?12:13,107));
    let value;
    for(value=0 ? "x" in {} : 0 ? 9 : 3;value<5;value++)print(value);
    print(log);
    function* stream(k) { return k===0 ? yield "left" : k===1 ? yield "middle" : yield "right"; }
    for(let i=0;i<3;i++){const s=stream(i); print(s.next().value,s.next(i*2).value);}
    for(const body of ["true?1:false?2:","1?2:3?4", "1 ? 2 : 3 ? 4 : 5 ?? 6 || 7"]) {
        try {Function("return "+body)();} catch(e){print(e.name);}
    }
})();
