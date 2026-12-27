// Keep stale optimized code alive across relinking, shape growth, and getters.
(function () {
    function primitive(p, value) {
        const read = Function("x","return x.beacon");
        const read2 = Function("x","return x.beacon");
        let hits=0;
        for(let i=0;i<240;i++) if(read(value)===undefined) hits++;
        Object.prototype.beacon=11;
        for(let i=0;i<240;i++) hits+=read2(value);
        print(typeof value,hits,read(value),read2(value));
        Object.prototype.beacon=14;
        print(read(value),read2(value));
        const prior=Object.getPrototypeOf(p);
        Object.setPrototypeOf(p,{beacon:17});
        print(read(value),read2(value));
        Object.setPrototypeOf(p,null);
        print(read(value),read2(value));
        Object.setPrototypeOf(p,prior);
        Object.defineProperty(p,'beacon',{configurable:true,get(){
            "use strict";
            if (this!==value) throw Error("primitive");
            return ++hits;
        }});
        print(read(value),read2(value));
        delete p.beacon;
        print(read(value),read2(value));
        for(let j=0;j<120;j++)Object.prototype["key"+j]=j;
        print(read(value),read2(value));
        for(let j=0;j<120;j++)delete Object.prototype["key"+j];
        delete Object.prototype.beacon;
        print(read(value),read2(value));
    }
    for(const [p,x] of [[String.prototype,"hi"],[Number.prototype,42],
        [Boolean.prototype,true],[Symbol.prototype,Symbol.iterator],[BigInt.prototype,5n]]) {
        primitive(p,x);
    }
    function test(depth) {
        const chain=[Object.create(null)];
        chain[0].beacon=29;
        for(let i=1;i<=depth;i++) chain.push(Object.create(chain[i-1]));
        const obj=chain[depth];
        obj.token=47;
        const read=Function("o","return o.beacon");
        const missing=Function("o","return o.north");
        let hits=0;
        for(let i=0;i<300;i++) hits+=read(obj)+(missing(obj)===undefined);
        const mid=chain[depth>>1];
        mid.north=22;
        mid.beacon=21;
        print(depth,hits,read(obj),missing(obj));
        delete mid.north;
        delete mid.beacon;
        print(read(obj),missing(obj));
        Object.setPrototypeOf(mid,{get beacon(){return this.token;},north:"ice"});
        print(read(obj),missing(obj));
        Object.setPrototypeOf(mid,chain[(depth>>1)-1]);
        print(read(obj),missing(obj));
        Object.defineProperty(chain[0],"beacon",{get(){return this.token+1;}});
        print(read(obj),missing(obj));
    }
    for (let depth of [2,4,6,8,10,12,13,18]) test(depth);
})();
