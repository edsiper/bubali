// More live results than caller-saved registers, with unaligned logical
// starts and independent reads and stores to overlapping views.
function mix(v, n, k, target) {
    let i=0, a=0,b=1,c=2,d=3,e=4,f=5,g=6,h=7,j=8,l=9,m=10,p=11;
    do {
        a = a + v[i] | 0;
        b = b ^ (v[i] >>> k);
        c = (c - v[i]) | 0;
        d = (d + a) & 0x7fff;
        e = e ^ (c | d);
        f = (f << 3) + b | 0;
        g = (g + f) | 0;
        h = (h >> k) ^ j;
        j = (~j + i) | 0;
        l = (l + j) | 0;
        m = m ^ f ^ h;
        p = (p + m) | 0;
        target[i] = p ^ c;
    } while (++i < n);
    return [a,b,c,d,e,f,g,h,j,l,m,p,i,target[0],target[n-1]];
}
function split(input,out,stop,mask) {
    let x=17,y=23,i=0,t=0;
    do {
        t=input[i];
        x = (x + t) | 0;
        if ((x & mask) > 3) {
            y = (y ^ x) | 0;
            out[i] = x + y;
        } else {
            x = (y + x) | 0;
            out[i] = x - y;
        }
    } while (++i < stop);
    return [x,y,t,i,out[stop-1]];
}
for (const T of [Int8Array, Uint8Array, Int16Array, Uint16Array, Int32Array, Uint32Array]) {
    const full=new T(293), out=full.subarray(1);
    for(let i=0;i<full.length;i++) full[i]=i%5?i*19549:-i*1381;
    for(let k=0;k<100;k++)mix(full,128,k,out);
    for (const len of [1,2,4,29,130,292,293,294]) {
        print(T.name,len,mix(full,len,len,out));
        print(split(full,out,len,13));
        print(split(full,out,len,0));
    }
}
const v=new Uint32Array(100).fill(0xffffffff);
const target=new Int16Array(74);
for(let i=0;i<240;i++) mix(v,70,i,target);
print(mix(v,100,31,target));
print(split(v,target,100,7));
let calls=0;
const slow={get 0(){calls++;return 3},get 1(){calls++;return -1}};
print(mix(slow,2,1,target),calls);

