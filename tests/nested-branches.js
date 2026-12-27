// A guarded nested call can finish in its caller or restart before effects.
let calls=0, reads=0;
function objectLike(v){return v!=null && typeof v==="object"}
function special(v){return typeof v==="symbol" || (objectLike(v) && ++calls>0)}
function ask(v){return special(v)}
function joined(fn,v){if(fn(v))return 10; return v==null?20:30}
function forward(fn,v){return joined(fn,v)}
function yes(x){return x!=null}
function no(x){return x==null}
function val(x){return x.index}
function choose(f,x){return f(x)?x.index:42}
function first(f,x){return f(x,12)+1}
function sum(a,b){return a+b}
function middle(f,a,b){if(a===null)return b;return f(b,a)}
function record(v){return ++calls && v}
function nil(a,b){return a==null||b==null}
const pair={index:2};
for(let i=0;i<350;i++) {
    if(special(i)||ask(i)||joined(yes,i)!==10||forward(yes,i)!==10||choose(val,pair)!==2||
       first(sum,i)!==i+13||middle(nil,i,3)!==false) throw Error("invalid warmup");
}
for (const v of [undefined,null,NaN,"",false,42,Symbol(),1n,{},[],special]) {
    print(special(v),ask(v),joined(yes,v),forward(no,v),middle(nil,v,3),calls);
}
print(choose(val,{index:0}),choose(val,{get index(){return ++reads}}),reads);
print(joined(record,2),calls,forward(record,false),calls);
let obj={valueOf(){++calls;return 42}};
print(first(sum,obj),calls);
let old=objectLike;
objectLike=new Proxy(old,{apply(fn,receiver,args){calls++;return false}});
print(special({}),ask(2),calls);
objectLike=function(){calls++;throw "stop"};
try{ask(0)}catch(e){print(e,calls)}
print(special(Symbol()),calls);
const proxy=Proxy.revocable(yes,{});
proxy.revoke();
try{forward(proxy.proxy,null)}catch(e){print(e.name,calls)}
function withValue(x){return a=>a==x}
const aa=withValue(1),bb=withValue(2);
for(let i=0;i<180;i++) if(joined(aa,1)!==10) throw 1;
print(joined(bb,1),joined(aa,1),joined(aa,2),joined(bb,2));
