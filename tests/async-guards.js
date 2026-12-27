"use strict";
const output = [];
function note(x) { output.push(String(x)); }
function resolve(x) { return Promise.resolve(x); }
function watch(p,yes,no) { return p.then(yes,no); }
async function wrap(x) { return await resolve(x); }
async function bare(x) { return await x; }
async function record(x) { note(await x); }
async function check(x, label) {
    try {
        const a=await wrap(x), b=await bare(x);
        print(label,"yes",typeof a,typeof b,Object.is(a,b),a===x);
    } catch (e) {
        print(label,"error",e.name || e);
    }
    print(output.splice(0).join());
}
async function main() {
    for (let i=0;i<230;i++) {
        const obj={z:i};
        const one=resolve(obj), two=resolve(obj);
        if(one===two||resolve(one)!==one||await watch(one,x=>x)!==obj||
           await wrap(obj)!==obj||await bare(obj)!==obj)throw Error("lost promise identity");
    }
    const values=[1,undefined,NaN,null,"hi",false,-0,1n,Symbol(),{},Object.create(null),[],/x/,()=>{},resolve(31)];
    for (let i=0;i<values.length;i++)await check(values[i],i);
    record(1);
    watch(resolve(2), note);
    record(3);
    note(0);
    await check({then(yes,no){note("call");yes(4);no(5)}},"thenable");
    await check({get then(){note("access");return null}},"inert");
    await check({get then(){note("access");throw 42}},"throw");
    await check(new Proxy({}, {get(o,k){note(k); return undefined}}),"proxy");
    await check(Promise.reject("bad"),"rejected");
    const p = resolve(71);
    Object.defineProperty(p,"constructor",{get(){note("ctor");return Promise}});
    await check(p,"own");
    const q = resolve(72);
    Object.defineProperty(q,"constructor",{get(){note("throwing");throw Error("ctor")}});
    await check(q,"throwing");
    const r = resolve(73);
    watch(r,x=>note(x));
    const orig=Promise.prototype.constructor;
    Promise.prototype.constructor=class P extends Promise {};
    try{
        const s=resolve(r);
        print("ctor changed",s!==r);
        Promise.prototype.constructor=orig;
        await check(s,"new constructor");
    } finally {Promise.prototype.constructor=orig}
    const saved=Object.getOwnPropertyDescriptor(Promise,Symbol.species);
    class P extends Promise {}
    try{
        Object.defineProperty(Promise,Symbol.species,{configurable:true,get(){note("species");return P}});
        const next=watch(resolve(83),x=>x);
        print(next instanceof P);
        await check(next,"species");
    } finally {Object.defineProperty(Promise,Symbol.species,saved)}
    try {
        Object.defineProperty(Object.prototype,"then",{configurable:true,get(){
            note("inherited");return this.magic?resolve=>resolve(this.magic):undefined
        }});
        await check({magic:99},"inherit");
        await check({},"inherit undefined");
    } finally {delete Object.prototype.then}
    const fn=Promise.resolve;
    try{
        Promise.resolve=(x)=>{note("replace");return {then(f){f(x+10)}}};
        await check(123,"new static");
    } finally {Promise.resolve=fn}
    const late={answer:27};
    const task=bare(late);
    late.then=f=>f(late.answer);
    print("late then",await task);
    let accept;
    const pending=new Promise(f=>accept=f);
    const resume=bare(pending);
    accept(23);
    print("pending",await resume);
    for (let i=0;i<500;i++) {
        const t=await bare(i);
        if(t!==i)throw Error("bad resume");
    }
    print("done");
}
main().catch(err=>print("failure",err));
