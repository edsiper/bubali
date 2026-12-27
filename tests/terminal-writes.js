// Check that writes occur once and preserve values captured before assignment.
function show(x) {
    if (x === 0 && 1/x < 0) return "-0";
    return typeof x+" "+String(x);
}
function exchange(target, read, write, side) {
    "use strict";
    const old=read.v;
    if (side===true) target.v=write.v; else target.other=write.v*2;
    return old;
}
const values=[0,-0,1,0.25,-32,Infinity,-Infinity,NaN,true,false,null,undefined,
              "12","text",["9"],{valueOf(){return 99}},Symbol("sym"),3n];
const plain={v:2,other:5}, more={v:3,other:6}, x={v:4,other:7};
for(let i=0;i<250;i++) {
    x.v=i;
    exchange(plain,plain,x,true);
    exchange(plain,more,plain,false);
}
for(const side of [true,false]) {
    for(const target of [plain,more,x])for(const input of [plain,more,x]) {
        for(const v of values) {
            plain.v=1;
            more.v=2;
            x.v=3;
            input.v=v;
            let result;
            try { result=show(exchange(target,plain,input,side)) } catch(e) {result=e.name}
            print(side,show(v),result,show(target.v),show(target.other));
        }
    }
}
const log=[];
const read={get v(){log.push("read");return 55}};
const write={get v(){log.push("write");return {valueOf(){log.push("convert");return 23}}}};
const proto={set v(x){log.push("v",+x)}, set other(x){log.push("other",x)}};
const p=new Proxy(plain,{set(o,k,v,r){log.push("proxy",k,+v);return true}});
for(const dest of [Object.create(proto),p,Object.freeze({v:0,other:1}),null,1]) {
    for(const side of [true,false]) {
        try { log.push(exchange(dest,read,write,side)) } catch(e) {log.push(e.name)}
    }
}
print(log.join());

globalThis.direction={toRight:1};
const root={
    dst(){return this.dir==direction.toRight ? this.r : this.l},
    src(){return this.dir==direction.toRight ? this.l : this.r}
};
const relay=Object.create(root);
relay.move=function(){"use strict";return this.dst().v=this.src().v};
const channel=Object.create(relay);
channel.dir=0;
channel.l={v:0};channel.r={v:1};
function send(o){return o.move()}
for(let i=0;i<256;i++) {
    channel.l.v=i;channel.r.v=-i;channel.dir=i&1;
    if(i<230)send(channel);
    else print(send(channel),channel.l.v,channel.r.v);
}
function probe(o=channel) {
    log.length=0;
    try {log.push(show(send(o)))}catch(e){log.push(e.name)}
    print(log.join(","),channel.l.v,channel.r?.v);
}
direction={toRight:0};
channel.l.v=34;probe();
channel.r.v=54;
let count=0;
Object.defineProperty(globalThis,"direction",{configurable:true,get(){
    log.push("global");return {toRight:count++&1}
}});
probe();
Object.defineProperty(globalThis,"direction",{value:{toRight:1}});
const desc=Object.getOwnPropertyDescriptor(root,"src");
Object.defineProperty(root,"src",{get(){log.push("src");return desc.value}, configurable:true});
probe();
Object.defineProperty(root,"src",desc);
root.src=function(){log.push("new");return {v:4}};
probe();
Object.setPrototypeOf(relay,{
    dst(){log.push("dst");return this.l},
    src(){log.push("src");return this.r}
});
probe();
Object.defineProperty(channel.l,"v",{get(){return 0},set(v){log.push("set",v);throw Error("stop")}});
probe();
probe(new Proxy(channel,{get(o,k,r){log.push("proxy",k);return Reflect.get(o,k,r)}}));
channel.src=function(){log.push("fail");throw TypeError("stop")};
probe();
delete channel.src;
channel.r=null;
probe();

// The value of this can be a primitive, or replaced under sloppy binding.
function readVia(o){return o.read()}
for(const strict of [true,false]){
    const obj={value:14,read:Function((strict?'"use strict";':"")+
                'return this===null?33:this.value')};
    for(let i=0;i<170;i++)readVia(obj);
    Object.defineProperty(Number.prototype,"read",{value:obj.read,configurable:true});
    Object.defineProperty(Number.prototype,"value",{configurable:true,get(){return this+8}});
    try { print(readVia(obj),readVia(27)) }
    finally {delete Number.prototype.read;delete Number.prototype.value}
}

// A lazy path must preserve TDZ errors after its one visible store.
function afterWrite(o,init) {
    if(init===true) return o.v=9;
    o.v=10;
    return y;
    let y;
}
for(let k=0;k<150;k++)afterWrite(plain,true);
try { afterWrite(plain,false) } catch(e) {print(e.name,plain.v)}

