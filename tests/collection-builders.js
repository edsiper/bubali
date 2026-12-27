// Mixed map and set keys must retain their tagged values, iteration order
// and observable argument evaluation, even at a failed array guard.
(function () {
    function insert(keys, start, m) {
        for (let i = start; i < keys.length; i++) m.set(keys[i], i + 1);
    }
    function add(keys, s) {
        for (let i = 0; i < keys.length; i++) s.add(keys[i]);
    }
    function records(keys, m, n) {
        for (let i = 0; i < n; ++i) m.set(keys[i], { id:i*i, cost:i + 5 });
    }
    function append(keys, s) {
        for (const k of keys) s.add(k);
    }
    function mixed(keys, values, m) {
        for (let i = 0; i < keys.length; ++i) m.set(keys[i], values[i] * 2);
    }
    function both(keys, m) {
        for (let i = 0; i < keys.length; ++i) {
            const k=keys[i];
            m.set(k,k);
        }
    }
    function write(keys, dst, m) {
        for (let i = 0; i < keys.length; ++i) {
            m.set(keys[i], i);
            dst[i] = 4;
        }
    }
    function digest(keys, m) {
        const order = [];
        for (const [k,v] of m) order.push([typeof k, keys.findIndex(x=>Object.is(k,x)), typeof v=="object" ? v?.id : v]);
        print(m.size, JSON.stringify(order,(_,v)=>typeof v=="bigint"?String(v):v));
    }
    const a = {id:1}, b = {id:1}, c = Symbol("c"), d=Symbol("c");
    const strange = new Proxy({id:5}, {get(t,k,r){if(k===Symbol.toPrimitive)throw 1;return Reflect.get(t,k,r)}});
    const keys = [-0,1,2,3,NaN,undefined,null,a,c,"3",42n,1n,1,b,d,true,false,NaN,a,c,0,
        "β","🙂","\ud800","123","12"+String(3),strange,Infinity,-Infinity,3.25,1n<<85n];
    for (let t=0; t<50; ++t) {
        const m=new Map(),s=new Set();
        insert(keys,t%4,m);add(keys,s);
        if(t<4||t>=46) {
            digest(keys,m);
            print(s.size,Array.from(s,k=>keys.findIndex(x=>Object.is(k,x))).join("/"));
            print(s.has(a),s.has(b),m.get(d),m.has(c),m.get(3),m.get(3n),m.get(NaN));
            records(keys,m,keys.length); digest(keys,m);
        }
    }
    for(const mode of [0,1,2]) {
        const m=new Map(),s=new Set(),all=[];
        for(let i=0;i<1200;i++)all.push(mode===0?i:mode===1?keys[i%keys.length]:i%6?i:"key-"+i);
        insert(all,0,m);append(all,s);
        const it=m.entries(), sit=s.values();
        it.next();sit.next();
        for(let i=1;i<1000;i+=2){m.delete(all[i]);s.delete(all[i])}
        insert(all,7,m);add(all,s);
        print(mode,m.size,s.size,[...it].length,[...sit].length,m.get(all[1180]),s.has(all[812]));
        s.clear();m.clear();
        add(all,s);insert(all,0,m);
        print(mode,m.size,s.size,m.get(all[1]),m.get(all[10]),s.has(all[5]));
        insert(["abc",0],0,m);
        print(m.get(0),m.get("abc"),m.size);
    }
    const log=[],alias=[1,2,3,4,5],map=new Map();
    write(alias,alias,map);digest([1,2,3,4,5],map);
    const source=[1,2,3,4,5],values=[1,2,3,4,5];
    const dest=new Map();
    Object.defineProperty(source,2,{get(){
        log.push("key",dest.size);
        dest.set=function(k,v){log.push("override",k,v);return this};
        return "alt";
    }});
    Object.defineProperty(values,2,{get(){log.push("value",dest.size);return 42}});
    mixed(source,values,dest);
    print(log.join(","),dest.size,dest.get("alt"));
    const sparse=["a","b",,"d","e"],receiver=new Set();
    Object.setPrototypeOf(sparse,{get 2(){print("hole",receiver.size);return "c"}});
    add(sparse,receiver);
    print(Array.from(receiver).join());
    const list=["a","b","c","d"], out=new Map();
    Object.defineProperty(list,2,{get(){throw Error("stop")}});
    try{insert(list,0,out)}catch(e){print(e.message,out.size,out.get("b"))}
    const proxy=new Proxy([9,7,5],{get(t,k){print("read",k);return t[k]}});
    insert(proxy,0,out);
    print(out.size,out.get(7));
    const typed=new Uint16Array([20,30,40,30]);
    insert(typed,0,out);
    print(out.size,out.get(30));
    const reentry=new Map();
    Object.defineProperty(reentry,"set",{get(){log.push("set");return Map.prototype.set}});
    insert(keys,3,reentry);
    print(reentry.size,log.length);
    const bothMap=new Map();
    both(keys,bothMap);
    print(bothMap.size,Object.is(bothMap.get(NaN),NaN),bothMap.get(b)===b,bothMap.get(c)===c);
})();
