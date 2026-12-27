// Exercise both exits from a compound do/while condition and the colder
// path through the loop body. Calls on that path can change the next link.
function follow(bytes, links, start, extra, needle, stop, n, log) {
    let at, hits=0, cursor=start;
    do {
        at=cursor;
        if (bytes[at+extra] !== needle || bytes[at] !== 47) continue;
        log.push(at);
        hits += log.length;
    } while ((cursor=links[cursor&255])>stop && --n!==0);
    return [cursor, at, n, hits];
}
let bytes=new Uint8Array(256), links=new Uint16Array(256);
for (let i=1;i<256;i++) links[i]=i-1;
let result, log=[];
for (let i=0;i<250;i++) result=follow(bytes,links,227,7,41,1,252,log);
print(result, log);
bytes[150]=47; bytes[157]=41;
print(follow(bytes,links,227,7,41,1,252,log), log);

for (const ctor of [Uint8Array, Int8Array, Uint16Array, Int32Array, Uint32Array]) {
    const cells=new ctor(273).subarray(5,261);
    const edges=new ctor(275).subarray(7,263);
    for (let i=0;i<256;i++) {
        cells[i]=i%17===0?47:i%17===7?41:0;
        edges[i]=i-1;
    }
    for (const stop of [0,1,31,80,92,200,256]) {
        for (const count of [1,2,6,67,126,230]) {
            const seen=[];
            print(ctor.name,stop,count,follow(cells,edges,111,7,41,stop,count,seen),seen);
        }
    }
    const changing=[];
    changing.push=function(i) {
        Array.prototype.push.call(this,i);
        edges[i]=i-13;
        cells[i-17]=33;
        if (i===34) throw i;
    };
    try {print("change",follow(cells,edges,119,7,41,0,200,changing),changing)}
    catch(e){print("error",e,changing)}
    print(follow(cells,edges.subarray(0,38),120,7,41,0,200,changing));
}
const order=[];
function inspect(a,cursor,n,budget,cb) {
    let seen=0, old;
    do {
        old=cursor;
        if (a[cursor++] !== 7) continue;
        seen++;
        cb(old,cursor);
    } while (cursor < n && --budget!==0);
    return [cursor,old,budget,seen];
}
const input=new Uint8Array(1024);
function remember(a,b){order.push(a,b)}
for(let i=0;i<120;i++)inspect(input,0,1024,1250,remember);
for(let pos=0;pos<1024;pos+=97)input[pos]=7;
for(let n=0;n<=1024;n+=19) {
    order.length=0;
    print(inspect(input,0,n,608,remember),order);
}
let accesses=0;
const proxy=new Proxy({300:7},{get(o,p){++accesses;return o[p]}});
print(inspect(proxy,0,512,700,remember),accesses);
const coerced={valueOf(){order.push("convert");return 5}};
print(inspect(input,coerced,101,50,remember),order.slice(-3));

