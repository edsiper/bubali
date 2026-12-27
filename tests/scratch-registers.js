// Overlapping scratch ranges from adjacent expressions must never change
// an earlier argument, binding or value when evaluation can pause.
(function () {
    const log=[];
    function trace(x) { log.push(x); return x; }
    function arg(...args) { return args.join("/"); }
    function make(x) { return {v:x+1, read(){return this.v}} }
    function binary(seed) {
        let i=seed, last=0;
        const get=()=>({get v(){last=i;return ++i}});
        const k=get().v*get().v+get().v*get().v-get().v*get().v;
        const t=(seed%3&&get().v)&&get().v&&get().v&&(get().v||get().v);
        return [k,last,t,i].join();
    }
    function args(n) {
        let i=n;
        return arg(make(++i).read(),make(++i).read(),i,eval("i+=2"),i,make(++i).v);
    }
    function arrays(n) {
        let i=n;
        const v=[make(i++).v,make(i++).read(),i,make(i++).read()];
        const w=[make(i++).v,, ...v, ...[make(i++).read(),++i],make(i++).v];
        return arg(v,w,i);
    }
    function tag(parts,...args) { return parts.join("_")+":"+args.join("/"); }
    function strings(n) {
        let i=n;
        const a=`${make(++i).read()}..${make(++i).v}..${i}`;
        return tag`<${make(++i).read()}-${make(++i).v}-${i}-${a}>`;
    }
    function objects(n) {
        let i=n;
        const p={ a:make(i++).read(), b:class { static val = i++ }, c:() => i, d:make(i++).v, e:i++ };
        return arg(p.a,p.b.name,p.b.val,p.c.name,p.c(),p.d,p.e);
    }
    for(let n=0;n<95;n++) {
        const r=arg(args(n),binary(n),objects(n),strings(n),arrays(n));
        if(n%7===0) print(r);
    }
    function* generator(v) {
        return arg(trace(v++),yield trace(v++),make(v++).read(),yield* [v++],yield trace(v++),trace(v++),v);
    }
    const it=generator(5);
    print(it.next().value,it.next(22).value,it.next(33).value,it.next(44).value,log.join(","));
    try {arg(trace(1),trace(2),(()=>{throw 5})(),trace(3))} catch(e){print(e,log.join())}
    async function asyncFn(a){
        return arg(trace(a++),await Promise.resolve(a++),make(a++).read(),await (a++),a);
    }
    asyncFn(11).then(v=>print(v,log.join()));
    const many=Array.from({length:100},(_,i)=>"f("+i+", "+i+"+1, "+i+"+2)");
    const f=(a,b,c)=>a+b+c;
    print(eval(many.join("+")),eval("["+many.join(",")+"].at(-1)"));
})();
