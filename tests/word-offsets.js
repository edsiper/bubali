"use strict";
const values = [
    -0,0,1,-1,2,-2,0.25,0.1,2**30,-(2**30),2**31-1,-(2**31),
    2**32,2**53-1,2**53,2**54,Number.MAX_VALUE,Number.MIN_VALUE,
    Infinity,-Infinity,NaN,"1",true,null,1n,Symbol(),{valueOf(){return 17}}
];
const pairs = [
    [4294967295,4294967294], [4294967295,4294967295],
    [4294967295,2147483648], [2147483648,4294967296],
    [9007197107257343,9007197107257342], [9007197107257344,9007197107257343],
    [9007199254740991,9007199254740991], [9007199254740992,9007199254740992],
    [4294967295.125,4294967294.125], [4294967296,3]
];
for(const [a,b] of pairs)for(const op of ["+-","-+","++","--"]){
    const fn = Function("x","return (x"+op[0]+a+")"+op[1]+b);
    for(let i=0;i<160;i++)fn(i);
    const results=values.map(x=>{
        try{const r=fn(x);return Object.is(r,-0)?"-0":String(r)}
        catch(e){return e.name}
    });
    print(a,b,op,results.join());
}
