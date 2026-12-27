// UTF-16 offsets include interior surrogate boundaries on views of long strings.
function direct(s,k,p){
    return [s.startsWith(k,p),s.endsWith(k,p),s.includes(k,p),s.indexOf(k,p),s.lastIndexOf(k,p)].join()
}
function callHas(fn,s,k,p){return fn.call(s,k,p)}
function callFirst(fn,s,k,p){return fn.call(s,k,p)}
function callLast(fn,s,k,p){return fn.call(s,k,p)}
function callStart(fn,s,k,p){return fn.call(s,k,p)}
function callEnd(fn,s,k,p){return fn.call(s,k,p)}
const P=String.prototype, methods=[P.startsWith,P.endsWith,P.includes,P.indexOf,P.lastIndexOf];
const calls=[callStart,callEnd,callHas,callFirst,callLast];
function borrowed(s,k,p){return calls.map((f,i)=>f(methods[i],s,k,p)).join()}
function empty(s){return [s.includes(),s.indexOf(),s.lastIndexOf(),s.startsWith(),s.endsWith()].join()}
const base="\ud83d\udc31βabaあāx".repeat(68);
const subjects=["","x","a","abababa","undefined","xxundefinedundefined",base.slice(10,510).slice(27,397)];
const needles=["","ab","x","あ","ā","\udc31","\ud83d","β","\ud83d\udc31","undefined",undefined];
for(let i=0;i<300;++i){
    const s=subjects[i%subjects.length],k=needles[i%needles.length];
    direct(s,k,i%61);borrowed(s,k,i%61);empty(s)
}
for(const s of subjects) {
    print(s.length,empty(s));
    for(const k of needles) {
        let values=[];
        for(const p of [undefined,-2147483648,-0.1,0,1.9,2,7,32,67,130,135,324,365,s.length+1,2147483647]){
            const d=direct(s,k,p),b=borrowed(s,k,p);
            if(d!==b)throw Error(d+" vs "+b);
            values.push(d);
        }
        print(values.join("|"));
    }
}
for(const p of [NaN,Infinity,-Infinity,2**40,-(2**40),null,true,"2",{}])
    print(direct("βabba","a",p),borrowed("βabba","a",p));

let events=[];
const object={toString(){events.push("receiver");return "abba"}};
const key={get [Symbol.match](){events.push("match");return false},toString(){events.push("key");return "b"}};
const offset={valueOf(){events.push("position");return 1}};
function log(fn){
    events=[];
    let value;
    try{value=fn()}catch(e){value=e.name}
    print(value,events.join())
}
for(let i=0;i<calls.length;i++){
    const fn=calls[i],method=methods[i];
    log(()=>fn(method,object,key,offset));
    log(()=>fn(method,"abc",/b/,offset));
    log(()=>fn(method,null,key,offset));
    log(()=>fn(method,"abc",Symbol(),offset));
    log(()=>fn(method,"abc","a",{valueOf(){events.push("throw");throw RangeError()}}));
    log(()=>fn(methods[(i+1)%methods.length],"abc","a",2));
    log(()=>fn(new Proxy(method,{apply(t,r,args){events.push("proxy");return Reflect.apply(t,r,args)}}),"abc","a",2));
    method.call=function(s,k,p){events.push("overridden");return p};
    log(()=>fn(method,"x","x",9));
    delete method.call;
    log(()=>fn(method,"x","x",0));
}

