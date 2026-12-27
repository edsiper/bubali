// A data read in the successful branch can reuse a previously guarded
// field. A getter may return a different value or change the receiver.
(function () {
    const functions=[
        function truth(o) { if (o.key) return o.key; return "none"; },
        function falsy(o) { if (!o.key) return o.key; return "present"; },
        function some(o) { if (o.key != null) return o.key; return "missing"; },
        function empty(o) { if (o.key == null) return o.key; return "exists"; },
        function nonNull(o) { if (o.key !== null) return o.key; return "null"; },
        function exact(o) { if (o.key === false) return o.key; return "other"; },
        function self() {if (this.key !== true) return this.key; return "bool";},
        function chained(o) { return o.key && o.key.x; },
        function nested(o) { if (o.key != null) return o.key.value; return "-"; }
    ];
    const values=[0, 1, NaN, false, true, -0, "", "nonempty", 3n, Symbol("s"), null, undefined, {x:4,value:5}];
    function test(fn, o, i) {
        try {
            let value=fn.call(o,o);
            if (value && typeof value === "object") value=value.value;
            print(fn.name, i, typeof value, String(value));
        } catch(e) {
            print(fn.name, i, e.name);
        }
    }
    for(const f of functions) {
        const p = {key:1};
        for(let i=0;i<160;i++) {
            p.key=values[i%values.length];
            f.call(p,p);
        }
        for(let i=0;i<values.length;i++) {
            p.key=values[i];
            test(f,p,i);
            let count=0;
            const accessor={get key(){
                count++;
                if(count===1)return values[i];
                if(i%2)throw new RangeError("second read");
                return {x:i, value:i+101};
            }};
            test(f,accessor,i);
            print("accessor",count);
            count=0;
            const proxied=new Proxy(p, {get(t,k){if (k==="key")return ++count===1?values[i]:{x:i,value:i+33};return t[k]}});
            test(f,proxied,i);
            print("proxy",count);
        }
    }
    let current={key:16};
    function capture() {if (current.key!=null) return current.key; return "missing";}
    for(let i=0;i<160;i++) capture.call(null);
    current={get key(){current={key:41};return 20;}};
    print("new receiver",capture.call(null));

    function local(o) {
        function change(){o={key:67}}
        o.change=change;
        if(o.key!=null) return o.key;
        return "missing";
    }
    for(let i=0;i<160;i++)local.call(null,{key:6});
    print("boxed",local.call(null,{get key(){this.change();return 15}}));

    function different(o) { if(o.key != null) return o.next; return 1; }
    function mutate(o) { if(o.key != null) {o.key++;return o.key;}return null; }
    for(let i=0;i<160;i++) {
        const o={key:i,next:i+3};
        print(different.call(null,o),mutate.call(null,o));
    }
})();

// The receiver can move to a new register between the condition and a
// compound assignment. A getter that changes the sum or field still runs.
(function() {
    function sum(list, n) {
        let total=0;
        for(let i=0; i<n; ++i) {
            const row=list[i%list.length];
            if(row.entry!=null) total+=row.entry.price;
            if(row.value) total+=row.value;
        }
        return total;
    }
    const data=Array.from({length:127},(_,i)=>({entry:i%3?{price:i}:null,value:i%6}));
    for(let k=0;k<150;k++) print(sum(data,177+k));
    let count=0;
    data[3]={get entry(){return {price:++count}}, get value(){return ++count}};
    data[11]=new Proxy(data[32], {get(o,k){count++;return Reflect.get(o,k)}});
    for(let k=0;k<31;k++) print(sum(data,107+k),count);
})();
