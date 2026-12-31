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

// Two names may share both a prefix and a suffix. A computed write must
// check all of the name and perform the key conversion exactly once.
(function () {
    "use strict";
    function put(o, k, v) { o[k] = v; return o; }
    function grow(k, v) { return put({start: 0}, k, v); }
    let misses = 0, calls = 0;
    for (let i = 0; i < 900; ++i) {
        const k = (i & 1 ? "_abcd0efgh" : "_abcd1efgh").slice(1);
        const o = grow(k, i);
        if (o[k] !== i || Object.keys(o).join() !== "start," + k) ++misses;
    }
    const coercion = { [Symbol.toPrimitive]() { ++calls; return "abcd0efgh"; } };
    const sym = Symbol("abcd0efgh");
    for (const key of ["abcd2efgh", "", "abc\u0000def", "é", "0", "01", "0123456789abcdefg", sym, coercion]) {
        const name = key === coercion ? "abcd0efgh" : key;
        const o = grow(key, -0);
        if (!Object.is(o[name], -0) || !Object.hasOwn(o, name)) ++misses;
    }
    print(misses, calls);
    for (const value of [-(2 ** 30), 2 ** 30, -0, 0.25, NaN, Infinity, {x: 7}]) {
        const o = grow("abcd1efgh", value);
        print(o.start, Object.is(o.abcd1efgh, value));
    }
    const locked = Object.preventExtensions({start: 0});
    try { put(locked, "abcd1efgh", 99); }
    catch (e) { print(e.name, Object.keys(locked).join()); }
})();
