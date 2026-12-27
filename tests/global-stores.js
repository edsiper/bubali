// Identical writes to a global slot can stop being identical at any
// point, including between resolving a reference and evaluating the RHS.
function repr(x){return Object.is(x,-0)?"-0":typeof x+" "+String(x)}
const vals=[-0,0,1,8,NaN,Infinity,-Infinity,2**54,1.25,true,false,undefined,null,
            "str","",9n,Symbol("x"),{},[2,3]];
let lexical=0;
for(let j=0;j<vals.length;j++){
    const before=vals[j],after=vals[(j+1)%vals.length];
    for(const strict of ["","'use strict';"]){
        const set=Function("v",strict+"return live=v");
        const local=Function("v",strict+"return lexical=v");
        globalThis.live=lexical=before;
        for(let i=0;i<100;i++){set(before);local(before)}
        print(repr(set(after)),repr(live),repr(local(after)),repr(lexical));
        for(const v of vals)print(repr(set(v)),repr(live),repr(local(v)),repr(lexical));
        delete globalThis.live;
    }
}
for(const strict of ["","'use strict';"]){
    for(const kind of ["keep","setter","remove","lock","mutate","throw"]){
        let count=0,events=[],armed=false;
        const set=Function("rhs",strict+"return output=rhs()");
        globalThis.output=17;
        function rhs(){
            count++;
            if(armed) {
                switch(kind) {
                    case "setter":Object.defineProperty(globalThis,"output",{get(){events.push("g");return 18},set(v){events.push("s",v)},configurable:true});break;
                    case "remove":delete globalThis.output;break;
                    case "lock":Object.defineProperty(globalThis,"output",{writable:false,configurable:true});break;
                    case "mutate":globalThis.output=5;break;
                    case "throw":throw RangeError("stop");
                }
            }
            return 17;
        }
        for(let i=0;i<130;i++)set(rhs);
        armed=true;
        try {events.push(set(rhs))}catch(e){events.push(e.name)}
        events.push(globalThis.output);
        print(strict,kind,count,events.join(","));
        delete globalThis.output;
    }
}
