// Enter and leave the same wrapper with other truthy and falsy inputs.
// The optimized path must not convert objects or duplicate the write.
(function () {
    const log=[];
    const inputs=[0,1,-0,null,NaN,"x","",false,true,undefined,0n,1n,Symbol(),
        {valueOf(){throw Error("coercion");}},[],new Boolean(false)];
    const box={n:0};
    function read(a,flag) {
        a.n++;
        if(flag)return a.n;
        try{throw a.n;}catch(e){log.push(e);return -e;}
    }
    function chain(value,active) {return read(value,active);}
    function first(active){return chain(box,active);}
    function second(value,active){return chain(value,active);}
    for(let i=0;i<200;++i) {first(true);second(box,true);}
    for(const x of inputs) print(first(x),second(box,x),box.n,log.length);
    function test(flag,x) {
        if (!flag) return x;
        const value=arguments[1];
        log.push(value);
        return value;
    }
    function invoke(flag,x) {return test(flag,x);}
    for(let i=0;i<200;++i) invoke(false,i);
    for(const x of inputs) print(invoke(x,1000),log.length);
    class Fail { constructor() { log.push("entry"); throw "failed"; } }
    function choice(flag) {
        if(flag)return 3;
        try {return new Fail();} catch(e) {log.push(e);return 4;}
    }
    function wrapper(flag){return choice(flag);}
    for(let i=0;i<170;++i)wrapper(true);
    for (const x of inputs) print(wrapper(x),log.length);
    print(log.join());
})();

