// The actual target and the values bound to a new wrapper can change at
// every call. A valueOf hook or replacement method must run exactly once.
(function () {
    "use strict";
    const inputs=[0,-0,-4,5.25,-8.75,Infinity,-Infinity,NaN,"24",{},2n,Symbol()];
    const unary=["abs","clz32","fround","floor","sign","sqrt","trunc","round"];
    const binary=["atan2","imul","min","max","hypot","pow"];
    const show=x=>Object.is(x,-0)?"-0":String(x);
    function test(f,name) {
        for(let i=0;i<80;i++)f(-4,2);
        for(const x of inputs) {
            try {print(name,show(f(x,2)));} catch(e){print(name,e.name);}
        }
        const log=[];
        const a={valueOf(){log.push(1);return -4;}};
        const b={valueOf(){log.push(2);return 5;}};
        print(name,show(f(a,b)),log.join());
    }
    for(const method of unary.concat(binary)){
        const args=unary.includes(method)?"x":"x,y";
        const m="Math."+method;
        test(Function("x,y","return "+m+".call(null,"+args+")"),method+"Call");
        test(Function("x,y","return "+m+".bind(null)("+args+")"),method+"Empty");
        test(Function("x,y","return "+m+".bind(null,"+args+")()"),method+"Bound");
        if(args!=="x")test(Function("x,y","return "+m+".bind(null,x)(y)"),method+"First");
    }
    const original=Math.imul;
    function variable(f,x){return f(x);}
    for(let i=0;i<100;i++)variable(original.bind({},i),-3);
    const log=[];
    const make=(v)=>({valueOf(){log.push("value:"+v);return v;}});
    print(variable(original.bind({},make(-3)),make(4)),log.join());
    print(variable(Math.min.bind(null,-1,8),-2));
    print(variable(Math.max.bind(null,7),3));
    print(variable(original.bind({},9).bind({},-1),1));
    function fresh(x,y){return original.bind(undefined,x)(y);}
    for (let i=0;i<100;i++)fresh(-i,i+1);
    const oldLength=Object.getOwnPropertyDescriptor(original,"length");
    const oldName=Object.getOwnPropertyDescriptor(original,"name");
    try {
        Object.defineProperty(original,"length",{get(){log.push("length");return 2;}});
        Object.defineProperty(original,"name",{get(){log.push("name");return "multiply";}});
        print(fresh(3,5),log.join());
        print(fresh(make(2),make(4)),log.join());
    } finally {
        Object.defineProperty(original,"length",oldLength);
        Object.defineProperty(original,"name",oldName);
    }
    function through(f,x,y){return f.call(-2,x,y);}
    for(let i=0;i<100;i++)through(Math.imul,i,3);
    print(through(Math.min,-3,5));
    const proxy=new Proxy(original,{apply(t,receiver,args){print(receiver,args.join());return 42;}});
    print(through(proxy,7,6));
    original.call=function(t,x,y){print(t,x,y,this===original);return x+y;};
    try {print(through(original,1,5));} finally {delete original.call;}
})();

// Reuse numeric powers only after observing both the target and operands.
(function () {
    function twice(x, y) { return Math.pow(x, y) + (x ** y); }
    for (let i = 0; i < 512; ++i) {
        if (twice(-2, 5) !== -64 || twice(2, 5) !== 64) throw Error("sign");
        if (!Object.is(twice(-0, 3), -0) || !Object.is(twice(0, 3), 0)) throw Error("zero");
    }
    const log = [];
    function arg(x) { return {valueOf() { log.push(x); return x; }}; }
    print(twice(arg(3), arg(4)), log.join(), twice(-0, -3));
    const pow = Math.pow;
    try {
        Math.pow = (x, y) => x + y;
        print(twice(3, 4));
    } finally {
        Math.pow = pow;
    }
    print(twice(3, 4));
})();
