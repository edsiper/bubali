// Forward evaluated arguments through Function.prototype.call. Include
// closures sharing code, receiver coercions, re-entry and implementation
// changes at the call site.
(function () {
    function invoke(f, self, x, y) { try {return f.call(self,x,y)} catch(e){return e.name + "/" + String(e.message === "caught");} }
    function bare(f) { return f.call(); }
    function maker(v) {
        return function(a,b) { "use strict"; if(a<0)throw Error("caught"); return this.x + v + a + b; };
    }
    const a = maker(2), b = maker(4);
    const r = { x: 12 };
    let total = 0;
    for (let i=0;i<500;i++) total += invoke(i&1?a:b,r,i,20);
    print(total,invoke(a,r,-1,4),invoke(b,r,5,4));
    function sloppy(){return [typeof this,this===globalThis,String(this===globalThis?"g":this),arguments.length].join("/")}
    function strict(){ "use strict"; return [typeof this,this===undefined,arguments.length,arguments[0]].join("/") }
    for (let i=0;i<200;i++) bare(strict);
    print(bare(strict),bare(sloppy),invoke(strict,null,8,9),invoke(sloppy,null,8,9),invoke(sloppy,123,1,2));
    const arrow = (x,y) => x*y;
    print(invoke(arrow,r,5,6),invoke(arrow.bind(null,9),r,3,5));
    const trace = [];
    const p = new Proxy(a, { apply(t,self,args){trace.push("apply");return Reflect.apply(t,self,args);} });
    print(invoke(p,r,7,2),trace.join());
    Object.defineProperty(a,"call",{configurable:true,get(){trace.push("get"); return function(receiver,x,y) { return this===a?receiver.x-x-y:0; };}});
    print(invoke(a,r,2,1),invoke(b,r,2,1),trace.join());
    delete a.call;
    print(invoke(a,r,2,1));
    function rec(n,v){return n===0?v:invoke(rec,this,n-1,v+this.x);}
    print(invoke(rec,r,73,4),invoke(rec,r,15,3));
    function remove() { "use strict"; return this.a; }
    const receiver = { get a(){trace.push("nested"); return invoke(a,r,5,2);} };
    print(invoke(remove,receiver,8,7),trace.join());
    print(invoke(class C{}, r,1,2));
    function* gen(x,y){yield this.x+x+y;}
    print(invoke(gen,r,1,2).next().value);
    function set(a,b){arguments[0]+=this.x;return a+b+arguments.length;}
    print(invoke(set,r,2,4),invoke(Math.max,r,8,3));
    const revoked = Proxy.revocable(b,{});
    revoked.revoke();
    print(invoke(revoked.proxy,r,2,4));
    if (typeof Realm !== "undefined") {
        const index = Realm.createAllowCrossRealmAccess();
        const fn = Realm.eval(index,"(function(x,y){return this.x*x+y})");
        print(invoke(fn,r,3,7));
    }
})();
