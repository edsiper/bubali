// Re-enter optimized callees after closure changes, throw, OSR, and callbacks.
(function(){
    function make(seed) {
        return function (x,y,cb) {
            "use strict";
            let n=0;
            for (let j=0;j<4;++j) n+=seed+j;
            if(x<0) throw new RangeError("negative " + seed);
            if (x===0) try { cb(x); } catch(err) { n+=err.value; }
            return [n,x+y,arguments.length,this===undefined,typeof this,cb(seed)].join(",");
        };
    }
    let a=make(8), b=make(10), log=[];
    function invoke(f,x,cb) { try {return f(x,11,cb)} catch(e){return e.name+" "+e.message} }
    function dispatch(obj,x,cb){return obj.method(x,12,cb)}
    function adjust(x){if (x===0)throw {value:41};return x*12;}
    function special(x,y,cb){return cb(x-y)}
    let o={method:a};
    for(let j=0;j<80;j++){invoke(a,j,adjust); dispatch(o,j,adjust);}
    for(let j=0;j<100;j++) {
        let f=j&1?a:b;
        o.method=f;
        const i=j%11-2;
        print(invoke(f,i,adjust),dispatch(o,j%8,adjust));
    }
    print(invoke(special,5,adjust),invoke(a,"7",adjust));
    const proxy = new Proxy(a,{apply(target,that,args){log.push("once");return Reflect.apply(target,13,args)}});
    print(invoke(proxy,2,adjust),log);
    let before=Number.prototype.testCall;
    try {
        Number.prototype.testCall=a;
        function plus(x){return x.testCall(3,4,adjust)}
        for(let i=0;i<90;i++) plus(i);
        print(plus(1));
        Number.prototype.testCall=function(x,y,cb){return typeof this + "-" + (this+x+y)};
        print(plus(1));
    } finally {
        if(before===undefined) delete Number.prototype.testCall;
        else Number.prototype.testCall=before;
    }
    function first(x,y) {
        let result=0;
        for(let i=0;i<3;i++) result+=x+y;
        return [result,arguments.length,arguments[5],arguments[9],this===globalThis].join();
    }
    function ten(y) { return first(5,y,7,8,9,10,11,12,13,y+2); }
    for (let i=0;i<60;i++) ten(i);
    print(ten(26),ten("s"));
    function sub(f,n) { return f(n); }
    function visit(n) { if(n<1)return this===globalThis?7:0;return sub(visit,n-1)+1; }
    for(let j=0;j<50;j++)visit(5);
    print(visit(24));
    function producer(cb,n) {
        let x=[];
        for (let i=0; i<n; ++i) x.push({i:i});
        let t=cb(x);
        return x[0].i + t + x[n-1].i;
    }
    function update(x){x[0].i+=3; return x.length;}
    function run(n){return producer(update,n)}
    for(let j=0;j<100;j++)print(run(j+1));
})();
