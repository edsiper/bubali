//! Small cross-tier regressions. These run offline without a Test262 checkout.
const std = @import("std");
const bubali = @import("root.zig");

fn check(source: []const u8, expected: []const u8) !void {
    try checkDialect(source, expected, false);
}

fn checkDialect(source: []const u8, expected: []const u8, d8: bool) !void {
    for ([_]bubali.JitMode{ .off, .baseline, .auto, .optimized }) |mode| {
        if (!bubali.jit_supported and mode != .off) continue;
        var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = mode, .threshold = 3, .time_zone = "UTC", .dialect = .{ .d8 = d8 } });
        defer vm.deinit();
        const result = vm.eval(source, "regression.js") catch |err| {
            const msg = if (err == error.Exception) try vm.valueText(vm.temp(), vm.exception) else vm.diagnostic.message;
            std.debug.print("{t} failed at {d}:{d} with {s}\n", .{ mode, vm.diagnostic.loc.line, vm.diagnostic.loc.column, msg });
            return err;
        };
        try std.testing.expectEqualStrings(expected, try vm.valueText(vm.temp(), result));
        if (mode != .off) {
            try std.testing.expect(vm.stats.native_entries > 0);
            try std.testing.expectEqual(0, vm.stats.interpreted_entries);
            try std.testing.expectEqual(0, vm.stats.fallbacks);
        }
    }
}

test "bitwise truncation includes out-of-range doubles and dynamic shifts" {
    try check(
        \\function f(x, y) { return [x|0, x>>>y, x<<y, ~x, x^y].join('/'); }
        \\function fold(n, x) {
        \\    let a = x;
        \\    for(let i=0;i<n;i++) a = ((a<<5)-a+i)|0;
        \\    return a;
        \\}
        \\[fold(32768,1), f(-1.125,32), f(2**63 + 2048,1),
        \\ f(-(2**83 + 2**31),-1), f(Infinity, NaN), f(NaN,0), f(2**84,0)].join(';')
    , "2121285633;-1/4294967295/-1/0/-33;2048/1024/4096/-2049/2049;-2147483648/1/0/2147483647/2147483647;0/0/0/-1/0;0/0/0/-1/0;0/0/0/-1/0");
}

test "indexed strings retain lone surrogates and count code units" {
    try check(
        \\const s = "𐐀zxあ".repeat(100);
        \\[s.length,s.charCodeAt(185),s.indexOf("あ",344),s.slice(337,340),s[469],
        \\ s.substring(180,181).charCodeAt(0),s.at(-1),
        \\ /foo(.+)bar\1/u.test("foo\uD834bar\uD834\uDC00")].join("/")
    , "500/55297/344/zxあ/あ/55297/あ/false");
}

test "dynamic function grammar and distinct parameter environments" {
    try check(
        \\function f(a=1,b=()=>a,c=()=>arguments) {
        \\    var a=2,arguments=3;
        \\    return [a,b(),arguments,c().length];
        \\}
        \\let bad=false;
        \\try { Function("/*", "*/) {"); } catch (e) {bad=e instanceof SyntaxError;}
        \\const test=Function("return [typeof anonymous, 42]");
        \\[...f(),bad,...test(),test.name].join(',')
    , "2,1,3,0,true,undefined,42,anonymous");
}

test "strict class keys, super calls, auto-accessors and order of effects" {
    try check(
        \\let strict=false;
        \\try { class Bad { [Object.freeze({}).x = 1]() {} } } catch(e){ strict=e instanceof TypeError; }
        \\class Base { constructor(n){this.n=n} f(){return this.n} }
        \\class Derived extends Base {
        \\    constructor(){ super((Object.setPrototypeOf(Derived,null),3)) }
        \\    accessor x=4;
        \\    get x(){return 5}
        \\    method(){return super.f((Object.setPrototypeOf(Derived.prototype,null),0))}
        \\}
        \\let d=new Derived();
        \\[strict,d.x,d.method()].join(',')
    , "true,5,3");
}

test "sloppy eval declarations target the variable environment" {
    try check(
        \\function f(){
        \\    function g() {return "before"}
        \\    let o={g(){return "with"}};
        \\    with(o) eval('{ function g(){return "after"} }');
        \\    return g()+","+o.g();
        \\}
        \\function test(x=eval("function g(){'use strict';return this} with({}) {g()}")) {return x}
        \\f()+","+String(test())
    , "after,with,undefined");
}

test "Temporal date arithmetic, precision, rounding and invalid fields" {
    try check(
        \\const date=Temporal.PlainDate.from("2024-01-31").add({months:1});
        \\const time=Temporal.Instant.from("1969-12-31T23:59:59.999999999Z");
        \\const d=Temporal.Duration.from("P1M").total({unit:"days",relativeTo:date});
        \\let error;
        \\try{Temporal.PlainMonthDay.from({month:1,monthCode:"M02",day:5})}catch(e){error=e.name}
        \\[date,time.epochNanoseconds,time.round('second'),d,error].join(',')
    , "2024-02-29,-1,1970-01-01T00:00:00Z,29,RangeError");
}

test "Intl exact decimal input, segmentation, literal date parts and ranges" {
    try check(
        \\const n=new Intl.NumberFormat("en-US",{useGrouping:false,maximumFractionDigits:2});
        \\const s=new Intl.Segmenter("en",{granularity:"grapheme"});
        \\const fmt=new Intl.DateTimeFormat("en-US",{timeZone:"+02:00",year:"numeric",month:"long",day:"numeric"});
        \\const parts=fmt.formatToParts(Date.UTC(2024,1,29,23));
        \\[n.format("9007199254740993.125"),Array.from(s.segment("A👩‍🚀e\u0301")).length,
        \\ parts.map(p=>p.value).join(""),fmt.formatRange(0,0)===fmt.format(0)].join('|')
    , "9007199254740993.13|3|March 1, 2024|true");
}

test "Set side effects and legacy getter definitions use partial descriptors" {
    try check(
        \\const s = new Set([1,2]);
        \\const other = {size:0,has(){},keys(){return {get next(){s.clear();s.add(8);return ()=>({done:true})}}}};
        \\const keys=[...s.union(other)];
        \\const p = new Proxy({},{defineProperty(t,k,d){keys.push(Object.keys(d).sort().join('/'));return true}});
        \\p.__defineGetter__('x',function(){});
        \\keys.join(',')
    , "8,configurable/enumerable/get");
}

test "array loop exits preserve holes, accessors, bounds, and aliasing" {
    try check(
        \\function sum(a){let s=0;for(let i=0;i<a.length;i++)s+=a[i];return s}
        \\const a=Array.from({length:100},(_,i)=>i);
        \\const expected=sum(a);
        \\let reads=0;
        \\Object.defineProperty(a,"64",{get(){reads++;return 11}});
        \\const changed=sum(a);
        \\delete a[22];
        \\const missing=Number.isNaN(sum(a));
        \\function copy(x,y,n){for(let i=0;i<n;i++)y[i]=x[i]+1}
        \\const all=new Uint32Array(101);
        \\copy(all.subarray(0,100),all.subarray(1),100);
        \\function fromView(v){let s=0;for(let i=0;i<v.length;i++)s+=v[i];return s}
        \\const before=fromView(all);
        \\let calls=0;
        \\Object.defineProperty(all,"length",{get(){calls++;return 4}});
        \\[expected,changed,reads,missing,all[100],before,fromView(all),calls].join(',')
    , "4950,4897,2,true,100,5050,6,5");
}

test "floating point indexed reads canonicalize raw NaNs and guard changed buffers" {
    try check(
        \\const b = new ArrayBuffer(1600,{maxByteLength:3200});
        \\const a=new Float64Array(b);
        \\a.fill(2);
        \\function sum(v,n){let s=0;for(let i=0;i<n;i++)s+=v[i];return s}
        \\let result=[sum(a,200)];
        \\const bits = new BigUint64Array(b);
        \\for (const payload of [0xfffb000000000123n, 0xffff000000000123n]) {
        \\  bits[122]=payload;
        \\  result.push(Number.isNaN(a[122]),Number.isNaN(sum(a,200)));
        \\}
        \\b.resize(512);
        \\result.push(sum(a,64),Number.isNaN(sum(a,65)));
        \\b.transfer();
        \\result.push(Number.isNaN(sum(a,4)));
        \\result.join(',')
    , "400,true,true,true,true,128,true,true");
}

test "indexed stores and loads specialize every supported numeric layout" {
    if (!bubali.jit_supported) return error.SkipZigTest;
    for ([_][]const u8{ "Int8", "Uint8", "Int16", "Uint16", "Int32", "Uint32", "Float32", "Float64" }) |layout| {
        var vm = try bubali.Engine.init(std.testing.allocator, .{ .threshold = 4 });
        defer vm.deinit();
        const source = try std.mem.concat(vm.temp(), u8, &.{
            "let a=new ", layout, "Array(300);",
            \\function fill(x,b){for(let i=0;i<x.length;i++)x[i]=i*b-100}
            \\function dot(x,y,n){let s=0;for(let i=0;i<n;i++)s+=x[i]*y[i];return s}
            \\fill(a,235);
            \\const ref=a.reduce((s,x)=>s+x*x,0);
            \\const expected=new a.constructor(1);
            \\dot(a,a,300)===ref && a.every((x,i)=>{expected[0]=i*235-100;return x===expected[0]})
        });
        const code = try vm.compile(source, "views.js");
        const result = try vm.run(code);
        try std.testing.expect(result.is(bubali.Value.yes));
        try std.testing.expect(vm.stats.register_loop_entries >= 2);
        try std.testing.expect(vm.stats.element_hits >= 870);
    }
}

test "recursive numeric calls preserve live operands, argument order and guards" {
    try check(
        \\function tree(x) {return x<2 ? x : tree(x-1) + tree(x-2)}
        \\function ack(m,n){if(m===0)return n+1;if(n===0)return ack(m-1,1);return ack(m-1,ack(m,n-1));}
        \\function rotate(n,a,b,c,d,e){
        \\  if(n<=0)return a*10000+b*1000+c*100+d*10+e;
        \\  return rotate(n-1,b,c,d,e,a)+n;
        \\}
        \\function bits(n,a,b) { if(n>0)return (bits(n-1, (b<<1)^n, ~a) - (n|a))>>>0; return a>>>b; }
        \\const parts = [tree(10),tree("8"),ack(2,5),rotate(2,1,2,3,4,5),bits(3,2,1)];
        \\const old=tree;
        \\tree=x=>x+10;
        \\parts.push(old(6));
        \\let reads=0;
        \\Object.defineProperty(globalThis,"step",{get(){reads++;return via}});
        \\function via(n){return n<=0?1:step(n-1)+1}
        \\parts.push(via(7),reads);
        \\parts.join(',')
    , "55,21,13,34515,33554432,29,8,7");
}

test "native recursion honors depth limits, returns normally afterwards and respects fuel" {
    if (!bubali.jit_supported) return error.SkipZigTest;
    for ([_]u64{ 0, 10000 }) |fuel| {
        var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = .optimized, .max_call_depth = 12, .fuel = fuel });
        defer vm.deinit();
        const result = try vm.eval(
            \\function count(n){return n>0?count(n-1)+1:0}
            \\let result="";
            \\try{count(12)}catch(e){result=e.name}
            \\result+" "+count(11)
        , "depth.js");
        try std.testing.expectEqualStrings("RangeError 11", result.bytes());
        try std.testing.expect(vm.stats.recursive_sites > 0);
        try std.testing.expectEqual(if (fuel == 0) @as(u64, 11) else 0, vm.stats.recursive_hits);
    }
}

test "branch joins retain incoming values and skip observable operations" {
    try check(
        \\function series(n,flag) {
        \\    let a=1, b=2;
        \\    for(let i=0;i<n;i++){
        \\        if(i%3===0) {a+=i;b-=a} else {b+=i;a-=b}
        \\        if(flag)a++;
        \\        if(!flag)b+=i&1 ? 2 : -3;
        \\    }
        \\    return [a,b].join();
        \\}
        \\function side(n,p){
        \\    let m=2;
        \\    for(let i=0;i<n;i++){if(i<3)m=p.x;else m+=p.y()}
        \\    return m;
        \\}
        \\let trace="";
        \\const log=side(9,{get x(){trace+="x";return 1},y(){trace+="y";return 2}});
        \\[series(15,NaN),series(15,1),log,trace].join('/')
    , "-649,252/-1086,416/13/xxxyyyyyy");
}

test "guarded integer remainders agree with floating point, including signed zero" {
    if (!bubali.jit_supported) return error.SkipZigTest;
    var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer vm.deinit();
    const result = try vm.eval(
        \\function range(a,n){
        \\    let s=a;
        \\    for(let i=a;i<n;i++)s+=i%3+i%-5+i%4294967295+i%2147483649+i%2147483648+i%65537+i%1;
        \\    return s;
        \\}
        \\function last(a,n){let s=3;for(let i=a;i<n;i++)s=i%3;return s}
        \\function branch(n){let s=0;for(let i=0;i<n;i++){if(i%3===0)s+=i;else s-=i}return s}
        \\[branch(32768),Object.is(last(-0,1),-0),range(.125,3.125),range(-.75,2.25),
        \\ range(2147483641,2147483644),range(4294967292,4294967295),
        \\ range(4294967295,4294967298),range(4294967296,4294967299)].join(',')
    , "remainder.js");
    try std.testing.expectEqualStrings("-178951510,true,20.75,3.5,21474934717,30064967655,12884901896,8589934615", result.bytes());
    try std.testing.expect(vm.stats.register_loop_entries >= 3);
}

test "calls to floating point helpers preserve live registers inside array loops" {
    try check(
        \\function map(a,n,x,y) { for(let i=0;i<n;i++)a[i]=((x*i-1)%y)+(i%5)**2;return a.join() }
        \\const a=new Float64Array(6);
        \\[map(a,6,3,4),map(a,6,-2.25,-4),map(a,3,3,0)].join(';')
    , "-1,3,5,9,19,2;-1,-2.25,2.5,5.25,14,-0.25;NaN,NaN,NaN,5.25,14,-0.25");
}

test "loop property guards handle aliases, writable changes, conversions and partial exits" {
    try check(
        \\function calc(n,a,b){for(let i=0;i<n;i++){a.x=a.x+b.x;b.x=b.x+1}return a.x}
        \\function sum(a,v,n){for(let i=0;i<n;i++)a.x+=v[i];return a.x}
        \\function coerce(n,a){for(let i=0;i<n;i++){+a;a.x++}return a.x}
        \\function inc(n,a){"use strict";for(let i=0;i<n;i++)a.x++;return a.x}
        \\const o={x:1}, p={x:7};
        \\const log=[calc(5,o,p),p.x,calc(3,o,o)];
        \\let trace="", calls=0;
        \\const a=new Proxy(o,{get(t,k){trace+="r";return t[k]},set(t,k,v){trace+="w";t[k]=v;return true}});
        \\log.push(inc(3,a),trace,inc(10,p));
        \\Object.freeze(p);
        \\try{inc(2,p)}catch(e){log.push(e.name)}
        \\const v={x:3}, data=[1,2,3,4,5,6];
        \\let seen;
        \\Object.defineProperty(data,3,{get(){seen=v.x;v.x=100;return 8}});
        \\log.push(sum(v,data,6),seen);
        \\log.push(coerce(5,{x:1,valueOf(){calls++;return 4}}),calls);
        \\log.join()
    , "46,12,375,378,rwrwrwr,22,TypeError,28,9,6,5");
}

