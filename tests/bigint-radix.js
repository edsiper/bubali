"use strict";
const alphabet = "0123456789abcdefghijklmnopqrstuvwxyz";
function fromDigits(text, base) {
    let n = 0n;
    const sign = text[0] === "-" ? -1n : 1n;
    for (let i = sign < 0n ? 1 : 0; i < text.length; i++) {
        const digit = alphabet.indexOf(text[i]);
        if (digit < 0 || digit >= base) throw Error("Invalid digit");
        n = n * BigInt(base) + BigInt(digit);
    }
    return sign*n;
}
const mask = 0x92ba796a419cadef1af80efe1435b2247f5e84e61f384dban;
for (const width of [0,1,2,3,4,5,31,32,61,62,63,64,65,66,67,68,69,95,125,126,127,128,129,130,131,190,191,192,193,194,195,249,254,255,256,257,258,319,320,321,511,512,513,1025]) {
    const bit = 1n << BigInt(width);
    const v = bit | ((bit - 1n) & mask);
    for (const base of [2,4,8,16,32]) {
        for (const n of [bit-1n,bit,v,-v]) {
            const s = n.toString(base);
            if (fromDigits(s,base) !== n) throw Error("Round trip failed at " + width + " bits, base " + base);
            print(base,width,s);
        }
    }
}
for(let base=2;base<=36;base++){
    const v=(mask<<104n)+1735n;
    print(base,v.toString(base),(-v).toString(base));
}
