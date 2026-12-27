(function () {
    "use strict";
    const bytes = readbuffer("src/wasm/testdata/imports.wasm");
    const cases = [0,-0,1,-1,2147483647,-2147483648,2147483646,-2147483647,65537,-65537,4095,4096];
    const ops = [
        (x,y) => (9007197090488318+x+y*y)|0,
        (x,y) => ((x>>>0)*2097151+y)|0,
        (x,y) => ((x>>>0)*2097152+y)|0,
        (x,y) => ((x>>>0)*2097152+y+0.125)|0,
        (x,y) => (x*4194303-y)|0,
        (x,y) => (x*4194304-y)|0,
        (x,y) => ((x|0)+4294967297-(y>>>0))|0,
        (x,y) => ((x >>> y)*31 + (y>>>x)) ^ (x << y),
        (x,y) => (-(x+y)*5+2147483648)|0,
        (x,y) => (x+y+9007199254740991)|0,
        (x,y) => (((x+y)|0)*3+((x+y)>>>0))>>>0,
        (x,y) => (x*y+x-y)|0,
        (x,y) => ((x||0)*65536)^y,
        (x,y) => (x*31 + y*y)|0,
        (x,y) => ((x>>>0)+(y>>>0)*y)|0,
        (x,y) => (x-y*y*y)|0,
        (x,y) => (x+y*0.5)|0,
        (x,y) => (x+((y*y)|0))|0,
    ];
    for (const op of ops) {
        const mod = new WebAssembly.Module(bytes);
        const fn = new WebAssembly.Instance(mod,{env:{op}}).exports;
        for(let i=0;i<80;i++){fn.pair(-i,i); fn.constant(); fn.fold(i,12)}
        for (const x of cases) {
            const row=cases.map(y=>fn.pair(x,y));
            for(let i=0;i<cases.length;i++)if(row[i] !== (op(x,cases[i])|0))throw Error("pair");
            print(row.join());
        }
        const values=[];
        for(const n of [1,2,31,32,128,255,512,4094,4095,4096,4097,8192]){
            const x=fn.fold(-2147483648,n);
            let check=-2147483648;
            for(let j=n;j>0;--j)check=op(check,j)|0;
            if(x!==check)throw Error("fold "+n);
            values.push(x);
        }
        for(const n of [4095,4096,1,8192,512]){
            let x=fn.fold(2147483647,n);
            let check=2147483647;
            for(let j=n;j>0;--j)check=op(check,j)|0;
            if(x!==check)throw Error("upper fold "+n);
            values.push(x);
        }
        print(fn.constant(),values.join());
    }
})();
