// Eval spelling in text, nested functions, property names and strings
// does not introduce dynamic bindings in the containing function.
(function () {
    function evaluate(target) {
        const comments = "eval(\"var ignored = 1\")";
        function evaluateInner(x) {
            const prior=()=>[typeof dynamicName,x];
            (e\u0076al)("var dynamicName = 40+x;");
            return prior;
        }
        const f = evaluateInner(target);
        const tokens = /eval/.test(comments);
        return [f(),tokens,typeof dynamicName,typeof ignored];
    }
    function method(x) {
        const obj = {[eval("var marker=x+2; 'read'")]() {
            eval("var marker=19");
            return marker;
        }};
        return [marker,obj.read(),marker];
    }
    const param=(x=eval("var a=45; 0"),y=()=>a)=>{
        eval("var a=11;");
        return [x,y(),a];
    };
    function enclosing(k) {
        let f;
        if(k&1){
            f=(x=eval("var local=k; local"))=>[x,local];
        }else{
            f=(x)=>{eval("var local=k*2;");return [x,local]};
        }
        return [f(),typeof local];
    }
    function shadow(k) {
        function local(eval){return (eval)("var total=1;"),typeof total}
        function fallback(k) {
            const check=()=>typeof late;
            const before=check();
            if(k) eval("var late=k+1;");
            return [before,check(),k?late:0];
        }
        return [local(x=>x),fallback(k)];
    }
    for(let i=0;i<180;i++){
        const results=[evaluate(i),method(i),param(),enclosing(i),shadow(i)];
        if (i%12===0 || i%17===0)print(JSON.stringify(results));
    }
    const composed = Function("k", "return { [eval('var privateName = k + 1; 3')](){return privateName} }[3]()");
    print(composed(8));
    function tagged(v) {
        let held;
        const t=`a${eval('var dynTemplate=v; held=()=>dynTemplate; 3')}`;
        return [held(),t];
    }
    print(tagged(13));
})();
