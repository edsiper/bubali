// Proxy identity can repeat along a finite walk when a trap has state.
(function () {
    for (let n of [0,1,8,127]) {
        let count=0;
        let p=new Proxy({}, {getPrototypeOf(){ return count++ < n ? p : Array.prototype; }});
        print(p instanceof Array,count);
        count=0;
        print(Array.prototype.isPrototypeOf(p),count);
        count=0;
        print(typeof Object.prototype.__lookupGetter__.call(p,"missing"),count);
    }
    let count=0;
    let p=new Proxy({}, { getPrototypeOf(){ count++;return p; } });
    try { print(p instanceof Array); } catch(e){print(e.name,count);}
    function iter(x){let r=0;for(let i of x)r+=i;return r}
    let gets=0, first=0, second=0;
    let method=function() { ++first;return [2,3].values(); };
    let obj={get [Symbol.iterator]() { ++gets;return method; }};
    for(let j=0; j<110; ++j)iter(obj);
    method=function() { ++second;return [4,5].values(); };
    print(iter(obj),gets,first,second);
    method=function(){++second;return 7;};
    try {iter(obj)} catch(e){print(e.name,gets,first,second);}
})();
