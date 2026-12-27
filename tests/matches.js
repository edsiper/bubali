"use strict";
function score(re,s,bias) {
    let match,total=bias;
    while ((match=re.exec(s))!==null)
        total+=Number(match[1])+match[2].length+(Number(match[3])^bias);
    return [total,match===null,re.lastIndex,RegExp.lastMatch,RegExp.$1,RegExp.$2,RegExp.$3,RegExp.lastParen];
}
function measure(re,s){
    let m, x=0,y=1,z=5;
    while((m=re.exec(s))){
        const index=m.index;
        x+=m[1].length+Number(m[2]);
        y+=index;
        z=(z*31+x+(m.length<<2))|0;
    }
    return [x,y,z,m,re.lastIndex,RegExp.leftContext.slice(-7),RegExp.rightContext.slice(0,7)];
}
function count(re,s){
    let n=0;
    while(re.test(s))n++;
    return [n,re.lastIndex,RegExp.lastMatch];
}
function calc(re,s,x,y) {
    let m;
    while((m=re.exec(s))!=null){
        x-=m[1];
        y*=+m[2];
    }
    return [x,y];
}
function captured(re,s){
    let m,total=0;
    while((m=re.exec(s))!==null)total+=Number(m[1]);
    return [total,RegExp.$1,RegExp.$2,RegExp.lastMatch];
}
function absent(re,s){
    let m,total=0;
    while((m=re.exec(s)))total+=Number(m[3]);
    return total;
}
function concatenate(re,s){
    let m,list="";
    while((m=re.exec(s)))list+=m[1];
    return list.slice(-10);
}
function overridden(re,s){
    let m,total=0, saved;
    while((m=re.exec(s))){
        saved=m;
        total+=m[1].length;
    }
    return [total,saved[1],m];
}
function sideEffect(re,s){
    let m,total=0;
    while((m=re.exec(s)))total+=m[1].length;
    return [total,m];
}
function simple(s){
    let m,t=0,re=/([a-z]+)=([0-9]+)/g;
    while((m=re.exec(s)))t+=m[1].length+Number(m[2]);
    return t;
}
const words="one=17;two=809;three=14;four=93".repeat(30);
print(simple(words));
const text="10ABC333 20D4 30ZZ9999 ".repeat(84);
for(const re of [/(\d+)([A-Z]+)(\d+)/g,/(\d+)([A-Z]+)(\d+)/gd,/(\d+)([A-Z]+)(\d+)/gy]){
    for(const i of [0,2,6,55,9999,2.3,-1]){
        re.lastIndex=i;
        print(score(re,text,5));
    }
}
for(const s of [words,words+"@","é"+words,"é=44;"+words,""]){
    print(measure(/([a-z]+)=(\d+)/g,s),count(/[a-z]+/g,s));
    print(captured(/(\d+)?;([a-z]+)/g,s));
    print(concatenate(/(\d+)/g,s));
}
print(calc(/(\d+),(\d+)/g,"2,3 4,5 5,3 ".repeat(100),3,1));
print(calc(/(a)|(b)/g,"ab".repeat(101),3,1));
const optional=/(\d+)([a-z]+)?(,)/g;
try {print(score(optional,"1a,2b,3,",4))}catch(e){print(e.name,optional.lastIndex,RegExp.lastMatch)}
const frozen=Object.freeze(/(\d+)/g);
try {captured(frozen,text)}catch(e){print(e.name)}
let actual=/(\d+)/g, custom=0;
Object.defineProperty(actual,"exec",{get(){custom++;return RegExp.prototype.exec}});
print(sideEffect(actual,text),custom);
print(overridden(/(\d+)/g,text));
const original=Number;
let seen=0;
Number=function(x){seen++;return original(x)+1};
print(captured(/(\d+)/g,text),seen);
Number=original;
let visits=0;
const rx=/(\d+)/g;
rx.lastIndex={valueOf(){visits++;return 3}};
print(captured(rx,text),visits);
const a=Array.prototype;
Object.defineProperty(a,"3",{get(){visits++;return "17"},configurable:true});
const v=absent(/(\d+)/g,text);
delete a[3];
print(v,visits);
let passes=3;
const dynamic={exec(){return passes--?["x","sample"]:null}};
print(sideEffect(dynamic,words),passes);
const repeated=/(\d+)/g;
print(captured(repeated,text),captured(repeated,"-"),captured(repeated,"x".repeat(40)+"2"));

