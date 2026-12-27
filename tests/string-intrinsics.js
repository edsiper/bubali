// Method guards must preserve evaluation order if arguments or the
// receiver change type, including across prototype mutations and realms.
(function () {
    function ranges(s,a,b) {return [s.slice(a,b),s.substr(a,b),s.substring(a,b)]}
    function match(s,part,pos) {
        return [s.indexOf(part,pos),s.lastIndexOf(part,pos),s.includes(part,pos),s.startsWith(part,pos),s.endsWith(part,pos)];
    }
    function trim(s){return [s.trim(),s.trimStart(),s.trimEnd()]}
    function show(x){print(JSON.stringify(x))}
    const data = "  a🦊BCza🦊\t";
    let h=0;
    for(let i=0;i<320;i++) {
        h+=ranges(data,i%10,3)[1].length;
        h+=match(data,"a",i%10)[0];
        h+=trim(data)[0].length;
    }
    print(h);
    const pos=[1,0,-0,-2.5,1.7,2**34,Infinity,-Infinity,NaN,undefined,null,true,"4"];
    for (const a of pos) {
        show(match(data,"a",a)); show(match(data,"",a));
        for(const b of pos) show(ranges(data,a,b));
    }
    for(const s of ["","abc","  ","\ufeff \u00a0\r\nX \u3000",new String(data)]) show(trim(s));
    let calls=[];
    const k={valueOf(){calls.push("position");return -3}};
    const v={toString(){calls.push("value");return "z"}};
    show(match(data,v,k));show(ranges(data,k,4));show(calls);
    for (const pattern of [/a/,{[Symbol.match]:true}]) {
        try {match(data,pattern,1)}catch(e){print(e.name)}
    }
    for (const key of [1n, Symbol(), {valueOf(){throw "boom"}}]) {
        try {ranges(data,key,10)}catch(e){print(e.name||e)}
    }
    const old=String.prototype.slice;
    const other=String.prototype.substring;
    let reads=0;
    Object.defineProperty(String.prototype,"slice",{get(){ reads++; return other },configurable:true});
    show(ranges(data,-2));print(reads);
    Object.defineProperty(String.prototype,"slice",{value:old,writable:true,configurable:true});
    show(ranges(data,-2));
    const custom={slice(){return 17},substr(){return 18},substring(){return 19}};
    show(ranges(custom,0,2));
})();