test "integer recurrences require exact intermediate values and validate counter bounds" {
    if (!bubali.jit_supported) return error.SkipZigTest;
    var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer vm.deinit();
    const v = try vm.eval(
        \\function step(a,start,n){let i=start;for(;i<=n;i++)a=((a<<5)-a+i)|0;return [a,i]}
        \\function unsigned(a,n){for(let i=0;i<n;++i)a=(a*17+i)>>>0;return a}
        \\function rounded(a,n){for(let i=0;i<n;i++)a=(a*4294967295+i)|0;return a}
        \\const saved=step(-0,-0,-1);
        \\[step(1,0,32767),step(0,4294967292,4294967295),step(.75,-1,5),
        \\ unsigned(4294967295,2),rounded(2147483647,1),Object.is(saved[0],-0),
        \\ Object.is(saved[1],-0),Object.is(unsigned(-0,0),-0)].join()
    , "ints.js");
    try std.testing.expectEqualStrings("2121285633,32768,-122110,4294967296,-886517566,6,4294967008,-2147483648,true,true,true", v.bytes());
    try std.testing.expectEqual(3, vm.stats.integer_loop_entries);
}

test "parameter expressions retain their own eval environment" {
    try check(
        \\const x=1;
        \\function f(a=44, read=()=>[a, x], lookup=()=>eval("x")) {
        \\  eval("var a, x=2");
        \\  let before=String(a);
        \\  eval("a=3");
        \\  return [read(),lookup(),before,a,x].join("/");
        \\}
        \\function* g(first=eval("var y=8"), read=()=>y) {
        \\  eval("var y=9");
        \\  yield [read(),y].join("/");
        \\}
        \\f()+" "+g().next().value;
    , "44,1/1/undefined/3/2 8/9");
}

test "object environments repeat HasProperty before reading a proxy binding" {
    try check(
        \\const log=[];
        \\const env=new Proxy({x:17},{
        \\  has(t,k){log.push("has");return k==="x"},
        \\  get(t,k){log.push(k===Symbol.unscopables?"scope":"get");return t[k]}
        \\});
        \\with(env) { x; }
        \\log.join(",");
    , "has,scope,has,get");
}

test "enclosing lexical function declarations block inner legacy hoisting" {
    try check(
        \\(function(){
        \\    {function read(){return 1}
        \\      {function read(){return 2}}
        \\    }
        \\    return read()
        \\})();
    , "1");
}

test "for-in follows proxy prototypes and hides shadowed nonenumerable keys" {
    try check(
        \\const proto={x:1,y:2,z:3};
        \\const target={a:1,b:2};
        \\Object.defineProperty(target,"x",{value:5});
        \\const keys=[];
        \\for (const name in new Proxy(target,{getPrototypeOf:()=>proto})) {
        \\  keys.push(name);
        \\  delete target.b;
        \\}
        \\keys.join("-");
    , "a-y-z");
}

test "closing a consumer leaves native iterators without return available" {
    try check(
        \\const it=new Set([1,{},21]).values();
        \\let closed=0;
        \\try { Math.sumPrecise(it) } catch(err){ if(!(err instanceof TypeError))throw err }
        \\const custom={next(){return {value:1}}, [Symbol.iterator](){return this}, return(){++closed;return {}}};
        \\for(const item of custom)break;
        \\[it.next().value,closed].join("/");
    , "21/1");
}

test "failed unbounded regular expression runs advance without skipping alternatives or captures" {
    try check(
        \\const long="a".repeat(65536);
        \\[
        \\ /[a-z]+0/.test(long),
        \\ /^\?|a*$/.exec(long+"!").index,
        \\ /([a]+)9\1/.exec("aa9a").index,
        \\ /[ab]+z|b/.exec("abb").index,
        \\ /x[ab]*$/.exec("xxa").index,
        \\ /(?:aa)*c/.exec("aaaaac").index,
        \\ /(?i:a+)A/.exec("aaaaA")[0],
        \\ /[^0-9]+0/.exec("90x0").index,
        \\ /[a\n]*$/m.exec("a\nax")[0]
        \\].join("/");
    , "false/65537/1/1/1/1/aaaaA/2/a");
}

test "trailing word boundary, optional runs, non-ASCII branches, and Unicode class strings" {
    try check(
        \\const long='xy'.repeat(8192);
        \\[ /\B\w+\B/.exec("aXbXc")[0],
        \\  /[a!]+\b/.exec('aa!')[0],
        \\  /(?:((.*)*)*z)Ā|y/.exec(long).index,
        \\  /^(?:Ā)?z$/.test('z'), /^(?:Ā)*$/.test(''),
        \\  /(?=Ā)|(?!.+Ā)ab/.test('ab'),
        \\  /([^\0-\x7f]+|x)/.test('xx'),
        \\  /[\q{\uD83D\u{DE00}}]/v.test('😀'),
        \\  /[\q{\uD83D\uDE00}]/v.test('😀'),
        \\  /[\q{x\u{D83D}\uDE00}]/iv.test('X😀')
        \\].join('/');
    , "XbX/aa/1/true/true/true/true/false/true/false");
}

test "nondecimal conversion rounds once with ties to even and formats subnormal values" {
    try check(
        \\[0x1000000000000081, Number('0x1000000000000080').toString(16),
        \\ parseInt("1000000000000180",16).toString(16),
        \\ Number("0x"+"f".repeat(256)), Number("0x"+"f".repeat(300)+"!"),
        \\ Number.MIN_VALUE.toString(2).length, (0.1).toString(16)].join("/")
    , "1152921504606847200/1000000000000000/1000000000000200/Infinity/NaN/1076/0.1999999999999a");
}

test "sparse array concatenation and join observe inherited elements and getters in order" {
    try check(
        \\let sparse=Array(2**31+1);
        \\sparse[2**31]=9;
        \\Object.setPrototypeOf(sparse,Object.assign(Object.create(Array.prototype),{3:7}));
        \\let out=["start"].concat(sparse,[12]);
        \\let trace=[], observable=[1,,3];
        \\Object.defineProperty(observable,0,{get(){trace.push(0);observable[1]=2;return 1}});
        \\[out.length,out[4],out.at(-2),out.at(-1),sparse.join(""),
        \\ observable.join(""),trace.length].join("/")
    , "2147483651/7/9/12/79/123/1");
}

test "combinator element closures return the result of the final capability call only once" {
    try check(
        \\let callbacks=[], log=[];
        \\function Ctor(start){start(v=>{log.push(v.join("+"));return "done"},x=>{throw x})}
        \\Ctor.resolve=x=>x;
        \\Promise.all.call(Ctor,Array.from({length:2},()=>({then(fn){callbacks.push(fn)}})));
        \\[callbacks[1](7),callbacks[1](5),callbacks[0](4),callbacks[0](6),log.join()].join("/");
    , "//done//4+7");
}

test "property descriptors observe conversion order and JSON error positions count code units" {
    try check(
        \\let log=[],target={},descs={};
        \\for(let k of ['a','b'])Object.defineProperty(descs,k,{enumerable:true,
        \\ get(){log.push(k);return {get value(){log.push(Object.keys(target).length);return k}}}});
        \\Object.defineProperties(target,descs);
        \\let message;
        \\try{JSON.parse('{"🙂" \r\n  ]')}catch(e){message=e.message}
        \\[log.join(''), target.a+target.b, /position 10 \(line 2 column 3\)/.test(message)].join('/')
    , "a0b0/ab/true");
}

test "ISO parsing rejects malformed time while named zones and nested comments work in legacy dates" {
    try check(
        \\const inputs=["2000-01-01T08:00:00Z","Jan01 00 12:00 AM PST",
        \\ "2000-01-01T08:00:00Z\0ignored","2000-01-01T08:00:00.0005Z",
        \\ "01-Jan-2000 3:00 ((ignored) 04:00) EST","2000/1/1 16:30 +830",
        \\ "2000/1/1 8:00 PM GMT+12:00","1 Jan 08:00 UT 2000"];
        \\const invalid=["2000-01-01T1:00","2000-01-01T24:01Z","2000-01-01T08:00-4",
        \\ "2000-01-01T24:00:00.0001Z","\0Jan 1 2000",
        \\ "2000-01-01 11:00(AM)","unknown12", "Jan 01 2000 20:00 PM"];
        \\const early=new Date("-000010-02-03T01:02:03Z");
        \\[inputs.every(d=>Date.parse(d)===946713600000),
        \\ invalid.every(d=>Number.isNaN(Date.parse(d))),
        \\ Date.parse(early.toUTCString())===+early,
        \\ Date.parse("0001-02-03Z")===Date.UTC(2003,0,2),
        \\ Date.parse("0001-02-03")===Date.parse("0001-02-03T00:00Z")].join("/")
    , "true/true/true/true/true");
}

test "long operator chains preserve left association, conversions and short circuit order" {
    try check(
        \\const literal=eval(Array(3600).fill("'🙂'").join('+'));
        \\const expr=Function('n','return n' + '+1'.repeat(4000));
        \\let calls=0,trace=[];
        \\function f(n){trace.push(n); return n;}
        \\let x=f(1)&&f(2)&&f(0)&&f(3)||f(4);
        \\let y=1+2+'3'+4+({valueOf(){calls++;return 5}});
        \\let z=eval("0"+'+1'.repeat(3100));
        \\[literal.length,expr(2),trace.join(""),x,y,calls,z, 67-14-8-5].join("/")
    , "7200/4002/1204/4/3345/1/3100/40");
}

test "dynamic compilation distinguishes nesting exhaustion from a syntax error" {
    try check(
        \\let large="(".repeat(300)+"42"+")".repeat(300), log=[];
        \\for(const fn of [()=>eval(large),()=>Function("return "+large),()=>eval("1 +")]){
        \\  try{fn()}catch(e){log.push(e.name)}
        \\}
        \\log.join('/')
    , "RangeError/RangeError/SyntaxError");
}

test "break iterator bound methods cache their owner and report UTF-16 boundaries" {
    try check(
        \\function show(type,str){
        \\    let b=new Intl.v8BreakIterator('en',{type});
        \\    const {first,current,next,breakType,adoptText}=b;
        \\    if(first!==b.first || first()!==0 || current()!==0)throw 1;
        \\    adoptText(str);
        \\    const result=[];
        \\    for(let i=next();i>=0;i=next())result.push(current()+'@'+breakType());
        \\    return result.join(',');
        \\}
        \\[show('character','a\u0301🙂'),show('word',"Ab 3.14"),
        \\ show('line',"A B\r\nC"),show('sentence',"A! B")].join('/');
    , "2@none,4@none/2@letter,3@none,7@number/2@none,5@number,6@none/3@none,4@number");
}

test "fused literals preserve keys, inferred names, holes, aliases and ordering" {
    try check(
        \\const log=[];
        \\function make(i) {
        \\  const o = {x:i++,y:i++,z:[i++, ,{a:i}], f:function(){}, '2':i, g:class {}};
        \\  log.push(Object.keys(o).join(''), o.f.name,o.g.name,o.z[2].a,1 in o.z);
        \\  return o;
        \\}
        \\let a=make(1), b=make(5);
        \\a.z[2].a=0; a.f=1; delete a.x;
        \\let q={x:1,x:2,__proto__:null,get y(){return this.x}};
        \\[log.join(':'),b.x,b.y,b.z[2].a,b.f.name,q.y,Object.getPrototypeOf(q)===null].join('/');
    , "2xyzfg:f:g:4:false:2xyzfg:f:g:8:false/5/6/8/f/2/true");
}

test "ordered hash collections compact, handle mixed keys and respect live iterators" {
    try check(
        \\const m = new Map(), log=[];
        \\for(let i=0;i<200;i++)m.set(i,i+1);
        \\for(let i=0;i<150;i++)m.delete(i);
        \\for(let i=0;i<150;i++)m.set(i,10*i);
        \\log.push(m.size,m.get(150),m.get(-0),m.get(42),m.has(100));
        \\m.set(3.25,4).set(NaN,5).set('7',6).set(7,8);
        \\log.push(m.size,m.get('7'),m.get(7),m.get(NaN),m.get(3.25));
        \\const entries=m.keys(); log.push(entries.next().value);
        \\for(let k=0;k<149;k++)m.delete(k);
        \\m.set(20,'twenty'); log.push(entries.next().value);
        \\m.clear();m.set(9,10);log.push(entries.next().value,entries.next().done);
        \\const s=new Set([1,2,3]);
        \\s.forEach(x=>{log.push(x); if(x===2){s.clear();s.add(4);}});
        \\const h=new Map([[2,'first'],['two',2]]);
        \\h.set(2,'updated');log.push(h.size,h.get(2));
        \\log.join(',');
    , "200,151,0,420,true,203,6,8,5,4,150,151,9,true,1,2,4,2,updated");
}

test "hashed strings agree for literals, inline values and views" {
    try check(
        \\const key="π😀".repeat(120), s=("x"+key+"y").slice(1,-1);
        \\const m=new Map([[s,2], [typeof null,5], ["number",6], ["0",4]]);
        \\let n=0;
        \\for(let i=0;i<64;i++){
        \\  n+=m.get(i&1?s:key)+m.get("object")+m.get(typeof i)+m.get(String(0));
        \\  m.set(String(i+1),i);
        \\}
        \\m.set(("!"+s).slice(1),99);
        \\const z=Symbol("object");
        \\m.set(z,7);m.set(-0,1);m.set(NaN,9);m.set(Math.sqrt(-1),10);
        \\[n,m.size,m.get(key),m.get(z),m.get(Symbol("object")),m.get(0),m.get(0/0),m.delete(s),m.has(key)].join()
    , "1088,71,99,7,,1,10,true,false");
}

test "prototype hints revalidate descriptor kind and builtin call identity" {
    try check(
        \\function add(a,b) {return a.push(b)}
        \\const a=[],saved=Array.prototype.push,log=[];
        \\for(let i=0;i<10;i++)add(a,i);
        \\Object.defineProperty(a,"push",{get(){return function(n){return this.length+n}},configurable:true});
        \\log.push(add(a,5)); delete a.push;
        \\Array.prototype.push=function(x){return -x};
        \\const r=add(a,6); Array.prototype.push=saved; log.push(r,add(a,7));
        \\const m=new Map(); function put(k){return m.set(k,1)}
        \\for(let i=0;i<10;i++)put(i);
        \\const p=Object.create(Map.prototype,{set:{get(){return function(x){return x+1}}}});
        \\Object.setPrototypeOf(m,p);log.push(put(10),m.size);
        \\const b=[];Object.defineProperty(Array.prototype,0,{set(x){this.x=x},configurable:true});
        \\const n=add(b,42);delete Array.prototype[0];
        \\log.push(n,b.x,0 in b);
        \\log.join(',');
    , "15,-6,11,11,10,1,42,false");
}

