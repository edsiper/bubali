// Stage all inputs before the first store and preserve ordering on a miss.
function marker(x) {
    if (typeof x === "number" && Object.is(x,-0)) return "-0";
    return x === undefined ? "undefined" : String(x);
}
function show(row) {
    return [row.first,row.second,row.third,row.last].map(marker).join("|");
}
function exchange(row,other,which) {
    const before = other.first;
    if (which) {
        other.first = row.second;
        row.second = row.third;
        row.third = before;
        other.last = other.first;
    } else {
        other.first = row.third;
        row.third = row.second;
        row.second = before;
        other.last = row.second;
    }
    return before;
}
function readAfter(row,other,v) {
    let was = other.first;
    row.first = v;
    row.last = other.first;
    return was;
}
function replace(row,which) {
    if (which) row.first = row.third;
    row.first = row.second;
    row.second = row.first;
    return row.first;
}
function row(a,b,c,d){return {first:a,second:b,third:c,last:d}}
const a=row(true,-0,"a",null), b=row(27,41,NaN,undefined);
for(let n=0;n<400;n++) {
    const other = (n & 4) ? b : a;
    print(n,marker(exchange(a,other,n&1)),show(a),show(b));
    print(marker(readAfter(other,b,n)),show(a),show(b));
    if(n % 7 === 0) print(marker(replace(other,n&1)),show(other));
}
const log=[];
Object.defineProperty(a,"third",{
    get(){log.push("get",a.first,a.second);return 99;},
    set(v){log.push("set",v,a.first,a.second);throw "stop";}
});
for(let n=0;n<20;n++) {
    log.length=0;
    try{exchange(a,(n&2)?a:b,n&1)}catch(e){log.push(e)}
    print(log.map(marker).join("/"),show(a),show(b));
}
const c=row(2,4,6,8), derived=Object.create(c);
print(marker(readAfter(c,derived,-0)),show(c),show(derived));
const proxy=new Proxy(c,{
    get(t,k,r){print("get",k,marker(t.first));return Reflect.get(t,k,r)},
    set(t,k,v,r){print("set",k,marker(v));return Reflect.set(t,k,v,r)}
});
print(marker(exchange(c,proxy,true)),show(c));
print(marker(exchange(proxy,c,false)),show(c));
Object.defineProperty(c,"third",{writable:false});
print(marker(exchange(c,c,false)),show(c));

const child={n:0,switch(x){this.n=x;return this}};
const parent={
    child,stamp:0,
    use(x){this.stamp=this.child.n;this.child.switch(x);return this.child}
};
for(let i=1;i<=300;i++) print(i,parent.use(i)===child,child.n,parent.stamp);
child.switch = function(x) {print("new",this===child,x,parent.stamp);throw "late"};
try{parent.use(301)}catch(e){print(e,parent.stamp,child.n)}
Object.defineProperty(parent,"stamp",{set(x){print("stamp",x);this.child={n:999,switch(v){print("replaced",v)}}}});
print(parent.use(302).n,child.n);

// Argument identity and rejected stores across strict and sloppy receivers.
function strictSet(a,b,x) {
    "use strict";
    a.first=x;
    b.first=x+1;
    return a.first;
}
for(let i=0;i<100;i++)print(strictSet(a,b,i),a.first,b.first);
Object.freeze(b);
try {strictSet(a,b,1234)}catch(e){print(e.name,a.first,b.first)}

