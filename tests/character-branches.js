// Partial character reads can return early only within a proven range.
for (const method of ["charCodeAt","codePointAt"]) {
    for (const op of ["<","<=",">",">="]) for (const flipped of [false,true]) {
        for (const boundary of [0,1,65,128,255,65536,0x10ffff]) {
            const cond = flipped ? boundary+op+"c" : "c"+op+boundary;
            const returns = Function("c","return "+cond)(0);
            const test = Function("input","index",
                "const c=input."+method+"(index);if(" + cond + ")return " +
                (returns ? "c" : "-c") + ";return " + (returns ? "-c" : "c"));
            const reader = Function("read","return function(s,i){return read(s,i)}")(test);
            for (let k=0;k<130;k++) reader("\0!",0);
            const samples=[0,1,32,64,65,66,127,128,129,254,255,256,0xd7ff,0xd800,0xdfff,0xe000,0xffff,0x10000,0x10ffff];
            print(method,op,flipped,boundary,
                samples.map(n=>reader(String.fromCodePoint(n),0)).join(),
                reader("",0),reader("abc",-1),reader("abc",NaN),reader("abc",1.9));
        }
    }
}
const log=[];
function inspect(){
    const u=this.source.charCodeAt(this.cursor);
    if(u<126) return u;
    log.push("slow",u);
    return this.transform(u);
}
function reader(r){ return r.inspect() }
const transform=u=>u+1;
const rows=[
    {source:"ab",cursor:0,inspect,transform},
    {transform,cursor:1,inspect,source:"xy"},
    {a:1,b:2,c:3,cursor:2,transform,source:"1234",inspect},
    {source:"abc",cursor:1,z:1,x:2,y:3,inspect,transform}
];
for(let i=0;i<500;i++)reader(rows[i%4]);
for(const o of rows) {
    print(reader(o));
    o.source="u~é\u{1f604}";
    for(let i=0;i<=o.source.length;i++){o.cursor=i;print(reader(o))}
    const proto={get cursor(){log.push("proto");return 1}};
    delete o.cursor;
    Object.setPrototypeOf(o,proto);
    print(reader(o));
}
const readerProxy=new Proxy(rows[0],{get(o,k,r){log.push(String(k));return Reflect.get(o,k,r)}});
print(reader(readerProxy));
const x=rows[2];
Object.defineProperty(x,"source",{get(){ log.push("src");return "ok" }});
Object.defineProperty(x,"cursor",{get(){ log.push("idx");return {valueOf(){log.push("num");return 1}} }});
print(reader(x));
const desc=Object.getOwnPropertyDescriptor(String.prototype,"charCodeAt");
Object.defineProperty(String.prototype,"charCodeAt",{configurable:true,get(){log.push("method");return desc.value}});
try { print(reader(x)) } finally { Object.defineProperty(String.prototype,"charCodeAt",desc) }
print(log.join(","));