test "JSON handles dense data and switches paths before any observable conversion" {
    try check(
        \\const log=[], s='{"x":-0,"y":"\\ud83c\\udf3f","z":[3,4,5]}';
        \\let v=JSON.parse(s);
        \\log.push(Object.is(v.x,-0),JSON.stringify(v));
        \\let calls=0;
        \\v.z.push({get toJSON(){calls++;return function(k){calls++;return k;}}});
        \\log.push(JSON.stringify(v),calls);
        \\delete v.z[2];
        \\Object.defineProperty(Array.prototype,2,{value:9,configurable:true,writable:true});
        \\let a=JSON.stringify(v.z);
        \\delete Array.prototype[2];log.push(a,calls);
        \\Array.prototype.toJSON=function(k){return k+'!'};
        \\let b=JSON.stringify(v);delete Array.prototype.toJSON;
        \\log.push(b,JSON.stringify({x:1,"7":2,"3":4,y:undefined,z:Symbol()}));
        \\log.push(JSON.stringify(["\ud800",false,NaN,null,undefined]));
        \\log.join('|')
    , "true|{\"x\":0,\"y\":\"🌿\",\"z\":[3,4,5]}|{\"x\":0,\"y\":\"🌿\",\"z\":[3,4,5,\"3\"]}|2|[3,4,9,\"3\"]|4|{\"x\":0,\"y\":\"🌿\",\"z\":\"z!\"}|{\"3\":4,\"7\":2,\"x\":1}|[\"\\ud800\",false,null,null,null]");
}

test "native for of preserves the iterator cursor at accessors, exceptions and sparse tails" {
    try check(
        \\function sum(a){let r=0;for(const v of a)r+=v;return r}
        \\function dot(a){let r=0;for(const v of a)r+=v.x*v.y;return r}
        \\const a=Array.from({length:50},(_,x)=>({x,y:2})), b=new Uint32Array([1,2,3,4,5]);
        \\let effects=[], it=a.values();
        \\it.next();
        \\Object.defineProperty(a[17],"x",{get(){effects.push(17);return it.next().value.x}});
        \\const total=dot(it);
        \\const sparse=[1,2,3,4,5,6,,8,9];
        \\Object.setPrototypeOf(sparse,{__proto__:Array.prototype,get 6(){effects.push(6);sparse.length=8;return 7}});
        \\const r=sum(sparse);
        \\const custom=Object.assign([],{*[Symbol.iterator](){yield 9;yield 8}});
        \\const bad=[1,2,3,4,5,{valueOf(){throw 42}},7].values();
        \\bad.return=()=>{effects.push("closed");return {}};
        \\try{sum(bad)}catch(e){effects.push(e)}
        \\[total,it.next().done,r,sum(b),sum(b),sum(custom),bad.next().value,effects.join("|")].join()
    , "2416,true,36,15,15,17,7,17|6|closed|42");
}

test "array builders commit only successful iterations before getters, aliasing and changed methods" {
    try check(
        \\function fill(n){let r=new Array(n);for(let i=0;i<n;i++)r[i]=i*2;return r}
        \\function build(a,r){for(let i=0;i<a.length;i++)r.push({x:a[i],y:i+1});return r}
        \\function same(a,n){for(let i=0;i<n;i++)a.push(a[i]*2);return a}
        \\function add(dst,n){for(let i=0;i<n;i++)dst.push(i);return dst}
        \\const a=fill(80), effects=[], out=[0];
        \\Object.defineProperty(a,35,{get(){effects.push(out.length,out[35].x);out.push(7);return 42}});
        \\build(a,out);
        \\const dst=[]; let called=0;
        \\Object.defineProperty(dst,"push",{get(){called++;return Array.prototype.push}});
        \\add(dst,16);
        \\const src=fill(80), partial=[];
        \\Object.defineProperty(src,53,{get(){throw new Error("stop")}});
        \\try{build(src,partial)}catch(e){effects.push(e.message)}
        \\[out.length,out[36],out[37].x,out[81].y,partial.length,partial[52].x,
        \\ effects.join("|"),same([1],5).join("/"),dst.length,called].join()
    , "82,7,42,80,53,104,36|68|stop,1/2/4/8/16/32,16,16");
}

test "generated code builds arrays of records and consumes their numeric fields" {
    if (!bubali.jit_supported) return error.SkipZigTest;
    var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer vm.deinit();
    const result = try vm.eval(
        \\function make(n){let a=[];for(let i=0;i<n;i++)a.push({x:i,y:i*2});return a}
        \\function sum(a){let t=0;for(const v of a)t+=v.x+v.y;return t}
        \\const points=make(512);
        \\sum(points)
    , "builders.js");
    try std.testing.expect(result.is(bubali.Value.int(392448)));
    try std.testing.expect(vm.stats.array_builds >= 1);
    try std.testing.expectEqual(512, vm.stats.array_appends);
    try std.testing.expect(vm.stats.register_loop_entries >= 2);
    try std.testing.expect(vm.stats.property_hits >= 1000);
    try vm.collect();
    const last = try vm.eval("points[511].y", "last.js");
    try std.testing.expect(last.is(bubali.Value.int(1022)));
}

test "positional Map and Set loops keep insertion order, recheck methods and handle mixed keys" {
    try check(
        \\function load(m,n,x){for(let i=0;i<n;i++)m.set(i,x+i)}
        \\function keys(s,n){for(let i=0;i<n;i++)s.add(i)}
        \\function sum(m,n){let t=0;for(let i=0;i<n;i++)t+=m.get(i);return t}
        \\function copy(m,a){for(let i=0;i<a.length;i++)m.set(i,a[i]*2)}
        \\const m=new Map(), s=new Set(), mi=m.keys(), si=s.values();
        \\load(m,100,2);keys(s,64);
        \\const a=sum(m,100);
        \\let during;
        \\const data=Array.from({length:128},(_,i)=>i);
        \\Object.defineProperty(data,110,{get(){during=m.size;m.delete(2);return 42}});
        \\copy(m,data);
        \\const b=m.get(110);
        \\load(m,6,8);s.delete(3);keys(s,10);
        \\const mixed=new Map([["k",4],[4,10]]); load(mixed,10,1);
        \\let calls=0; m.get=function(){calls++;return 1};
        \\[a,during,b,m.size,Array.from(mi).at(-1),Array.from(si).at(-1),
        \\ sum(m,40),calls,mixed.size,sum(mixed,10),mixed.get("k")].join()
    , "5150,110,84,128,2,3,40,40,11,55,4");
}

test "native regexp backtracking, legacy captures, recompilation, and long input limits" {
    if (!bubali.jit_supported) return error.SkipZigTest;
    var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer vm.deinit();
    const result = try vm.eval(
        \\const r=new RegExp("(a+)(a|b)","gd");
        \\const m=r.exec("aab!");
        \\const parts=[m[0],m[1],m[2],m.indices[1].join("/"),r.lastIndex];
        \\m[1]="bad";RegExp.input="changed";parts.push(RegExp.$1,RegExp.input,RegExp.rightContext);
        \\r.compile("^x.*","g");parts.push(r.test("x".repeat(180000)),r.lastIndex,RegExp.lastMatch.length);
        \\const over=/^a*a*a*b$/;
        \\parts.push(over.test("a".repeat(40)));
        \\parts.push(/(ab)\1/.test("abab"),/🌿/u.test("🌿"));
        \\parts.join()
    , "pattern-tier.js");
    try std.testing.expectEqualStrings("aab,aa,b,0/2,3,aa,changed,!,true,180000,180000,false,true,true", result.bytes());
    try std.testing.expect(vm.stats.regexp_compilations >= 3);
    try std.testing.expect(vm.stats.regexp_entries >= 3);
    try std.testing.expect(vm.stats.regexp_exits >= 1);
}

test "dictionary words, original UTF-16 indices and sequential line breaks" {
    try check(
        \\const w = new Intl.Segmenter("ja", {granularity:"word"});
        \\const s = w.segment("😄東京都に行きます。ｶﾀｶﾅｶﾒﾗ");
        \\const line = new Intl.v8BreakIterator("th", {type:"line"});
        \\line.adoptText("aภาษาไทยb");
        \\let parts = [];
        \\for (let i = line.first(), end; (end = line.next()) >= 0; i = end)
        \\  parts.push(end);
        \\const a = s[Symbol.iterator](), b = s[Symbol.iterator]();
        \\a.next();
        \\[s.containing(1).index, s.containing(3).segment, a.next().value.index,
        \\ b.next().value.segment.length, Array.from(s, x => x.segment).join("|"),
        \\ Array.from(w.segment("ภาษาไทยພາສາລາວ"), x => x.segment).join("|"),
        \\ parts.join("|")].join(" ")
    , "0 東京 2 2 😄|東京|都|に|行き|ます|。|ｶﾀｶﾅ|ｶﾒﾗ ภาษา|ไทยພາສາ|ລາວ 5|9");
}

test "shell dialect controls key coercion, streaming decoder boundaries and tail frames" {
    const src =
        \\let obj = {0:3}, count=0, key = {toString(){return count++}};
        \\function change(){obj[key] += 2;}
        \\function save(){return new Error()}
        \\function leaf(){"use strict";return save()}
        \\Error.prepareStackTrace = (_,s)=>s;
        \\change();
        \\let read;
        \\try {read = new Uint8Array(3).setFromBase64("QUJD!").read}
        \\catch(e){read=e.name}
        \\[count,obj[0],obj[1],read,leaf().stack.length].join("/")
    ;
    try checkDialect(src, "1/5//4/2", false);
    try checkDialect(src, "2/3/5/SyntaxError/3", true);
}

test "saved async frames and source metadata survive a full collection" {
    for ([_]bubali.JitMode{ .off, .optimized }) |mode| {
        if (!bubali.jit_supported and mode != .off) continue;
        var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = mode, .threshold = 2 });
        defer vm.deinit();
        _ = try vm.eval(
            \\Error.prepareStackTrace = (_,s)=>s;
            \\var held;
            \\async function leaf(){await 1; return new Error("🙂")}
            \\async function parent(){return await Promise.all([0,leaf()])}
            \\parent().then(x=>held=x[1]);
            \\//# sourceURL=awaited.js
        , "entry.js");
        try vm.collect();
        const result = try vm.eval(
            \\let [first,second,third] = held.stack;
            \\[first.getFunctionName(), first.getFileName(), first.getScriptNameOrSourceURL(),
            \\ first.getScriptHash().length, first.getScriptHash()===third.getScriptHash(),
            \\ second.isPromiseAll(),second.getPromiseIndex(), third.isAsync(),
            \\ third.getFunctionName(),third.getLineNumber(), third.getColumnNumber()].join("/")
        , "check.js");
        try std.testing.expectEqualStrings("leaf/entry.js/awaited.js/64/true/true/1/true/parent/4/32", try vm.valueText(vm.temp(), result));
    }
}

test "developer shell syntax requires an explicit opt-in and isolates REPL declarations" {
    for ([_]bubali.JitMode{ .off, .baseline, .auto, .optimized }) |tier| {
        if (!bubali.jit_supported and tier != .off) continue;
        var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = tier, .threshold = 2, .dialect = .{ .native_syntax = true, .linear_regexp = true, .linear_captures = true } });
        defer vm.deinit();
        _ = try vm.eval(
            \\let results=[],b=4;
            \\function tag(x,y){let n=x+y;return [%IsSmi(n),%IsSmi(n|0)].join("/")}
            \\class Reading { #raw=21; get #answer(){return this.#raw*2} }
            \\results.push(tag(0.5,1.5),tag(1,2),%GetPrivateMember(new Reading(),"#answer"));
            \\results.push(/(?<=([ab]+))c/l.exec("abc")[1],/abc/l.linear);
            \\function submit(source) {
            \\  try {
            \\    %RuntimeEvaluateREPL(source).then(o=>results.push(o[".repl_result"]),e=>results.push(e.name));
            \\  } catch(e) { results.push(e.name); }
            \\}
            \\submit("let b=5");
            \\submit("let x=1; function read(){return x}; read()");
            \\submit("let x=x+1; read()");
            \\submit("const c=3; c=4");
            \\submit("await 0; read()+3");
        , "shell.js");
        try vm.collect();
        const out = try vm.eval("results.join(',')", "report.js");
        try std.testing.expectEqualStrings("false/true,true/true,42,ab,true,SyntaxError,1,2,TypeError,5", try vm.valueText(vm.temp(), out));
        try std.testing.expectError(error.Exception, vm.eval("let x=0", "separate.js"));
        try std.testing.expectError(error.SyntaxError, vm.eval("%MissingIntrinsic(3)", "bad.js"));
    }
    var locked = try bubali.Engine.init(std.testing.allocator, .{});
    defer locked.deinit();
    try std.testing.expectError(error.SyntaxError, locked.eval("%IsSmi(1)", "disabled.js"));
    try std.testing.expectError(error.SyntaxError, locked.eval("/a/l", "disabled.js"));
}

test "locale calendars, day periods and zone punctuation across clock patterns" {
    const source =
        \\function stamp(locale, options, zone="UTC") {
        \\  return new Intl.DateTimeFormat(locale, {timeZone:zone, ...options}).format(0);
        \\}
        \\const clock = {hour:"numeric", minute:"numeric", timeZoneName:"short"};
        \\const date = {year:"numeric", month:"short", day:"numeric"};
        \\[stamp("th", {}), stamp("fa", date), stamp("ko", {timeStyle:"short"}), stamp("cs", date),
        \\ stamp("es-CR",{hour:"numeric", minute:"numeric"}), stamp("fr",clock,"America/New_York"),
        \\ stamp("lt",clock,"America/New_York"), stamp("fa",clock,"America/New_York"),
        \\ stamp("fi",{...clock,timeZoneName:"longOffset"},"+04:30"),
        \\ stamp("zh-HK",{dateStyle:"medium",timeStyle:"short"}), stamp("vi",clock,"+05:00"),
        \\ stamp("zh-Hant",clock,"America/New_York")].join("|")
    ;
    const common = "1/1/2513|۱۱ دی ۱۳۴۸|오전 12:00|1. 1. 1970|12:00 a. m.|19:00 UTC−5|19:00; GMT−5|" ++
        "۱۹:۰۰ (\u{200e}−۵ گرینویچ)|4.30 UTC+04.30|1970年1月1日 上午12:00|05:00 GMT+5|下午7:00 ";
    try checkDialect(source, common ++ "[EST]", true);
    try checkDialect(source, common ++ "[GMT-5]", false);
}

test "optional shell uses stable time zone names and d8 proposal defaults" {
    const source =
        \\const timezone = name => new Intl.DateTimeFormat("en", {timeZone:name}).resolvedOptions().timeZone;
        \\const prefix = "function" + " ".repeat(65526) + "f(){}";
        \\const f = eval("(" + prefix + ")");
        \\const obj = { [Symbol("key")]: class { static saved = this.name; static name = "override" } };
        \\const Fields = class { ["test"] = class { static saved = this.name } };
        \\[timezone("GMT"), timezone("Asia/Kolkata"), typeof Iterator.prototype.chunks,
        \\ Object.getPrototypeOf(WebAssembly.Module.prototype)===Object.prototype, f.toString().length,
        \\ obj[Object.getOwnPropertySymbols(obj)[0]].saved, new Fields().test.saved].join("|")
    ;
    try checkDialect(source, "UTC|Asia/Calcutta|undefined|true|30|[key]|test", true);
    try checkDialect(source, "GMT|Asia/Kolkata|function|false|65539|[key]|test", false);
}

