"use strict";
function series(a,b,n) {
    for(let i=0;i<n;i++){
        const next=a+b;
        a=b;
        b=next;
    }
    return [a,b];
}
function reverse(a,b,n) {
    for(let j=3;j<=n;++j){
        const next=a-b;
        a=b;
        b=next;
    }
    return [a,b];
}
function steps(x,y,z,n){
    for(let i=0;i<n;++i){
        x+=y;
        z=x-z;
        x--;
        y++;
        z=~z;
        y^=0x123456789abcdef01n;
        y&=0b111111111111111111111111111111111n;
        x|=0o123456701234567012345670n;
    }
    return [x,y,z];
}
function mirror(x,n){
    for(let i=0;i<n;i++)x=-x;
    return x;
}
function parallel(x,y,z,n){
    let i=0;
    for(;i<n;++i){
        const a=x;
        x=y;
        y=z;
        z=a;
        z+=y;
    }
    return [i,x,y,z];
}
function edge(x,y,n){
    let i=0, a=1n;
    for(;i<n;++i){
        x++;
        a+=x;
        y-=1n;
    }
    return [i,x,y,a];
}
function add(x,n){
    for(let i=-0;i<n;++i)x+=1n;
    return x;
}
function wrongType(x,n){
    for(let i=0;i<n;i++){
        x++;
        x=x+1;
    }
    return x;
}
function plus(x,n){
    for(let i=0;i<n;++i){
        x+=2n;
        +x;
    }
    return x;
}
const top=1n<<255n;
const vals=[0n,1n,-1n,0xffffffffffffffffn,1n<<127n,-(1n<<192n),top,-top,top-1n,-top+1n,(1n<<512n)+13n];
for(const v of vals){
    for(const n of [0,1,2,31,49,99,380]){
        print(v,n,series(v,1n,n),reverse(v,-2n,n),steps(v,7n,-11n,n));
        print(mirror(v,n),parallel(1n,-1n,v,n),edge(v,-v,n),add(v,n));
    }
}
for(const c of [1n,33n,90n,100n,200n]) {
    print(add(top-c,257),edge(top-c,-top+c,257),series(top-c,3n,200));
}
for(const fn of [add,wrongType,plus]){
    for(const x of [0,1n,"A",{valueOf(){print("convert");return 1n}}]){
        try {print(fn(x,70))}catch(e){print(e.name)}
    }
}
for(const n of [true,-0,NaN,1,11.3,100,3n]){
    print(series(1n,1n,n),reverse(0n,1n,n));
}
print(series(1,2,50),series("x","y",7));
print((-1n)**(2n**70n+1n),0n**(2n**120n),1n**(2n**110n));

