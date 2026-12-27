// Keep several generations of overlapping slices, including boundaries
// between halves of surrogate pairs. Exercise the sparse UTF-16 index.
(function () {
    function digest(s) {
        let h = 19;
        for (let i=0; i < s.length; ++i) h = Math.imul(h ^ s.charCodeAt(i), 16777619);
        return [s.length,h,s.charCodeAt(0),s.codePointAt(32),s.indexOf("Q",91),s.lastIndexOf("😀")].join(",");
    }
    for (const unit of ["Qabcdefghij","AπQ你😀ç","𐐀Q\uD800\uDC00\uD800B\uDC00","Q ".repeat(17)+"\u2002"]) {
        const whole=unit.repeat(247);
        let s=whole, saved=[];
        for(let i=0;i<98;++i) {
            s=i%3===0?s.substring(1,s.length-1):i%3===1?s.slice(2):s.substr(3,s.length-4);
            if(i%11===0)saved.push(s);
        }
        const front="  "+s, back=s+" ";
        print(digest(whole),digest(s),digest(front.trimStart()),digest(back.trimEnd()));
        for(const p of saved) print(digest(p),digest(p.slice(-110,-1)),digest(p+"++"));
        const str="prefix"+s+"|"+whole;
        const parts=str.split("|"), [,a,b]=/^(prefix[^|]+)\|(.+)$/s.exec(str);
        print(digest(a),digest(b),a===parts[0],b===parts[1]);
        print(digest(str.replace("prefix","")),digest(str.replace(/^prefix/,"")));
        print(digest(str.split(/\|/)[1]),digest(str.replace(/\|[^|]+$/,"")));
        const r=/Q(.{70,80})/dgs;
        for(const pos of [0,1,31,32,33,63,64,499,1090,s.length-105]) {
            r.lastIndex=pos;
            const m=r.exec(s);
            if(!m){print("miss",r.lastIndex);continue}
            print(m.index,r.lastIndex,digest(m[1]),m.indices.join(":"),m.input===s);
        }
        let count=0;
        for (const m of s.matchAll(/(?:)/gu)) count++;
        print("boundaries",count,Array.from(s).length);
    }
    const log=[];
    const recv={toString(){log.push("s");return "x".repeat(510)}};
    function num(n){return {valueOf(){log.push(n);return n}}}
    print(String.prototype.substring.call(recv,num(399),num(1)).length,log.join(","));
    const copy=String.prototype.trim.call({toString(){return " "+("Ω".repeat(300))+" "}});
    print(digest(copy));
})();
