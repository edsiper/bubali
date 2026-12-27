// Missing values must only turn into NaN at arithmetic use sites.
function show(x) {return Object.is(x,-0)?"-0":typeof x+" "+String(x)}
function get(a,i){return a[i]}
function observe(a,b,i,j) {
    const x=a[i],y=b[j], value=x+y;
    const after=[show(x),show(y),x===y,x==y,typeof x,x===undefined,show(value),show(x*4),show(y/2),show(x%2)];
    try { after.push(x.p) } catch (e) { after.push(e.name) }
    return after.join(",");
}
function retain(a,i,v) {const x=a[i];v[0]=x*2;return [typeof x,0 in v,show(v[0])].join()}
const input=[.25,,4.25,undefined,-0,NaN,Infinity,-Infinity,9], output=[];
for(let i=0;i<200;i++){
    observe(input,input,0,2);
    retain(input,2,output);
    get(input,0)
}
function stage() {
    for(let i=0;i<10;i++)for(let j=0;j<10;j++){
        print(i,j,observe(input,input,i,j),show(get(input,i)),retain(input,i,output));
    }
}
stage();
const proto=Object.create(Array.prototype);
Object.defineProperty(proto,"1",{value:44,writable:true,configurable:true});
Object.setPrototypeOf(input,proto);stage();
delete proto[1];
input[1]=undefined;
stage();
const values=[0,-0,1.25,"x","",true,false,null,undefined,12n,Symbol("sym"),["52"],
             {valueOf(){return 5}},{valueOf(){throw EvalError("bad")}}];
for(let i=0;i<values.length;i++){
    const v=values[i];
    let log=[];
    const a=[7,23],b=[8,45];
    Object.defineProperty(a,1,{get(){log.push("a");return v}});
    Object.defineProperty(b,1,{get(){log.push("b");return values[values.length-i-1]}});
    for(const f of [()=>get(a,1),()=>observe(a,b,1,1),()=>retain(a,1,output)]){
        try { print(i,show(f()),log.join()) } catch(e) { print(i,e.name,log.join()) }
    }
}
for (const mode of ["getter","setter","proxy","throw","inherit","convert","sparse","shrink"]) {
    const select=Function("a","k","return a[k]");
    const a=[1,2,3];
    for(let i=0;i<90;i++) select(a,i%3);
    const log=[];
    const k={toString(){log.push("toString");return "1"}};
    let v=a;
    switch(mode) {
        case "getter": Object.defineProperty(a,1,{get(){log.push(1);return 7}});break;
        case "setter": Object.defineProperty(a,1,{set(v){log.push("set")}});break;
        case "proxy": v=new Proxy(a,{get(o,k){log.push(k);return o[k]}});break;
        case "throw": Object.defineProperty(a,1,{get(){log.push(2);throw TypeError("stop")}});break;
        case "inherit": delete a[1]; Object.setPrototypeOf(a,{get 1(){log.push("inherited");return 42}});break;
        case "convert": k.toString=()=>{log.push("convert");a.length=0;return "1"};break;
        case "sparse": delete a[1];a[1e7]=7;break;
        case "shrink": a.length=0;break;
    }
    for(const input of [k,1,"1",-1,1e7]){
        log.length=0;
        try{print(mode,show(select(v,input)),log.join())} catch(e){print(mode,e.name,log.join())}
    }
}
