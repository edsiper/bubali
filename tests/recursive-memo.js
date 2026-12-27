// Closed numeric recursion is eligible for result reuse only while the
// same binding resolves to the same closure and the depth budget suffices.
function choose(n) {
    if(n>=24) return 1/n;
    if(n>0) return choose(n-1)+choose(n-3);
    return 1/n;
}
function odd(n){return n<2?n+1:odd(n-1)*2-odd(n-2)}
function bits(n){return n<3?n|0:(bits(n-3)+bits(n-2))^(n*1470)}
function value(n){return n<2?n:value(n-1)+value(n-2)}
for(let n=0;n<150;n++) {
    odd(9);bits(11);choose(10);value(11);
}
for(let k=0;k<5;k++) {
    for(const n of [0,-0,1.5,1,2.25,5,6,8,12.5,13,14,16.125,64,128,129,-64,-65,-2.25,1e45,Infinity,NaN]) {
        print(choose(n),choose(n-64),choose(n+64));
        if(n>=0 && n<=16.5) print(value(n),bits(n),odd(n));
    }
}
const original=value;
function replacement(n){return 2*n}
value=replacement;
print(original(12));
value=original;
print(original(12));
const calls=[];
Object.defineProperty(globalThis,"lookup",{get(){calls.push(1);return via},configurable:true});
function via(n){ return n<2?n:lookup(n-1)+lookup(n-2) }
print(via(9),calls.length);
for(let k=0;k<6;k++) {
    const copy=Function("return function walk(n){if(n<=2)return 3-n;return walk(n-1)-walk(n-2)}")();
    for(let i=0;i<54;i++)copy(9);
    print(k,copy(10),copy(11),copy(12));
}