test "with environment lookup keeps evaluation order across both dialects" {
    const source =
        \\let log = [];
        \\const p = new Proxy({x:1},{
        \\  has(target,k) { log.push("has "+String(k)); return k in target },
        \\  get(target,k) { log.push("get "+String(k)); return target[k] }
        \\});
        \\with(p) { x }
        \\log.join("|")
    ;
    try checkDialect(source, "has x|get Symbol(Symbol.unscopables)|get x", true);
    try checkDialect(source, "has x|get Symbol(Symbol.unscopables)|has x|get x", false);
}

test "concatenation preserves UTF-16 offsets in shared append buffers and wide suffixes" {
    try check(
        \\function combine(a,b){return a+b}
        \\const wide='é'.repeat(130), ascii='a'.repeat(130);
        \\let a=combine(wide,'\uD83D');
        \\let b=combine(a,'\uDE00tail');
        \\let c=combine(a,'x');
        \\let d=combine(ascii,wide+'!');
        \\let e=combine(wide.slice(8,126),ascii.slice(2,125));
        \\[a.length,a.charCodeAt(130),b.length,b.codePointAt(130),b.slice(-4),
        \\ c.length,c[131],d.length,d[129],d[130],d[260],e.length,e.slice(117,119)].join()
    , "131,55357,136,128512,tail,132,x,261,a,é,!,241,éa");
}

test "numeric character reads preserve UTF-16 indexing and conversion side effects" {
    try check(
        \\function unit(s,i){return s.charCodeAt(i)}
        \\function point(s,i){return s.codePointAt(i)}
        \\const s="a".repeat(255)+"\uD83D\uDE00é";
        \\for(let i=0;i<100;i++) {unit(s,255);point(s,255)}
        \\let count=0;
        \\let i={valueOf(){count++;return 1}};
        \\[unit(s,-0.9),point(s,NaN),unit(s,255.5),point(s,255),point(s,256),
        \\ point(s,257),unit("",NaN),unit(s,Infinity),point(s,-Infinity)===undefined,
        \\ unit("abc",i),point("abc",i),count].join()
    , "97,97,55357,128512,56832,233,NaN,NaN,true,98,98,2");
}

test "JSON templates trace their own tree across collections and never share mutable fields" {
    for ([_]bubali.JitMode{ .off, .optimized }) |tier| {
        if (!bubali.jit_supported and tier != .off) continue;
        var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = tier, .threshold = 2 });
        defer vm.deinit();
        _ = try vm.eval(
            \\function read() {
            \\  return JSON.parse('{"id":-0,"a":[1,2,3,4,{"deep":"yes"}],"n":null}');
            \\}
            \\for(let i=0;i<2;i++){
            \\  let result=read(); result.a[4].deep=0; result.id=1; Object.freeze(result.a);
            \\}
        , "template.js");
        try vm.collect();
        const out = try vm.eval(
            \\let saved=read();
            \\[Object.is(saved.id,-0),saved.a[4].deep,Object.isFrozen(saved.a),saved.n===null,read().a!==saved.a].join("/")
        , "read.js");
        try std.testing.expectEqualStrings("true/yes/false/true/true", try vm.valueText(vm.temp(), out));
        try std.testing.expect(vm.stats.json_template_hits >= 2);
    }
}

test "one-off JSON keys leave space for repeated schemas and ordinary classes" {
    var vm = try bubali.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const count = try vm.eval(
        \\let total = 0;
        \\for (let i = 0; i < 2048; i++) {
        \\  const key = "sample" + i;
        \\  const obj = JSON.parse('{"' + key + '":1,"ok":true}');
        \\  if (obj.ok) total += obj[key];
        \\}
        \\total
    , "unique.js");
    try std.testing.expectEqual(2048, count.asNum());
    const table = vm.heap.shapes_table.?;
    try std.testing.expect(table.json_misses != null);
    try std.testing.expect(table.transitions.count() < 600);
    try vm.collect();
    const row = try vm.eval(
        \\let row;
        \\for (let i = 0; i < 16; i++) row = JSON.parse('{"unit":true,"reading":' + i + '}');
        \\row
    , "repeat.js");
    const Object = @import("heap.zig").Object;
    try std.testing.expect(Object.from(row).props.layout != null);
    const point = try vm.eval("class Point { constructor() { this.x = 17; this.y = 9; } } new Point()", "point.js");
    try std.testing.expect(Object.from(point).props.layout != null);
    const keys = try vm.eval(
        \\const obj = JSON.parse('{"new":3,"__proto__":2,"new":7}');
        \\[row.reading, Object.keys(obj).join(), obj.new, obj.__proto__, Object.getPrototypeOf(obj) === Object.prototype].join("/")
    , "duplicates.js");
    try std.testing.expectEqualStrings("15/new,__proto__/7/2/true", keys.bytes());
}

test "guarded JSON.parse preserves native frames and the depth limit on a cache miss" {
    for ([_]bubali.JitMode{ .off, .auto }) |tier| {
        if (!bubali.jit_supported and tier != .off) continue;
        var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = tier, .threshold = 4, .gc_interval = 4 });
        defer vm.deinit();
        const out = try vm.eval(
            \\function decode(s) { return JSON.parse(s); }
            \\for (let i=0; i<50; i++) decode("[" + i + "]");
            \\let stack, limit;
            \\try { decode("[1,]"); } catch (e) {
            \\  stack=e instanceof SyntaxError && e.stack.includes("at JSON.parse ") &&
            \\        e.stack.includes("at decode (guarded.js:");
            \\}
            \\function nested(n) { return "[".repeat(n)+"1"+"]".repeat(n); }
            \\let ok=decode(nested(511));
            \\try { decode(nested(512)); } catch (e) { limit=e instanceof RangeError; }
            \\[stack,limit,ok.length,decode("[7]")[0]].join()
        , "guarded.js");
        try std.testing.expectEqualStrings("true,true,1,7", out.bytes());
        try std.testing.expectEqual(0, vm.gc_block);
        try std.testing.expectEqual(0, vm.call_depth);
    }
}

test "interleaved JSON templates recover after a stream of unique inputs and yield to pressure" {
    var vm = try bubali.Engine.init(std.testing.allocator, .{ .max_heap_bytes = 16 * 1024 * 1024 });
    defer vm.deinit();
    _ = try vm.eval(
        \\for(let i=0;i<100;i++) JSON.parse('{"x":'+i+'}');
        \\function alternating(i) {
        \\  let s=i%2?'{"a":[-0]}':'{"a":[1]}';
        \\  return JSON.parse(s.split('').join(''));
        \\}
        \\for(let i=0;i<110;i++) {
        \\  const value=alternating(i);
        \\  value.a[0]=7;
        \\  Object.freeze(value.a);
        \\}
    , "stream.js");
    try std.testing.expect(vm.stats.json_template_hits >= 40);
    try vm.collect();
    const before = vm.stats.json_template_hits;
    const out = try vm.eval(
        \\const x=alternating(0),y=alternating(1);
        \\let visits=0;
        \\JSON.parse('{"a":[1]}',(k,v)=>{visits++;return v});
        \\[x.a[0],Object.is(y.a[0],-0),Object.isFrozen(y.a),visits].join()
    , "check.js");
    try std.testing.expectEqualStrings("1,true,false,3", out.bytes());
    try std.testing.expectEqual(before + 2, vm.stats.json_template_hits);
    vm.heap.budget.?.next_gc = 0;
    try vm.collect();
    try std.testing.expect(vm.realm.json_cache.source.is(bubali.Value.undef));
    try std.testing.expect(vm.realm.json_cache.previous_source.is(bubali.Value.undef));
}

test "native continuations preserve results across scripts, traps and promise jobs" {
    const Host = struct {
        fn collect(engine: *bubali.Engine, _: bubali.Value, _: []const bubali.Value) bubali.Error!bubali.Value {
            try engine.collect();
            return bubali.Value.undef;
        }

        fn nested(engine: *bubali.Engine, _: bubali.Value, _: []const bubali.Value) bubali.Error!bubali.Value {
            _ = try engine.eval("({n: 3})", "inner.js");
            try engine.collect();
            return bubali.Value.undef;
        }
    };
    for ([_]bubali.JitMode{ .off, .baseline, .auto, .optimized }) |tier| {
        if (!bubali.jit_supported and tier != .off) continue;
        var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = tier, .threshold = 2 });
        defer vm.deinit();
        try vm.builtin(vm.globalObject(), "sweep", try vm.hostFunction("sweep", 0, Host.collect));
        try vm.builtin(vm.globalObject(), "nested", try vm.hostFunction("nested", 0, Host.nested));
        const result = try vm.eval(
            \\ "use strict";
            \\ let caught = 0;
            \\ function rejectLater() { sweep(); throw 17; }
            \\ Promise.resolve({then() { return rejectLater() }}).catch(n => { caught = n; });
            \\ queueMicrotask(nested);
            \\ ({n: 41})
        , "outer.js");
        try vm.collect();
        try std.testing.expect(vm.last_result.is(result));
        try std.testing.expect((try vm.get(result, "n")).is(bubali.Value.int(41)));
        try std.testing.expect((try vm.eval("caught", "caught.js")).is(bubali.Value.int(17)));
        const proxy = try vm.eval(
            \\const target = new Proxy({}, {
            \\  getOwnPropertyDescriptor() { sweep(); return undefined; }
            \\});
            \\new Proxy(target, { get() { return {n: 42}; } })
        , "traps.js");
        const before = vm.heap.collections;
        const value = try vm.get(proxy, "field");
        try std.testing.expect((try vm.get(value, "n")).is(bubali.Value.int(42)));
        try std.testing.expect(vm.heap.collections > before);
        try std.testing.expect(vm.native_roots == null);
    }
}

test "direct constructors, callbacks, accessors and iterators allow collection inside the callee" {
    const Host = struct {
        fn sweep(engine: *bubali.Engine, _: bubali.Value, _: []const bubali.Value) bubali.Error!bubali.Value {
            try engine.collect();
            return bubali.Value.int(engine.heap.collections);
        }
    };
    for ([_]bubali.JitMode{ .off, .baseline, .auto, .optimized }) |tier| {
        if (!bubali.jit_supported and tier != .off) continue;
        var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = tier, .threshold = 2 });
        defer vm.deinit();
        try vm.builtin(vm.globalObject(), "sweep", try vm.hostFunction("sweep", 0, Host.sweep));
        const result = try vm.eval(
            \\"use strict";
            \\let missed = [];
            \\function check(kind) {
            \\  const before = sweep();
            \\  if (sweep() <= before) missed.push(kind);
            \\}
            \\function Box(item) {
            \\  check("new");
            \\  if (new.target !== Box) throw Error();
            \\  this.item = item;
            \\}
            \\class Base {
            \\  constructor(offset) {
            \\    check("super");
            \\    return new Proxy({offset}, {
            \\      get defineProperty() {
            \\        sweep();
            \\        return (target, key, desc) => Reflect.defineProperty(target, key, desc);
            \\      }
            \\    });
            \\  }
            \\}
            \\class Child extends Base {
            \\  data = {x: [this.offset + 10]};
            \\  constructor(i) { super(i); }
            \\}
            \\class Implicit extends Base {
            \\  data = {x: [this.offset + 20]};
            \\}
            \\function read(kind, v) {
            \\  check(kind);
            \\  return arguments[1].x + this.offset;
            \\}
            \\const bound = read.bind({offset: 2}, "bound");
            \\function* sequence(v) { check("generator"); yield v; }
            \\function run(i) {
            \\  const box = new Box({x:i});
            \\  if (new Child(i).data.x[0] !== i + 10) throw Error();
            \\  if (new Implicit(i).data.x[0] !== i + 20) throw Error();
            \\  const a = read.call({offset:1}, "call", box.item);
            \\  const b = bound(box.item);
            \\  let saved = null;
            \\  new Promise(resolve => {
            \\    check("promise");
            \\    saved = {x:a+b};
            \\    resolve(saved);
            \\  });
            \\  const target = {
            \\    get item() { check("get"); return this.slot; },
            \\    set item(v) { check("set"); this.slot = v; }
            \\  };
            \\  target.item = saved;
            \\  const array = [];
            \\  Object.defineProperty(array, 0, {
            \\    get() { check("index get"); return this.slot; },
            \\    set(v) { check("index set"); this.slot = v; }
            \\  });
            \\  array[0] = target.item;
            \\  let answer;
            \\  for (const v of sequence(array[0])) answer = v;
            \\  const iter = {
            \\    [Symbol.iterator]() { return this; },
            \\    next() { check("next"); return {value:answer, done:false}; }
            \\  };
            \\  for (const v of iter) { if (v.x !== i*2+3) throw Error(); break; }
            \\}
            \\for (let i=0;i<4;++i) run(i);
            \\missed.join()
        , "rooted-calls.js");
        try std.testing.expectEqualStrings("", result.bytes());
        try std.testing.expect(vm.native_roots == null);
        try std.testing.expectEqual(0, vm.gc_block);
    }
}

test "sort comparisons retain private runs after the input is removed" {
    const Host = struct {
        fn sweep(engine: *bubali.Engine, _: bubali.Value, _: []const bubali.Value) bubali.Error!bubali.Value {
            try engine.collect();
            return bubali.Value.undef;
        }
    };
    for ([_]bubali.JitMode{ .off, .baseline, .auto, .optimized }) |tier| {
        if (!bubali.jit_supported and tier != .off) continue;
        var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = tier, .threshold = 2 });
        defer vm.deinit();
        try vm.builtin(vm.globalObject(), "sweep", try vm.hostFunction("sweep", 0, Host.sweep));
        const before = vm.heap.collections;
        const result = try vm.eval(
            \\function run(n, copy) {
            \\  const items = Array.from({length:n}, (_,i) => ({k:(i*37)%n}));
            \\  let count = 0;
            \\  function compare(a,b) {
            \\    items.length = 0;
            \\    if ((count++ % 11) === 0) sweep();
            \\    return a.k-b.k;
            \\  }
            \\  const output = copy ? items.toSorted(compare) : items.sort(compare);
            \\  if (copy && items.length !== 0) throw Error();
            \\  for (let i=0;i<n;++i) if (output[i].k !== i) throw Error();
            \\  return output.length;
            \\}
            \\let total = 0;
            \\for (let i=0;i<8;++i) total += run(7,false);
            \\try { [3,2,1].sort(() => { sweep(); throw {ok:true}; }); }
            \\catch (e) { if (!e.ok) throw e; }
            \\total + run(139,false) + run(139,true)
        , "sort-roots.js");
        try std.testing.expect(result.is(bubali.Value.int(334)));
        try std.testing.expect(vm.heap.collections >= before + 100);
        try std.testing.expect(vm.native_roots == null);
        try std.testing.expectEqual(0, vm.gc_block);
    }
}

