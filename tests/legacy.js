for(const p of [/(a)(b)(c)/d,/(a)|b/,/ABC/i,/a(b)c/,/(.)(.)(.)(.)(.)(.)(.)(.)(.)(.)(.)(.)/,/(a)(z)?/,/(?:Z)/]) {
    for (const s of ["abc","!abcd?","0123456789abcdef","ab", "1b45", "𐐀ba𐐀zz"]) {
        if(!p.test(s))continue;
        RegExp.input="other";
        print(JSON.stringify([RegExp.$1,RegExp.$2,RegExp.$3,RegExp.$9,RegExp.lastMatch,RegExp.lastParen,RegExp.input,RegExp.leftContext,RegExp.rightContext]));
    }
}
const re=/(\w+)/g;
let hit=0;
const original=RegExp.prototype.exec;
Object.defineProperty(re,"exec",{get(){hit++;return original}});
for(let i=0;i<4;i++)print(re.test("hello world"),RegExp.$1,re.lastIndex,hit);
const custom=/a/;custom.exec=()=>({});print(custom.test("x"));
const a=/a/;a.exec=()=>0;try{print(a.test("x"))}catch(e){print(e.name)}
const b=/a/;let m=b.exec("aaa");m[0]="changed";print(RegExp.lastMatch);

