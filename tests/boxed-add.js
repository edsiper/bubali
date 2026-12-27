// Compare string addition with observable conversions after warmup.
const signs=["","a","b","\u0000","\u00e9","\ud83d","\ude03","😃","x".repeat(160)];
const strings=signs.map(s=>new String(s));
function add(a,b){return a+b}
function append(a,b){const y=a+b;return y+"!"}
function twice(a,b){return (a+b)+(a+b)}
for(let i=0;i<320;i++) {
    const a=strings[i%strings.length];
    add(a,"!");append(a,a);twice("",a);
}
for(let i=0;i<strings.length;i++) for(let j=0;j<strings.length;j++) {
    const a=strings[i],b=strings[j];
    print(JSON.stringify([add(a,b),add(a,signs[j]),append(signs[i],b),twice(a,b)]));
}
const changes=[
    (obj,log)=>{obj.valueOf=function(){log.push("override");return 17}},
    (obj,log)=>{Object.defineProperty(obj,"valueOf",{get(){log.push("method");return null}})},
    (obj,log)=>{obj[Symbol.toPrimitive]=function(hint){log.push(hint);return 23n}},
    (obj,log)=>{Object.setPrototypeOf(obj,{toString(){log.push("string");return "new"}})},
    (obj,log)=>{obj.toString=()=>{log.push("unused");throw 1}},
    (obj,log)=>{Object.defineProperty(obj,Symbol.toPrimitive,{get(){log.push("throw");throw 7}})},
    (obj,log)=>{obj.valueOf=function(){log.push("symbol");return Symbol()}},
];
for (const change of changes) {
    const sum=Function("a","b","return a+b");
    const a=new String("L"),b=new String("R");
    const log=[];
    for(let k=0;k<166;k++)sum(a,b);
    change(a,log);
    for(const pair of [[a,b],[b,a],[2,a],[a,a],[Object(8),b],[b,Symbol("s")]]) {
        try {log.push(sum(...pair))}catch(e){log.push(e.name || e)}
    }
    print(log.join(","));
}
for (const base of [String.prototype,Object.prototype]) {
    const sum=Function("a","b","return a+b");
    const log=[];
    const a=new String("L"),b=new String("R");
    for(let k=0;k<154;k++)sum(a,b);
    Object.defineProperty(base, Symbol.toPrimitive,{configurable:true,get(){
        log.push("get");return function(hint){log.push(hint);return 4}
    }});
    try {log.push(sum(a,b),sum("abc",a),sum(b,2))}finally{delete base[Symbol.toPrimitive]}
    print(log.join(","));
}
function middle(a,b,fn) {
    const first=a+b;
    fn();
    return first+(a+b);
}
const one=new String("x"),two=new String("y");
function nothing() {}
for(let i=0;i<200;i++)middle(one,two,nothing);
print(middle(one,two,()=>{one.valueOf=()=>"z"}));
const source=new String("w");
const sink=new String("w");
const conversion={
    [Symbol.toPrimitive](){sink[Symbol.toPrimitive]=()=>12;return 7}
};
print(add(conversion,sink));
let count=0;
const proxy=new Proxy(source,{get(o,k,r){
    count++;
    if(k===Symbol.toPrimitive)return undefined;
    if(k==="valueOf")return ()=>"p";
    return Reflect.get(o,k,r);
}});
print(add(proxy,proxy),count);