test "array callbacks root partial results and removed elements over nested collections" {
    const host = struct {
        fn collect(engine: *bubali.Engine, _: bubali.Value, _: []const bubali.Value) bubali.Error!bubali.Value {
            try engine.collect();
            return bubali.Value.undef;
        }
    };
    for ([_]bubali.JitMode{ .off, .baseline, .auto, .optimized }) |tier| {
        if (!bubali.jit_supported and tier != .off) continue;
        var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = tier, .threshold = 2 });
        defer vm.deinit();
        try vm.builtin(vm.globalObject(), "sweep", try vm.hostFunction("sweep", 0, host.collect));
        const before = vm.heap.collections;
        const result = try vm.eval(
            \\function run(n) {
            \\  let m=[{x:n},,{x:n+2},{x:n+3}].map(function(v,i,a) {
            \\    delete a[i];
            \\    if(i===0) a[1]={x:this.t};
            \\    sweep();
            \\    return [v].map(q=>{sweep();return {x:q.x}})[0];
            \\  }, {t:n+1});
            \\  let f=m.filter((v,i,a)=>{delete a[i];sweep();return i!==2});
            \\  let r=f.reduce((p,v,i,a)=>{a[i]=null;sweep();return {x:p.x+v.x}}, {x:0});
            \\  try { [r].every(q=>{sweep();throw {z:q.x}}) }
            \\  catch(e) { if(e.z!==r.x) throw e }
            \\  return [r].findLast((v,i,a)=>{a.length=0;sweep();return true}).x;
            \\}
            \\let total=0;
            \\for(let i=0;i<6;i++) total+=run(i);
            \\total
        , "callbacks.js");
        try std.testing.expect(result.is(bubali.Value.int(69)));
        // Coalescing every request at the end of each outer method would
        // produce only 30 collections. Nested callbacks must also collect.
        try std.testing.expect(vm.heap.collections >= before + 60);
        try std.testing.expect(vm.native_roots == null);
        try std.testing.expectEqual(0, vm.gc_block);
    }
}

test "ordered and packed iteration keep removed entries, nested cursors and receivers across collection" {
    const Host = struct {
        fn collect(engine: *bubali.Engine, _: bubali.Value, _: []const bubali.Value) bubali.Error!bubali.Value {
            try engine.collect();
            return bubali.Value.undef;
        }
    };
    for ([_]bubali.JitMode{ .off, .baseline, .auto, .optimized }) |tier| {
        if (!bubali.jit_supported and tier != .off) continue;
        var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = tier, .threshold = 2 });
        defer vm.deinit();
        try vm.builtin(vm.globalObject(), "sweep", try vm.hostFunction("sweep", 0, Host.collect));
        const before = vm.heap.collections;
        const result = try vm.eval(
            \\const m=new Map(), log=[];
            \\for(let i=0;i<200;i++)m.set(i,{i});
            \\m.forEach(function(v,k,t) {
            \\  if(k===1) {
            \\    try {t.forEach(()=>{sweep(); throw 7})} catch(e) {log.push(e)}
            \\    for(let i=0;i<197;i++) t.delete(i);
            \\    sweep();
            \\    t.set(200,{i:200});
            \\  }
            \\  sweep();
            \\  log.push(this.base+v.i);
            \\}, {base:1});
            \\const s=new Set([{i:1},{i:2}]);
            \\s.forEach((v,k,t)=>{
            \\  if(v.i===1){t.clear(); sweep(); t.add({i:3})}
            \\  if(v!==k)throw 0;
            \\  sweep();log.push(k.i);
            \\});
            \\const key={id:12};
            \\log.push(m.getOrInsertComputed(key,k=>{m.clear();sweep();return {id:k.id+3}}).id);
            \\function visit(a,change){
            \\  let total=0;
            \\  a.forEach((v,i,t)=>{
            \\    if(change && i===0){
            \\      delete t[0];
            \\      Object.defineProperty(t,1,{get(){sweep();return {x:13}}});
            \\    }
            \\    sweep();
            \\    total+=v.x;
            \\  });
            \\  return total;
            \\}
            \\for(let i=0;i<4;i++)log.push(visit([{x:1},{x:2},{x:4}],i===3));
            \\log.join()
        , "iteration-roots.js");
        try std.testing.expectEqualStrings("1,7,2,198,199,200,201,1,3,15,7,7,7,18", result.bytes());
        try std.testing.expect(vm.heap.collections >= before + 19);
        try std.testing.expect(vm.native_roots == null);
        try std.testing.expectEqual(0, vm.gc_block);
    }
}

test "direct coercion, replacement and JSON callbacks can collect inside the native walk" {
    const Host = struct {
        fn collect(engine: *bubali.Engine, _: bubali.Value, _: []const bubali.Value) bubali.Error!bubali.Value {
            try engine.collect();
            return bubali.Value.undef;
        }
    };
    for ([_]bubali.JitMode{ .off, .baseline, .auto, .optimized }) |tier| {
        if (!bubali.jit_supported and tier != .off) continue;
        var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = tier, .threshold = 2 });
        defer vm.deinit();
        try vm.builtin(vm.globalObject(), "sweep", try vm.hostFunction("sweep", 0, Host.collect));
        const before = vm.heap.collections;
        const result = try vm.eval(
            \\const trace=[];
            \\const l={valueOf(){sweep();return "x".repeat(100)}};
            \\const r={[Symbol.toPrimitive](hint){sweep();trace.push(hint);return 2}};
            \\trace.push((l+r).length,+r);
            \\const key={toString(){sweep();return "x".repeat(100)}};
            \\const p=new Proxy({}, {get(t,k){sweep();Object.defineProperty(t,k,{value:13});return 13}});
            \\trace.push(p[key]);
            \\trace.push(Reflect.apply(x=>{sweep();return x.i},null,[{i:26}]));
            \\const needle={toString(){return "a".repeat(2)}};
            \\const text="a".repeat(8).replaceAll(needle,(m,i)=>{sweep();return m.length+i});
            \\trace.push(text);
            \\const source='{"x":1,"skip":{"old":true},"z":1e3}';
            \\const obj=JSON.parse(source,function(k,v,c){
            \\  if(k==="x"){delete this.skip;this.new=3}
            \\  sweep();
            \\  if(k==="skip")trace.push(v===undefined,c.source===undefined);
            \\  if(k==="z")trace.push(c.source);
            \\  return v;
            \\});
            \\const out=JSON.stringify(obj,function(k,v){
            \\  if(k==="x"){delete this.z;v=[{n:5}]}
            \\  sweep();
            \\  return v;
            \\});
            \\trace.push(out);
            \\try{JSON.stringify(obj,()=>{sweep();throw {a:42}})}catch(e){trace.push(e.a)}
            \\trace.join("|")
        , "conversion-roots.js");
        try std.testing.expectEqualStrings("default|number|101|2|13|26|2468|true|true|1e3|{\"x\":[{\"n\":5}],\"new\":3}|42", result.bytes());
        try std.testing.expect(vm.heap.collections >= before + 17);
        try std.testing.expect(vm.native_roots == null);
        try std.testing.expectEqual(0, vm.gc_block);
    }
}

test "only unaliased arguments reads can use the incoming frame" {
    const source =
        \\function count(a) { 'use strict'; a = 99; return arguments.length + arguments[0]; }
        \\function alias(a) { a = 5; return arguments[0]; }
        \\function captured() { 'use strict'; return [() => arguments, arguments[0]]; }
        \\function callee() { 'use strict'; return arguments[0](); }
        \\function dynamic() { 'use strict'; eval("arguments[0] = 17"); return arguments[0]; }
        \\function update() { 'use strict'; arguments.length = 77; return arguments.length; }
        \\function read(k) { 'use strict'; return [arguments[k], arguments.length, arguments[0]]; }
        \\function value() { 'use strict'; return this.length; }
        \\Object.defineProperty(Object.prototype, 'probe', {
        \\    get() { this[0] = 4; this.length = 9; return 2; }
        \\});
        \\count(5) === 6 && alias(1) === 5 && captured(6)[0]()[0] === 6 && callee(value) === 1 &&
        \\dynamic(1) === 17 && update() === 77 && read("probe").join() === "2,9,4"
    ;
    for ([_]bubali.JitMode{ .off, .baseline, .auto, .optimized }) |mode| {
        if (!bubali.jit_supported and mode != .off) continue;
        var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = mode, .threshold = 1 });
        defer vm.deinit();
        const code = try vm.compile(source, "arguments.js");
        defer vm.releaseCode(code);
        try std.testing.expect((try vm.run(code)).is(bubali.Value.yes));
        for (code.children[0..7], [_]usize{ 2, 0, 0, 0, 0, 0, 3 }) |child, expected| {
            try child.prepare(&vm);
            var reads: usize = 0;
            var created = false;
            for (child.insts) |ins| {
                if (ins.op == .argument_get) reads += 1;
                if (ins.op == .arguments) created = true;
            }
            try std.testing.expectEqual(expected, reads);
            try std.testing.expectEqual(expected == 0, created);
        }
    }
}

test "apply keeps detached scratch arguments alive across nested collections and exceptions" {
    const host = struct {
        fn collect(engine: *bubali.Engine, _: bubali.Value, _: []const bubali.Value) bubali.Error!bubali.Value {
            try engine.collect();
            return bubali.Value.undef;
        }
    };
    for ([_]bubali.JitMode{ .off, .baseline, .auto, .optimized }) |tier| {
        if (!bubali.jit_supported and tier != .off) continue;
        var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = tier, .threshold = 2 });
        defer vm.deinit();
        try vm.builtin(vm.globalObject(), "sweep", try vm.hostFunction("sweep", 0, host.collect));
        const before = vm.heap.collections;
        const result = try vm.eval(
            \\let reads=0;
            \\function inner() {
            \\  sweep();
            \\  const strings=Array.from({length:60},(_,i)=>String(i)).join();
            \\  sweep();
            \\  if(strings.length<100) throw Error();
            \\  return this.k + arguments[0].x;
            \\}
            \\function outer(first) {
            \\  sweep();
            \\  let sum=inner.apply(this,[first]);
            \\  sweep();
            \\  throw {x:sum+arguments[1].x};
            \\}
            \\function run(n) {
            \\  let a={length:2,get 0(){++reads;return {x:n}},
            \\                  get 1(){++reads;delete this[0];return {x:n+1}}};
            \\  try { outer.apply({k:2},a) } catch(e) { return e.x }
            \\}
            \\let total=0;
            \\for(let i=0;i<10;i++) total+=run(i);
            \\[total,reads,inner.apply({k:1},[{x:3}])].join()
        , "apply.js");
        try std.testing.expectEqualStrings("120,20,4", result.bytes());
        try std.testing.expect(vm.heap.collections >= before + 40);
        try std.testing.expect(vm.native_roots == null);
        try std.testing.expectEqual(0, vm.gc_block);
    }
}

test "developer tier controls issue real OSR, deopt after effects, and clear feedback" {
    if (!bubali.jit_supported) return error.SkipZigTest;
    var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 1000, .dialect = .{ .native_syntax = true } });
    defer vm.deinit();
    const result = try vm.eval(
        \\function add(v){return v+1}
        \\let flags=[];
        \\%PrepareFunctionForOptimization(add);
        \\add(1);
        \\%OptimizeFunctionOnNextCall(add);
        \\flags.push(%GetOptimizationStatus(add)&128);
        \\flags.push(add(4),%GetOptimizationStatus(add)&8);
        \\%DeoptimizeFunction(add);
        \\flags.push(%GetOptimizationStatus(add)&8);
        \\function loop(n) {
        \\    let sum=0;
        \\    for(let j=0;j<n;j++){if(j===2)%OptimizeOsr(); sum+=j;}
        \\    return sum;
        \\}
        \\flags.push(loop(10));
        \\flags.join();
    , "controls.js");
    try std.testing.expectEqualStrings("128,5,8,0,45", result.bytes());
    try std.testing.expect(vm.stats.optimized_entries >= 2);
    try std.testing.expectEqual(1, vm.stats.loop_transfers);
    const before = vm.stats.deoptimizations;
    const callbacks = try vm.eval(
        \\let count=0, log=[];
        \\function cb(x){
        \\   count++;
        \\   if(count===2)%ClearFunctionFeedback(outer);
        \\   return x*2;
        \\}
        \\function outer(n){
        \\   log.push(n);
        \\   const value=cb(n);
        \\   log.push(value);
        \\   return value+1;
        \\}
        \\%PrepareFunctionForOptimization(outer); outer(3);
        \\%OptimizeFunctionOnNextCall(outer);
        \\let v=outer(7);
        \\[v,count,log,%GetOptimizationStatus(outer)&8].join();
    , "callback.js");
    try std.testing.expectEqualStrings("15,2,3,6,7,14,0", callbacks.bytes());
    try std.testing.expectEqual(before + 1, vm.stats.deoptimizations);
    try vm.collect();
    const last = try vm.eval(
        \\%OptimizeFunctionOnNextCall(outer);
        \\let again=outer(12);
        \\function now(){count++;%DeoptimizeNow();count++;return count;}
        \\%PrepareFunctionForOptimization(now);now();
        \\%OptimizeFunctionOnNextCall(now);
        \\let calls=now();
        \\%NeverOptimizeFunction(outer);
        \\[again,calls,%GetOptimizationStatus(now)&8,%GetOptimizationStatus(outer)&2].join();
    , "deopt.js");
    try std.testing.expectEqualStrings("25,7,0,2", last.bytes());
    try std.testing.expect(vm.stats.deoptimizations >= before + 2);
    try std.testing.expectError(error.SyntaxError, vm.eval("%DeoptimizeNow(1)", "arity.js"));
    try std.testing.expectError(error.SyntaxError, vm.eval("%OptimizeFunctionOnNextCall()", "arity.js"));
    var locked = try bubali.Engine.init(std.testing.allocator, .{});
    defer locked.deinit();
    try std.testing.expectError(error.SyntaxError, locked.eval("%OptimizeOsr()", "disabled.js"));
}

test "developer tier controls respect interpreter and baseline mode" {
    for ([_]bubali.JitMode{ .off, .baseline }) |mode| {
        if (!bubali.jit_supported and mode != .off) continue;
        var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = mode, .dialect = .{ .native_syntax = true } });
        defer vm.deinit();
        const out = try vm.eval(
            \\function f(){let x=0; for(let j=0;j<9;j++){if(j===0)%OptimizeOsr(); ++x;}return x}
            \\%PrepareFunctionForOptimization(f); %OptimizeFunctionOnNextCall(f);
            \\[f(),%GetOptimizationStatus(f)&8].join();
        , "locked.js");
        try std.testing.expectEqualStrings("9,0", out.bytes());
        try std.testing.expectEqual(0, vm.stats.optimized_entries);
        try std.testing.expectEqual(0, vm.stats.loop_transfers);
    }
}

