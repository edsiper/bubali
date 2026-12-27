// Compare returned values, own keys and mutations after every operation.
// Calls are kept at stable sites so the optimized paths see changing shapes.
(function () {
    "use strict";
    const sample = [1,,3,4,undefined,-0,7,8,9,10,11,12];
    function shift(a) { return a.shift(); }
    function front(a,x,y) { return a.unshift(x,y); }
    function reverse(a) { return a.reverse(); }
    function fill(a,x,y) { return a.fill("f",x,y); }
    function move(a,x,y) { return a.copyWithin(x,y,9); }
    function put(a,x) { return a.with(x,"w"); }
    function reversed(a) { return a.toReversed(); }
    function cut(a,x,y) { return a.splice(x,y,55,66); }
    function copied(a,x,y) { return a.toSpliced(x,y,55,66); }
    function removeTail(a,x) { return a.splice(x); }
    function untouched(a) { return a.splice(); }
    const funcs=[shift,front,reverse,fill,move,put,reversed,cut,copied,removeTail,untouched];
    function item(x) {
        return x === undefined ? "u" : Object.is(x,-0) ? "-0" : String(x);
    }
    function describe(a) {
        if (!Array.isArray(a)) return item(a);
        let pieces = [];
        for (let i=0;i<a.length;i++) pieces.push(Object.hasOwn(a,i) ? item(a[i]) : "_");
        return "["+pieces.join(",")+"]";
    }
    let log = [];
    function run(f,a,x,y) {
        let result;
        try { result = f(a,x,y); } catch(e) { result = e.name; }
        print(f.name,describe(result),describe(a),log.join("|"));
        log.length=0;
    }
    for (const f of funcs) {
        for(let i=0;i<100;i++) f(sample.slice(),i%6,4);
        for (const data of [[],[1],[,,],[0,,2],sample,new Array(7)]) {
            for (const x of [undefined,-Infinity,-14.5,-2,-0,1.9,4,13,Infinity,NaN,"2",null]) {
                for (const y of [undefined,0,1,3,-2,8,Infinity]) run(f,data.slice(),x,y);
            }
        }
        for (const protect of [Object.freeze,Object.seal,Object.preventExtensions]) {
            run(f,protect(sample.slice()),2,4);
            run(f,protect([1,2,3,4,5,6]),1,3);
        }
        run(f,Object.defineProperty(sample.slice(),"length",{writable:false}),1,2);
        run(f,Object.defineProperty(sample.slice(),2,{writable:false}),0,4);
        const a=sample.slice();
        const change = {valueOf(){log.push("valueOf");a.length=2;return 1;}};
        run(f,a,change,3);
        run(f,sample.slice(),{valueOf(){log.push("throw");throw new RangeError()}},6);
        const proto=Object.create(Array.prototype, {1:{
            get(){log.push("inherited");return 87;},
            set(v){log.push("set"+v);}
        }});
        run(f,Object.setPrototypeOf(sample.slice(),proto),0,3);
        const b=sample.slice();
        Object.defineProperty(b,2,{
            get(){log.push("get");b[3]=88;return 23;},
            set(v){log.push("own"+v);}
        });
        run(f,b,0,4);
        run(f,new Proxy(sample.slice(),{
            has(t,k){log.push("has"+k);return Reflect.has(t,k);},
            get(t,k,r){log.push("get"+String(k));return Reflect.get(t,k,r);},
            set(t,k,v){log.push("set"+k);return Reflect.set(t,k,v);},
            deleteProperty(t,k){log.push("delete"+k);return Reflect.deleteProperty(t,k);}
        }),0,4);
    }
    function literal() { return [4,5,6,7,8,9,10]; }
    for(const f of funcs){
        const a=literal();
        run(f,a,2,4);
        print(describe(literal()));
    }
    const a=sample.slice();
    a.constructor={get [Symbol.species](){log.push("species");return class extends Array {
        constructor(n){super(n);log.push("new "+n);}
    }}};
    run(cut,a,1,3);
    run(copied,a,1,3);
    const saved=Array.prototype.shift;
    Array.prototype.shift=function(){return "changed";};
    try {run(shift,[1,2,3]);} finally {Array.prototype.shift=saved;}
    run(shift,[4,5]);
})();
