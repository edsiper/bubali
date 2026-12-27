// Fully dynamic argument forwarding. Test both the numeric cases and
// the first change to every read that the caller might have inlined.
(function () {
    "use strict";
    const inputs=[-7,0,-0,3.5,NaN,Infinity,-Infinity,"-9",false,null,undefined,
        {valueOf(){print("coercion");return -2;}},1n,Symbol("s")];
    const forms=["op.apply(undefined,arguments)","Math[NAME].apply(null,arguments)",
        "Reflect.apply(op,null,arguments)","Reflect.apply(Math[NAME],null,arguments)",
        "op(...arguments)","Math[NAME](...arguments)"];
    for (const method of ["abs","floor","fround","sign","min","max","hypot","imul","pow"]) {
        const unary=Math[method].length===1;
        for(const form of forms) {
            const expr=form.replace("NAME",JSON.stringify(method));
            const f=Function("op",'"use strict";function wrap(){return '+expr+
                '}return function outer(x){return wrap('+(unary?"x":"x,3")+')}')(Math[method]);
            for(let j=0;j<90;++j)f(-j);
            for (const x of inputs) {
                try {const r=f(x);print(method,form,Object.is(r,-0)?"-0":r);}
                catch(e){print(method,form,e.name);}
            }
        }
    }
    let active=Math.min;
    function helper(){return active.apply(null,arguments);}
    function invoke(x,y){return helper(x,y);}
    for(let i=0;i<100;++i)invoke(-i,i);
    for(const op of [Math.max,Math.min,Math.imul,Math.abs,(x,y)=>x-y,undefined]){
        active=op;
        try {print("changing",invoke(3,4));}catch(e){print(e.name);}
    }
    const log=[];
    const holder={f:Math.max};
    function lookup(){return holder.f.apply(null,arguments);}
    function lookupOuter(x,y){return lookup(x,y);}
    for(let i=0;i<100;++i)lookupOuter(-i,i);
    Object.defineProperty(holder,"f",{get(){log.push("get");return Math.min;}});
    print(lookupOuter(2,3),log.join());
    const negate=Math.abs;
    function viaApply(){return negate.apply(null,arguments);}
    function callApply(x){return viaApply(x);}
    for(let i=0;i<100;++i)callApply(i);
    Object.defineProperty(negate,"apply",{configurable:true,get(){
        log.push("method");
        return function(t,args){log.push(t===null,this===negate,args.length);return args[0]+4;};
    }});
    try{print(callApply(-9),log.join());}finally{delete negate.apply;}
    function reflect(){return Reflect.apply(negate,undefined,arguments);}
    function callReflect(x){return reflect(x);}
    for(let i=0;i<100;++i)callReflect(i);
    const original=Reflect.apply;
    Reflect.apply=function(f,t,args){log.push("reflect",f===negate,t===undefined);return args[0]+18;};
    try{print(callReflect(-5),log.join());}finally{Reflect.apply=original;}
    function spread(){return Math.imul(...arguments);}
    function callSpread(x,y){return spread(x,y);}
    for(let i=0;i<100;++i)callSpread(i,i);
    const proto=Object.getPrototypeOf([][Symbol.iterator]()),next=proto.next;
    let steps=0;
    proto.next=function(){
        ++steps;
        const item=next.call(this);
        if(!item.done)item.value+=10;
        return item;
    };
    let r;
    try{r=callSpread(2,3);}finally{proto.next=next;}
    print("spread",r,steps);
    function other(){return Math.min.apply(null,arguments);}
    function callback(f,x,y){return f(x,y);}
    for(let i=0;i<100;i++)callback(other,i,i);
    print(callback((x,y)=>x+y,2,4));
    const bad={valueOf(){log.push("number");throw new RangeError("bad");}};
    try{callback(other,bad,bad);}catch(e){print(e.name,log.join());}
})();
var mathForwardReceiver;
function mathForwardInner(){return Math.abs.apply(mathForwardReceiver,arguments);}
function mathForwardTop(x){return mathForwardInner(x);}
for(let i=0;i<80;++i)mathForwardTop(i);
print(mathForwardTop(-5));