test "explicit tier requests bypass previously inlined calls" {
    if (!bubali.jit_supported) return error.SkipZigTest;
    var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 4, .dialect = .{ .native_syntax = true } });
    defer vm.deinit();
    _ = try vm.eval(
        \\function inc(x){return x+1}
        \\function outer(x){return inc(x)}
        \\for(let j=0;j<100;++j) outer(j);
    , "warm.js");
    try std.testing.expect(vm.stats.inline_hits > 50);
    const before = vm.stats.inline_hits;
    const result = try vm.eval(
        \\%DeoptimizeFunction(inc);
        \\%OptimizeFunctionOnNextCall(inc);
        \\let pending=%GetOptimizationStatus(inc)&128;
        \\let first=outer(17);
        \\let ready=%GetOptimizationStatus(inc)&(8|128);
        \\%NeverOptimizeFunction(inc);
        \\let second=outer(22);
        \\[pending, first, ready,second,%GetOptimizationStatus(inc)&2].join();
    , "request.js");
    try std.testing.expectEqualStrings("128,18,8,23,2", result.bytes());
    try std.testing.expectEqual(before, vm.stats.inline_hits);
}

test "microtask checkpoints keep FIFO order and detach invalidates live views" {
    var vm = try bubali.Engine.init(std.testing.allocator, .{ .dialect = .{ .native_syntax = true, .d8 = true }, .io = std.testing.io });
    defer vm.deinit();
    var shell = bubali.Shell{ .started = std.Io.Clock.awake.now(std.testing.io) };
    defer shell.deinit(&vm);
    try shell.install(&vm);
    const result = try vm.eval(
        \\let log = [];
        \\let array = new Uint16Array([3,4,5]), iter = array.values();
        \\function consume() { return iter.next().value }
        \\%EnsureFeedbackVectorForFunction(consume);
        \\log.push(consume());
        \\onerror=(msg,file,line,col,error)=>{log.push(error.name);return true};
        \\queueMicrotask(()=>{
        \\   log.push("first");
        \\   queueMicrotask(()=>log.push("last"));
        \\   %PerformMicrotaskCheckpoint();
        \\   log.push("inner");
        \\   %ArrayBufferDetach(array.buffer);
        \\});
        \\queueMicrotask(consume);
        \\Promise.resolve("promise").then(x=>log.push(x));
        \\%PerformMicrotaskCheckpoint();
        \\%ArrayBufferDetach(array.buffer);
        \\log.push(array.length);
        \\log.join();
    , "checkpoints.js");
    try std.testing.expectEqualStrings("3,first,inner,TypeError,promise,last,0", result.bytes());
    try std.testing.expect(vm.jobs.len == 0);
    try std.testing.expect(vm.exception.is(bubali.Value.undef));
    try std.testing.expectError(error.SyntaxError, vm.eval("%PerformMicrotaskCheckpoint(1)", "arity.js"));
}

test "d8 map checks the destination representation after conversion" {
    for ([_]bool{ false, true }) |d8| {
        var vm = try bubali.Engine.init(std.testing.allocator, .{ .dialect = .{ .native_syntax = true, .d8 = d8 } });
        defer vm.deinit();
        const result = try vm.eval(
            \\function run(ctor) {
            \\    let count=0, src=new Uint8Array(2), out=new ctor(2);
            \\    src.constructor = { [Symbol.species]: function(){ return out; } };
            \\    try {
            \\        src.map(()=>({valueOf(){
            \\            count++; %ArrayBufferDetach(out.buffer);return 1;
            \\        }}));
            \\        return count;
            \\    } catch(e){return e.name+count}
            \\}
            \\[run(Uint8Array),run(Int8Array)].join();
        , "map.js");
        try std.testing.expectEqualStrings(if (d8) "TypeError1,2" else "2,2", result.bytes());
    }
}

test "managed frames return their byte budget after an overflow" {
    for ([_]bubali.JitMode{ .off, .optimized }) |mode| {
        if (!bubali.jit_supported and mode != .off) continue;
        var vm = try bubali.Engine.init(std.testing.allocator, .{
            .jit = mode,
            .dialect = .{ .d8 = true },
            .max_managed_stack_bytes = 32 * 1024,
        });
        defer vm.deinit();
        const result = try vm.eval(
            \\let calls=0;
            \\function depth(n) { ++calls; return n ? 1+depth(n-1) : 0; }
            \\const results = [];
            \\for (let i=0;i<3;++i) {
            \\    calls=0;
            \\    try { depth(2000); }
            \\    catch (e) { results.push(e instanceof RangeError && calls>=64 && calls<2000); }
            \\    results.push(depth(70));
            \\}
            \\results.join()
        , "stack.js");
        try std.testing.expectEqualStrings("true,70,true,70,true,70", result.bytes());
        try std.testing.expect(vm.stats.heap_calls > 0);
        try std.testing.expectEqual(0, vm.managed_stack_bytes);
        try std.testing.expectEqual(0, vm.managed_depth);
        try std.testing.expectEqual(0, vm.call_depth);
    }
}

test "managed strict calls in d8 mode run beyond ten thousand frames" {
    try checkDialect(
        \\function sum(n, x) { "use strict"; return n ? sum(n-1,x+n) : x; }
        \\function nest(n) { "use strict"; return n ? 2+nest(n-1) : sum(10000,9); }
        \\nest(810)
    , "50006629", true);
}

test "RegExp replacement keeps match state and falls back on changed protocols" {
    for ([_]bubali.JitMode{ .off, .baseline, .auto, .optimized }) |mode| {
        if (!bubali.jit_supported and mode != .off) continue;
        var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = mode, .threshold = 2 });
        defer vm.deinit();
        const actual = try vm.eval(
            \\const r=new RegExp("([a-z])(\\d)?","g"), log=[];
            \\log.push("a1 b c3".replace(r,(all,a,b,k)=>{
            \\    log.push([a,b,k,r.lastIndex].join(":"));
            \\    if(k===0) {r.compile(/.*/y); r.lastIndex=2;}
            \\    return a.toUpperCase();
            \\}));
            \\log.push("A😃B".replace(/(?:)/gu,"|"));
            \\const alt=/ab/g;
            \\Object.defineProperty(alt,"global",{get(){log.push("g");return false}});
            \\log.push("abab".replace(alt,"!"));
            \\RegExp.prototype.exec=()=>null;
            \\log.push("foo".replace(/o/g,"a"));
            \\log.join(",")
        , "replace.js");
        try std.testing.expectEqualStrings("a:1:0:0,b::3:2,c:3:5:2,A B C,|A|😃|B|,g,!ab,foo", try vm.valueText(vm.temp(), actual));
        try std.testing.expectEqual(2, vm.stats.regexp_fast_replace);
        try std.testing.expect(vm.stats.regexp_fast_exec >= 8);
    }
}

test "single byte replacements guard the captured table on every call" {
    if (!bubali.jit_supported) return error.SkipZigTest;
    var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 2 });
    defer vm.deinit();
    const actual = try vm.eval(
        \\"use strict";
        \\(function() {
        \\    let table = {a: "💡", b: "Ω"};
        \\    const convert = c => table[c], re = /[ab]/g;
        \\    let wide, plain;
        \\    for (let i = 0; i < 120; i++) wide = "λba😃a".replace(re, convert);
        \\    for (let i = 0; i < 120; i++) plain = "a=b".replace(re, convert);
        \\    const result = [wide, wide.length, plain, plain.length, RegExp.leftContext];
        \\    table.a = "x";
        \\    result.push("aba".replace(re, convert));
        \\    let reads = 0;
        \\    Object.defineProperty(table, "b", {get() {
        \\        reads++;
        \\        table.a = "after";
        \\        return "G";
        \\    }});
        \\    result.push("aba".replace(re, convert), reads);
        \\    table = new Proxy({a: "P"}, {get(t,k) { reads++; return t[k]; }});
        \\    result.push("ab".replace(re, convert), reads);
        \\    return result.join("/");
        \\})()
    , "replacement-table.js");
    try std.testing.expectEqualStrings("λΩ💡😃💡/8/💡=Ω/4/a=/xΩx/xGafter/1/Pundefined/3", try vm.valueText(vm.temp(), actual));
    try std.testing.expect(vm.stats.regexp_table_hits > 400);
}

test "literal replacement guards both captured tables and the live regexp protocol" {
    if (!bubali.jit_supported) return error.SkipZigTest;
    inline for (.{ .auto, .optimized }) |jit| {
        var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = jit, .threshold = 2 });
        defer vm.deinit();
        const text = try vm.eval(
            \\"use strict";
            \\function strip(s) { return s.replace(/[ab]/g, ""); }
            \\for (let i = 0; i < 300; i++) strip("a-b");
            \\[strip("ab!"), RegExp.input, RegExp.leftContext, RegExp.rightContext].join("/")
        , "literal-string.js");
        try std.testing.expectEqualStrings("!/ab!/a/!", try vm.valueText(vm.temp(), text));
        const strings = vm.stats.regexp_literal_replacements;
        try std.testing.expect(strings > 0);
        const actual = try vm.eval(
            \\(function () {
            \\    let table = {a: "X", b: "Y"};
            \\    function convert(s) { return s.replace(/[ab]/g, c => table[c]); }
            \\    for (let i = 0; i < 300; i++) convert("a-b");
            \\    const output = [convert("ab"), RegExp.lastMatch];
            \\    table = {a: "α", b: "2"};
            \\    output.push(convert("ba"));
            \\    table = {a: "A", get b() { this.a = "B"; return "+"; }};
            \\    output.push(convert("aba"));
            \\    RegExp.prototype[Symbol.replace] = function (s, fn) { return s + this.lastIndex + fn("a"); };
            \\    output.push(convert("ab"));
            \\    return output.join("/");
            \\}())
        , "literal-closure.js");
        try std.testing.expectEqualStrings("XY/b/2α/A+B/ab0B", try vm.valueText(vm.temp(), actual));
        try std.testing.expect(vm.stats.regexp_literal_replacements > strings);
    }
}

test "primitive and deep prototype guards survive shadowing and replacement" {
    if (!bubali.jit_supported) return error.SkipZigTest;
    var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 5 });
    defer vm.deinit();
    const actual = try vm.eval(
        \\function read(x){return x.beacon}
        \\function primitive(x){return x.beacon}
        \\const p={beacon:3};
        \\let child=p, total=0;
        \\for(let i=0;i<10;++i)child=Object.create(child);
        \\for(let i=0;i<160;++i) total+=read(child)+(primitive("s")===undefined);
        \\Object.prototype.beacon=7;
        \\total+=primitive("s");
        \\Object.setPrototypeOf(String.prototype,{beacon:5});
        \\total+=primitive("s");
        \\Object.setPrototypeOf(child,{get beacon(){return 13}});
        \\total+=read(child);
        \\total
    , "deep.js");
    try std.testing.expectEqual(665, actual.asNum());
    try std.testing.expect(vm.stats.primitive_hits > 80 and vm.stats.path_hits > 80 and vm.stats.missing_hits > 80);
}

test "exec index projection keeps null exits and the live match state" {
    if (!bubali.jit_supported) return error.SkipZigTest;
    var vm = try bubali.Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer vm.deinit();
    const result = try vm.eval(
        \\function read(re, s) {
        \\  var m = re.exec(s);
        \\  if (m) {
        \\    var count = 10, start = 3;
        \\    return count + m.index - start;
        \\  }
        \\  return -1;
        \\}
        \\const probe = /[?!]/;
        \\let total = 0;
        \\for (let i = 0; i < 300; ++i) total += read(probe, i % 3 ? "!" : "x");
        \\const wide = read(probe, "\uD83C\uDF31?");
        \\const g = /(!)/g;
        \\[total, wide, read(g,"a!"), g.lastIndex, RegExp.$1, read(g,"a!"), g.lastIndex].join();
    , "projected-index.js");
    try std.testing.expectEqualStrings("1300,9,8,2,!,-1,0", result.bytes());
    try std.testing.expect(vm.stats.regexp_index_reads > 0);
    const reads = vm.stats.regexp_index_reads;
    const retained = try vm.eval(
        \\function keep(s, escape) {
        \\  const m = probe.exec(s);
        \\  if (m) {
        \\    const at = m.index;
        \\    return escape ? m.input : at;
        \\  }
        \\  return -1;
        \\}
        \\for (let i = 0; i < 120; ++i) keep("x!", false);
        \\keep("visible!", true);
    , "escaped-index.js");
    try std.testing.expectEqualStrings("visible!", retained.bytes());
    try std.testing.expectEqual(reads, vm.stats.regexp_index_reads);
}

test "guarded builtins observe live calls and preserve exotic receiver behavior" {
    if (!bubali.jit_supported) return error.SkipZigTest;
    var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 4, .gc_interval = 64 });
    defer vm.deinit();
    const actual = try vm.eval(
        \\const check=Array.isArray, owns=Object.hasOwn, test=Object.prototype.hasOwnProperty;
        \\function array(o){return check(o)}
        \\function call(f,o,k){return f.call(o,k)}
        \\function own(o,k){return owns(o,k)}
        \\function dot(o,k){return o.hasOwnProperty(k)}
        \\function match(r,t){return r.test(t) && r.exec(t)[0]}
        \\const a=[1,,3], re=/abc/, o={x:true}; let n=0;
        \\for(let i=0;i<120;i++) {
        \\  n+=array(a)+call(test,o,"x")+own(a,0)+dot(o,"x")+(match(re,"abc")==="abc");
        \\}
        \\let seen=0;
        \\const rev=Proxy.revocable(a,{getOwnPropertyDescriptor(t,k){seen++;return Reflect.getOwnPropertyDescriptor(t,k)}});
        \\const result=[n,call(test,rev.proxy,1),own(rev.proxy,"0"),array(rev.proxy),seen,call(()=>43,o,"x")];
        \\rev.revoke();
        \\try{array(rev.proxy)}catch(e){result.push(e.name)}
        \\re.exec=()=>null;
        \\result.push(match(re,"abc"));
        \\result.join()
    , "builtin.js");
    try std.testing.expectEqualStrings("600,false,true,true,2,43,TypeError,false", actual.bytes());
    try std.testing.expect(vm.stats.inline_hits >= 600);
    try std.testing.expect(vm.stats.regexp_fast_exec >= 200);
}

test "resizable DataView accessors preserve the selected shell dialect" {
    const source =
        \\const buffer=new ArrayBuffer(4,{maxByteLength:8}), v=new DataView(buffer,1,3);
        \\function read(k){try{return v[k]}catch(e){return e.name}}
        \\buffer.resize(2);
        \\const values=[read("byteLength"),read("byteOffset")];
        \\try{v.getInt8(0)}catch(e){values.push(e.name)}
        \\buffer.resize(6);
        \\values.concat(v.byteLength,v.byteOffset).join(",");
    ;
    try checkDialect(source, "0,0,TypeError,3,1", false);
    try checkDialect(source, "TypeError,TypeError,TypeError,3,1", true);
}

test "d8 hidden assignment names affect diagnostics and leave function names intact" {
    try checkDialect(
        \\const owner={};
        \\owner.run=()=>new Error("one");
        \\const err=owner.run();
        \\err.message="changed";
        \\const first=err.stack;
        \\Error.stackTraceLimit="disabled";
        \\[owner.run.name,first.startsWith("Error: one"),first.includes("owner.run"),
        \\ new Error().stack===undefined].join(",");
    , ",true,true,true", true);
}

