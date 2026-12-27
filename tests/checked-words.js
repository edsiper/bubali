// Test exact guards for signed arithmetic, including the boundaries at
// -2^31, 2^31, -0 and the first integers that are rounded by binary64.
function repr(x) { return Object.is(x,-0)?"-0":typeof x+" "+String(x) }
function record(fn,a,b) {
    try { return repr(fn(a,b)) }
    catch(e) { return e.name }
}
const events=[];
const numbers=[0,1,2,3,-1,-3,32,-32,213,-755,46340,46341,32767,65535,
               0x40000000,-0x40000000,0x7fffffff,-0x80000000,0x80000000,
               0xffffffff,0x100000000,-0x80000001,2**53-1,2**53,2**100,
               -0,2.5,-2.5,1/3,1e100,NaN,Infinity,-Infinity,undefined,null,
               true,false,"3","",4n,Symbol("s"),{valueOf(){events.push(1);return 11}},
               {valueOf(){events.push(2);throw TypeError("stop")}}];
const operations=[
    "x/y","x%y","((x/y)|0)+1","(x%y)&255","x+y","x-y","x*y","x*0","x*2","x*-1","x*-128","(x|0)/2","x/64",
    "x%8","(x-1)*-4","((x+y)*8)/2","((x+1)%16)*3","(x*y)|0",
    "(((x+y)*8)>>31)^3","((x*y)<<4)>>>0","(((x&y)|12345)>>>5)+127",
    "((x|y)*0)^7","((x^y)>>32)*17","((x<<y)>>>31)-2","((x>>y)<<8)&4095",
    "((x>>>y)+44)&127","(((((((x+y)*8)/4)%16)<<21)>>2)|19)^4",
    "(x===1?x+y:x-y)*-8","((x&&y)+1)/8","((x||y)-1)<<0",
    "((x+y)*1073741824)|0","((x+1)*8)/4","(x/8)|0","(x/4+2)**2"
];
for(const expr of operations) {
    for(let pass=0;pass<3;pass++) {
        const fn=Function("x","y","return "+expr);
        let s=0;
        for(let i=0;i<192;i++) s+=fn((i%32+1)*64,2);
        print(expr,pass,repr(s));
        if(pass===0) print(record(fn,0,-1),record(fn,-0,3));
        if(pass===1) print(record(fn,numbers.at(-2),numbers.at(-1)));
        if(pass===2) print(record(fn,-0x80000000,0x7fffffff));
        for(let i=0;i<numbers.length;i++) {
            const x=numbers[i], y=numbers[(i*7+3)%numbers.length];
            events.length=0;
            print(i,record(fn,x,y),record(fn,y,x),record(fn,x,2),events.join(""));
        }
    }
}
function typed(a,b) {
    try { return (((a*b)/4+3)>>>1)^92 }
    finally { events.push(a===b) }
}
for(let i=0;i<135;i++)typed(i*2,2);
for(const num of numbers) {
    events.length=0;
    print(record(typed,num,2),events.join());
}
