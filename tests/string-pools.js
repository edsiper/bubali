// A same-source literal can use identity after both pool checks.
function eq(a,b){return a==b}
function ne(a,b){if(a!=b)return "different";return "same"}
function first(){return "s\u0061me"}
function second(){return "same"}
const literals=["same","diff","", "π","㊈","💚","\ud800","é","e\u0301"];
for(let i=0;i<400;i++) {
    let a=literals[i%literals.length];
    if(!eq(a,a)||ne(first(),second())!=="same")throw Error("same");
    if(eq("π","㊈")||ne("same","diff")!=="different")throw Error("different")
}
// The other source has its own pool, even when it uses the same literal.
const other=Function(" ".repeat(1100)+'return ["same","diff","","π","㊈","💚","\\ud800","é","e\\u0301"]')();
for(const left of [literals,other]) for(const right of [other,literals]) {
    for(const x of left) for(const y of right) {
        print(eq(x,y),ne(x,y),eq(x,(y+"_").slice(0,-1)),ne(x,["",y].join("")));
    }
}
const log=[];
for(const s of literals) {
    const o={[Symbol.toPrimitive](h){log.push(h);return s}};
    print(eq(o,s),ne(s,o),log.join());
    log.length=0;
}
print(eq(first(),"sa"+"me"),ne(second(),["sa","me"].join("")));
print(eq("3",3),eq("3",3n),ne("1",true),eq("same",Symbol("same")));

