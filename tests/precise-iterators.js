// Exact sums across backing stores and observable changes to iterator state.
(() => {
    "use strict";
    const sum = Math.sumPrecise;
    const show = v => Object.is(v, -0) ? "-0" : String(v);
    function check(label, input) {
        try { print(label, show(sum(input))); }
        catch (e) { print(label, e.name); }
    }
    function* scalar(input) { for (let i=0; i<input.length; i++) yield input[i]; }
    const kinds = [Array, Float16Array, Float32Array, Float64Array, Int8Array, Uint8Array,
                   Uint8ClampedArray, Int16Array, Uint16Array, Int32Array, Uint32Array];
    const cases = [[], [-0], [0,-0], [NaN,-Infinity], [Infinity,-Infinity], [Infinity,1,2],
                   [2**53, 1, -(2**53)], [1e100, -1, -1e100], [1e308,1e308,-1e308],
                   [Number.MIN_VALUE, -Number.MAX_VALUE, Number.MAX_VALUE],
                   [1,2**-53,Number.MIN_VALUE], [-1,-(2**-53),-Number.MIN_VALUE]];
    let state = 81147;
    function rand() {
        state = (Math.imul(state, 1664525) + 1013904223) >>> 0;
        return state;
    }
    for (let i=0; i<80; i++) {
        const values = [];
        for (let j=0; j<13+i%17; j++) {
            const x = (rand() | 0) * (2 ** ((rand() % 2050)-1073));
            values.push(x, (rand() % 256)-128, -x);
        }
        cases.push(values);
    }
    for (const ctor of kinds) {
        let n = 0;
        for (const raw of cases) {
            const a = ctor === Array ? raw.slice() : ctor.from(raw);
            const value = sum(a), slow = sum(scalar(a));
            if (!Object.is(value, slow)) throw Error("iterator mismatch "+ctor.name+":"+n);
            print(ctor.name,n++,show(value));
            if (ctor !== Array && a.length > 0) check("sub",a.subarray(1));
        }
    }
    for (const input of [[1,2,3], new Float32Array([2,3,4]), new Set([3,4,5]),
                         new Map([[1,7],[2,8],[3,9]]).values()]) {
        const it = input[Symbol.iterator]();
        print("skip", it.next().value);
        check("remaining",it);
        print("exhausted",it.next().done,show(sum(it)));
    }
    const set = new Set([1,2,3,4]);
    set.delete(3);
    check("deleted", set);
    const map = new Map([[3,7],[4,9],[2,11]]);
    map.delete(4);
    check("keys", map.keys());
    check("values", map.values());
    check("big",new BigInt64Array([1n,0n]));
    check("emptyBig",new BigUint64Array([]));
    check("shared",new Int32Array(new SharedArrayBuffer(32)).fill(-17));
    const buf = new ArrayBuffer(32,{maxByteLength:128});
    const tracking = new Float64Array(buf,8), fixed = new Float64Array(buf,8,2);
    tracking.set([3.5,4.5,5.5]);
    check("offset",fixed);
    buf.resize(16);
    check("tracking",tracking);
    check("too short",fixed);
    buf.resize(56);
    check("longer",tracking);
    structuredDetach();
    function structuredDetach() {
        const first = tracking.values();
        buf.transfer();
        check("detached iterator",first);
        check("detached",tracking);
    }
    const a = [4, , 6, 7], trace = [];
    Object.defineProperty(a,1,{get(){trace.push("getter"); a[2]=100; return 5;}});
    check("accessor",a);
    const bad = [1,2,{},5].values();
    bad.return = function() { trace.push("close:"+this.next().value); throw 1; };
    check("close",bad);
    for (const x of [[1,2],new Uint8Array([3,4]),new Set([5,6])]) {
        x[Symbol.iterator] = function*(){trace.push("custom");yield 42; yield -11;};
        check("custom",x);
    }
    const saved = [5,6,7].values();
    const redirect = new Uint8Array([1]);
    redirect[Symbol.iterator] = function(){trace.push(saved.next().value);return saved;};
    check("redirect",redirect);
    print("done",saved.next().done);
    const proto = Object.getPrototypeOf([].values());
    const next = proto.next;
    proto.next = function(){
        const r = next.call(this);
        trace.push(r.done);
        if(!r.done) r.value *= 2;
        return r;
    };
    try {
        check("patched",[1,2,3]);
        check("patched",new Float32Array([0.25,0.5]));
    } finally { proto.next = next; }
    print(trace.join());
})();

