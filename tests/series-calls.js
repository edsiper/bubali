// A pure arithmetic callee may participate in an exact sum. Observable
// lookup, non-integer intermediates or a replacement target require guards.
(function(){
    function poly(x){return (x+4)*(x-2)}
    function shift(x){return x+2}
    function neg(x){return -x}
    function f(x){return x*x*x}
    function sum(start,n,d,bias,fn){
        let i=start,q=bias;
        for(;i<n;i+=d)q+=fn(i);
        return [i,q,Object.is(q,-0)];
    }
    function pair(n,a,b){let q=1;for(let i=n;i>0;--i)q-=a(i)*b(i);return q}
    function capture(fn){return n=>{let q=-1;for(let i=2;i<n;i+=3)q+=fn(i);return q}}
    function guard(fn,n){let q=0;for(let i=0;fn(i)<=n;i+=2)q+=i;return q}
    const saved=capture(f);
    for(let t=0;t<64;t++){
        const n=t*11;
        print(n,sum(-t,n,2,t,poly),pair(n,poly,shift),saved(n),guard(shift,n));
    }
    for(const start of [-0,0,-2,1,2,5.25]){
        for(const x of [-0,0,1,Number.MAX_SAFE_INTEGER,-(2**54),NaN,Infinity,0.125]) {
            print(start,x,sum(start,285,3,x,poly),sum(start,285,3,x,neg));
        }
    }
    let hits=0;
    const proxy=new Proxy(poly,{apply(f,t,args){hits++;return args[0]+5}});
    print(sum(0,200,1,0,proxy),pair(200,proxy,shift),capture(proxy)(200),guard(proxy,200),hits);
    const obj={valueOf(){hits++;return 1}};
    print(sum(1,300,1,obj,poly),hits);
    globalThis.compute=poly;
    function named(n){let q=-1;for(let i=2;i<n;i+=3)q+=compute(i);return q}
    for(let t=0;t<50;t++)print(named(100+t));
    Object.defineProperty(globalThis,"compute",{get(){hits++;return hits%2?shift:neg},configurable:true});
    print(named(350),hits);
    delete globalThis.compute;
    try{named(350)}catch(e){print(e.name,hits)}
    try{sum(0,120,1,0,x=>{if(x===71)throw x;hits++;return x})}catch(e){print(e,hits)}
    try{sum(0,120,1,0,5)}catch(e){print(e.name)}
})();
