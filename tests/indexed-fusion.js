(function() {
    function byLength(n,b) {
        const a=[];for(let i=1;i<=n;++i)a.push({a:i+b,b:2*i});
        let s=0;
        for(let j=0;j<a.length;++j)s+=a[j].a+a[j].b;
        return s;
    }
    function byLimit(n,b) {
        const a=[];for(let i=0;i<n;++i)a.push({a:i+b,b:3*i});
        let s=3;
        for(let j=0;j<n;++j){const r=a[j];s+=r.a-r.b}
        return s;
    }
    function scalar(n,b) {
        const a=[];for(let i=0;i<n;++i)a.push(i+b);
        let s=0;
        for(let j=0;j<a.length;++j)s+=a[j]*a[j];
        return s;
    }
    // The following consumers traverse a different range, order or stride.
    function step(n,b) {
        const a=[];for(let i=0;i<n;++i)a.push(i+b);
        let s=11;
        for(let j=0;j<a.length;j+=2)s+=a[j];
        return s;
    }
    function last(n,b) {
        const a=[];for(let i=0;i<n;++i)a.push(i+b);
        let s=0;
        for(let j=0;j<a.length;j++)s+=a[n-1];
        return s;
    }
    function off(n,b) {
        const a=[];for(let i=0;i<=n;++i)a.push(i+b);
        let s=0;
        for(let j=0;j<n;++j)s+=a[j];
        return s;
    }
    function reversed(n,b) {
        const a=[];for(let i=0;i<n;++i)a.push(i+b);
        let s=1;
        for(let j=n-1;j>=0;--j)s=s/2+a[j];
        return s;
    }
    function beyond(n,b) {
        const a=[];for(let i=0;i<n;++i)a.push(i+b);
        let s=0;
        for(let j=0;j<=a.length;++j)s+=a[j];
        return s;
    }
    const funcs=[byLength,byLimit,scalar,step,last,off,reversed,beyond];
    for(let f of funcs) {
        for(let i=0;i<40;++i)f(36,i&1);
        for(let n of [-1,0,1,3,20,33,47,64,70.75])for(let b of [-2,0.75,3,NaN])print(f.name,n,b,f(n,b));
    }
    let calls=0;
    const limit={valueOf(){calls++;return 6}};
    print(byLimit(limit,2),calls);
    const iter=Array.prototype[Symbol.iterator];
    try {
        Array.prototype[Symbol.iterator]=function(){throw Error("unexpected iterator")};
        const v=byLength(9,2);
        print(v);
    } finally {Array.prototype[Symbol.iterator]=iter}
})();