test "string range and search intrinsics exit before observable coercions" {
    if (!bubali.jit_supported) return error.SkipZigTest;
    var engine = try bubali.Engine.init(std.testing.allocator, .{ .jit = .optimized, .gc_interval = 16 });
    defer engine.deinit();
    const output = try engine.eval(
        \\const input=" zy🦊a ".repeat(100);
        \\function range(s,a,b){return s.slice(a,b)}
        \\function search(s,t,i){return s.indexOf(t,i)}
        \\let total=0;
        \\for(let i=0;i<150;i++){
        \\  total+=range(input,i,i+210).length;
        \\  total+=search(input,"z",0);
        \\}
        \\total;
    , "string-path.js");
    try std.testing.expectEqual(@as(f64, 31650), output.asNum());
    try std.testing.expect(engine.stats.inline_hits >= 250);
    const result = try engine.eval(
        \\const calls=[];
        \\const x={valueOf(){calls.push("x");return -3}};
        \\const y={valueOf(){calls.push("y");return -1}};
        \\const t={toString(){calls.push("t");return "b"}};
        \\const a=range("abc",x,y), b=search("abc",t,x);
        \\String.prototype.slice=()=>42;
        \\[a,b,range("abc",0,2),calls.join("")].join();
    , "string-side-exit.js");
    try std.testing.expectEqualStrings("ab,1,42,xytx", result.bytes());
}

test "whole subject literal alternatives run natively with exact offsets and no restarts" {
    if (!bubali.jit_supported) return error.SkipZigTest;
    var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer vm.deinit();
    const answer = try vm.eval(
        \\const table = /^(?:a|ax|axa|axe|axel|axes|axis|axiom|axle|actor|act|acting|action|actress|acted|active|actively|activation|)$/dgy;
        \\let n=0, m=0, k=0;
        \\for (let i=0; i<400; ++i) {
        \\  table.lastIndex=0;
        \\  const r = table.exec(i%2 ? 'activation' : 'activate');
        \\  if (r) { n++; m+=r.indices[0][1]; k+=r.index; }
        \\}
        \\table.lastIndex=1;
        \\[n,m,k,table.test("axe"),table.lastIndex,table.exec("").indices[0].join("-")].join();
    , "literal-set.js");
    try std.testing.expectEqualStrings("200,2000,0,false,0,0-0", answer.bytes());
    try std.testing.expect(vm.stats.regexp_entries >= 402);
    try std.testing.expectEqual(0, vm.stats.regexp_exits);
}

test "dynamic regexps share a program across collections, retain separate state and survive eviction" {
    if (!bubali.jit_supported) return error.SkipZigTest;
    var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 4 });
    defer vm.deinit();
    const first = try vm.eval(
        \\let source="(x+y)", left=new RegExp(source,"gy"), right=new RegExp(source,"gy");
        \\let total=0;
        \\for(let i=0; i<100; ++i) {
        \\    let item = new RegExp(source,"gy");
        \\    if (item.test("xxxy")) total+=item.lastIndex;
        \\}
        \\[total,left.test("xxy"),left.lastIndex,right.lastIndex].join();
    , "regexp-reuse.js");
    try std.testing.expectEqualStrings("400,true,3,0", first.bytes());
    try std.testing.expect(vm.stats.regexp_cache_hits >= 100);
    try std.testing.expectEqual(1, vm.stats.regexp_compilations);
    try std.testing.expect(vm.stats.regexp_entries >= 96);
    try vm.collect();
    const next = try vm.eval(
        \\right.compile(right);
        \\right.compile("another","i");
        \\for(let i=0;i<600;++i)new RegExp("other_"+i);
        \\left.lastIndex;
    , "evict.js");
    try std.testing.expectEqual(3, next.asNum());
    try vm.collect();
    const last = try vm.eval(
        \\let list = [left.exec("xxyxy")[1],left.lastIndex,right.test("ANOTHER"),right.lastIndex];
        \\left=right=null;
        \\list.join();
    , "after-eviction.js");
    try std.testing.expectEqualStrings("xy,5,true,0", last.bytes());
    try vm.collect();
    for (vm.regexp_cache.slots) |entry| try std.testing.expect(entry == null);
}

test "dynamic regexp collisions preserve the hot owner and evicted receivers" {
    var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = .off });
    defer vm.deinit();
    // Pick three sources that would all map to one direct-mapped slot.
    const count = vm.regexp_cache.slots.len;
    var first: [count]?usize = @splat(null);
    var second: [count]?usize = @splat(null);
    var buf: [128]u8 = undefined;
    const source = for (0..count * 2 + 1) |i| {
        const key = try std.fmt.bufPrint(&buf, "p{d}", .{i});
        const slot = std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, "g"), key) % count;
        if (second[slot]) |b| break try std.fmt.bufPrint(&buf,
            \\let a="p{d}", b="p{d}", c="p{d}";
            \\let left=new RegExp(a,"g"), right=new RegExp(b,"g");
        , .{ first[slot].?, b, i });
        if (first[slot] == null) first[slot] = i else second[slot] = i;
    } else unreachable;
    _ = try vm.eval(source, "colliding-sources.js");
    try vm.collect();
    const before = vm.stats.regexp_cache_hits;
    _ = try vm.eval(
        \\for (let i=0; i<100; ++i) {
        \\    new RegExp(a,"g");
        \\    new RegExp(b,"g");
        \\}
        \\new RegExp(a,"g");
        \\new RegExp(c,"g");
        \\new RegExp(a,"g");
        \\new RegExp(b,"g");
        \\0;
    , "colliding-lookups.js");
    try std.testing.expectEqual(before + 202, vm.stats.regexp_cache_hits);
    try vm.collect();
    const alive = try vm.eval(
        \\let result = left.test(a) && right.test(b);
        \\left = right = null;
        \\result;
    , "colliding-owners.js");
    try std.testing.expectEqual(bubali.Value.yes.bits, alive.bits);
    try vm.collect();
    for (vm.regexp_cache.slots) |entry| try std.testing.expect(entry == null);
}

test "RegExp descriptor storage traces values and invalidates cached addresses when expanded" {
    var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = if (bubali.jit_supported) .optimized else .off, .gc_interval = 16 });
    defer vm.deinit();
    _ = try vm.eval(
        \\let r = new RegExp("x","g"), proto = Object.create(r);
        \\function read(obj){return obj.lastIndex}
        \\for(let i=0;i<200;i++){r.lastIndex = i; read(r);read(proto)}
        \\r.lastIndex={n:7}; void 0;
    , "embedded.js");
    try vm.collect();
    const answer = try vm.eval(
        \\let stats=[read(r).n,read(proto).n];
        \\r.extra=2;
        \\stats.push(read(r).n,read(proto).n);
        \\r.lastIndex=1;
        \\stats.push(r.exec("yx").index,read(r),read(proto),Object.getOwnPropertyNames(r).join("-"));
        \\r.compile("z","g");
        \\stats.push(read(r),read(proto),r.extra);
        \\Object.freeze(r);
        \\try {r.exec("z")}catch(e){stats.push(e.name)}
        \\stats.join();
    , "dictionary.js");
    try std.testing.expectEqualStrings("7,7,7,7,1,2,2,lastIndex-extra,0,0,2,TypeError", answer.bytes());
    try vm.collect();
}

test "prefix filters trim anchored failures and long alternatives share native scratch space" {
    if (!bubali.jit_supported) return error.SkipZigTest;
    var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 2 });
    defer vm.deinit();
    const answer = try vm.eval(
        \\const list = "abcdefghijklmnopqrstuv".split("").map(x=>x+"\\d").join("|");
        \\const long = new RegExp("^("+list+")([x-z]?)$","id");
        \\const prefix = /^(?:foo|bar)+$/i;
        \\let n=0;
        \\for (let i=0; i<100; i++){
        \\  if(!prefix.test(i&1 ? "bad" : "zzz")) n++;
        \\  const hit = long.exec(i&1 ? "V5y" : "e2");
        \\  n+=hit.indices[1][1]+hit[2].length;
        \\}
        \\[n,prefix.test("foObAR"),prefix.test("z🙂"),long.exec("V5y").join("-")].join();
    , "filter.js");
    try std.testing.expectEqualStrings("350,true,false,V5y-V5-y", answer.bytes());
    try std.testing.expect(vm.stats.regexp_rejections >= 48);
    try std.testing.expect(vm.stats.regexp_entries >= 99);
    try std.testing.expectEqual(0, vm.stats.regexp_exits);
}

test "series loop calls recheck target identity and accessor bindings before eliminating work" {
    if (!bubali.jit_supported) return error.SkipZigTest;
    var vm = try bubali.Engine.init(std.testing.allocator, .{ .threshold = 3 });
    defer vm.deinit();
    _ = try vm.eval(
        \\function quad(x){return (x+4)*(x-2)}
        \\function other(x){return x+5}
        \\function sum(n,fn){let s=0;for(let i=0;i<n;i++)s+=fn(i);return s}
        \\function pair(n,f,g){let s=0;for(let i=0;i<n;i++)s+=f(i)*g(i);return s}
        \\globalThis.next = quad;
        \\function globalSum(n){let s=0;for(let i=0;i<n;i++)s+=next(i);return s}
        \\for(let j=0;j<20;j++){sum(100,quad); pair(100,quad,other); globalSum(100)}
    , "warm.js");
    try vm.collect();
    const loops = vm.stats.series_loops;
    const work = vm.stats.series_iterations;
    const calls = vm.stats.inline_hits;
    const result = try vm.eval(
        \\[sum(100,quad),pair(100,quad,other),globalSum(100)].join();
    , "series.js");
    try std.testing.expectEqualStrings("337450,26806850,337450", result.bytes());
    try std.testing.expectEqual(loops + 3, vm.stats.series_loops);
    try std.testing.expectEqual(work + 300, vm.stats.series_iterations);
    try std.testing.expectEqual(calls + 400, vm.stats.inline_hits);
    const changed = try vm.eval(
        \\let count=0;
        \\const px=new Proxy(quad,{apply(f,t,[i]){count++;return i}});
        \\Object.defineProperty(globalThis,'next',{get(){count++;return other}});
        \\[sum(100,px),pair(100,quad,px),globalSum(100),count].join();
    , "effects.js");
    try std.testing.expectEqualStrings("4950,25119600,5450,300", changed.bytes());
    try std.testing.expectEqual(loops + 3, vm.stats.series_loops);
}

test "collection builders keep tagged keys, replacement order and observable exits" {
    if (!bubali.jit_supported) return error.SkipZigTest;
    var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer vm.deinit();
    const result = try vm.eval(
        \\function fill(keys,m) { for (let i=0; i<keys.length; ++i) m.set(keys[i], i+1) }
        \\function add(keys,s) { for (let i=0; i<keys.length; ++i) s.add(keys[i]) }
        \\const k={}, sym=Symbol('k'), keys=[-0,1,2,"k",k,sym,NaN,undefined,null,1n,NaN,0,k];
        \\const m=new Map(),s=new Set();
        \\fill(keys,m);add(keys,s);
        \\[s.size,m.size,m.get(0),m.get(1),m.get(1n),m.get(k),m.get(NaN),
        \\ m.get(sym),s.has(k),s.has(sym),Object.is(s.values().next().value,0)].join();
    , "mix.js");
    try std.testing.expectEqualStrings("10,10,12,2,10,13,11,6,true,true,true", result.bytes());
    try std.testing.expectEqual(26, vm.stats.collection_key_writes);
    try vm.collect();
    const changed = try vm.eval(
        \\const input=["a","b","a","skip","d"], out=new Map();
        \\let seen=[];
        \\Object.defineProperty(input,3,{get(){
        \\    seen.push(out.size,out.get("a"),out.get("b"));
        \\    out.set=function(k,v){seen.push(k,v);return this};
        \\    return "c";
        \\}});
        \\fill(input,out);
        \\[seen.join("-"),out.size,m.get(k),s.has(sym)].join();
    , "exit.js");
    // The call to set has already selected its method before the key getter runs.
    try std.testing.expectEqualStrings("2-3-2-d-5,3,13,true", changed.bytes());
    try std.testing.expectEqual(29, vm.stats.collection_key_writes);
    try vm.collect();
}

test "argument and expression scratch space is independent of a binary chain's length" {
    var vm = try bubali.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(std.testing.allocator);
    try source.appendSlice(std.testing.allocator, "function f(a,b,c){return a+b+c} function sum(x){return x");
    for (0..160) |_| try source.appendSlice(std.testing.allocator, "+f(x+1,x+2,x+3)");
    try source.appendSlice(std.testing.allocator, "} sum(2)");
    const code = try vm.compile(source.items, "chain.js");
    defer vm.releaseCode(code);
    try std.testing.expectEqual(2, code.children.len);
    try std.testing.expect(code.children[1].regs < 24);
    const result = try vm.eval(source.items, "sum.js");
    try std.testing.expectEqual(1922, result.asNum());
}

test "logical chains branch directly while retaining expression results" {
    try check(
        \\const seen = [];
        \\function p(x) { seen.push(x); return x }
        \\function choose(x) {
        \\    if ((p(x) || p(2)) && !p(0) && (p(3) || p(4))) {
        \\        return !x || p(5) ? (x && p(7) || "zero") : 10;
        \\    }
        \\}
        \\[choose(0), choose(1), seen.join("")].join();
    , "zero,7,020310357");

    var vm = try bubali.Engine.init(std.testing.allocator, .{ .dialect = .{ .lazy = false } });
    defer vm.deinit();
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(std.testing.allocator);
    try source.appendSlice(std.testing.allocator, "function chain(n){if(n<0");
    for (0..2048) |_| try source.appendSlice(std.testing.allocator, "|| n===0");
    try source.appendSlice(std.testing.allocator, ") return 1; return 2} chain(0)+chain(3)");
    const code = try vm.compile(source.items, "logical.js");
    defer vm.releaseCode(code);
    try std.testing.expect(code.children[0].regs < 12);
    var comparisons: usize = 0;
    for (code.children[0].insts) |ins| {
        if (ins.op == .if_false or ins.op == .if_true) {
            try std.testing.expectEqual(1, ins.c);
            try std.testing.expect(ins.b < code.children[0].insts.len);
            comparisons += 1;
        }
    }
    try std.testing.expectEqual(2049, comparisons);
    try std.testing.expectEqual(3, (try vm.eval(source.items, "chain.js")).asNum());
}

test "typed conditions publish index increments only after all checks" {
    if (!bubali.jit_supported) return error.SkipZigTest;
    var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer vm.deinit();
    const result = try vm.eval(
        \\let calls = 0;
        \\function compare(a, b, i, j) {
        \\    calls++;
        \\    if (a[++i] === b[++j]) return i * 100 + j;
        \\    return -(i * 100 + j);
        \\}
        \\const a = new Uint8Array([1, 2, 3, 4, 5]);
        \\const b = new Uint8Array([0, 1, 2, 3, 4]);
        \\let total = 0;
        \\for (let i = 0; i < 100; ++i) total += compare(a, b, 0, 1);
        \\total;
    , "typed.js");
    try std.testing.expectEqual(10200, result.asNum());
    try std.testing.expect(vm.stats.typed_conditions >= 90);
    try std.testing.expectEqual(vm.stats.typed_conditions * 2, vm.stats.typed_hits);
    const cold = try vm.eval(
        \\let trace = "";
        \\const x = { get 2() { trace += "g"; return 2; }};
        \\const i = { valueOf(){ trace += "i"; return 1; }};
        \\const first = compare(a, x, 0, i);
        \\const second = compare(a, b, 0, 20);
        \\const third = compare(a, b, -1, 0);
        \\b.buffer.transfer();
        \\[first, second, third, compare(a, b, 0, 0), trace, calls].join();
    , "miss.js");
    try std.testing.expectEqualStrings("102,-121,1,-101,ig,104", cold.bytes());
}

