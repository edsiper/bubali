// Actual numeric callback arguments in map-like methods are (element,
// index, array). Reducers get (accumulator, element, index, array).
(function () {
    "use strict";
    const methods=["map","filter","forEach","find","findIndex","findLast",
        "findLastIndex","every","some","reduce","reduceRight"];
    const ops=["abs","sign","clz32","trunc","imul","sqrt","pow","floor","round","fround"];
    const cases=[[],[0],[-0],[NaN,Infinity,-Infinity],[-7,5,0,-0,3,1.5,1],
        Object.freeze([3,-4,5]),["4",-7],[-2,,5],[1,2n],[0,Symbol("key")]];
    const show=x=>Array.isArray(x) ? "["+x.map(show).join(",")+"]" :
        (Object.is(x,-0)?"-0":String(x));
    for (const method of methods) {
        for (const op of ops) {
            const initial=method.startsWith("reduce") ? ", -2" : "";
            const f=Function("a","return a."+method+"(Math."+op+initial+")");
            for(let i=0;i<80;i++)f([-2,0,1,-3]);
            for(const array of cases) {
                try{print(method,op,show(f(array)));}catch(e){print(method,op,e.name);}
            }
        }
        const f=Function("a","return a."+method+"(Math.abs)");
        for(let i=0;i<80;i++)f([1,-2,3]);
        const log=[];
        const a=[-1,2,-3];
        const seen={valueOf(){log.push("convert");a[2]=7;return 5;}};
        a[1]=seen;
        Object.defineProperty(a,"constructor",{get(){
            log.push("constructor");return {get [Symbol.species](){
                log.push("species");return class extends Array{
                    constructor(n){super(n);log.push("build",n);}
                };
            }};
        }});
        const out=f(a);
        print(method,log.join(),Array.isArray(out)?Array.from(out).join():show(out));
        const p=new Proxy([-1,2,0],{get(t,k){log.push(String(k));return t[k];}});
        print(method,show(f(p)),log.join());
    }
    // The rest of the callback arguments are observable for variadic Math.
    for(const fn of [Math.min,Math.max,Math.hypot]) {
        const a=[1,2];
        a.toString=()=>{print("array",fn.name);return "5";};
        print(fn.name,a.map(fn).join(),a.reduce(fn));
    }
})();


(function () {
    function mapOps(a){
      return [a.map(Math.abs),a.map(Math.fround),a.map(Math.sqrt),a.map(Math.clz32),
              a.map(Math.trunc),a.map(Math.floor),a.map(Math.ceil),a.map(Math.imul),
              a.reduce(Math.imul,-3),a.reduceRight(Math.imul,5)].join("/")
    }
    function one(a){return 1/a.reduce(Math.imul)}
    function none(a,x){return 1/a.reduceRight(Math.imul,x)}
    for(let i=0;i<100;i++){mapOps([1,2,3,4]);one([1,2]);none([1,2],3)}
    const log=[one([-0]),none([],-0),none([],0.5),one([2**63+65536,3]),mapOps([-2.5,0.25,4,NaN])];
    const b=[2,3,{valueOf(){log.push("late");throw "stop"}}];
    try{one(b)}catch(e){log.push(e)}
    print(log.join("|"));
})();
