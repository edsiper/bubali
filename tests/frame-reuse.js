// Deep calls borrow storage from the engine. A tail transfer releases a
// frame before entering a target that can immediately borrow the same slot.
(function () {
    const wide = Function("x", "f", "const row=[" + Array.from({length:610}, (_,i)=>"x+"+i).join(",") +
        "]; return f(row[602])+row[606];");
    let visits=0, returns=0;
    function retry(n,bias,obj) {
        "use strict";
        let save = {n,bias,obj};
        if (n>0) {
            visits++;
            try { return retry(n-1,bias+n,save)+save.n; }
            finally { returns++; }
        }
        return finish(73,save,bias,obj);
    }
    function finish(n,save,bias,obj) {
        "use strict";
        if(n===0) return obj.n+save.n+save.bias+bias+arguments[2];
        if(n===40) return wide(n,x=>finish(n-1,save,bias,obj)+x);
        return 1+finish(n-1,save,bias,obj);
    }
    function nest(n,cb) {
        if (n===0) return cb();
        const v={inner:n};
        return nest(n-1,cb)+v.inner;
    }
    for (let i=0;i<14;++i) {
        let v=retry(85+8*i,237+i,{});
        let k=nest(70+i,()=>[1,2,3].map(x=>retry(60,100+x,{})).reduce((a,b)=>a+b));
        print(i,v,k,visits,returns);
        try { nest(94,()=>{throw i+11}); } catch (e) { print(e); }
    }
})();
