function wrapper() {
  return function() { this.start.apply(this, arguments); };
}
const W=wrapper(), Q=wrapper();
function initialize(x,y,z) {
  if (!x) x=0;
  this.x=x;
  this.y=y?y:0;
  this.z=z<0?-z:z;
  this.sum=this.x+this.y+this.z;
}
W.prototype={ start:initialize };
Q.prototype={ start(a,b,c) { this.x=a; this.y=b; this.z=c; this.sum=a-b*c; } };
const run=(ctor,x,y,z)=>new ctor(x,y,z);
function probe(ctor,x=2,y=3,z=-4){
  const o=run(ctor,x,y,z);
  print(ctor===W, Object.getPrototypeOf(o)===ctor.prototype, JSON.stringify(o), Object.keys(o).join("|"));
}
let checksum=0;
for(let i=0;i<300;i++)checksum+=run(W,i,i-1,-i).sum;
print(checksum);
probe(W);
probe(Q);
probe(W,"a",false,0);
probe(W,NaN,-0,1/0);
let calls=0, log=[];
const prior=W.prototype;
W.prototype={start(x,y){ calls++; this.x=x+y; }};
probe(W);
W.prototype=prior;
Object.defineProperty(prior,"x",{configurable:true,set(x){log.push(x);this.alt=x;},get(){return this.alt*2;}});
probe(W);
delete prior.x;
probe(W);
Object.defineProperty(prior,"sum",{value:-1,configurable:true,writable:false});
probe(W);
delete prior.sum;
Object.defineProperty(prior,"start",{configurable:true,get(){ calls++; return initialize; }});
probe(W);
Object.defineProperty(prior,"start",{configurable:true,value:initialize,writable:true});
initialize.apply=function(thiz,args){ calls+=2; thiz.args=Array.from(args); };
probe(W);
delete initialize.apply;
let oldApply=Function.prototype.apply;
Function.prototype.apply=function(thiz,args){calls++; thiz.flag=args[0]+10;};
const modified=run(W,4,5,6);
Function.prototype.apply=oldApply;
print(modified.flag);
probe(W);
const baseProto=Object.getPrototypeOf(prior);
Object.setPrototypeOf(prior,new Proxy(baseProto,{set(t,k,v,r){calls+=4;return Reflect.set(t,k,v+1,r);}}));
probe(W);
Object.setPrototypeOf(prior,baseProto);
probe(W);
W.prototype=new Proxy(prior,{get(t,k,r){calls++;return Reflect.get(t,k,r);}});
probe(W);
W.prototype=prior;
prior.start=new Proxy(initialize,{apply(t,obj,args){calls++; return Reflect.apply(t,obj,args);}});
probe(W);
prior.start=initialize;
delete prior.start;
try{probe(W);}catch(e){print(e.name);}
prior.start=initialize;
probe(W);
print(calls,log.join(","));

function WithEffects() { this.setup.apply(this,arguments); calls++; }
WithEffects.prototype.setup=initialize;
function F() { this.do.apply(this, arguments); }
F.prototype.do=function(source){this.x=source.o.value;};
for(let i=0;i<100;i++) {
  checksum+=new WithEffects(i,2,3).sum;
  checksum+=new F({o:{get value(){calls++;return i;}}}).x;
}
print(checksum,calls);

function mergeWithDefault(a,b,c,d,e) {
  let t = a < 0 ? -a : a;
  if (!b) b=10;
  if (c>4) c+=2;
  return t + b + c + (d ? d : 3) + (e ? -e : 1);
}
for(let i=-100;i<100;i++)checksum+=mergeWithDefault(i,i%3,i%8,i%2,i%11);
print(checksum,mergeWithDefault("2",0,1,0,false));

