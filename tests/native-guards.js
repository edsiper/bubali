(function() {
    const array=Array.isArray, has=Object.hasOwn, own=Object.prototype.hasOwnProperty;
    function isArray(value){ return array(value); }
    function ownKey(value, name) {return has(value,name);}
    function call(method, value, key) { return method.call(value,key); }
    function dot(value,key) {return value.hasOwnProperty(key);}
    function rx(r,s){ return [r.test(s),r.exec(s)?.[0],r.lastIndex]; }
    const small={x:11}, arr=[1,,3], symbol=Symbol("x"), re=/([abc])+/g;
    let sum=0, seen=0;
    for(let i=0;i<500;i++) {
        sum+=isArray(arr)+ownKey(small,"x")+call(own,arr,0)+dot(small,"x");
        sum+=rx(re,"aaabbbccc")[0];
    }
    print(sum);
    small[symbol]=7;
    const dict=Object.create(null);
    Object.defineProperty(dict,"w",{get(){throw Error("unexpected getter")}});
    Object.defineProperty(arr,"17",{enumerable:true,value:42});
    Object.defineProperty(arr,"1",{get(){return -9}});
    for (const value of [small,arr,dict,"abc",false,42,1n,symbol,new Uint8Array(2),new Date(1),()=>{},arguments]) {
        for (const key of ["x",0,1,2,17,"01","17","w","length",symbol,NaN,-0,Infinity,-1,
            {toString(){seen++;return "x";}}]) {
            print(ownKey(value,key),call(own,value,key));
        }
    }
    print(seen);
    const proxy=Proxy.revocable(arr,{getOwnPropertyDescriptor(target,key) {
        print("trap",key);return Reflect.getOwnPropertyDescriptor(target,key);
    }});
    print(isArray(proxy.proxy),ownKey(proxy.proxy,"x"),call(own,proxy.proxy,"1"),dot(proxy.proxy,"length"));
    proxy.revoke();
    for(const fn of [()=>isArray(proxy.proxy),()=>ownKey(proxy.proxy,0),()=>call(own,proxy.proxy,"x")]) {
        try { fn(); } catch(e){print(e.name);}
    }
    print(call(function(k){return this.x+k},small,9));
    Object.defineProperty(small,"hasOwnProperty",{get(){seen++;return key=>"new "+key}});
    print(dot(small,"k"),seen);
    re.lastIndex={valueOf(){seen++;return 2}};
    print(rx(re,"abcaab"),seen);
    Object.defineProperty(re,"exec",{get(){seen++;return RegExp.prototype.exec}});
    print(rx(re,"abc"),seen);
    delete RegExp.prototype.test;
    try { rx(re,"z"); } catch(e){print(e.name);}
})();
