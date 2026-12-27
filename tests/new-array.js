// The constructor distinguishes a length from a single element by type.
function make(C,x){return new C(x)}
function direct(C,x){return C(x)}
function pair(C,x,y){return new C(x,y)}
function several(C,x,y,z,w){return C(x,y,z,w)}
function none(C){return new C()}
function mark(x){
    if (typeof x==="number" && Object.is(x,-0)) return "-0";
    if (typeof x==="object" && x!==null) return "obj";
    return typeof x+":"+String(x)
}
function flag(a){
    return [a.length,Object.getPrototypeOf(a)===Array.prototype,Array.isArray(a),
        Object.keys(a).join("/"),0 in a,1 in a,2 in a,3 in a,
        mark(a[0]),mark(a[1]),mark(a[2]),mark(a[3])].join("|")
}
const A=Array;
for(let i=0;i<300;i++){
    make(A,3);direct(A,1);pair(A,i,i+1);several(A,i,i,i,i);none(A)
}
const obj={valueOf(){throw 12},toString(){throw 14}};
const inputs=[0,-0,1,2,3,4,true,"2",undefined,null,1n,Symbol("s"),obj,{},[],NaN,-1,-3.25,1.5,Infinity,-Infinity,4294967296,5,6,13,175,16381,65535,4294967294,4294967295];
for(let pass=0;pass<2;pass++){
    for(const x of inputs) {
        for(const fn of [make,direct]){
            try{
                const arr=fn(A,x);
                print(fn.name,mark(x),flag(arr));
                if(arr.length<=16){
                    arr[1]=x;
                    const second=arr.slice();
                    print(flag(second),flag(second.reverse()),flag(arr.concat([,3])));
                    arr.length=1;
                    print(flag(arr));
                    arr.unshift("new");
                    print(flag(arr));
                }
            }catch(e){print(fn.name,mark(x),e.name||e)}
        }
        print(flag(pair(A,x,undefined)),flag(several(A,x,"next",0,-0)));
    }
}
const row=make(A,4);
let hits=0, last;
Object.defineProperty(Array.prototype,2,{get(){return 42},set(v){hits++;last=this},configurable:true});
row[2]=55;
const seen=row[2], row2=several(A,1,2,3,4);
delete Array.prototype[2];
print(seen,hits,last===row,flag(row),flag(row2));
const proxy=new Proxy(A,{
    construct(C,args,t){print("construct",args.length,t===proxy);return Reflect.construct(C,args,t)},
    apply(C,t,args){print("apply",args.length);return Reflect.apply(C,t,args)}
});
print(flag(make(proxy,3)),flag(direct(proxy,2)),flag(pair(proxy,1,2)));
function Other(size){this.size=size}
print(make(Other,20).size,make(A,1).length,none(Other) instanceof Other);
class Sub extends Array {}
print(flag(make(Sub,3)),make(Sub,3) instanceof Sub);
for(let i=0;i<100;i++) print(flag(make(i%3===0?Sub:A,i%6)));
for(const bad of [0,{},null,undefined,()=>0])try{make(bad,9)}catch(e){print(e.name)}

