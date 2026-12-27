"use strict";
function head(a){return BigInt(a[0])}
function calc(a){return a[2]+1}
function inc(a){return a[0]++}
function last(a){return a[6] | 0}
function apply(f,v){try{return String(f(v))}catch(e){return e.name}}
function snapshot(a){
    const list=[];
    for(let i=0;i<a.length;i++)list.push(Object.hasOwn(a,i)?(Object.is(a[i],-0)?"-0":String(a[i])):"hole");
    return list.join();
}
const producers=[
    ()=>[-0],()=>[1,2],()=>[0x3fffffff,0,-0x40000000],
    ()=>[4,3,2,1],()=>[-1,0,-0,3,4,5,6,7],()=>[1,,3],
    ()=>[-0,42n,1],()=>[4,"",false],()=>[2**32,-(2**32),1/2],
    ()=>eval("[12,-34,-0]"),()=>[12,0,3.5,1e90,-9]
];
const actions=[
    a=>a[0]=20,a=>a[1]=2**31,a=>a[2]=4,a=>a[3]={x:7},
    a=>delete a[0],a=>Object.defineProperty(a,"0",{get(){return 12}}),
    a=>Object.defineProperty(a,"2",{value:-6,enumerable:false}),
    a=>{a.length=0;a.length=4},a=>a.splice(1,1,31),a=>a.reverse(),
    a=>a.unshift(-19),a=>a.pop(),a=>a.shift(),a=>a.push(19),
    a=>a.fill(0),a=>a.copyWithin(1,0),a=>a.sort(),
    a=>a[12]=13,a=>Object.freeze(a),a=>Object.seal(a),
    a=>Object.preventExtensions(a),a=>Object.setPrototypeOf(a,{get 2(){return 81}})
];
const nums=[12,-3,4,5,6,7,8];
for(let i=0;i<150;i++){head(nums);calc(nums);last(nums);inc([1,2,3])}
for(const make of producers) {
    const original=make(),before=snapshot(original);
    for(let index=0;index<actions.length;index++){
        const a=make();
        let error="";
        try{actions[index](a)}catch(e){error=e.name}
        print(index,error,a.length,snapshot(a),apply(head,a),apply(calc,a),apply(last,a),apply(inc,a),snapshot(a));
        if(snapshot(original)!==before||snapshot(make())!==before)throw Error("aliased backing");
    }
}
let seed=113;
function next(){seed=(Math.imul(1664525,seed)+1013904223)>>>0;return seed}
for(let trial=0;trial<320;trial++){
    const a=producers[next()%producers.length]();
    for(let j=0;j<12;j++) {
        const action=actions[next()%actions.length];
        try{action(a)}catch(e){}
    }
    print(trial,snapshot(a),apply(head,a),apply(calc,a),apply(last,a));
}
