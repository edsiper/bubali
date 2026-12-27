(function () {
    "use strict";
    const names = ["red", "green", "blue", "alpha", "__proto__", "1", "-0", ""];
    function read(o,k) { return o[k]; }
    function write(o,k,v) { return o[k] = v; }
    function update(o,k) { return o[k] += 2; }
    const records = [{red:1,green:3,blue:5,alpha:7}, {alpha:4,green:2,blue:3,red:1}];
    for (let i=0; i<1400; ++i) {
        const k = names[i & 3], obj = records[(i >> 2) & 1];
        write(obj,k,read(obj,k)+i);
        if (!(i & 3)) print(k,read(obj,k),update(obj,names[(i>>4)&3]));
    }
    const a = Object.create(null);
    for (const k of names) a[k] = k.length;
    for (let i=0;i<128;++i) {
        const k = names[i&7];
        print(k,read(a,k),write(a,k,i),update(a,k));
    }
    const log = [];
    const p = new Proxy(records[0], {
        get(t,k) {log.push("get",k);return t[k];},
        set(t,k,v) {log.push("set",k,v);t[k]=v;return true;}
    });
    const convert = {[Symbol.toPrimitive](hint){log.push(hint);return "green";}};
    log.push(update(p,convert), read(p,"green"));
    Object.defineProperty(records[0],"red",{set(v){log.push("write",v);},get(){log.push("read");return 33;}});
    log.push(update(records[0],"red"),read(records[0],"red"));
    const id = Symbol("red");
    write(records[1],id,109);
    log.push(read(records[1],id),read(records[1],"red"));
    try {write(Object.freeze(records[1]),"blue",29);} catch(e){log.push(e.name);}
    print(log.join());
})();

