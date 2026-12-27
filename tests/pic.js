
function fields(o,k){return o[k]}
function change(o,x){o.x+=o.y+x;return o.x;}
const data=[{x:1,y:3},{y:7,x:2},{a:10,y:4,x:3},{b:5,x:2,y:6}];
for(let n=0;n<6;n++){
 let total=0;
 for(let i=0;i<1000;i++){
  let o=data[i%data.length];
  total+=change(o,i);
  total+=fields(o,(i&4)?'x':'y');
 }
 print(total);
 if(n===0)data.push({x:8,y:2,k:1},{p:3,y:7,x:1});
 if(n===1)Object.defineProperty(data[3],'x',{get(){return this.b},set(v){this.b=v*2}});
 if(n===2)data.splice(0,1);
 if(n===3)delete data[2].y;
}
const len=a=>a.length;
for(let i=0;i<10;i++)print(len([2,3]),len({length:9}),len('abc'));


function mutable(records, n) {
    const lengths = [[1,2,3], { length: 16 }, "hello", new Uint32Array(17), { x: 1, length: 9 }];
    for (let i = 0; i < n; i++) {
        const r = records[i % records.length];
        r.position = { i, r };
        if ((i & 127) === 1) r["extra" + i] = i;
        const length = lengths[(i >> 4) % lengths.length].length;
        print(r.position.i, r.position.r === r, length);
    }
}
const records = [{ position: 0 }];
for (let i = 0; i < 5; i++) {
    mutable(records, 512);
    const r = {};
    for (let j = 0; j <= i; j++) r["prefix" + j] = j;
    r.position = undefined;
    records.push(r);
}
let traps = 0;
Object.defineProperty(records[1], "position", {
    get() { traps++; return this.backing; },
    set(v) { traps++; this.backing = v; }
});
Object.freeze(records[2]);
mutable(records, 1024);
print(traps);