(function () {
    function read(a,stop) {
      let sum=0;
      for(const v of a){sum+=v;if(stop)break}
      return sum;
    }
    let a=[1,2,4],log=[],hits=0,total=0;
    for(let j=0;j<400;j++)total+=read(a,false);
    const proto=Object.getPrototypeOf(a.values()),next=proto.next;
    proto.return=function(){log.push("close",next.call(this).value);return {}};
    log.push(total,read(a,true));
    delete proto.return;
    Object.defineProperty(proto,"next",{configurable:true,get(){hits++;return next}});
    log.push(read(a,false),hits);
    Object.defineProperty(proto,"next",{configurable:true,value:next,writable:true});
    Object.defineProperty(a,Symbol.iterator,{configurable:true,get(){hits++;return function(){return [9,8].values()}}});
    log.push(read(a,false),hits);
    delete a[Symbol.iterator];
    log.push(read(a,false),hits);
    const desc=Object.getOwnPropertyDescriptor(Array.prototype,Symbol.iterator);
    Object.defineProperty(Array.prototype,Symbol.iterator,{configurable:true,get(){hits++;throw 41}});
    try{read(a,false)}catch(e){log.push(e,hits)}finally{Object.defineProperty(Array.prototype,Symbol.iterator,desc)}
    print(log.join());
})();

(function () {
    function add(s,input){s.calls++;return Math.sumPrecise(input)}
    function work(s,input,n){let sum=0;for(let i=0;i<n;i++)sum+=add(s,input);return sum}
    const s={calls:0},a=[2**75,1,-(2**75)],v=new Uint32Array([4294967295,13]),set=new Set([2,3,4]),log=[];
    let last;
    for(let i=0;i<500;i++)last=work(s,v,2);
    log.push(last,work(s,a,1),work(s,set,1),s.calls);
    v[0]=17;
    set.delete(3);set.add(19);
    log.push(work(s,v,1),work(s,set,1),s.calls);
    const p=Object.getPrototypeOf(v),base=Object.getPrototypeOf(p);
    const foreign=Object.create(base);
    Object.defineProperty(foreign,Symbol.iterator,{get(){log.push("proto",s.calls);return function(){return [17,19].values()}}});
    Object.setPrototypeOf(p,foreign);
    try{log.push(work(s,v,1))}finally{Object.setPrototypeOf(p,base)}
    const d=Object.getOwnPropertyDescriptor(base,Symbol.iterator);
    Object.defineProperty(base,Symbol.iterator,{configurable:true,get(){log.push("typed",s.calls);return function(){return [5,9].values()}}});
    try{log.push(work(s,v,1))}finally{Object.defineProperty(base,Symbol.iterator,d)}
    let it=[13,11].values();
    set[Symbol.iterator]=function(){log.push("set",s.calls);return it};
    log.push(work(s,set,1),it.next().done);
    Object.defineProperty(a,1,{get(){log.push("one",s.calls);return 26}});
    log.push(work(s,a,1));
    const nextProto=Object.getPrototypeOf(it),next=nextProto.next;
    nextProto.next=function(){const r=next.call(this);if(!r.done)r.value++;return r};
    try{log.push(work(s,v,1))}finally{nextProto.next=next}
    const old=Math.sumPrecise;
    Math.sumPrecise=x=>{log.push(s.calls,x===v);throw 89};
    try{work(s,v,1)}catch(e){log.push(e,s.calls)}finally{Math.sumPrecise=old}
    print(log.join());
})();

(function () {
    const v=new Float64Array([-0,-0]), a=[3,5], log=[];
    function total(x){return Math.sumPrecise(x)}
    let last;
    for(let i=0;i<500;i++)last=total(v);
    log.push(Object.is(last,-0),Object.is(total(new Uint16Array(0)),-0));
    const proto=Object.getPrototypeOf(v.values());
    const next=proto.next;
    let calls=0;
    Object.defineProperty(proto,"next",{configurable:true,get(){++calls;return function(){let r=next.call(this);if(!r.done)r.value+=7;return r}}});
    try{log.push(total(v),total(a),calls)}finally{Object.defineProperty(proto,"next",{configurable:true,writable:true,value:next})}
    const numbers=new Set([1,"bad",13]);
    const owner=Object.getPrototypeOf(numbers.values());
    owner.return=function(){log.push("close",this.next().value);return {}};
    try{total(numbers)}catch(e){log.push(e.name)}finally{delete owner.return}
    print(log.join());
})();
