// Repeated negative lookups must observe changes to every link, including
// replacing the final null prototype with a live object.
(function () {
    function read(o) { return o.absent; }
    function check(o,tag) {
        let n=0;
        for(let i=0;i<120;++i) n+=read(o)===undefined;
        print(tag, n, read(o));
    }
    let last=Object.create(null), next=Object.create(last), first=Object.create(next);
    check(first,1);
    Object.setPrototypeOf(last,{absent:4});
    check(first,2);
    Object.setPrototypeOf(last,null);
    check(first,3);
    let calls=0;
    Object.defineProperty(last,"absent",{configurable:true,get(){
        ++calls;
        return this===first?7:8;
    }});
    check(first,4);
    print(calls);
    delete last.absent;
    check(first,5);
    next.absent=13;
    check(first,6);
    delete next.absent;
    first.absent=14;
    check(first,7);
    delete first.absent;
    check(first,8);
    Object.defineProperty(first,"absent",{configurable:true,set(x){++calls;}});
    first.absent=42;
    check(first,9);
    delete first.absent;
    for(let i=0;i<40;++i) first["s"+i]=i;
    check(first,10);
    Object.defineProperty(first,"absent",{value:9,writable:false,configurable:true});
    check(first,11);
    delete first.absent;
    Object.setPrototypeOf(first,new Proxy(first.__proto__||last,{get(v,k,r){
        calls++;
        return k==="absent"?41:Reflect.get(v,k,r);
    }}));
    check(first,12);
    print(calls);
    for(const x of [[],{},function(){},new Map(),new Set(),new Date(),/xyz/,Object.create(null)]) {
        check(x,"plain");
        x.absent=3;
        check(x,"own");
        delete x.absent;
        check(x,"back");
    }
    function length(x){return x.length}
    let o={};for(let i=0;i<80;i++)length(o);
    print(length([]),length(new Uint16Array(5)),length(Object("hello")),length("world"));
    const holder={get absent(){return this.code;}};
    const derived={__proto__:holder,code:4,run(){return super.absent;}};
    for(let i=0;i<80;i++)derived.run();
    print(derived.run());
    const many=[];
    for(let i=0;i<100;i++) {
        let a=Object.create({p:i});
        if(i%3===1) a.absent=5;
        if(i%3===2) Object.getPrototypeOf(a).absent=i;
        many.push(read(a));
    }
    print(many.join());
})();
