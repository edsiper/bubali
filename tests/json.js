"use strict";
const keys=["id","price","flag","name","extra"];
const variants=[
    '{"id":1,"price":0.25,"flag":true,"name":"normal"}',
    '{"id":1,"price":2,"flag":false,"name":"xyz","extra":14}',
    '{"id":1,"flag":["red","green"],"name":"xyz"}',
    '{"id":1,"price":2,"flag":false,"name":"xyz","id":4}',
    '{"name":"\\ud834\\udd1e","flag":true,"id":null}',
    '{"id":1,"price":0.125,"flag":true,"name":"\\u0000"}',
    '{"i\\u0064":1,"price":.5,"name":"bad"}'.replace(".5","0.5"),
    '{"id":1,"price":2}',
    '{"id":{},"price":{"id":5,"name":"nested"},"flag":[{"id":6}]}',
    '{"__proto__":{"id":3},"toString":{},"":"empty"}',
    '{"\\u0001":1,"\\\"":2,"\\\\":3,"\\udc00":4,"\\ud800":5}',
    '{"id":1,"0":2,"88":3,"7":4,"2a":5}',
    '{"id":1,"price":-0,"flag":true,"name":"n","toJSON":8}',
    '{"id":null,"price":-1.23, "flag":false,"name":"b"}',
    '{"id":1,"price" :2, "flag": true, "name":"c"}',
    '{"id":-0.0,"price":123456789.123456,"flag":null,"name":"d"}',
    '{"id":5,"price":12345678901234.56,"flag":[],"name":"e"}',
    '{"id":2,"price":5.0000000000000001,"flag":true,"name":"f"}'
];
function check(a){
    const text="["+a.join(",")+"]";
    const items=JSON.parse(text);
    const plain=JSON.stringify(items);
    const revived=JSON.parse(text,(key,x)=>x);
    if(plain!==JSON.stringify(revived))throw Error("records");
    print(plain);
}
check(variants);
check(variants.slice().reverse());
for(let k=0;k<variants.length;k++){
    const x=variants[k];
    check([variants[0],x,x,variants[1],variants[1],variants[3]]);
    const v=JSON.parse(x);
    print(Object.keys(v).join(":"),Object.getPrototypeOf(v)===Object.prototype,Object.is(v.id,-0));
}
function read(input){
    try { return JSON.stringify(JSON.parse(input)); }
    catch(e){return e.name;}
}
for(const tail of ["","]","}",",}",",]","x",",1}",',"price":1,}',',"price" :3]',',"price":09}',',"price":null,"flag":[1,2,]}']){
    JSON.parse(variants[0]);
    print(read('{"id":4'+tail));
}
let hit=0;
const obj=JSON.parse(variants[1]);
Object.defineProperty(obj,"price",{get(){hit++;delete obj.name;return 2.5}});
print(JSON.stringify(obj),hit);
Object.prototype.toJSON=function(key){++hit;return key+"!"};
const item=JSON.parse(variants[2]);
print(JSON.stringify(item),hit);
delete Object.prototype.toJSON;
const cyclic=JSON.parse(variants[1]);
cyclic.child=cyclic;
try {JSON.stringify(cyclic)}catch(e){print(e.name)}
const src=JSON.parse('{"id":0.1,"price":-0.0,"flag":-1.00,"name":1.356789e6}',(k,v,c)=>{
    if(k)print(k,c.source);
    return v;
});
print(JSON.stringify(src));
const decimals=["","+",".","-.","+.","+.1","-.03","-0.",".0",".001000000000000","0.000000000000001","123456789012345.","-1.005","-9999.9999","1e+00","12.3.4","0xAB","40.0400"];
for(const x of decimals)print(JSON.stringify(x),Number(x),Object.is(Number(x),-0),read(x));


// Delimiters and escape sequences straddle every possible SIMD boundary.
const special = ['"', "\\", "\r\n", "\0", "\t\b\f", "\x1f", "\x20", "\uD000", "\uD7FF",
                 "\uD800", "\uDC00", "\uDBFF\uDFFF", "\uDC00\uD800", "\r🎨\n", "漢字"];
for(let i=0;i<48;++i){
    const row = special.map(x => "a".repeat(i)+x+"z".repeat(48-i));
    const encoded=JSON.stringify(row);
    const decoded=JSON.parse(encoded);
    if(JSON.stringify(decoded)!==encoded || decoded.some((x,j)=>x!==row[j]))throw Error("round trip");
    print(encoded);
    print(read('"'+'x'.repeat(i)+'\x1b'+'y'.repeat(64)+'"'));
}
// Fractions on either side of the exact integer and formatting bounds.
for(const n of [0.000001, -0.000001, 0.00000099999999999, 2.003007, 4294967295.999999,
                4294967296.000001, -4294967295.123456, 9007199254740991, -1e-9, 1e+25]){
    print(n,n.toString(),JSON.stringify([n,n+n*Number.EPSILON,n-n*Number.EPSILON]));
}
for(const s of ["-0.00000000000000", "0.000000000000001", "9".repeat(100), "9".repeat(400),
                "-1.1e-400", "123456789012345.1", "0.0123456789000", "999999999999999"]){
    const n=JSON.parse(s);
    print(n,Object.is(n,-0),JSON.stringify(n));
}

