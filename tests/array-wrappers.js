// JavaScript methods may delegate an operation to a different backing
// array on each call. Check results, access order and the array length.
(function () {
    "use strict";
    class Container {
        constructor(){ this.store=[]; }
        append(v){ return this.store.push(v); }
        put(v){ this.store.push(v); }
        take(){ return this.store.pop(); }
        discard(){ this.store.pop(); }
    }
    function step(q,v) {
        const a=q.append(v), b=q.put(false), c=q.discard(), d=q.take();
        return [a,b,c,d===v].join("/");
    }
    const queue=[new Container(),new Container(),new Container()];
    for(let i=0;i<250;++i){
        const item=queue[i%3],value={n:i};
        if((i&7)===1)item.store=[i];
        print(i,step(item,value),item.store.length);
    }
    const target={store:[],append:Container.prototype.append,take:Container.prototype.take,
        put:Container.prototype.put,discard:Container.prototype.discard};
    print("borrow",step(target,null));
    const log=[];
    const save=target.store;
    Object.defineProperty(target,"store",{get(){log.push("read");return save;}});
    print(step(target,"now"),log.join());
    const variants=[
        ()=>[1,2,3], ()=>Array(2), ()=>Object.seal([1,2]), ()=>Object.freeze([2]),
        ()=>Object.preventExtensions([4]), ()=>Object.defineProperty([1],"length",{writable:false}),
        ()=>Object.defineProperty([1],0,{get(){log.push("get");return 13;}}),
        ()=>new Proxy([1,2],{
            get(t,k,r){log.push("read:"+String(k));return Reflect.get(t,k,r);},
            set(t,k,v,r){log.push("write:"+String(k));return Reflect.set(t,k,v,r);},
            deleteProperty(t,k){log.push("delete:"+String(k));return Reflect.deleteProperty(t,k);}
        }),
        ()=>({0:5,length:1,push:Array.prototype.push,pop:Array.prototype.pop}),
        ()=>{const a=[3];a.push=a.pop=function(){log.push(this===a,arguments.length);return 99;};return a;},
        ()=>{const a=new Array(1),p=Object.create(Array.prototype);
            Object.defineProperty(p,0,{get(){log.push("inherited");return 85;}});
            Object.defineProperty(p,1,{set(x){log.push("setter",x);}});
            return Object.setPrototypeOf(a,p);},
        ()=>{const a=[3];for(const name of ["push","pop"])Object.defineProperty(a,name,{
            get(){log.push("method",name);return Array.prototype[name];}
        });return a;},
        ()=>null
    ];
    for(const op of ["push","pop"])for(const field of [false,true])for(const ret of [false,true]) {
        for(const make of variants) {
            const receiver=field?"obj.store":"obj";
            const inner=(ret?"return ":"")+receiver+"."+op+"("+(op==="push"?"value":"")+")";
            const test=Function('"use strict";function wrapper(obj,value){'+inner+
                '}return function invoke(input,value){return wrapper(input,value)}')();
            const wrap=a=>field?{store:a}:a;
            for(let j=0;j<90;j++)test(wrap([j]),j);
            log.length=0;
            const a=make();
            let result;
            try {result=test(wrap(a),88);}catch(e){result=e.name;}
            print(op,field,ret,result,a===null?"null":a.length,log.join());
        }
    }
    // Mutation of the prototype during argument evaluation must be seen
    // by the wrapper, even if its caller already loaded the JS function.
    function add(a,x){return a.push(x);}
    function invoke(a,f){return add(a,f());}
    const a=[];
    for(let i=0;i<100;i++)invoke(a,()=>i);
    const original=Array.prototype.push;
    let n;
    try {n=invoke(a,()=>{Array.prototype.push=function(x){return this.length+x;};return 7;});}
    finally {Array.prototype.push=original;}
    print("changed prototype",n,a.length);

    // Exercise spare slots after truncating shared numeric literals, then
    // cross the embedded capacity and read through a dependent prototype.
    function literal(){return [1,2,3,4,5,6];}
    function appendTo(list,item){return add(list,item);}
    function inherited(list){return list[2];}
    const token={x:11};
    for(let i=0;i<120;i++)appendTo([i],token);
    for(const list of [[1,2,3,4],literal()]){
        list.length=2;
        const view=Object.create(list);
        for(let i=0;i<120;i++)inherited(view);
        print(appendTo(list,token),inherited(view)===token,list[2]===token);
        for(let i=0;i<10;i++)appendTo(list,i);
        print(list.length,list[2].x,list.pop(),literal().join());
    }
})();

// A packed receiver may be followed by a hole, an overridden method
// or a proxy. Neither a failed guard nor a resumed call may repeat work.
(function () {
    let checks = 0, gets = 0, total = 0;
    function take(a) { return a.pop(); }
    function check(a) { ++checks; return Array.isArray(a); }
    for (let i = 0; i < 800; ++i) {
        const a = [0, i];
        if (check(a)) total += take(a);
    }
    const inherited = Object.create(Array.prototype, {
        1: { get() { ++gets; return 42; } }
    });
    const hole = Object.setPrototypeOf([1, ,], inherited);
    print(total, take([]), take(hole), hole.length, gets);
    const own = [3];
    own.pop = function() { ++gets; return this[0] + 1; };
    print(take(own), own.length, take([9]), gets);
    const p = Proxy.revocable([], {});
    print(check(p.proxy), check(Object.create([])), check({}), check(null));
    p.revoke();
    try { check(p.proxy); } catch (e) { print(e.name, checks); }
    const locked = Object.freeze([5]);
    try { take(locked); } catch (e) { print(e.name, locked.length, locked[0]); }
})();
