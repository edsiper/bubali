// Scalar replacement must preserve evaluation order and all escape paths.
(function(){
    "use strict";
    function points(n,bias) {
        const a = [];
        for(let i=0;i<n;++i) a.push({x:i+bias,y:2*i});
        let total=0;
        for(const p of a) total += p.x + p.y;
        return total;
    }
    function numbers(n,x) {
        const a=[];
        for(let i=2;i<=n;i++) a.push(i*x);
        let result=7;
        for(const item of a) result -= item*item;
        return result;
    }
    function real(n,x,y) {
        const a=[];
        for(let i=1;i<=n;i++) a.push({first:i*x,second:y/i,third:i+x});
        let sum=3;
        for(const q of a) sum += (q.third - q.second)*q.first;
        return sum;
    }
    for(let i=0;i<30;++i) {points(94,i);numbers(40,i);real(90,i,i+1)}
    function repr(x) {return Object.is(x,-0) ? "-0" : String(x)}
    for(let n of [-1,-0,0,1,2,3,3.5,15,31,32,33,127,512,2049]) {
        for(let x of [-0,0,1,-3,0.25,1e15,1e-16,Infinity,-Infinity,NaN]) {
            print(n,repr(x),repr(points(n,x)),repr(numbers(n,x)),repr(real(n,x,3)));
        }
    }
    // Coercing a nonnumeric argument can mutate the array prototype
    // between successive pushes, or expose the result to an accessor.
    let log="";
    let x={ valueOf(){ log+="n";return log.length } };
    print(points(6,x),log);
    print(numbers(5,x),log);
    print(points(4,"test"));
    try {points(4,1n)} catch(e){print(e.name)}
    const original=Array.prototype.push;
    let escaped;
    try {
        Array.prototype.push=function (v) {
            escaped=this;
            v.x+=100;
            return original.call(this,v);
        };
        print(points(5,0),escaped.length,escaped[2].x);
    } finally {Array.prototype.push=original}
    const iterator=Array.prototype[Symbol.iterator];
    try {
        Array.prototype[Symbol.iterator]=function*(){
            escaped=this;
            for(let i=this.length-1;i>=0;i-=2) yield this[i];
        };
        const val=points(6,3);
        print(val,escaped.length,escaped[0].x);
    } finally {Array.prototype[Symbol.iterator]=iterator}
    const proto=Object.getPrototypeOf([][Symbol.iterator]()),next=proto.next;
    let n=0;
    try {
        proto.next=function(){++n;return next.call(this)};
        const val=points(9,1);
        print(val,n);
    }finally{proto.next=next}
    let hits=0;
    try{
        Object.defineProperty(Array.prototype,"push",{configurable:true,get(){hits++;return original}});
        const result=points(3,2);
        print(result,hits);
    }finally{Object.defineProperty(Array.prototype,"push",{value:original,writable:true,configurable:true})}
    const index=2;
    let redirected;
    try {
        Object.defineProperty(Array.prototype,index,{configurable:true,set(v){redirected=v},get(){return {x:2,y:3}}});
        const r=points(5,10);
        print(r,redirected.x,redirected.y);
    } finally{delete Array.prototype[index]}
    print(points(512,1),numbers(1024,3),real(44,2,11));
    function keep(n,ref) {
        const a=[];for(let i=0;i<n;++i)a.push({x:i,y:i*i});
        ref[0]=a;
        let sum=0;for(const p of a)sum+=p.y;
        return sum;
    }
    function close(n) {
        const a=[];for(let i=0;i<n;++i)a.push({x:i});
        let sum=0;for(const p of a)sum+=p.x;
        return ()=>[sum,a,a[4]];
    }
    function miss(n) {
        const a=[];for(let i=0;i<n;++i)a.push({x:i});
        let sum=0;for(const p of a)sum+=p.extra;
        return sum;
    }
    const ref={};
    for(let i=0;i<50;++i){keep(8,ref);close(8);miss(8)}
    let count=0;
    try {
        Object.defineProperty(Object.prototype,"extra",{get(){++count;return this.x+4},configurable:true});
        print(miss(64),count);
    } finally {delete Object.prototype.extra}
    const [k,a,f]=close(10)();
    print(k,a.length,a[4]===f,a[9].x,keep(11,ref),ref[0][10].y);
})();
