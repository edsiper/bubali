// The same key can be used again after a callback, suspension or side exit.
(function() {
    function change(o,cb) {
        const prior = o.x++;
        o.x += cb(o);
        const count = ++o["x"];
        o.y ||= o.x;
        o.z ??= 0;
        o.z &&= o.x + 2;
        let x = o.x;
        return [prior,count,x,o?.x,o.y,o.z,delete o.z,o.z,delete o["x"],o.x].join();
    }
    function twice(o) { return o.x*2; }
    for(let j=0;j<150;++j) change({x:j,y:0,z:j},twice);
    print(change({x:42},o=>{o.x=4;return 10;}));
    print(change(Object.assign(Object.create({x:2,y:7}),{z:11}),twice));
    let seen=[];
    let obj={x:2,y:0,z:8};
    let proxy=new Proxy(obj,{
        get(t,k,r){seen.push("get "+String(k));return Reflect.get(t,k,r)},
        set(t,k,v,r){seen.push("set "+String(k));return Reflect.set(t,k,v,r)},
        deleteProperty(t,k){seen.push("delete "+String(k));return Reflect.deleteProperty(t,k)}
    });
    print(change(proxy,twice),JSON.stringify(seen));
    seen=[];
    let replacement={set x(v){seen.push(v);},get x(){seen.push("rd");return 21;}};
    print(change({x:0},o=>{delete o.x;Object.setPrototypeOf(o,replacement);return 2;}),seen);
    function* task(o) {
        o.x += yield o.x;
        o["y"] = (yield ++o.x) + o.x;
        return [o.x,o.y,delete o.z].join();
    }
    for(let i=0;i<40;++i) {
        let o={x:i,y:1,z:0}, t=task(o);
        let a=t.next();o.x=42;
        let b=t.next(i+2);delete o.y;
        print(a.value,b.value,t.next(11).value);
    }
    function read(o,k) {
        let v = o[k];
        o[k] = v + 1;
        return [o.x, o.y, o[k],o["1"],o.length,delete o?.x].join();
    }
    for (let j=0;j<180;++j) {
        let o=j%3?{x:1,y:2,1:4}:[1,3];
        o.x=j;o.y=j+2;
        print(read(o,j%2?"x":"y"));
    }
    const base={get x(){return this._x},set x(v){this._x=v}};
    let o={__proto__:base, _x:9, update(){super.x++;return super.x;}};
    for(let j=0;j<120;++j) o.update();
    print(o.update());
    function remove(o){return delete o?.x}
    print(remove(null),remove(undefined),remove(o),remove(Object.freeze({x:2})));
})();
