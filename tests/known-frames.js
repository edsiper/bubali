// Fixed and dynamically sized frames share the same stack. Reserve
// different numbers of locals in independently compiled call sites.
(function () {
    function record(v) {
        if (v<0) throw {v};
        return v;
    }
    for(let width=0;width<=36;width++){
        const declarations=Array.from({length:width},(_,i)=>"let x"+i+"={v:n+"+i+"};").join("");
        const total=Array.from({length:width},(_,i)=>"+x"+i+".v").join("");
        const build=Function("cb",`
            function read(n){
                ${declarations}
                let t;
                try { t=cb(n) } catch (e) { t=e.v*2 }
                return t ${total} + this.offset;
            }
            return function run(self,n){
                const left={k:n*3}, right={k:n*5};
                const value=self.read(n);
                return value+left.k+right.k;
            }.bind(null,{offset:17,read:read});
        `);
        const call=build(record);
        let sum=0;
        for(let i=0;i<160;i++)sum+=call(i%15-2);
        print(width,sum,call(-3),call(11));
    }
    function nested(a,n) {
        const left={v:a}, right={v:a+n};
        if(n===0) return a;
        const result=nested(a+n,n-1);
        return left.v + result + right.v;
    }
    for(let i=1;i<=120;i++)print(nested(i,i));
})();