test "suspension releases expired operands and keeps earlier arguments live" {
    for ([_]bubali.JitMode{ .off, .baseline, .auto, .optimized }) |mode| {
        if (!bubali.jit_supported and mode != .off) continue;
        var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = mode, .threshold = 3 });
        defer vm.deinit();
        _ = try vm.eval(
            \\let finish, result, weak;
            \\function arg() { return {inner:{temp:{id:9}}} }
            \\function sum(a,b,c) {return a.id+b+c.id}
            \\async function pause(){
            \\  weak=new WeakRef(arg().inner.temp);
            \\  result=sum({id:17},await new Promise(f=>finish=f),{id:2});
            \\}
            \\pause();
            \\function* values(){
            \\  const first=new WeakRef(arg().inner.temp);
            \\  yield first;
            \\  try { return sum({id:3},yield 1,{id:4}) }
            \\  finally { result+=10 }
            \\}
            \\const it=values(), ref=it.next().value;
        , "pause.js");
        try vm.collect();
        const first = try vm.eval(
            \\const gone = weak.deref()===undefined && ref.deref()===undefined;
            \\finish(4);
            \\[gone,it.next().value].join();
        , "resume.js");
        try std.testing.expectEqualStrings("true,1", first.bytes());
        try vm.collect();
        const done = try vm.eval("[result,it.next(3).value,result].join()", "done.js");
        try std.testing.expectEqualStrings("23,10,33", done.bytes());
    }
}

test "integer SIMD sums keep both word halves and all tail lengths" {
    if (!bubali.jit_supported) return error.SkipZigTest;
    var vm = try bubali.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function totalU(a,start,end,sum){
        \\    for(let i=start;i<end;i++)sum+=a[i];
        \\    return sum;
        \\}
        \\function totalI(a,start,end,sum){
        \\    for(let i=start;i<end;i++)sum+=a[i];
        \\    return sum;
        \\}
        \\const base=new Uint32Array(80);
        \\for(let i=0;i<base.length;i++)base[i]=[4294967295,2147483648,1,2147483647,0,123456789][i%6];
        \\const u=base.subarray(1),s=new Int32Array(base.buffer,4);
        \\let failures=0;
        \\for(let offset=0;offset<4;offset++){
        \\    let x=91,y=-43;
        \\    for(let stop=offset;stop<=u.length;stop++){
        \\        if(totalU(u,offset,stop,91)!==x||totalI(s,offset,stop,-43)!==y)failures++;
        \\        if(stop<u.length){x+=u[stop];y+=s[stop]}
        \\    }
        \\}
        \\[failures,totalU(u,1,78,0),totalI(s,2,79,0),totalU(u,3,71,0.75),totalI(s,4,71,2**53)].join()
    , "sum-tails.js");
    try std.testing.expectEqualStrings("0,111126604292,1604938243,95970761969.75,9007200736222448", result.bytes());
    try std.testing.expect(vm.stats.sum_iterations > 8000);
}

test "integer SIMD sums respect sign, exactness limits and dynamic string widths" {
    if (!bubali.jit_supported) return error.SkipZigTest;
    var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer vm.deinit();
    const result = try vm.eval(
        \\function sum(a,n,total){for(let i=0;i<n;i++)total+=a[i];return total}
        \\function chars(s,n,total){for(let i=0;i<n;i++)total+=s.charCodeAt(i);return total}
        \\const bytes=new Uint8Array(137).fill(255);
        \\const abc="a".repeat(128), wide="☃".repeat(128);
        \\sum(bytes,136,1);chars(abc,128,7);
        \\[sum(bytes,137,2),chars(abc,127,1),chars(wide,125,-2)].join()
    , "exact.js");
    try std.testing.expectEqualStrings("34937,12320,1216373", result.bytes());
    try std.testing.expect(vm.stats.sum_iterations >= 112 + 120 + 128);
    const before = vm.stats.sum_iterations;
    const rounded = try vm.eval(
        \\bytes.fill(1);
        \\[sum(bytes,128,2**53)===2**53,sum(bytes,128,-0.5),Object.is(sum(bytes,0,-0),-0)].join()
    , "round.js");
    try std.testing.expectEqualStrings("true,127.5,true", rounded.bytes());
    try std.testing.expectEqual(before, vm.stats.sum_iterations);
}

test "native syntax uses JS comparison order and builds fresh iterator results" {
    const source =
        \\function compare(x,y) {
        \\  if (%Typeof(x) !== typeof x ||
        \\      %Equal(x,y) !== (x==y) || %NotEqual(x,y) !== (x!=y) ||
        \\      %StrictEqual(x,y) !== (x===y) || %StrictNotEqual(x,y) !== (x!==y) ||
        \\      %LessThan(x,y) !== (x<y) || %LessThanOrEqual(x,y) !== (x<=y) ||
        \\      %GreaterThan(x,y) !== (x>y) || %GreaterThanOrEqual(x,y) !== (x>=y))
        \\    throw Error("comparison");
        \\}
        \\const vals=[1,1.25,-0,NaN,0n,-2n,3n,"03","1.5","",null,undefined,true,false,Object(3n)];
        \\for (const x of vals) {
        \\  for (const y of vals) compare(x,y);
        \\  const r=%CreateIterResultObject(x,x);
        \\  if (Object.getPrototypeOf(r)!==Object.prototype ||
        \\      !Object.is(x,r.value) || r.done!==!!x || Object.keys(r).join()!=="value,done" ||
        \\      r===%CreateIterResultObject(x,x)) throw Error("iterator result");
        \\}
        \\let order="";
        \\function arg(tag) {
        \\  order+=tag;
        \\  return {valueOf(){ order+=tag.toUpperCase(); return 12 }};
        \\}
        \\if (!%GreaterThanOrEqual(arg("a"),arg("b"))) throw Error("arguments");
        \\try { %LessThan(Symbol(),2) } catch(e) { order+=e.name }
        \\try { %Typeof(absentName) } catch(e) { order+=e.name }
        \\order
    ;
    for ([_]bubali.JitMode{ .off, .baseline, .auto, .optimized }) |tier| {
        if (!bubali.jit_supported and tier != .off) continue;
        var vm = try bubali.Engine.init(std.testing.allocator, .{ .jit = tier, .threshold = 2, .dialect = .{ .native_syntax = true } });
        defer vm.deinit();
        const out = try vm.eval(source, "native-syntax.js");
        try std.testing.expectEqualStrings("abABTypeErrorReferenceError", try vm.valueText(vm.temp(), out));
        try std.testing.expectError(error.SyntaxError, vm.eval("%Equal(1)", "args.js"));
        try std.testing.expectError(error.SyntaxError, vm.eval("%Typeof(1,2)", "args.js"));
        try std.testing.expectError(error.SyntaxError, vm.eval("%CreateIterResultObject(...[1,2])", "spread.js"));
    }
}

test "ShadowRealm exposes only formatted text and callable wrappers" {
    try checkDialect(
        \\const r = new ShadowRealm();
        \\r.evaluate("globalThis.touched=0;Error.prepareStackTrace=e=>'inside '+e.name");
        \\let answer;
        \\try {
        \\  r.evaluate("let e = new Error('original');Object.defineProperty(e,'message',{get(){touched++;return 'read'}});throw e");
        \\} catch(e) {
        \\  answer = [e instanceof TypeError,e.message,e.stack,r.evaluate("touched")];
        \\}
        \\const wrapped = r.evaluate("function f(a, b, c){}; f.bind(0,1)");
        \\answer.push(wrapped instanceof Function,wrapped.name,wrapped.length);
        \\answer.join('/')
    , "true/ShadowRealm evaluate threw (Error)/inside Error/0/true/bound f/2", true);
}

test "ShadowRealm CallSites hide objects but retain undefined for strict and script frames" {
    try checkDialect(
        \\const r = new ShadowRealm();
        \\const f=r.evaluate(`
        \\  Error.prepareStackTrace=(_,fs)=>fs.map(s=>["getThis","getFunction"].map(k=>{
        \\    try { return typeof s[k]() } catch(e){ return e.name }
        \\  }).join("-")).join("|");
        \\  function inner(){return new Error().stack} inner;
        \\`);
        \\function strict(){ "use strict";return f() }
        \\function sloppy(){return f()}
        \\strict() + "/" + sloppy()
    , "object-function|undefined-undefined|undefined-undefined/object-function|TypeError-TypeError|TypeError-undefined", true);
}

test "bound function name snapshots preserve getter order and independent descriptors" {
    try check(
        \\function target(){}
        \\let calls=0;
        \\Object.defineProperty(target,'name',{configurable:true,get(){calls++;return "kept"}});
        \\let first=target.bind(null);
        \\let next=first.bind(null);
        \\Object.defineProperty(first, "name", {value:"changed"});
        \\Object.defineProperty(target,"name",{value:"discarded"});
        \\for(let i=0;i<128;i++) next=next.bind(null);
        \\const desc=Object.getOwnPropertyDescriptor(next,"name");
        \\[calls, first.name, desc.value==="bound ".repeat(130)+"kept",desc.writable,
        \\ desc.enumerable,desc.configurable,Reflect.get(next,"name")===desc.value].join("|")
    , "1|changed|true|false|false|true|true");
}

test "Intl range modifiers, conditional currency spacing and search extensions" {
    try checkDialect(
        \\const collation = name => new Intl.Collator("de-u-co-phonebk", {usage:"search",collation:name}).resolvedOptions();
        \\const range = (lang, opts, a, b) => new Intl.NumberFormat(lang, opts).formatRange(a,b);
        \\const usd = {style:"currency",currency:"USD"};
        \\const code = {...usd,currencyDisplay:"code"};
        \\const p = new Intl.PluralRules("en");
        \\[collation().locale,collation().collation,collation("emoji").locale,collation("bogus").locale,
        \\ p.selectRange(1,1),p.selectRange(-1,1),range("en",{},1,-2),range("en",{},-2,1),
        \\ range("en",code,1,Infinity),range("en",code,Infinity,1),
        \\ range("bn",usd,1,Infinity),range("bn",usd,Infinity,1),
        \\ range("ar",{style:"unit",unit:"hour",unitDisplay:"long"},1,1),
        \\ range("ar",usd,1,1),range("ar-EG",usd,1,1),
        \\ range("he",{...usd,signDisplay:"always"},1,1),
        \\ range("en",{...usd,currencySign:"accounting"},-1,-1),
        \\ new Intl.NumberFormat("he",{notation:"compact"}).formatRangeToParts(1000,2000).map(p=>p.type).join(",")
        \\].join("|")
    , "de-u-co-phonebk|default|de|de-u-co-phonebk|other|other|1–-2|-2 – 1|USD\u{a0}1.00–∞|USD∞–1.00|১.০০–∞US$|∞–১.০০\u{a0}US$|ساعة|\u{200f}~1.00\u{a0}US$|~\u{200f}١٫٠٠\u{a0}US$|\u{200f}~\u{200e}+1.00\u{a0}\u{200f}$|($1.00)|integer,literal,integer,compact,literal", true);
    try check(
        \\[new Intl.Collator("de-u-co-phonebk",{usage:"search"}).resolvedOptions().locale,
        \\ new Intl.PluralRules("en").selectRange(1,1)].join(" ")
    , "de one");
}

test "full and abridged Lao and Khmer word and line dictionaries" {
    const probe =
        \\const it=new Intl.Segmenter("en",{granularity:"word"});
        \\const br=new Intl.v8BreakIterator("en",{type:"line"});
        \\["ທໍາມະຊາດ","ທຳມະຊາດ","ທໍາມະດາ","កកកុញឫក្កមុង្គ្រេ","កកកុះយ៉ាដតិនិស្ច័យ","ພາສາລາວ"].map(input=>{
        \\  br.adoptText(input);
        \\  const breaks=[];
        \\  for(let n=br.first();n>=0;n=br.next()) breaks.push(n);
        \\  const s=it.segment(input);
        \\  const offsets=Array.from(s,x=>x.index);
        \\  for(let i=0;i<input.length;i++) {
        \\    if(s.containing(i).index!==offsets.filter(x=>x<=i).pop()) throw Error("index");
        \\  }
        \\  return offsets.join()+":"+breaks.join();
        \\}).join("|")
    ;
    try checkDialect(probe, "0,5:0,5,8|0:0,7|0:0,7|0,9:0,9,17|0,5:0,5,18|0,4:0,4,7", true);
    try check(probe, "0,3,5:0,3,5,8|0:0,7|0,3,5:0,3,5,7|0,5,6,9:0,5,6,9,17|0,5,9,11:0,5,9,11,18|0,4:0,4,7");
}

test "short string literal branches and inline return values compare all bytes without coercion" {
    try check(
        \\function test(x) {
        \\  if (x === '') return 1;
        \\  if ('a\0c' === x) return 2;
        \\  if (x === 'abcdefg') return 3;
        \\  if ('0123456789abcdef' === x) return 4;
        \\  return x !== '💚\ud800' ? 0 : 5;
        \\}
        \\function branch(x) { return test(x) + 10 * test(x); }
        \\function loose(x) { return x == 'abcdefg'; }
        \\let calls = 0;
        \\const object = { [Symbol.toPrimitive]() { calls++; return 'abcdefg'; } };
        \\for (let k = 0; k < 80; ++k) {
        \\  if (branch('abcdefg') !== 33 || !loose('abcdefg')) throw 'warm';
        \\}
        \\let out = ['', 'a\0c', 'abcdefg', '0123456789abcdef', '💚\ud800', '💚\ud801',
        \\  'b\0c', 'a\0b', 'abcXefg', '0123456789abcdeF', object, null, 0n].map(branch);
        \\out.push(calls, loose(object), calls);
        \\out.join()
    , "11,22,33,44,55,0,0,0,0,0,0,0,0,0,true,1");
}

test "built-in regexp scans restore indices and retain the sticky splitter" {
    try check(
        \\const text = "x\n🌕yz";
        \\const re = /(?<pair>(.))/gdu;
        \\const a = [text.match(re).join('/'), RegExp.$1, RegExp.lastParen, re.lastIndex];
        \\a.push(text.match(/(?:)/gu).length, text.match(/(?:)/g).length);
        \\re.lastIndex = -0;
        \\a.push(text.search(re), Object.is(re.lastIndex, -0));
        \\let splitter;
        \\const separator = /(x)|(y)/;
        \\separator.constructor = { [Symbol.species]: function (p, f) {
        \\    return splitter = new RegExp(p, f);
        \\}};
        \\a.push(text.split(separator, 5).join('|'), splitter.lastIndex);
        \\a.push(text.split(separator).join('|'), splitter.lastIndex);
        \\a.join(';')
    , "x/🌕/y/z;z;z;0;6;7;0;true;|x||\n🌕|;5;|x||\n🌕||y|z;0");
}
