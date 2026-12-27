function build(token) {
    function same(x) {return x==token}
    function not(x) {return x!=token}
    function branch(x) {if(x==token)return "y";return "n"}
    function flip(x) {if(token!=x)return 42;return 14}
    function change(value) {token=value}
    return {same,not,branch,flip,change}
}
const a=build(null), b=build(3), ref={};
const log=[];
const noisy={ [Symbol.toPrimitive](hint){ log.push(hint);return 3 } };
const fail={valueOf(){log.push("throw");throw Error("stop")}};
const revoked=Proxy.revocable({},{});
revoked.revoke();
for(let i=0;i<160;i++) {
    const v=i&1?null:ref; a.same(v);a.not(v);a.branch(v);a.flip(v);
}
function show(unit){
    for(const x of [ref,null,undefined,false,true,0,NaN,-0,3,3n,4n,Symbol("x"),"", "3",noisy,revoked.proxy,fail]){
        for(const method of ["same","not","branch","flip"]){
            log.length=0;
            try {print(method,unit[method](x),log.join());}catch(e){print(method,e.name,log.join())}
        }
    }
}
show(a);
show(b);
for(const t of [undefined,3n,noisy,fail,"3",null]) {
    a.change(t);
    show(a);
}
