"use strict";
const original=RegExp.prototype.exec;
function test(re, text) {return re.test(text)}
function exec(re, text) {return re.exec(text)}
function warm(r) {
    for(let i=0;i<120;i++) {
        test(r,"cbaaxx");
        exec(r,"aba");
    }
}
const trace=[];
const list=[/a/g,/b/y,/(?:a|😀)/ug,/(ab)(a)?/d,/x*/g,/b/];
for(const r of list) {
    warm(r);
    for(const value of [0,1,2,3,4,5,6,10,-3,5.75,Infinity,-Infinity,NaN,1.25,1234567891234,undefined,null,false,"1"]){
        for(const fn of [test,exec]){
            r.lastIndex = value;
            const m=fn(r,"ba😀abx");
            print(r.flags,fn.name,value,m===null?"miss":typeof m==="boolean"?m:m.index+"/"+m[0],r.lastIndex);
        }
    }
    for(let i=0;i<150;i++)r["x"+i]=i;
    for(let i=0;i<145;i++)delete r["x"+i];
    r.lastIndex=0;
    print(test(r,"abc"),r.lastIndex,exec(r,"aab"),r.lastIndex);
    Object.defineProperty(r,"exec",{configurable:true,get(){trace.push("own");return original}});
    r.lastIndex=0;print(test(r,"aaba"),trace.join(),r.lastIndex);
    delete r.exec;
}
const r=/t/g;
warm(r);
r.lastIndex={valueOf(){r.extra=7;trace.push("number");return 1}};
print(test(r,"tt"),r.lastIndex,r.extra);
const origTest=RegExp.prototype.test;
try {
    RegExp.prototype.exec=function(s){trace.push(s);return null};
    print(test(/x/,"x"),trace.join());
    Object.defineProperty(RegExp.prototype,"exec",{get(){trace.push("get");return original},configurable:true});
    print(test(/x/,"x"),trace.join());
    Object.defineProperty(RegExp.prototype,"exec",{value:()=>7,writable:true,configurable:true});
    try{test(/x/,"x")}catch(e){print(e.name)}
    RegExp.prototype.test = () => 57;
    print(test(/x/,"x"));
} finally {
    Object.defineProperty(RegExp.prototype,"exec",{value:original,configurable:true,writable:true});
    RegExp.prototype.test=origTest;
}
for(const v of [Object.freeze(/x/),Object.freeze(/x/g),Object.freeze(/z/y)]) {
    for(const fn of [test,exec]) {
        try{print(fn(v,"x"),v.lastIndex)}catch(e){print(e.name)}
    }
}
