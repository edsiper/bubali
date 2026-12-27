(function () {
    "use strict";
    const token = {};
    const trace = [];
    function step(id,x) {trace.push(id);return x}
    function first(a,b) {return {first:a,last:b}.first}
    function second(a,b) {return {first:a,last:b}.last}
    function ordered(a,b) {return {first:step(1,a),last:step(2,b),unused:step(3,a)}.last}
    function emptyLength() {return [].length}
    function packed(a,b) {return [a,b,a,b][1]}
    function packedText(a,b) {return [a,b,a,b]["2"]}
    function constant() {return [,1,"two",,4][2]}
    function length(a,b) {return [a,,b,,].length}
    function maybe(a,b) {return [a,,b][1]}
    function hole() {return [1,,3][1]}
    function absent(a,b) {return {first:a,last:b}.someMissing}
    function accessor(a) {return {get first(){return this.second}, second:a}.first}
    function spread(a,b) {return [a,...b][1]}
    function keyed(a,b,k) {return {first:a,last:b}[k]}
    function named(a,b) {return {name:function(){}, b}.name.name}
    function later(x,cb) {return {x,k:cb()}.x}
    function branch(x,y,z) {if(z)return {x,y}.x;return [y,x][0]}
    function identity(value) {
        if(Object.is(value,-0))return "-0";
        if(value===token)return "token";
        return String(value);
    }
    for(let it=0;it<150;it++) {
        const a=it%3?it:token,b=it+2;
        trace.length=0;
        if (first(a,b)!==a || second(a,b)!==b || ordered(a,b)!==b || packed(a,b)!==b || packedText(a,b)!==a)throw Error("identity");
        if(trace.join()!=="1,2,3")throw Error("order");
        if(hole()!==undefined || absent(1,2)!==undefined || maybe(it,it)!==undefined)throw Error("missing");
        print(emptyLength(),constant(),length(a,b),accessor(b),spread(a,[b]),keyed(a,b,"last"),named(),identity(branch(a,b,it&1)));
    }
    const values=[-0,0,1,1.5,NaN,Infinity,"str",1n,Symbol("z"),true,false,null,undefined,token];
    for(const a of values)for(const b of values){
        trace.length=0;
        print(...[first(a,b),second(a,b),ordered(a,b),packed(a,b),packedText(a,b),trace.join()].map(identity));
    }
    let hit=0;
    Object.defineProperty(Array.prototype,1,{configurable:true,get(){++hit;return 71}});
    let a,b;
    try{a=hole();b=maybe(1,2)}finally{delete Array.prototype[1]}
    print(a,b,hit);
    Object.defineProperty(Object.prototype,"someMissing",{configurable:true,get(){return this.last}});
    try{print(absent(1,2))}finally{delete Object.prototype.someMissing}
    const key={toString(){trace.push("key");return "last"}};
    print(keyed(1,2,key),trace.join());
    try{later(token,()=>{throw Error("last value")})}catch(e){print(e.message)}
})();
