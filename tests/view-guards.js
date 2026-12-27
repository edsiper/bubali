// A specialized access must validate a live global view every time.
var lookup;
(function () {
    "use strict";
    const types = [Int8Array,Uint8Array,Int16Array,Uint16Array,Int32Array,Uint32Array,Float32Array,Float64Array];
    for(let T of types) {
        const width=T.BYTES_PER_ELEMENT;
        lookup = new T(new ArrayBuffer(40*width),3*width,32);
        const get = Function("i", "return lookup[i]");
        const put = Function("i","x","lookup[i]=x");
        for(let i=0;i<80;++i){put(i&31, 0x123456*(i+1));get(i&31)}
        print(T.name,get(0),get(31),get(4),new T(lookup.buffer).slice(0,5).join());
        let order="";
        const key = { [Symbol.toPrimitive](hint){order+=hint;return "3"} };
        const value = {valueOf(){order+="V";return 513}};
        put(key,value);
        print(order,get(key),order,lookup[3]);
        for (let x of [1.25,-1,32,1e200,NaN,Infinity,-0,"01","0"]) {
            put(x,13);
            print(String(x),get(x));
        }
        // Transfer between invocations. The old view remains observable.
        const a=lookup;
        const moved=a.buffer.transfer();
        print(get(3),lookup.length);
        lookup=new T(moved,3*width,32);
        print(get(3),lookup.length);
        Object.preventExtensions(lookup);
        put(2,1023);
        print(get(2));
    }
    function train(n) {
        lookup = new Int32Array(n).fill(5);
        const read = Function("k", "return lookup[k]");
        const write = Function("k", "v", "lookup[k]=v");
        for(let i=0;i<90;++i){write(0,i);read(0)}
        return [read,write];
    }
    for (const next of [new Int32Array([6,7]),new Uint16Array([14,15]),[20,21],{0:25,1:26}]) {
        const [read,write]=train(8);
        lookup=next;
        print(read(0),read(1));
        write(1,-2);
        print(lookup[1],read(1));
    }
    {
        const [read,write]=train(8);
        let seen="";
        const base=lookup;
        let key = {toString(){seen+="K"; lookup=new Int32Array(8).fill(66); return "1"}};
        write(key, {valueOf(){seen+="V";return 123}});
        print(seen,base[1],lookup[1],read(1));
    }
    {
        const [read,write]=train(8);
        const source=lookup;
        let seen=0;
        const key = { [Symbol.toPrimitive]() { ++seen;source.buffer.transfer();return "0"} };
        print(read(key),seen,lookup.length);
        write(0, {valueOf(){++seen;return 7}});
        print(seen,lookup[0]);
    }
    {
        // The image on the stack must keep guarding accesses across a call.
        lookup=new Int32Array(4).fill(3);
        function callback(i) { if(i) lookup.buffer.transfer() }
        function readAfter(i) { const before=lookup[1];callback(i);return [before,lookup[1]].join("/") }
        for(let i=0;i<40;++i) readAfter(0);
        print(readAfter(1),lookup.length);
    }
})();
