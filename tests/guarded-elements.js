// A watched prototype can change while an optimized activation is live.
function load(a,k){return a[k]}
function extend(a,x){return a.push(x)}
function put(a,k,x){a[k]=x}
function update(a,k,f){const old=a[k];f();return [old,a[k]].join("/")}
const ordinary=Object.create(Array.prototype);
const original=Array.prototype.push;
let events=[];
function record(v){events.push(v)}
function warm(a){
    for(let i=0;i<200;++i) {
        load(a,2);put(a,1,i);extend(a,i);update(a,2,()=>{});
    }
}
const parent=Object.create(ordinary), a=Object.setPrototypeOf([1,2,,4],parent);
warm(a);
print(a.length,load(a,2),Object.hasOwn(a,"2"));
print(update(a,2,()=>Object.defineProperty(ordinary,"2",{
    get(){record("read");return 73},
    set(v){record("write"+v)},
    configurable:true
})));
put(a,2,11);
print(load(a,2),events.join(),Object.hasOwn(a,"2"));
delete ordinary[2];
print(load(a,2));
Object.defineProperty(parent,a.length,{set(x){record("append"+x)}});
print(extend(a,33),Object.hasOwn(a,204),events.join());
const mid=[], child=Object.setPrototypeOf([,,,],mid);
function peek(o,k){return o[k]}
function add(o,k,v){o[k]=v}
for(let i=0;i<220;++i){peek(child,0);delete child[1];add(child,1,i)}
print(peek(child,0));mid[0]=37;print(peek(child,0));
delete mid[0];print(peek(child,0));
Object.setPrototypeOf(mid,new Proxy(Array.prototype,{
    get(t,k,r){record("get"+String(k));return 17},
    set(t,k,v,r){record("set"+String(k));return true}
}));
delete child[1];
add(child,1,44);
print(peek(child,0),Object.hasOwn(child,"1"),events.join());
const p=[], s=Object.setPrototypeOf([],p);
function watch(){return s[0]}
for(let i=0;i<250;++i){watch();extend([],i)}
print(watch());extend(p,88);print(watch());
let counter=0;
let v=[,1];
const mid2=Object.create(Array.prototype);
Object.setPrototypeOf(v,mid2);
for(let i=0;i<350;++i) load(v,0);
Object.defineProperty(mid2,"0",{get(){if(++counter===1)delete mid2[0];return counter},configurable:true});
print(load(v,0),load(v,0),counter);
print(Array.prototype.push===original);

