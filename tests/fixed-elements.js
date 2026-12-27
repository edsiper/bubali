// Constant offsets in an array captured by different closures. Changes
// to element kind, extent and accessors must be visible immediately.
function repr(x) {return Object.is(x,-0)?"-0":typeof x+" "+String(x)}
function run(f,args) {
    try{return repr(Reflect.apply(f,null,args||[]))}
    catch(e){return e.name}
}
const programs=[
    "a=>()=>a[0]","a=>()=>a[2]","a=>()=>a[6]","a=>()=>a[1.5]",
    "a=>()=>a['2']","a=>()=>a[-0]","a=>()=>a[123456]",
    "a=>()=>a[true?0:1]","a=>()=>a.length","a=>()=>a.at(0)"
].map(src=>Function("return "+src));
const values=[-0,0,4,NaN,456.25,Infinity,-Infinity,false,null,true,undefined,"X",
              "abcdefghij",Symbol("x"),33n,{toString(){return "object"}}];
for(const create of programs){
    for(const v of values){
        const a=[v,2,v],b=[v,3,v,2,-3,-5,v],log=[];
        const factory=create(),f=factory(a),g=factory(b);
        for(let i=0;i<135;i++)f();
        log.push(run(f),run(g));
        a[0]=123;a[2]=123;
        log.push(run(f),run(g));
        b.length=1;
        log.push(run(g));
        b.length=7;
        log.push(run(g));
        const proto=Object.create(Array.prototype);
        Object.defineProperty(proto,"2",{get(){log.push("prototype");return 55}});
        Object.setPrototypeOf(b,proto);
        log.push(run(g));
        Object.defineProperty(a,0,{get(){log.push("get");return 99}});
        Object.defineProperty(a,2,{get(){log.push("throw");throw TypeError("stop")}});
        log.push(run(f));
        const wrapped=factory(new Proxy(a,{get(t,k){log.push("proxy",String(k));return 7}}));
        log.push(run(wrapped),run(factory(null)),run(factory("abc")));
        print(repr(v),log.join("|"));
    }
}
let active=[-0,2,3,4,5,6,7];
function last(){return active[6]}
function first(){return active[0]}
for(let i=0;i<120;i++){last();first()}
for(const next of [[1],active,[],{},null,[],Object.freeze([0,1,2,3,4,5,6]),
                       [4.5,1,2,3,4,5,NaN],["a",2,3,4,5,6,"b"],[{},2,3,4,5,6,{}]]) {
    active=next;
    print(run(first),run(last));
}
function mutate(a,k,v) {a[k]=v}
const dummy=[1,2,3,4], used=[1,2,3,4];
function read(){return used[2]}
for(let i=0;i<150;i++){mutate(dummy,2,i);read()}
for(const value of values) {
    mutate(used,2,value);print(run(read));
}
delete used[2];
print(run(read));
used[2]=43;Object.seal(used);
print(run(read));used[2]=35;print(run(read));
Object.freeze(used);mutate(used,2,15);print(run(read));

