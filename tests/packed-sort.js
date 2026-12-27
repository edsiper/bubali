"use strict";
function order(a, compare) { return a.sort(compare) }
function numeric(x, y) { return x - y }
function warm(fn) {
    for (let i = 0; i < 200; ++i) {
        const a = [4, 2, 3, 1];
        if (fn(a, numeric) !== a || a.join() !== "1,2,3,4") throw new Error("warmup");
    }
}
warm(order);
const vals = Array.from({length:32}, (_, i) => ({ id:i, key:(i*11)%5 }));
const saved = vals.slice();
print(order(vals, (x, y) => x.key - y.key).map(o => o.id).join());
print(saved.map(o => o.id).join());
for (let n = 0; n <= 32; n++) {
    let a = Array.from({length:n}, (_, i) => ((i+7)*13+n)%19);
    print(n, order(a, numeric) === a, a.join());
}
for(const op of ["grow","zero","shrink","freeze","seal","throw","setter","readonly","inherit","proxy","nest","valueOf","original"]) {
    let a = [3,1,4,2], log=[], changed=false;
    function compare(x,y) {
        if(this !== undefined || arguments.length !== 2) throw new Error("call");
        if(changed) return x-y;
        changed=true;
        log.push(op);
        if(op==="grow") for(let i=4;i<45;i++)a.push(-i);
        if(op==="zero")a.length=0;
        if(op==="shrink")a.length=2;
        if(op==="freeze")Object.freeze(a);
        if(op==="seal")Object.seal(a);
        if(op==="throw"){a[0]="changed";throw Error("stop")}
        if(op==="setter")Object.defineProperty(a,"1",{get(){return 41},set(v){log.push("put",v)}});
        if(op==="readonly")Object.defineProperty(a,"2",{writable:false});
        if(op==="inherit"){
            delete a[1];
            Object.setPrototypeOf(a, {__proto__:Array.prototype, set 1(v){log.push("proto",v)},get 1(){return 55}});
        }
        if(op==="proxy"){
            const proto = new Proxy([], {set(t,k,v,r){log.push(k,v);return Reflect.set(t,k,v,r)}});
            delete a[0];
            Object.setPrototypeOf(a, proto);
        }
        if(op==="nest")log.push(order([8,5,3],numeric).join());
        if(op==="valueOf")return {valueOf(){a.length=1;log.push("convert");return x-y}};
        return x-y;
    }
    try{log.push(order(a,compare)===a)}catch(e){log.push(e.name)}
    print(log.join("/"),a.join(),a.length);
}
let saw=false;
const cmp=(x,y)=>{if(x===undefined||y===undefined)saw=true;return x-y};
for(let i=0;i<5;i++){
    print(order([2,undefined,1],cmp).join(),saw);
    const hole=[3,,1,2];print(order(hole,cmp).join(),3 in hole,saw);
}
function generic(a,c){return a.sort(c)}
warm(generic);
const a=[4,1,0,2], events=[];
Object.defineProperty(a,"1",{get(){events.push("get");return 3},set(v){events.push("set",v)}});
print(generic(a,numeric)===a,events.join(),a.join());
function method(a,c){return a.sort(c)}
warm(method);
print(method({sort(c){return c(5,2)}},numeric));
print(method([2,1],new Proxy(numeric,{apply(f,t,args){return f(...args)}})));
function invalid(a,c){return a.sort(c)}
warm(invalid);
for(const c of [null,22,{},class C {},undefined]){
    try{print(invalid([20,11,3],c).join())}catch(e){print(e.name)}
}
function large(a,c){return a.sort(c)}
warm(large);
print(large(Array.from({length:33},(_,i)=>33-i),numeric).join());

