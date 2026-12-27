(function () {
    const patterns = ["", "(a)|(b)", "a+", "(?=(.))", "(?<=([ab]))", "[a-c]", "a{0,2}", "(.)(.)?", "(😃)?", "(?<alpha>a)(b)?", "\\b", "x$", "^", "[^a]+", "(a(b)?)+", "((a)|(c))?b"];
    const strings = ["", "foo", "abab", "a😃b\ud800", "𝄞b", "ßba", "a\nab", "a\u0300😃z"];
    const repl = "[$'|$$|$&|$`|$1|$2|$09|$01|$10|$<alpha>]";
    for (const pattern of patterns) for (const flags of ["g","giu","y","dg","uy","gy","v","m"]) {
        const re = new RegExp(pattern,flags);
        for (const s of strings) {
            const log=[];
            for (const replacement of ["!", repl, function (...args) {
                log.push([args,re.lastIndex]);
                return "("+args[0]+")";
            }]) {
                for (const i of [0,1,s.length]) {
                    re.lastIndex=i;
                    const result=s.replace(re,replacement);
                    log.push([result,re.lastIndex]);
                }
            }
            print(JSON.stringify([pattern,flags,s,log]));
        }
    }
    const re=new RegExp("([a-z])(\\d)?","g");
    let n=0;
    print("a1-b-c3".replace(re,(all,letter,digit,index)=>{
        print(n,all,letter,digit,index,re.lastIndex,RegExp.lastMatch,RegExp.$1);
        if(++n===1){
            re.compile(/./y);
            re.lastIndex=2;
            re.exec("1234");
            re.exec=()=>{throw Error("unexpected exec");};
        }
        return letter.toUpperCase();
    }),n,re.lastIndex);
    const others = [/x/g, /x/g, /x/g, /x/g, /x/g];
    const original = RegExp.prototype.exec;
    Object.defineProperty(others[0],"exec",{get(){print("read exec");return original;}});
    Object.defineProperty(others[1],"flags",{get(){print("read flags");return "";}});
    others[2].lastIndex={valueOf(){print("lastIndex");return 1;}};
    Object.defineProperty(others[3],"global",{get(){print("read global");return false;}});
    Object.freeze(others[4]);
    for (const x of others) {
        try { print("xxy".replace(x,"Q"), x.test("xx"), x.lastIndex); }
        catch(e){print(e.name);}
    }
    const r=/[a-z]/g;
    const sub={toString(){r.exec=function(s){print("new exec"); return null;};return "A";}};
    print("abcdef".replace(r,sub));
    delete r.exec;
    RegExp.prototype.exec=function(s){print("override",s);return original.call(this,s);};
    print("ab".replace(r,"X"),r.test("CD"));
    RegExp.prototype.exec=original;
    Object.defineProperty(RegExp.prototype,"multiline",{get(){print("multiline");return true;}});
    print(r.flags, "abc".replace(r,"X"));
})();
