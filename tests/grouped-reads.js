// Adjacent own-data loads in expressions and argument lists.
function pair(p) { return p.x + p.y }
function pack(a,b,c,d,e) { return [a,b,c,d,e].join("/") }
function read(p) { return pack(p.x,p.y,p.z,p.w,p.tail) }
function record(p) { return [p.x,p.y,p.x,p.z,p.y] }
function receiver() { return pack(this.x,this.y,this.z,this.w,this.tail) }
function check(actual, expected) {
  if (actual !== expected) throw new Error(actual + " !== " + expected)
}
const small={x:10,y:20};
const point={x:"x",y:"y",z:3,w:4,tail:5};
for(let i=0;i<96;i++) {
  small.x=i;
  check(pair(small),i+20);
  point.w=i;
  check(read(point),"x/y/3/"+i+"/5");
  check(receiver.call(point),"x/y/3/"+i+"/5");
  check(record(point).join(),"x,y,x,3,y");
}
let events=[];
const changing={
  get x() {
    events.push("first");
    Object.defineProperty(this,"y",{value:20,configurable:true});
    return 2
  }, y:10,z:30,w:40,tail:50
};
print(pair(changing),read(changing),receiver.call(changing),events.join());

const proxy=new Proxy(point,{
  get(t,k){events.push(k);return Reflect.get(t,k)}
});
events=[];
print(read(proxy),events.join());
events=[];
print(record(proxy).join(),events.join());
events=[];
const thrown={get x(){events.push("x");return 12},get y(){events.push("y");throw 7},
              get z(){events.push("z");return "unexpected"}};
try {read(thrown)} catch(e){print(e,events.join())}
try {pair(null)} catch(e){print(e.name)}
print(pair({x:"one",y:"two"}),pair({y:9,x:8}));
delete point.z;
Object.setPrototypeOf(point,{get z(){return this.w+1}});
print(read(point),receiver.call(point));

function captured(p) {
  function replace(){p={x:20,y:21}}
  return {replace,read:()=>p.x+p.y};
}
const box={x:2,y:3}, item=captured(box);
for(let i=0;i<120;i++)check(item.read(),5);
Object.defineProperty(box,"x",{get(){item.replace();return 100}});
print(item.read(),item.read());

function choose(a,b,useA) { return pack(a.x, useA ? a.y : b.y, a.z, b.w, a.tail) }
for(let i=0;i<120;i++)choose(point,changing,true);
print(choose(point,changing,false));
function mutate(o) { o.y+=1;return o.x }
function callBetween(o) { return pack(o.x,mutate(o),o.y,o.w,o.tail) }
let ordinary={x:1,y:2,z:3,w:4,tail:5};
for(let i=0;i<100;i++) callBetween(ordinary);
print(callBetween(ordinary));
function wide(o){return [o.a,o.b,o.c,o.d,o.e,o.f,o.g,o.h,o.i,o.j,o.k].join()}
const values={a:11,b:12,c:13,d:14,e:15,f:16,g:17,h:18,i:19,j:20,k:21};
for(let i=0;i<120;i++) wide(values);
print(wide(values));
values.g={toString(){return "g"}};
print(wide(values));
