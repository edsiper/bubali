(function () {
    function score(state, item) {
        return state.root.point.x * item.weight + state.bias;
    }
    function move(state, item) {
        item.weight = state.root.point.x;
        return state.bias;
    }
    function make(state) {
        return (item) => state.root.point.x + item.weight;
    }
    function call(f, item) { return f(item); }
    const first = {root:{point:{x: 11}},bias:-12};
    const second = {root:{point:{hidden:0,x:21}},bias:9};
    const f = make(first), g = make(second);
    const item = {weight:3};
    for (let i=0; i<200; i++) {
        move(first, item);
        score(first,item);
        call(f,item);
    }
    let trace=[];
    function see(o,k){return {get x(){trace.push(k);return o.x}}}
    const point = {x:31};
    const offset = {y:1,z:-1,x:17};
    const initial = {x:1};
    const chain = Object.create(Object.create(point));
    const changed = {x:101};
    const proxy = new Proxy(changed, {get(o,k){trace.push("proxy-"+k); return o[k]}});
    const outer = {get point(){trace.push("outer");return see(point,"inner")}};
    const choices=[{point},{point:offset},{point:see(point,"get")},{point:chain},outer,{point:proxy},{point:initial}];
    for(let i=0; i<320; ++i){
        const state = (i&1)?first:second;
        state.root=choices[i%choices.length];
        const w=(i%3) ? item : {pre:1,weight:2};
        if(i===71)Object.defineProperty(point,"x",{configurable:true,get(){trace.push("replacement");return this===chain?11:18}});
        if(i===117)Object.setPrototypeOf(chain,offset);
        if(i===164){delete point.x;point.x=44;}
        if(i===219)Object.defineProperty(initial,"x",{value:"32",writable:false});
        const a=score(state,w), b=call((i&1)?f:g,w);
        print(a,b,move(state,w),w.weight,trace.join());
        trace=[];
    }
    for(const o of [null,undefined,42,"zz",[],{}, {x:2}, Object.create(null)]) {
        first.root={point:o};
        try { print(score(first,item),call(f,item),move(first,item)); }
        catch(e){print(e.name,item.weight)}
    }
})();
