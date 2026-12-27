// Unaligned native loads and stores, all byte orders, and slow coercions.
var current;
(function () {
    function value(x) {return Object.is(x,-0) ? "-0" : String(x)}
    function trial(f,...args) {try{return value(f(...args))}catch(e){return e.name}}
    for (const kind of ["Int8","Uint8","Int16","Uint16","Int32","Uint32","Float16","Float32","Float64","BigInt64","BigUint64"]) {
        let wide=kind.startsWith("Big"), width=parseInt(kind.match(/[0-9]+/)[0],10)/8;
        let inputs=wide ? [1n,-1n,0n,((1n<<64n)-1n),-((1n<<102n)+901n),(1n<<100n)+21n] :
            [0,-0,1,-1.5,512.5,-65942,0x7fffffff,0x8000ffff,132.625,Infinity,-Infinity,1e-30,3.402823e38,Number.MIN_VALUE];
        current=new DataView(new ArrayBuffer(34),3,26);
        const get=Function("i","le","return current.get"+kind+"(i,le)");
        const set=Function("i","x","le","return current.set"+kind+"(i,x,le)");
        const read=Function("d","i","le","return d.get"+kind+"(i,le)");
        const write=Function("d","i","x","le","return d.set"+kind+"(i,x,le)");
        for(let i=0;i<64;++i){
            set(i%18,inputs[0],i&1);
            write(current,i%18,inputs[0],i&1);
            read(current,1,i&1);get(1,i&1);
        }
        for(let le of [false,true]){
            let i=1;
            for(let x of inputs){
                set(i,x,le);
                const bytes=Array.from(new Uint8Array(current.buffer,3+i,width)).join();
                print(kind,le,value(x),bytes,value(get(i,le)),value(read(current,i,!le)));
                write(current,26-width,x,!le);
                print(value(get(26-width,!le)),value(read(current,26-width,le)));
                ++i;
            }
        }
        print(kind,new Uint8Array(current.buffer,0,3).join(),new Uint8Array(current.buffer,29).join());
        for(let i of [-1,27-width,1.5,Infinity,2**35,undefined])print(kind,i,trial(get,i),trial(set,i,inputs[2]));
        print(trial(set,1,wide?1:1n));
        current.buffer.transfer();
        print(trial(get,1),trial(set,1,inputs[1]),trial(read,current,0));
    }
    function put(d,i,x,l){return d.setInt32(i,x,l)}
    function take(d,i,l){return d.getInt32(i,l)}
    const buffer=new ArrayBuffer(36,{maxByteLength:96});
    const lengthTracking=new DataView(buffer,2),fixed=new DataView(buffer,4,12);
    for(let i=0;i<65;++i){
        put(lengthTracking,6,i,true);take(fixed,4,true);
    }
    for(let bytes of [24,16,15,7,2,0,24,48]){
        buffer.resize(bytes);
        print(bytes,trial(put,lengthTracking,6,42,true),trial(take,fixed,4,true),trial(take,lengthTracking,6,true));
    }
    let order="";
    let pos={valueOf(){order+="i";return 8}};
    let x={valueOf(){order+="x";buffer.resize(4);return 72}};
    print(trial(put,lengthTracking,pos,x,true),order);
    const shared=new DataView(new SharedArrayBuffer(24));
    print(trial(put,shared,2,257,true),trial(take,shared,2,false));
    const fake={getInt32(i){order+="r";return 99},setInt32(i,x){order+="w";return i+x}};
    print(trial(take,fake,28),trial(put,fake,2,3),order);
    function store(i,v){current.setUint16(i,v,false)}
    function fetch(i){return current.getUint16(i,false)}
    current=new DataView(new ArrayBuffer(18),2,9);
    for(let i=0;i<80;++i){store(0,i);fetch(0)}
    let initial=current;
    let arg={valueOf(){order+="a";current=new DataView(new ArrayBuffer(16));return 77}};
    store(1,arg);
    print(order,initial.getUint16(1),fetch(1));
    let index={valueOf(){order+="d";current.buffer.transfer();return 1}};
    print(trial(fetch,index),order);
})();
