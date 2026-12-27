// Descriptors, prototypes, and enumeration order during object copies.
(function () {
    "use strict";
    function clone(o){return {...o};}
    function assign(o){return Object.assign({},o);}
    function merge(a,b){return {...a,...b};}
    function attrs(o, k) {
        const d = Object.getOwnPropertyDescriptor(o,k);
        return d ? [d.enumerable,d.configurable,d.writable,!!d.get,!!d.set].join() : "-";
    }
    function encode(o) {
        return Reflect.ownKeys(o).map(k=>String(k)+"="+String(o[k])+":"+attrs(o,k)).join("|");
    }
    const source = {a:1, "10":"ten", "3":"three", "1x":"one", b:2, c:3, d:4, e:5};
    const small = {a:0, b:1, c:3};
    for(let i=0;i<320;i++){
        const input = i&1 ? source : small;
        const c = clone(input), d = assign(input);
        c.a=100; d.b=200;
        if(c.b===200 || d.a===100 || input.a===100 || input.b===200)throw Error("alias");
        if(i%17===0) print(i, encode(c), encode(d));
    }
    function C(x){this.x=x;}
    const instance = new C(21);
    for(let i=0;i<350;++i){
        const a=new C(i);
        if(clone(a).x!==i || assign(a).x!==i)throw Error("constructor");
    }
    const copy=clone(instance);
    copy.x="changed";
    print(Object.getPrototypeOf(copy)===Object.prototype,copy.x,instance.x);
    const proto = {tag:"inherited"};
    const magic = {["__proto__"]:proto,value:8};
    const normal=clone(magic), assigned=assign(magic);
    print(Object.hasOwn(normal,"__proto__"),normal.__proto__===proto,
          Object.getPrototypeOf(normal)===Object.prototype,assigned.tag,Object.hasOwn(assigned,"__proto__"));
    const log=[];
    Object.defineProperty(Object.prototype, "p", {
        configurable:true,
        set(v){log.push("setter:"+v+":"+this.first);this.added=17;}
    });
    try {
        const value={first:2,p:10,last:3};
        print(encode(clone(value)),encode(assign(value)));
    } finally { delete Object.prototype.p; }
    Object.defineProperty(Object.prototype, "p",{writable:false,value:31,configurable:true});
    try {
        const dst={};
        try{Object.assign(dst,{first:3,p:1,last:4})}catch(e){log.push(e.name);}
        print(encode(dst),encode(clone({p:8})));
    } finally { delete Object.prototype.p; }
    const captured = Object.create({set a(v){log.push("own-proto:"+v);this.r=v;}});
    print(encode(Object.assign(captured,{a:21,b:7})));
    const base = Object.create(null);
    Object.assign(base,magic);
    print(Object.getPrototypeOf(base)===null,Object.hasOwn(base,"__proto__"));
    const fixed = Object.preventExtensions({});
    try{Object.assign(fixed,{x:2});}catch(e){log.push("fixed:"+e.name)}
    const changing = {get a(){log.push("get a");delete this.b;this.c+=1;return 1;},b:2,c:3};
    print(encode(clone(changing)),encode(assign(changing)));
    const proxy=new Proxy({x:1,y:2},{
        ownKeys(o){log.push("keys");return ["y","x"];},
        getOwnPropertyDescriptor(o,k){log.push("desc:"+k);return Reflect.getOwnPropertyDescriptor(o,k);},
        get(o,k){log.push("get:"+k);return o[k];}
    });
    print(encode(clone(proxy)),encode(assign(proxy)));
    const target=new Proxy({},{
        set(o,k,v){log.push("set:"+k);o[k]=v;return true;}
    });
    print(encode(Object.assign(target,{q:3,z:5})));
    const sym=Symbol("one");
    const atypical={p:3,r:7,[sym]:9,hidden:12};
    Object.defineProperty(atypical,"hidden",{enumerable:false});
    Object.defineProperty(atypical,"r",{writable:false});
    print(encode(atypical), encode(clone(atypical)),encode(assign(atypical)));
    const {p:ignored,...rest}=atypical;
    print(encode(rest), encode(merge({r:61},atypical)));
    print(log.join());
    const keys=["a","b","c","4","zz","Δ","name","foo","end"];
    for(let mask=0;mask<128;mask++){
        const x={};
        for(let i=0;i<keys.length;i++)x[keys[i]]=i+mask;
        for(let i=0;i<keys.length;i++)if(mask&(1<<(i%7))){
            Object.defineProperty(x,keys[i],{
                writable:i%2===0, configurable:i%3!==0, enumerable:i%4!==1
            });
        }
        const spread=clone(x), to=assign(x);
        print(mask,encode(spread),encode(to));
        delete spread.a; to.c="local";
        if(x.c!==mask+2 || !Object.hasOwn(x,"a"))throw Error("mutated source");
    }
})();
