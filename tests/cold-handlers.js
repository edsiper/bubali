// A previously unused catch entry may be absent from optimized code.
let count=0, trace=[];
function read(x){count++;return x.value}
function chain(x){
    try {
        try { return read(x); }
        catch (error) { throw error; }
    } catch (outer) {
        return outer;
    } finally { trace.push("finally"); }
}
function discard(x){
    let result = "before";
    try { result = read(x); } catch { result = "caught"; }
    return result;
}
function assign(x){
    let result;
    try { result = read(x); }
    catch(error) { result=error; }
    return result;
}
function value(x) {
    try { return read(x); }
    catch(error) { return error; }
}
function describe(x) {
    return Object.is(x,-0)?"-0":typeof x+" "+String(x);
}
const initial={value:17};
for(let i=0;i<200;i++){chain(initial);discard(initial);assign(initial);value(initial)}
trace=[];
for(let i=0;i<8;i++){
    for(const t of [undefined,null,-0,NaN,42,{toString(){return "object"}},false,"str",1n,Symbol("s")]){
        const o = {get value(){ trace.push("throw"); throw t }};
        for(const f of [chain,discard,assign,value]) {
            const answer=f(o);
            print(f.name,describe(answer),Object.is(answer,t),count,trace.join(","));
            trace=[];
            print(f.name,describe(f(initial)),count,trace.join(","));
            trace=[];
        }
    }
}
function* failed(g){try{yield g()}catch(e){yield e;yield 3}}
for(let i=0;i<120;i++){
    const it=failed(()=>i);
    print(it.next().value,it.throw(42).value,it.next().value,it.next().done);
}
