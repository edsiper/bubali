function populate(m,n,x){for(let i=0;i<n;++i)m.set(i,x+i);return m}
function records(m,n){for(let i=0;i<n;++i)m.set(i,{x:i*2,y:i+1});return m}
function values(s,n){for(let i=0;i<n;++i)s.add(i);return s}
function sum(m,n){let s=0;for(let i=0;i<n;i++)s+=m.get(i);return s}
function multi(m,n){let s=0;for(let i=0;i<n;i++)s+=m.get(i+1)*m.get(i);return s}
function pairs(m,n){let s=0;for(let i=0;i<n;i++){const p=m.get(i);s+=p.x+p.y}return s}
function load(m,a){for(let i=0;i<a.length;++i)m.set(i,a[i]*2);}
for(let k=0;k<3;k++){
    const m=new Map(),r=new Map(),s=new Set(),it=m.entries(),sit=s.values();
    populate(m,100,k);records(r,64);values(s,80);
    print(m.size,it.next().value,sum(m,100),multi(m,99),pairs(r,64),s.size,sit.next().value);
    populate(m,64,k+100);print(m.size,it.next().value,sum(m,100),sum(m,101));
    m.delete(42);print(sum(m,100),[...it].length);populate(m,60,0);print(sum(m,100),[...m.keys()].slice(-4));
    s.delete(48);values(s,100);print(s.size,[...sit].slice(-23));
}
const t=populate(new Map(),90,3);t.set(46,"#");print(sum(t,90));
t.get=function(i){return i+1};print(sum(t,90));
const c=new Map();let effects=[];
Object.defineProperty(c,"set",{get(){effects.push(c.size);return Map.prototype.set}});
populate(c,36,2);print(c.size,effects.join(','));
const m=new Map(),a=Array.from({length:120},(_,i)=>i);
Object.defineProperty(a,69,{get(){print(m.size,m.get(68));m.delete(13);return 2}});
load(m,a);print(m.size,m.get(69),m.has(13),[...m.keys()].slice(-4));
const proto=Map.prototype;let seen=0,store=proto.set;
proto.set=function(k,v){seen++;return store.call(this,k,2*v)};
const other=populate(new Map(),100,2);
proto.set=store;print(seen,sum(other,100));
let mixed=new Map([["k",4],[4,8]]);
populate(mixed,30,1);print(mixed.size,sum(mixed,30),Array.from(mixed.keys()).slice(0,7));
function zero(m,n){for(let i=-0;i<n;++i)m.set(i,i);}
let z=new Map();zero(z,10); print(z.size,1/z.keys().next().value,1/z.get(0));


function shifted(m,s,n,k) {
    for(let i=0;i<n;++i)m.set(k+i, i*3);
    for(let j=0;j<n;++j)s.add(j-k);
    let total=0;
    for(let i=0;i<n;++i)total+=m.get(i+k);
    return total;
}
function line(m,s,n,k) {
    print(shifted(m,s,n,k),m.size,s.size,[...m.keys()].slice(0,4),
        [...s.keys()].slice(-4),m.get(k),m.has(-0),s.has(0));
}
for(const k of [-2147483648, -131, -0, 5, 2147483647, 0.5, '1', 2**53]){
    const a=new Map(), b=new Set(), it=a.entries();
    line(a,b,140,k);
    print(it.next().value);
    line(a,b,85,k);
    a.delete(k);b.delete(-k);
    line(a,b,141,k);
    print([...it].slice(-2));
}
function adjust(m,k,n){for(let i=1;i<=n;++i)m.set(i-k,-i)}
function slice(m,k,n){let total=0;for(let i=1;i<=n;++i)total+=m.get(i-k+2);return total;}
for(const k of [9,0,-1,100000]){
    const a=new Map();adjust(a,k,150);
    adjust(a,k+2,165);
    print(a.size,slice(a,k,159),slice(a,k,162),[...a.keys()].slice(-4));
}
function addInto(a,b,delta,n) {
    for(let i=0;i<n;++i)a[i+delta]+=b[i];
    return a.slice(0,3)+"/"+a.slice(-3);
}
for(const d of [0,5,9,12,-3,0.1,"1"]){
    const a=Array.from({length:120},(_,i)=>i);
    print(d,addInto(a,a,d,109),a[0],a[-1]);
}
function mix(){
    const a=new Map(), b=new Set();
    const keys=Array.from({length:1009},(_,i)=>{
        switch(i%7){
            case 0:return Symbol('sym'+i);
            case 1:return {x:i};
            case 2:return i/10;
            case 3:return -i;
            case 4:return BigInt(i)*12345678901234567890123456789n;
            case 5:return 'key-'+i;
            case 6:return [i];
        }
    });
    keys.push(-0,0,NaN,1/0,-1/0,1n,0n,"",null,undefined,false,true);
    for(let j=0;j<20;++j){
        let hits=0,total=0;
        for(let i=0;i<2500;++i){
            let k=keys[(i*251+j*41)%keys.length];
            if(typeof k==="bigint")k=BigInt(String(k));
            if(typeof k==="string")k=("_"+k).slice(1);
            if((i%5)<j%5){
                if(a.delete(k))hits++;
                b.delete(k);
            }else{
                a.set(k,i+j);b.add(k);
            }
        }
        for(const k of keys){if(b.has(k))total+=a.get(k);}
        print(j,hits,a.size,b.size,total,[...a.values()].slice(-3));
    }
}
mix();
