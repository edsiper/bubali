// Many simultaneously live Number values, parallel copies and late guards.
function integrate(a, out, n, bias, rate, cap, z) {
    var i, x = 0, y = 0, u = 0, v = 0, w = 0, q = 0, r = 0, s = 0,
        t = 0, c = 0, d = 0, e = 0, k = 0, m = 0, p = 0, pos = 0;
    var last = 1, other = 2, tmp = 0, sum = 0;
    for (i = 0; i < n; ++i) {
        x = a[i] * rate + bias;
        y = i - x;
        if (x < -1) x = -1;
        else if (x > cap) x = cap;
        if (y < 0.5) y = 0.5;
        else if (y > cap) y = cap;
        u = x | 0;
        v = y | 0;
        w = u + 2;
        q = v + 1;
        r = x - u;
        s = y - v;
        t = 1 - r;
        c = 1 - s;
        d = z + u * 2;
        e = z - v * 3;
        k = a[(d + q) & 31];
        m = a[(e + w) & 31];
        p = t * (k + c) + s * m + r;
        tmp = last;
        last = other;
        other = tmp;
        sum += p + last - other;
        out[pos++] = p;
    }
    return [i,x,y,u,v,w,q,r,s,t,c,d,e,k,m,p,pos,last,other,tmp,sum].join();
}
let data = Array.from({length:96}, (_, i) => ((i * i + 3) % 67) / 8);
let dst = [];
for (let i=0; i<40; i++) integrate(data,dst,96,-3,1.375,43,7);
for (let n of [0, 1, 2, 9, 33, 95, 96, 97]) {
    let output = [];
    print(integrate(data, output, n, -3, 1.375, 43, 7));
    print(output.length, output[0], output[31], output[n-1]);
}
const mixed = data.slice(), partial = new Array(96).fill(-1);
Object.defineProperty(mixed, 26, {get() {
    print("read", partial.findIndex(v => v === -1), partial[25], partial[26]);
    return mixed[31]+0.5;
}});
print(integrate(mixed, partial, 96, -3, 1.375, 43, 7), partial.join());
const typed = new Float64Array(data);
print(integrate(typed, new Float32Array(96), 96, -3, 1.375, 43, 7));
data[63] = "9";
print(integrate(data, [], 96, 1.125, -0.25, 37, 3));
data[12] = null;
data[34] = NaN;
print(integrate(data, data, 96, -0, -0.75, 11, 14), data[95]);
