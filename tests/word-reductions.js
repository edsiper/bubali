// Compare bounded, order-sensitive 32-bit reductions to ordinary JS.
// A multiple of 2^32 may be dropped only at an explicit word operation.
(function () {
    "use strict";
    const forms=[
        "(a+v)|0","(a-v)>>>0","(v+a)>>>0","(a*v)|0",
        "a^v","a|v","a&v","Math.imul(a,v)","Math.imul(v,a)",
        "(Math.imul(a,31)+v)|0","(v+Math.imul(-17,a))>>>0",
        "(Math.imul(a,4294967293)-v)>>0","(a*1048576+v)|0",
        "(a*2097153+v)>>>0","(a*0.5+v)|0","Math.imul(a^v,-3)",
        "(Math.imul(a+v,7)>>>0)","((a*33)^v)","(v-a)|0"
    ];
    const fmt=x=>Object.is(x,-0)?"-0":String(x);
    const seeds=[0,-0,1,-5,2**31-1,-(2**31),2**31,2**32-1,2**32,1.5,
        -0.5,2**53-1,-(2**55),NaN,Infinity,-Infinity,null,"5"];
    function run(fn,src) {
        let ref=0;
        for (let i=0;i<80;++i) ref ^= fn(src,i&3,32,i)[0];
        print("warm",ref);
        for (const seed of seeds) {
            const results=[];
            for(const n of [0,1,3,7,16,33,65]) {
                const pair=fn(src,n%3,n,seed);
                results.push(pair.map(fmt).join(":"));
            }
            print(fmt(seed),results.join("/"));
        }
        for(const bounds of [[-0,0],[33,3],[-1,6],[3.5,4],[0,4.5],[0,66]]) {
            print(...fn(src,bounds[0],bounds[1],-0).map(fmt));
        }
    }
    function build(load,expr) {
        return Function("src,start,n,a","let i=start;for(;i<n;++i){const v="+load+
            ";a="+expr+";}return [a,i]");
    }
    const values=[0,255,-128,65535,-32768,-31,3,12345678,2**31,2**32-1,5];
    for(const expr of forms) {
        print(expr);
        for(const T of [Uint8Array,Int8Array,Uint16Array,Int16Array,Uint32Array,Int32Array]){
            const data=new T(73).subarray(3,68);
            for(let i=0;i<data.length;i++)data[i]=values[i%values.length];
            print(T.name);
            const fn=build("src[i]",expr);
            run(fn,data);
            data.buffer.transfer();
            print(fn(data,0,12,-89).map(fmt).join());
        }
        for(const method of ["charCodeAt","codePointAt"]){
            const fn=build("src."+method+"(i)",expr);
            run(fn,"abcdefg/".repeat(9));
            run(fn,"a\u0000é€\uD800𝓐\uDC00".repeat(9));
        }
    }
    // After warmup, a new method must observe each iteration exactly once.
    function fold(s) {
        let t=11;
        for(let i=0;i<s.length;i++)t=(Math.imul(t,9)+s.charCodeAt(i))|0;
        return t;
    }
    for(let i=0;i<80;i++)fold("a temporary string");
    const char=String.prototype.charCodeAt, mul=Math.imul, log=[];
    String.prototype.charCodeAt=function(i){log.push(i);return 4+i;};
    Math.imul=function(a,b){log.push(a,b);return mul(a,b);};
    let result;
    try {result=fold("abcd");} finally {Math.imul=mul;String.prototype.charCodeAt=char;}
    print(result,log.join(":"));
})();
