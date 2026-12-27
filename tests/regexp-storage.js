// Keep lastIndex observable through writes, property changes and compile.
(function(){
    const show = function(r) {
        const d = Object.getOwnPropertyDescriptor(r,"lastIndex");
        print(Reflect.ownKeys(r).map(String).join(), d.writable,d.enumerable,d.configurable,d.value);
    };
    function get(r) {return r.lastIndex}
    function set(r,n) {r.lastIndex=n;return r.lastIndex}
    let a=/x/gy;
    let b=new RegExp(a);
    let n=0;
    for(let i=0;i<2500;++i) {
        let r=i%2?a:b;
        set(r,i);
        n+=get(r);
    }
    print(n);
    show(a);show(b);
    print(Reflect.deleteProperty(a,"lastIndex"));
    print(Reflect.defineProperty(a,"lastIndex",{configurable:true}));
    print(Reflect.defineProperty(a,"lastIndex",{enumerable:true}));
    a.k=1;
    const mark=Symbol("extra");
    a[mark]="extra";
    print(get(a),set(a,2),get(a),a.test("11x"),get(a));
    show(a);
    a.compile("y","y");
    print(get(a),a.k,a[mark],a.test("y"));
    delete a.k;
    delete a[mark];
    for(let i=0;i<30;i++)a["p"+i]=i;
    for(let i=0;i<30;i++)delete a["p"+i];
    show(a);
    Object.seal(a); Object.freeze(b);
    show(a); show(b);
    print(Reflect.set(b,"lastIndex",0),Reflect.set(a,"lastIndex",0));
    try { b.exec("x"); }catch(e){print(e.name)}
    class Custom extends RegExp {get name(){return "custom"}}
    const c=new Custom("a","g");
    show(c);
    print(c.name,c.test("baa"),c.lastIndex);
    let count=0;
    const d=/x/g;
    d.lastIndex={valueOf() {++count; d.changed=true;return 1;}};
    print(d.exec("yx").index,count,d.lastIndex,d.changed);
    const e=/z/g;
    e.lastIndex={valueOf() {++count;Object.defineProperty(e,"lastIndex",{writable:false});return 0;}};
    try { e.exec("z") }catch(err) { print(err.name,count,typeof e.lastIndex); }
    const f=/a/g;
    let child=Object.create(f);
    print(get(child),set(child,6),get(f),get(child));
    f.lastIndex=4;delete child.lastIndex;
    print(get(child),get(f));
    const g=/(?<a>abc)/u;
    g.lastIndex = {valueOf(){g.compile("z","g");return 0}};
    print(g.exec("abc"),g.lastIndex,g.source);
})();
