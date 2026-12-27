// Prototype slots can be replaced or moved after native compilation.
// The receiver of an accessor is the original primitive.
function primitive(proto, value, other) {
  const method = Function("a", "return a.sample");
  const load = Function("a", "return a.sample");
  let seen=0, s=0;
  Object.defineProperty(proto,"sample",{configurable:true,writable:true,value:7});
  for(let i=0;i<160;i++){
    s+=method(value);
    s+=load(i%2 ? value : other)||0;
  }
  proto.sample=13;
  s+=method(value);
  for(let i=0;i<57;i++)proto["temp"+i]=i;
  s+=method(value);
  delete proto.temp0;
  s+=method(value);
  Object.defineProperty(proto,"sample",{configurable:true,get:function(){
    "use strict"; if(this!==value)throw Error("receiver"); return 20+seen++;
  }});
  s+=method(value);
  s+=method(value);
  delete proto.sample;
  print(typeof value,s,seen,method(value),load(nullSafe(other)));
  for(let i=1;i<57;i++)delete proto["temp"+i];
  for(const missing of [null,undefined]){
    try{method(missing);throw new Error("missing");}
    catch(e){if(!(e instanceof TypeError))throw e;}
  }
}
function nullSafe(x){return x||0;}
primitive(String.prototype,"hello","world");
primitive(Number.prototype,0,-2);
primitive(Number.prototype,-Infinity,{sample:2});
primitive(Boolean.prototype,true,false);
primitive(Symbol.prototype,Symbol("x"),2);
primitive(BigInt.prototype,1n,3n);
function test(s,i){return s.length+s.charCodeAt(i)+s.codePointAt(i);}
let sum=0;
for(let i=0;i<500;i++)sum+=test("abc",i%3);
print(sum);
for(const s of ["A😃\uD800B", "é", "", "a\u0301", "a".repeat(511)+"💐"]) {
  print(s.length,[-1,0,1,2,3,NaN,Infinity,-Infinity,0.5,511,512].map(i=>test(s,i)).join());
}
const save=String.prototype.charCodeAt;
String.prototype.charCodeAt=function(i){return 3+i;};
print(test("a",0));
String.prototype.charCodeAt=save;
Object.defineProperty(String.prototype,"charCodeAt",{configurable:true,get(){return function(){return 5;};}});
print(test("b",0));
Object.defineProperty(String.prototype,"charCodeAt",{configurable:true,writable:true,value:save});
print(test("a",0));
function one(s){return s["0"];}
String.prototype[0]="first";
let values="";
for(let i=0;i<80;i++)values+=one(i%3?"abc":"");
delete String.prototype[0];
print(values, one(""),one("x"));

