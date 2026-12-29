//! Scalar values, branch fusion, coercion and intrinsic calls.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const V = bc.Value;

test "SSA array searches retain omitted offsets and resume at the first observable read" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function score(o,a,x,k){
        \\    o.n++;
        \\    return a.indexOf(x,k)+10*(+a.includes(x))+
        \\           100*a.lastIndexOf(x,undefined)+1000*a.lastIndexOf(x);
        \\}
        \\function run(o,a,x,k){return score(o,a,x,k)}
        \\const counter={n:0}, row=[2,7,2,7];
        \\let scoreValue,offsets=0,reads=0,calls=0;
        \\for(let i=0;i<400;i++)scoreValue=run(counter,row,7,0);
        \\scoreValue
    , "search.js");
    try std.testing.expectEqual(@as(f64, 2911), warm.asNum());
    try std.testing.expect(vm.stats.ssa_hits > 100);
    const exits = vm.stats.inline_bailouts;
    const changed = try vm.eval(
        \\const converted=run(counter,row,7,{valueOf(){offsets++;return 2}});
        \\Object.defineProperty(row,0,{get(){reads++;return 7}});
        \\const getter=run(counter,row,7,0);
        \\row.includes=function(){calls++;return 8};
        \\[converted,getter,run(counter,row,7,0),offsets,reads,calls,counter.n].join()
    , "search-change.js");
    try std.testing.expectEqualStrings("2913,3010,3080,1,5,1,403", changed.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > exits);
}

test "SSA math guards retain the actual callee and run conversions exactly once" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function work(o,i){o.n++;return Math.sqrt(o.a[i])+Math.abs(-2)+Math.fround(3)+o.n}
        \\function run(o,i){return work(o,i)}
        \\const obj={n:0,a:[16]};
        \\let result,seen=0,calls=0;
        \\for(let j=0;j<400;j++)result=run(obj,0);
        \\result
    , "math.js");
    try std.testing.expectEqual(@as(f64, 409), warm.asNum());
    try std.testing.expect(vm.stats.ssa_hits > 100);
    const exits = vm.stats.inline_bailouts;
    const changed = try vm.eval(
        \\obj.a[0]={valueOf(){seen++;return 25}};
        \\const first=run(obj,0);
        \\Math.sqrt=function(v){calls++;return v===obj.a[0]?7:99};
        \\[first,run(obj,0),seen,calls,obj.n].join()
    , "math-change.js");
    try std.testing.expectEqualStrings("411,414,1,1,402", changed.bytes());
    try std.testing.expect(vm.stats.inline_bailouts >= exits + 2);
}

test "SSA identity guards preserve abstract equality conversion after a write" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function cmp(o,x,y){o.n++;return x==y ? o.a[0]+o.n : o.a[1]-o.n}
        \\function run(o,x,y){return cmp(o,x,y)}
        \\const obj={n:0,a:[2,3]}, left={valueOf(){seen++;return 7}},right={};
        \\let result,seen=0;
        \\for(let j=0;j<400;j++)result=run(obj,left,j%2?left:right);
        \\result
    , "identity.js");
    try std.testing.expectEqual(@as(f64, 402), warm.asNum());
    try std.testing.expect(vm.stats.ssa_hits > 100);
    const changed = try vm.eval(
        \\[run(obj,left,7),seen,obj.n].join()
    , "identity-change.js");
    try std.testing.expectEqualStrings("403,1,401", changed.bytes());
}

test "SSA fused flags preserve unordered comparisons and boolean recovery slots" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function compare(o,x,y) {
        \\  let sum=o.seed[0];
        \\  const equal=x===y;
        \\  if(equal) sum+=1;
        \\  if(x!==y) sum+=2;
        \\  if(x<y) sum+=4;
        \\  if(x>y) sum+=8;
        \\  if(x<=y) sum+=16;
        \\  if(x>=y) sum+=32;
        \\  o.total+=sum;
        \\  return o.bonus+(equal?sum:0)+sum;
        \\}
        \\function outer(o,x,y){return compare(o,x,y)}
        \\const o={total:0,bonus:1,seed:[0]};
        \\for(let i=0;i<400;i++)outer(o,i%3,1);
        \\[outer(o,-0,0),outer(o,NaN,0),outer(o,0,NaN),outer(o,-Infinity,0),outer(o,Infinity,0)].join()
    , "flags.js");
    try std.testing.expectEqualStrings("99,3,3,23,43", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 150);
    try std.testing.expect(vm.stats.ssa.branches_fused >= 5);
    const before = vm.stats.inline_bailouts;
    const late = try vm.eval(
        \\Object.defineProperty(o,"bonus",{get(){return 2}});
        \\outer(o,4,4)
    , "late.js");
    try std.testing.expectEqual(@as(f64, 100), late.asNum());
    try std.testing.expect(vm.stats.inline_bailouts > before);
}

test "SSA strict and typeof comparisons preserve live values across helper calls and branch exits" {
    if (!bc.supported) return error.SkipZigTest;
    const program =
        \\function classify(o,x,y){
        \\  const n=o.n, p=o.extra, k=o.a[0];
        \\  let v=0;
        \\  if(typeof x=="number")v+=1;
        \\  if(typeof x==="boolean")v+=2;
        \\  if(typeof x!="string")v+=4;
        \\  if(typeof x!=="symbol")v+=8;
        \\  if(typeof x==="bigint")v+=16;
        \\  if(typeof x==="object")v+=32;
        \\  if(typeof x==="function")v+=64;
        \\  if(typeof x==="undefined")v+=128;
        \\  const eq=x===y;
        \\  if(x!==y)v+=256;
        \\  if(eq)v+=512;
        \\  if(x===n+1)v+=1024;
        \\  if((n===1)!==x)v+=2048;
        \\  if(typeof x===typeof y)v+=4096;
        \\  return v+n+p+k+o.late;
        \\}
        \\function run(o,x,y){return classify(o,x,y)}
        \\const o={n:1,extra:40,a:[8],late:7};
        \\const sym=Symbol(), f=function(){};
        \\const args=[0,-0,NaN,2,true,false,undefined,null,{},f,new Proxy(f,{}),new Proxy({},{}),
        \\  "string",["str","ing"].join(""),"other",sym,Symbol(),12345678901234567890n,
        \\  BigInt("12345678901234567890"),17n];
        \\const out=[];
        \\for(let i=0;i<150;i++)run(o,args[i%args.length],args[(i+3)%args.length]);
        \\for(const a of args)for(const b of args)out.push(run(o,a,b));
        \\let reads=0;
        \\Object.defineProperty(o,"late",{get(){reads++;return 3}});
        \\out.push(run(o,args[12],args[13]),reads);
        \\out.join()
    ;
    var reference = try @import("vm.zig").Engine.init(std.testing.allocator, .{ .jit = .off });
    defer reference.deinit();
    var vm = try @import("vm.zig").Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const expected = try reference.eval(program, "type-check.js");
    const result = try vm.eval(program, "type-check.js");
    try std.testing.expectEqualStrings(expected.bytes(), result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 350);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA guarded loose string comparisons recover before observable conversion" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function check(o,x,y){
        \\  o.n++;
        \\  const same=x==y;
        \\  if(x!="abc")return -1;
        \\  return same?o.n:0;
        \\}
        \\function run(o,x,y){return check(o,x,y)}
        \\const obj={n:0};
        \\const str=["a","b","c"].join("");
        \\for(let i=0;i<400;i++)run(obj,str,i%2?"abc":"xyz");
        \\[run(obj,str,"abc"),run(obj,"xyz","xyz")].join()
    , "compare.js");
    try std.testing.expectEqualStrings("401,-1", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 200);
    const before = vm.stats.inline_bailouts;
    const late = try vm.eval(
        \\const events=[];
        \\const k={valueOf(){events.push(obj.n);return "abc"}};
        \\const bad={valueOf(){events.push(obj.n);throw 9}};
        \\const a=run(obj,k,"abc");
        \\try{run(obj,"abc",bad)}catch(e){events.push(e)}
        \\[a,obj.n,events.join()].join()
    , "coerce.js");
    try std.testing.expectEqualStrings("403,404,403,403,404,9", late.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > before);
}

test "SSA numeric helpers retain live values, signed zero and exact conversion exits" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function calc(o,x,y){
        \\  const a=o.a+1,b=o.b+2,c=o.c+3,d=o.d+4;
        \\  o.count++;
        \\  const r=x%y;
        \\  const q=x**y;
        \\  const p=Math.min(x,y)+Math.max(x,y)+Math.clz32(y);
        \\  return a+b+c+d+r+q+p+Math.sin(0)+Math.imul(x,y);
        \\}
        \\function run(o,x,y){return calc(o,x,y)}
        \\const obj={a:1,b:2,c:3,d:4,count:0};
        \\let r;
        \\for(let i=0;i<400;i++)r=run(obj,3,2);
        \\[r,obj.count,Number.isNaN(run(obj,3,0))].join()
    , "numeric-helpers.js");
    try std.testing.expectEqualStrings("71,400,true", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 200);
    const exits = vm.stats.inline_bailouts;
    const late = try vm.eval(
        \\const log=[];
        \\const original=Math.min;
        \\Math.min=function(a,b){log.push(obj.count);return a+b};
        \\const v=run(obj,3,2);
        \\Math.min=original;
        \\try{run(obj,4,{valueOf(){log.push(obj.count);throw "stop"}})}catch(e){log.push(e)}
        \\[v,obj.count,log.join()].join()
    , "numeric-helpers-miss.js");
    try std.testing.expectEqualStrings("74,403,402,403,stop", late.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > exits);
}

test "SSA numeric helper results preserve the sign of zero across a later guard" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function value(o,x,y){
        \\  const r=x%y;
        \\  const p=Math.pow(x,y);
        \\  const m=Math.min(x,0);
        \\  o.r=r;o.p=p;o.m=m;
        \\  return Math.round(x)
        \\}
        \\function run(o,x,y){return value(o,x,y)}
        \\const o={r:0,p:0,m:0};
        \\for(let i=0;i<400;i++)run(o,-2,3);
        \\const z=run(o,-0,3);
        \\[z,o.r,o.p,o.m].map(n=>1/n).join()
    , "signed-helpers.js");
    try std.testing.expectEqualStrings("-Infinity,-Infinity,-Infinity,-Infinity", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 200);
}

test "SSA truthiness keeps primitive branches in the region and preserves live temporaries" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function choose(o,x){
        \\  const a=o.a+1,b=o.b+2,c=o.c+3,d=o.d+4;
        \\  o.calls++;
        \\  const neg=!x;
        \\  let n;
        \\  if(x)n=a+b;else n=c+d;
        \\  return (neg?100:0)+n+a+b+c+d;
        \\}
        \\function batch(o,x,n){let v;for(let i=0;i<n;i++)v=choose(o,x);return v}
        \\const o={a:1,b:2,c:3,d:4,calls:0};
        \\batch(o,false,2);
        \\[batch(o,true,400),batch(o,false,1),o.calls].join()
    , "truthy.js");
    try std.testing.expectEqualStrings("26,134,403", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 200);
    const exits = vm.stats.inline_bailouts;
    const late = try vm.eval(
        \\const values=["","a",Symbol("s"),0n,2n,-0,NaN,null,undefined,{},1];
        \\const answers=[];
        \\for(const v of values)answers.push(batch(o,v,2));
        \\[answers.join(),o.calls].join()
    , "truthy-types.js");
    try std.testing.expectEqualStrings("134,26,26,134,26,134,134,134,134,26,26,425", late.bytes());
    try std.testing.expectEqual(exits, vm.stats.inline_bailouts);
}

test "SSA text reads guard primitive indices and preserve UTF-16 and effects at the call" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function at(s,x,i){s.n++;s.unit=x.charCodeAt(i);return x.codePointAt(i)}
        \\function batch(s,x,i,n){let a;for(let j=0;j<n;j++)a=at(s,x,i);return a}
        \\const s={n:0,unit:0};
        \\[batch(s,"abc",1,400),s.unit,s.n].join()
    , "text.js");
    try std.testing.expectEqualStrings("98,98,400", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try vm.collect();
    const result = try vm.eval(
        \\const log=[];
        \\for(const i of [1.5,2,-1,NaN,Infinity])log.push(batch(s,"A💡z",i,1),s.unit);
        \\const index={valueOf(){log.push(s.n);return 2}};
        \\log.push(batch(s,"abc",index,1),s.unit);
        \\const method=String.prototype.charCodeAt;
        \\String.prototype.charCodeAt=function(i){log.push(s.n,i);return 42};
        \\log.push(batch(s,"abc",0,1),s.unit);
        \\String.prototype.charCodeAt=method;
        \\log.join()
    , "text-miss.js");
    try std.testing.expectEqualStrings("128161,55357,56481,56481,,NaN,65,65,,NaN,406,406,99,99,407,0,97,42", result.bytes());
}

test "SSA replacements recover the current closure and convert each argument once" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{ .inline_counters = true });
    defer vm.deinit();
    const warm = try vm.eval(
        \\"use strict";
        \\function create(table) {
        \\    function convert(x) { return String(x).replace(/[ab]/g, c => table[c]); }
        \\    return function outer(s) { return convert(s); };
        \\}
        \\const table = {a:"!"}, first = create(table), second = create({a:"?"});
        \\for (let i = 0; i < 500; i++) first("aa");
        \\first("a") + second("a")
    , "inline-replace.js");
    try std.testing.expectEqualStrings("!?", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.regexp_literal_replacements > 300);
    const exits = vm.stats.inline_bailouts;
    const changed = try vm.eval(
        \\const log = [];
        \\Object.defineProperty(table, "b", {get() { log.push("get"); table.a = "+"; return "B"; }});
        \\const one = first("aba");
        \\const two = first({toString() { log.push("str"); return "ba"; }});
        \\RegExp.prototype[Symbol.replace] = function (s, fn) { return s + this.lastIndex + fn("a"); };
        \\[one, two, second("ab"), ...log].join()
    , "inline-replace-exit.js");
    try std.testing.expectEqualStrings("!B+,B+,ab0?,get,str,get", changed.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > exits);
}

test "SSA text search guards ToString, regexp hooks and position conversion" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function find(s,x,q,i){s.n++;s.first=x.indexOf(q,i);return x.includes(q,i)}
        \\function batch(s,x,q,i,n){let a;for(let j=0;j<n;j++)a=find(s,x,q,i);return a}
        \\const s={n:0,first:0};
        \\[batch(s,"a💡ab","a",1,400),s.first,s.n].join()
    , "find.js");
    try std.testing.expectEqualStrings("true,3,400", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try vm.collect();
    const result = try vm.eval(
        \\const log=[];
        \\const i={valueOf(){log.push("i",s.n);return 1}};
        \\log.push(batch(s,"aba","a",i,1),s.first);
        \\const q={get [Symbol.match](){log.push("match",s.first);throw "stop"},toString(){log.push("q",s.n);return "b"}};
        \\try{batch(s,"aba",q,0,1)}catch(e){log.push(e)}
        \\log.push(s.n);
        \\log.join()
    , "find-miss.js");
    try std.testing.expectEqualStrings("i,401,i,401,true,2,q,402,match,1,stop,402", result.bytes());
}

test "SSA checked equality handles nullable objects and exits once before coercion" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const special = try vm.htmlDDA(struct {
        fn call(_: *rt.Engine, _: V, _: []const V) rt.Error!V {
            return V.undef;
        }
    }.call);
    try vm.builtin(vm.globalObject(), "special", special);
    const warm = try vm.eval(
        \\function test(s,x,y){s.n=Math.max(0,s.n+1);return x!=y ? Math.max(2,s.a) : 1}
        \\function batch(s,x,y,n){let r=0;for(let i=0;i<n;i++)r+=test(s,x,y);return r}
        \\const s={n:0,a:3},o={},a={};
        \\[batch(s,o,null,400),s.n].join()
    , "checked.js");
    try std.testing.expectEqualStrings("1200,400", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    const result = try vm.eval(
        \\const log=[batch(s,o,o,1),batch(s,a,o,1),batch(s,null,undefined,1),
        \\  batch(s,special,null,1),batch(s,undefined,special,1),batch(s,special,o,1)];
        \\const t={valueOf(){log.push(s.n);throw "stop"}};
        \\try{batch(s,t,3,1)}catch(e){log.push(e,s.n)}
        \\log.join()
    , "checked-miss.js");
    try std.testing.expectEqualStrings("1,3,1,1,1,3,407,stop,407", result.bytes());
    try std.testing.expect(vm.stats.reconstructed_frames > 0);
}

test "SSA checked equality preserves numeric boolean feedback in branch and value positions" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function test(s,x,y){s.n=Math.max(0,s.n+1);s.same=x==y;return y!=x ? 7 : 1}
        \\function batch(s,x,y,n){let r=0;for(let i=0;i<n;i++)r+=test(s,x,y);return r}
        \\const s={n:0,same:false};
        \\const log=[batch(s,1,true,400),s.same,batch(s,-0,false,2),s.same,batch(s,NaN,true,2),s.same];
        \\const t={valueOf(){log.push(s.n);return 1}};
        \\log.push(batch(s,t,true,1),s.same,s.n);
        \\log.join()
    , "checked-number.js");
    try std.testing.expectEqualStrings("400,true,2,true,14,false,405,405,1,true,405", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
}

test "SSA word tests keep integer results through equality, truth tests and deopt" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function code(s,x,y){
        \\  s.n=Math.max(s.n+1,0);
        \\  let t=(x&y)!=0?1:0;
        \\  if(0===(x^y))t+=2;
        \\  if(!(x|y))t+=4;
        \\  if(x<<y)t+=8;
        \\  if((x>>>y)==0)t+=16;
        \\  if(~x)t+=32;
        \\  if((x>>y)!==0)t+=64;
        \\  return t
        \\}
        \\function batch(s,x,y,n){let t=0;for(let i=0;i<n;i++)t+=code(s,x,y);return t}
        \\const s={n:0};
        \\[batch(s,6,2,500),s.n].join()
    , "word-tests.js");
    try std.testing.expectEqualStrings("52500,500", warm.bytes());
    try std.testing.expect(vm.stats.ssa.word_tests >= 7);
    const result = try vm.eval(
        \\const log=[];
        \\for (const x of [NaN,Infinity,0,-1,-2.5,4294967297,2**64+65536])log.push(batch(s,x,0,1));
        \\const x={valueOf(){log.push(s.n);throw "stop"}};
        \\try{batch(s,x,1,1)}catch(e){log.push(e,s.n)}
        \\log.join()
    , "word-test-exits.js");
    try std.testing.expectEqualStrings("54,54,54,72,104,104,104,508,stop,508", result.bytes());
}

test "SSA word tests retain the full number when a later guard still needs it" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function code(s,x,y){
        \\  s.n=Math.max(0,s.n+1);
        \\  const w=x>>>y;
        \\  if(w===0)return 9;
        \\  return Math.max(w,s.x)
        \\}
        \\function batch(s,x,n){let t=0;for(let i=0;i<n;i++)t=code(s,x,0);return t}
        \\const s={n:0,x:1},log=[batch(s,2,400)];
        \\Object.defineProperty(s,"x",{get(){log.push(s.n);return 0}});
        \\log.push(batch(s,-1,1),batch(s,0,1),s.n);
        \\log.join()
    , "word-live.js");
    try std.testing.expectEqualStrings("2,401,4294967295,9,402", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 200);
    try std.testing.expectEqual(0, vm.stats.ssa.word_tests);
}

test "SSA short circuit returns thread opposite and matching branches across calls" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function either(s,x){return (x&s.mask)!==0 || x===s.z}
        \\function both(s,x){return (x&s.mask)!==0 && x!==s.z}
        \\function decide(s,x){
        \\  s.n=Math.max(0,s.n+1);
        \\  let t=0;
        \\  if(either(s,x))t++;
        \\  if(both(s,x))t+=2;
        \\  return t
        \\}
        \\function batch(s,n){let t=0;for(let i=0;i<n;i++)t+=decide(s,i&3);return t}
        \\const s={n:0,mask:2,z:1};
        \\[batch(s,400),s.n].join()
    , "thread.js");
    try std.testing.expectEqualStrings("700,400", warm.bytes());
    try std.testing.expect(vm.stats.ssa.branches_threaded >= 2);
    try std.testing.expect(vm.stats.ssa_hits > 200);
    const result = try vm.eval(
        \\const log=[];
        \\s.mask=1;
        \\log.push(batch(s,4),s.n);
        \\Object.defineProperty(s,"z",{get(){log.push(this.n);return 2}});
        \\log.push(batch(s,4),s.n);
        \\log.join()
    , "thread-miss.js");
    try std.testing.expectEqualStrings("4,404,405,406,407,408,7,408", result.bytes());
}

test "SSA short circuit results needed by a later exit stay materialized" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function either(s,x){return (x&s.mask)!==0 || x===s.z}
        \\function decide(s,x){
        \\  s.n=Math.max(0,s.n+1);
        \\  const yes=either(s,x);
        \\  if(yes)s.count++;
        \\  s.value=s.input;
        \\  return yes
        \\}
        \\function batch(s,n){let t;for(let i=0;i<n;i++)t=decide(s,i&3);return t}
        \\const s={n:0,mask:2,z:1,count:0,input:4,value:0};
        \\[batch(s,400),s.n,s.count].join()
    , "thread-live.js");
    try std.testing.expectEqualStrings("true,400,300", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 200);
    try std.testing.expectEqual(0, vm.stats.ssa.branches_threaded);
    const result = try vm.eval(
        \\const log=[];
        \\Object.defineProperty(s,"input",{get(){log.push(this.n,this.count);return 5}});
        \\log.push(batch(s,1),batch(s,2),s.value);
        \\log.join()
    , "thread-live-miss.js");
    try std.testing.expectEqualStrings("401,300,402,300,403,301,false,true,5", result.bytes());
}

test "SSA word conversions keep both operands live across large exponent and NaN paths" {
    var reference: [8192]u8 = undefined;
    var len: usize = 0;
    for ([_]bc.Mode{ .off, .baseline, .auto, .optimized }) |mode| {
        if (!bc.supported and mode != .off) continue;
        var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = mode });
        defer vm.deinit();
        const result = try vm.eval(
            \\function combine(s,x,y){
            \\  s.n=Math.max(0,s.n+1);
            \\  s.a=(x^y)>>>0;s.b=x&y;s.c=(x|y)>>>0;
            \\  s.d=x>>>y;s.e=y<<x;s.f=~y;
            \\  return ((x&y)!==0?1:0)+((x^y)===0?2:0)
            \\}
            \\function run(s,x,y,n){let v;for(let i=0;i<n;i++)v=combine(s,x,y);return v}
            \\const s={n:0,a:0,b:0,c:0,d:0,e:0,f:0},log=[];
            \\run(s,7,3,400);
            \\function check(x,y){log.push(run(s,x,y,1),s.a,s.b,s.c,s.d,s.e,s.f)}
            \\for(let k=62;k<=85;k++){
            \\  const a=2**k+3*2**(k-52),b=-(2**k+5*2**(k-52));
            \\  check(a,b);check(b,7);check(13,a)
            \\}
            \\check(NaN,-Infinity);check(Infinity,NaN);check(-(2**63),-0);
            \\log.push(s.n);log.join()
        , "word-high-bits.js");
        if (mode == .off) {
            len = result.bytes().len;
            @memcpy(reference[0..len], result.bytes());
        } else try std.testing.expectEqualStrings(reference[0..len], result.bytes());
        if (mode == .auto) try std.testing.expect(vm.stats.ssa_hits > 350);
    }
}

test "SSA receiver tests preserve HTMLDDA, primitive access, prototype guards and exact effects" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const special = try vm.htmlDDA(struct {
        fn call(_: *rt.Engine, _: V, _: []const V) rt.Error!V {
            return V.undef;
        }
    }.call);
    try vm.builtin(vm.globalObject(), "special", special);
    const warm = try vm.eval(
        \\function examine(s,p,q){s.n=Math.max(0,s.n+1);let a=0;if(p!=null)a=p.x;return a+(q?.x??0)}
        \\function run(s,p,q,n){let a;for(let i=0;i<n;i++)a=examine(s,p,q);return a}
        \\const proto={x:2},p=Object.create(proto),q={x:5},s={n:0},log=[];
        \\special.x=17;
        \\examine(s,null,undefined);run(s,p,q,400)
    , "null-receiver.js");
    try std.testing.expectEqual(7, warm.asNum());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    const exits = vm.stats.inline_bailouts;
    const after = try vm.eval(
        \\log.push(run(s,special,q,1),run(s,undefined,null,1));
        \\log.push(run(s,p,special,1),s.n);
        \\Object.defineProperty(Number.prototype,"x",{get(){log.push("number",s.n);return +this}});
        \\log.push(run(s,42,q,1));
        \\Object.defineProperty(proto,"x",{get(){log.push("proto",this===p,s.n);throw "stop"}});
        \\try{run(s,p,q,1)}catch(e){log.push(e)}
        \\log.push(s.n);log.join()
    , "null-receiver-exit.js");
    try std.testing.expectEqualStrings("5,0,19,404,number,405,47,proto,true,406,stop,406", after.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > exits);
}

test "SSA RegExp exec retains real captures on later exits and resumes before conversions" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function match(s,r,t,p){s.n++;const m=r.exec(t);if(m)return p.first?m[1]:m;return null}
        \\function run(r,t,p,n){let v;for(let i=0;i<n;i++)v=match(s,r,t,p);return v}
        \\const r=/(?<letter>[a-z])/d,s={n:0},p={first:true},log=[];
        \\match(s,r,"",p);run(r,"🌿a",p,400)
    , "inline-exec.js");
    try std.testing.expectEqualStrings("a", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try vm.collect();
    const exits = vm.stats.inline_bailouts;
    const after = try vm.eval(
        \\const q={get first(){log.push(RegExp.$1,s.n);return false}};
        \\const cap=run(r,"🌿b",q,1);
        \\log.push(cap.groups.letter,cap.index,cap.indices[1].join("/"),cap.input==="🌿b");
        \\const g=/([a-z])/g;log.push(run(g,"cc",p,1),g.lastIndex);
        \\r.lastIndex={valueOf(){log.push("index",s.n);throw "stop"}};
        \\try{run(r,{toString(){log.push("string",s.n);return "d"}},p,1)}catch(e){log.push(e)}
        \\r.lastIndex=0;
        \\log.push(run(r,"!",p,1),RegExp.$1,s.n);
        \\log.join()
    , "inline-exec-exit.js");
    try std.testing.expectEqualStrings("b,402,b,2,2/3,true,c,1,string,404,index,404,stop,,c,405", after.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > exits);
}

test "SSA RegExp test guards the implicit exec call and keeps effects before throwing getters" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function accepts(r,t,s){s.n++;return r.test(t)}
        \\function run(r,t,n){let v;for(let i=0;i<n;i++)v=accepts(r,t,s);return v}
        \\const r=/^(ab)\1$/,s={n:0},log=[];
        \\run(r,"abab",400)
    , "inline-test.js");
    try std.testing.expect(warm.is(V.yes));
    try std.testing.expect(vm.stats.ssa_hits > 300);
    const exits = vm.stats.inline_bailouts;
    const after = try vm.eval(
        \\log.push(RegExp.$1,run(r,"abaa",1),RegExp.$1);
        \\log.push(run(r,{toString(){log.push("coerce",s.n);return "abab"}},1));
        \\Object.defineProperty(r,"exec",{get(){log.push("get",s.n);throw "stop"}});
        \\try{run(r,"abab",1)}catch(e){log.push(e)}
        \\log.push(s.n);log.join()
    , "inline-test-exit.js");
    try std.testing.expectEqualStrings("ab,false,ab,coerce,402,true,get,403,stop,403", after.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > exits);
}

test "SSA masks restore exact literals, widen after changes and run conversions at the original operation" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\var MASK=-0;
        \\function fold(p,s){let n=0;while(p!=null){s.count++;let m=MASK;n+=p.k&m;s.last=m;p=p.next}return n}
        \\function run(p,s){return fold(p,s)}
        \\const p={k:7,next:{k:3,next:null}},s={count:0,last:0},log=[];
        \\for(let i=0;i<400;i++)run(p,s);
        \\[s.count,1/s.last].join()
    , "mask-stable.js");
    try std.testing.expectEqualStrings("800,-Infinity", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    const exits = vm.stats.inline_bailouts;
    try vm.collect();
    const late = try vm.eval(
        \\const late={get k(){log.push(s.count);MASK=1;return 7},next:null};
        \\log.push(run(late,s),1/s.last);
        \\MASK=0;log.push(run(p,s),1/s.last);
        \\MASK=4294967300.75;log.push(run(p,s),s.last);
        \\MASK={valueOf(){log.push("coerce",s.count);throw "stop"}};
        \\try{run(p,s)}catch(e){log.push(e)}
        \\log.push(run(null,s),s.count);log.join()
    , "mask-late.js");
    try std.testing.expectEqualStrings("801,0,-Infinity,0,Infinity,4,4294967300.75,coerce,806,stop,0,806", late.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > exits);
    const warmed = vm.stats.ssa_hits;
    const changed = try vm.eval(
        \\let total=0;
        \\for(let i=0;i<500;i++){MASK=i&1?1:4;total+=run(p,s)}
        \\[total,s.count,s.last].join()
    , "mask-variable.js");
    try std.testing.expectEqualStrings("1500,1806,1", changed.bytes());
    try std.testing.expect(vm.stats.ssa_hits > warmed + 350);
    const after = try vm.eval(
        \\MASK={valueOf(){log.push("late",s.count);return 2}};
        \\[run(p,s),s.count,log.slice(-4)].join()
    , "mask-retrained.js");
    try std.testing.expectEqualStrings("4,1808,late,1807,late,1808", after.bytes());
}

test "SSA word tests use byte, wide and dynamic masks and preserve zero-count shift flags" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function flags(x,y){
        \\  let v=0;
        \\  if(x&0)v+=1;
        \\  if(x&128)v+=2;
        \\  if(x&255)v+=4;
        \\  if((x&256)!=0)v+=8;
        \\  if((x&0x80000000)===0)v+=16;
        \\  if(x&0x5a5a5a5a)v+=32;
        \\  if(x&-1)v+=64;
        \\  if(x&y)v+=128;
        \\  if(x^0)v+=256;
        \\  if(x|0)v+=512;
        \\  if(x^y)v+=1024;
        \\  if(x|y)v+=2048;
        \\  if(x<<0)v+=4096;
        \\  if(x>>32)v+=8192;
        \\  return v
        \\}
        \\function probe(x,y){return flags(x,y)}
        \\for(let i=0;i<400;i++)probe(0,1);
        \\const nums=[NaN,Infinity,-0,-1.5,127,128,255,256,0x80000000,4294967551,2**63+65536,2**84];
        \\let result=[];
        \\for(const v of nums)result.push(probe(v,128),probe(v,v));
        \\result.join()
    , "word-flags.js");
    try std.testing.expectEqualStrings("3088,16,3088,16,3088,16,16366,15342,16244,15348,15318,15318,16374,15350,16216,15320,16192,15296,16374,15350,16208,15312,3088,16", result.bytes());
    try std.testing.expect(vm.stats.ssa.word_tests >= 12);
    try std.testing.expect(vm.stats.ssa_hits > 300);
}

test "SSA direct numeric intrinsics preserve live values, large words, NaNs and signed zero" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function mathFrame(s,x,y){
        \\  const a=s.a+1,b=s.b+2,c=s.c+3,d=s.d+4,e=s.e+5,f=s.f+6,g=s.g+7,h=s.h+8,j=s.j+9,k=s.k+10,l=s.l+11;
        \\  s.n++;
        \\  s.u=Math.imul(x,y);
        \\  s.v=Math.imul(x,0x80000001);
        \\  s.w=Math.clz32(y);
        \\  s.p=1/Math.min(x,y);
        \\  s.q=1/Math.max(x,y);
        \\  s.s=a+b+c+d+e+f+g+h+j+k+l+Math.abs(x);
        \\  return s.u
        \\}
        \\function callMath(s,x,y){return mathFrame(s,x,y)}
        \\const s={a:1,b:2,c:3,d:4,e:5,f:6,g:7,h:8,j:9,k:10,l:11,n:0,u:0,v:0,w:0,p:0,q:0,s:0},log=[];
        \\for(let i=0;i<400;i++)callMath(s,5,7);
        \\log.push(s.s,s.n);
        \\for(const [x,y] of [[-0,0],[0,-0],[NaN,-1],[2**63+65536,-2.2],[4294967299,2**63+65536],[Infinity,0x80000000]]) {
        \\  log.push(callMath(s,x,y),s.v,s.w,s.p===Infinity,s.p===-Infinity,s.q===Infinity,s.q===-Infinity,Number.isNaN(s.q));
        \\}
        \\const x={valueOf(){log.push("first",s.n);return 3}},y={valueOf(){log.push("second",s.n);throw "stop"}};
        \\try{callMath(s,x,y)}catch(e){log.push(e,s.n,s.u)}
        \\log.join()
    , "direct-numeric-intrinsics.js");
    try std.testing.expectEqualStrings("137,400,0,0,32,false,true,true,false,false,0,0,32,false,true,true,false,false,0,0,0,false,false,false,false,true,-131072,65536,0,false,false,false,false,false,196608,-2147483645,15,false,false,false,false,false,0,0,0,false,false,false,false,false,first,407,second,407,stop,407,0", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA projected math forwarding follows shared code with distinct closure cells" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\const log=[];
        \\function family(fn){
        \\  function apply(){return fn.apply(null,arguments)}
        \\  function spread(){return fn(...arguments)}
        \\  function project(o,x,y) {
        \\    o.count++;
        \\    o.product=apply(x,y);
        \\    o.calls++;
        \\    return o.product+spread(x,y)+apply(y,x);
        \\  }
        \\  return {project,replace(value){fn=value}};
        \\}
        \\function run(a,o,x,y){return a.project(o,x,y)}
        \\const o={count:0,calls:0,product:0},one=family(Math.imul),other=family(Math.max);
        \\let t=0;
        \\for(let i=0;i<400;i++)t+=run(one,o,i,3);
        \\log.push(t,o.count,o.calls,run(other,o,4,5),o.product);
        \\log.push(run(one,o,2**63+65536,3),run(one,o,NaN,1),run(one,o,-0,2));
        \\const x={valueOf(){log.push("x",o.count,o.calls);return 3}};
        \\const y={valueOf(){log.push("y",o.count,o.calls);throw "stop"}};
        \\try{run(one,o,x,y)}catch(e){log.push(e,o.count,o.calls)}
        \\one.replace(Math.min);
        \\log.push(run(one,o,6,7),o.count,o.calls);
        \\log.join()
    , "projected-math-forwarding.js");
    try std.testing.expectEqualStrings("718200,400,400,15,5,589824,0,0,x,405,404,y,405,404,stop,405,404,18,406,405", result.bytes());
    try std.testing.expect(vm.stats.math_forwards >= 1000);
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA projected math forwarding resumes before iterator and apply mutations" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\const log=[];
        \\const fn=Math.imul;
        \\function apply(){return fn.apply(null,arguments)}
        \\function spread(){return fn(...arguments)}
        \\function outer(s,a,b){s.n++;s.first=apply(a,b);s.m++;return spread(b,a)+s.first}
        \\function run(n,s,a,b){let r=0;for(let i=0;i<n;i++)r=outer(s,a,b);return r}
        \\let s={n:0,m:0,first:0};
        \\run(400,s,2,3);
        \\const nextProto=Object.getPrototypeOf([][Symbol.iterator]()),next=nextProto.next;
        \\nextProto.next=function(){log.push("next",s.n,s.m,s.first);let r=next.call(this);if(!r.done)++r.value;return r};
        \\try{log.push(run(1,s,2,3))}finally{nextProto.next=next}
        \\Object.defineProperty(fn,"apply",{configurable:true,get(){log.push("get",s.n,s.m);throw "own"}});
        \\try{run(1,s,3,4)}catch(e){log.push(e,s.n,s.m)}
        \\delete fn.apply;
        \\const original=Function.prototype.apply;
        \\Object.defineProperty(Function.prototype,"apply",{configurable:true,get(){log.push("proto",s.n,s.m);return function(){return -7}}});
        \\try{log.push(run(1,s,4,5),s.n,s.m)}finally{Object.defineProperty(Function.prototype,"apply",{value:original,writable:true,configurable:true})}
        \\log.join()
    , "projected-math-forwarding.js");
    try std.testing.expectEqualStrings("next,401,401,6,next,401,401,6,next,401,401,6,18,get,402,401,own,402,401,proto,403,401,13,403,402", result.bytes());
    try std.testing.expect(vm.stats.math_forwards >= 700);
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.inline_bailouts >= 3);
}

test "SSA cold receiver edges enter the correct phi and resume only at primitive reads" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function choose(s,p,q){
        \\  s.n=Math.max(0,s.n+1);
        \\  let a=3;if(p!=null)a=p.x;
        \\  return a+(q?.x??7)
        \\}
        \\function sum(s,p,q){return choose(s,p,q)+s.n}
        \\function run(s,p,q,n){let last;for(let i=0;i<n;i++)last=sum(s,p,q);return last}
        \\const s={n:0},p={x:42},q={x:11},log=[];
        \\sum(s,null,undefined);sum(s,p,q);
        \\log.push(run(s,p,q,420));
        \\for(const x of [null,undefined,p])for(const y of [q,null,undefined])log.push(run(s,x,y,1));
        \\Object.defineProperty(String.prototype,"x",{get(){log.push("read",s.n);return this.length},configurable:true});
        \\log.push(run(s,"abc",q,1),run(s,p,"hello",1),s.n);
        \\delete String.prototype.x;
        \\log.join()
    , "cold-receiver-edges.js");
    try std.testing.expectEqualStrings("475,437,434,435,440,437,438,482,479,480,read,432,read,433,446,480,433", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA register operands survive destructive arithmetic and a later nested bailout" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function compute(s,p,x,y) {
        \\  const a=x+1,b=x+2,c=x+3,d=x+4,e=x+5,f=x+6,g=x+7,h=x+8;
        \\  const i=y*2,j=y*3,k=y*4,l=y*5,m=y*6,n=y*7,r=y*8,t=y*9;
        \\  s.n=Math.max(0,s.n+1);
        \\  const bits=((r^h)>>>0)+(t>>>e)+(m&b)+(f|n);
        \\  return (t<a?2:7)+bits+p.v+(l-g)+(d/k)+(c-j)+(i-a)
        \\}
        \\function run(s,p,x,y,N){let v;for(let i=0;i<N;i++)v=compute(s,p,x,y);return v}
        \\const s={n:0},p={v:13},log=[];
        \\log.push(run(s,p,12,3,400));
        \\log.push(run(s,p,-14,-9,1),run(s,p,0,1,1));
        \\log.push(run(s,p,-0,0,1),run(s,p,30,-0,1));
        \\log.push(run(s,p,NaN,3,1),run(s,p,5,Infinity,1));
        \\Object.defineProperty(p,"v",{get(){log.push("get",s.n);return 50}});
        \\log.push(run(s,p,27,4,1),s.n);
        \\log.join()
    , "register-operands-survive.js");
    try std.testing.expectEqualStrings("53.333333333333336,494.27777777777777,29,Infinity,-Infinity,NaN,NaN,get,407,166.9375,407", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA numeric default selections preserve zeros, NaNs and later reference inputs" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function Pair(x,y){this.x=x?x:0;this.y=y?y:10}
        \\function make(s,x,y){s.n++;const q=new Pair(x,y);s.last=q;return q}
        \\function run(s,x,y,n){let q;for(let i=0;i<n;i++)q=make(s,x,y);return q}
        \\const s={n:0,last:null},log=[];
        \\run(s,1,2,400);
        \\for(const v of [-0,0,NaN,-1,2,5e-324,Infinity,-Infinity]){
        \\  let q=run(s,v,v,1);log.push(q.x,1/q.x,q.y,s.last===q)
        \\}
        \\const box={valueOf(){log.push("coerced");return 6}};
        \\const q=run(s,box,"abc",1);
        \\log.push(q.x===box,q.y,s.last===q,s.n);
        \\log.join()
    , "numeric-default-selections.js");
    try std.testing.expectEqualStrings("0,Infinity,10,true,0,Infinity,10,true,0,Infinity,10,true,-1,-1,-1,true,2,0.5,2,true,5e-324,Infinity,5e-324,true,Infinity,0,Infinity,true,-Infinity,0,-Infinity,true,true,abc,true,409", result.bytes());
    try std.testing.expect(vm.stats.ssa_constructors > 300);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA numeric truth branches retain unordered and signed zero semantics after inlining" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function score(s,x){
        \\  const y=x*2;
        \\  s.n=Math.max(0,s.n+1);s.f=!y;
        \\  if(y)return 17;
        \\  return 3
        \\}
        \\function run(s,x,n){let r;for(let i=0;i<n;i++)r=score(s,x);return r}
        \\const s={n:0,f:false},log=[];
        \\score(s,0);run(s,1,400);
        \\for(const v of [0,-0,NaN,-1,1,1e-300,Infinity,-Infinity])log.push(run(s,v,1),s.f);
        \\log.push(run(s,{valueOf(){log.push("coerce",s.n);return -0}},1),s.f,s.n);
        \\log.join()
    , "numeric-truth-branches.js");
    try std.testing.expectEqualStrings("3,true,3,true,3,true,17,false,17,false,17,false,17,false,17,false,coerce,409,3,true,410", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA masked exits resume at the original conversion after an earlier committed store" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function masked(s,x){s.n=Math.max(0,s.n+1);if(x&0x80001000)return 7;return 4}
        \\function opt(s,x){return masked(s,x)+1}
        \\function run(s,x,n){let r;for(let i=0;i<n;i++)r=opt(s,x);return r}
        \\const s={n:0},log=[];
        \\masked(s,4096);log.push(run(s,3,400));
        \\for(const x of [4096,-0,-1,NaN,Infinity,-Infinity,2**63+4096,-(2**63),2**82+2**30,2**84])log.push(run(s,x,1));
        \\const v={valueOf(){log.push("value",s.n);return 4096}};
        \\log.push(run(s,v,1),run(s,"4096",1),run(s,null,1));
        \\try{run(s,Symbol("m"),1)}catch(e){log.push(e.name,s.n)}
        \\try{run(s,3n,1)}catch(e){log.push(e.name,s.n)}
        \\log.join()
    , "masked-exits-resume.js");
    try std.testing.expectEqualStrings("5,8,5,8,5,5,5,8,5,5,5,value,412,8,8,5,TypeError,415,TypeError,416", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.word_tests > 0);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA bitwise input guards preserve both conversion effects and stores" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function bits(s,x,y){s.count=Math.max(0,s.count+1);s.out=x>>>y;return s.out}
        \\function mask(s,x,y){s.count=Math.max(0,s.count+1);return (x&y)!==0}
        \\function run(s,x,y,n){let v;for(let i=0;i<n;i++)v=bits(s,x,y);return v}
        \\function test(s,x,y,n){let v;for(let i=0;i<n;i++)v=mask(s,x,y);return v}
        \\const s={count:0,out:0},log=[];
        \\log.push(run(s,-3,4,300),test(s,5,4,300),run(s,2**63+4096,2,1),run(s,NaN,-1,1));
        \\const a={valueOf(){log.push("x",s.count,s.out);return -9}};
        \\const b={valueOf(){log.push("y",s.count,s.out);return 2}};
        \\log.push(run(s,a,b,1),test(s,-8,b,1),run(s,-7,b,1),test(s,a,16,1));
        \\try{run(s,9,Symbol(),1)}catch(e){log.push(e.name)}
        \\try{test(s,7n,3,1)}catch(e){log.push(e.name)}
        \\log.push(s.out,s.count);
        \\log.join()
    , "bitwise-input-guards.js");
    try std.testing.expectEqualStrings("268435455,true,1024,0,x,603,0,y,603,0,y,604,1073741821,y,605,1073741821,x,606,1073741822,1073741821,false,1073741822,true,TypeError,TypeError,1073741822,608", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 500);
    try std.testing.expect(vm.stats.inline_bailouts >= 4);
    try std.testing.expect(vm.stats.ssa.word_tests > 0);
    try std.testing.expect(vm.call_depth == 0);
}

test "SSA string joins resume at the template conversion and retain earlier string results" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\const log=[], t={n:0};
        \\function part(x,k){t.n++;return `(${x})`+k}
        \\function label(x,k){return "["+part(x,k)+"]"}
        \\const x={[Symbol.toPrimitive](hint){log.push(hint,t.n);return "changed"}};
        \\const stop={[Symbol.toPrimitive](hint){log.push(hint,t.n);throw "stop"}};
        \\const cases=["ok",x,"",stop,Symbol("s"),17,"after"],tag=[-5,7,x,9,10,-0,0.5];
        \\for(let i=0;i<606;i++){
        \\  const p=i<600?0:i-599;
        \\  try{const v=label(cases[p],tag[p]);if(i>=599)log.push(v)}
        \\  catch(e){log.push(e==="stop"?e:e.name)}
        \\}
        \\log.push(t.n);
        \\log.join()
    , "string-joins-resume.js");
    try std.testing.expectEqualStrings("[(ok)-5],string,601,[(changed)7],default,602,[()changed],string,603,stop,TypeError,[(17)0],[(after)0.5],606", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 400);
    try std.testing.expect(vm.stats.string_adds > 1500);
    try std.testing.expect(vm.stats.integer_joins > 400);
    try std.testing.expect(vm.stats.ssa.guards_removed > 0);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
}

test "SSA string guards precede both observable conversions on a polymorphic addition" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\const log=[],o={ticks:0};
        \\function join(a,b,o){o.ticks++;const r=a+b;return "#"+r}
        \\function hot(a,b,o){return join(a,b,o)+"!"}
        \\const x=new String("x"),y=new String("y");
        \\x.valueOf=function(){log.push("left",o.ticks);return 3};
        \\y.valueOf=function(){log.push("right",o.ticks);return 4};
        \\const fail={[Symbol.toPrimitive](hint){log.push(hint,o.ticks);throw 55}};
        \\const a=["a",x,fail,"b",2n],b=["z",y,y,fail,3n];
        \\for(let i=0;i<604;i++){
        \\  const k=i<600?0:i-599;
        \\  try{const r=hot(a[k],b[k],o);if(i>=599)log.push(r)}catch(e){log.push(e)}
        \\}
        \\log.push(o.ticks);
        \\log.join()
    , "string-guards-precede.js");
    try std.testing.expectEqualStrings("#az!,left,601,right,601,#7!,default,602,55,default,603,55,#5!,604", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 400);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
    try std.testing.expect(vm.stats.string_adds > 1200);
}

test "SSA nonzero numeric equality keeps strict tags separate and resumes loose coercions" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function eq(x){return x===3.25}
        \\function rev(x){return 3.25!==x}
        \\function loose(x,o){o.n++;if(x==3.25)return 1;return 0}
        \\function probe(x,o){
        \\  let n=0;
        \\  if(eq(x))n+=1;
        \\  if(rev(x))n+=2;
        \\  if(0===x)n+=4;
        \\  if(x===5e-324)n+=8;
        \\  return n+16*loose(x,o);
        \\}
        \\const log=[],o={n:0};
        \\const changed={valueOf(){log.push("v",o.n);return 3.25}};
        \\const a=[3.25,0,-0,NaN,5e-324,Infinity,-Infinity,3.2500000000000004,"3.25",changed,false,null];
        \\for(let i=0;i<512;i++){
        \\  const n=probe(a[i<500?i&1:i-500],o);
        \\  if(i>=500)log.push(n);
        \\}
        \\log.push(o.n);
        \\log.join()
    , "nonzero-numeric-equality.js");
    try std.testing.expectEqualStrings("17,6,6,2,10,2,2,2,18,v,510,18,2,2,512", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 400);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA projected integer string reads restore the actual joined text on a method miss" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\const log=[], o={n:0,prefix:"ab"};
        \\function last(i,s){const t=s+i;return t.charCodeAt(t.length-1)}
        \\function take(i,s){s.n++;return last(i,s.prefix)}
        \\function run(s,k,count){let v;while(count-->0)v=take(k,s);return v}
        \\log.push(run(o,37,500),o.n);
        \\const value={[Symbol.toPrimitive](hint){log.push(hint,o.n);return "Q"}};
        \\log.push(run(o,value,1),o.n);
        \\const old=Object.getOwnPropertyDescriptor(String.prototype,"charCodeAt");
        \\Object.defineProperty(String.prototype,"charCodeAt",{configurable:true,get(){
        \\  log.push("get",String(this),o.n);
        \\  return function(at){log.push("call",String(this),at);return 77};
        \\}});
        \\try{log.push(run(o,-42,1),o.n)}finally{Object.defineProperty(String.prototype,"charCodeAt",old)}
        \\log.push(run(o,8,1),o.n);
        \\log.join()
    , "projected-integer-string.js");
    try std.testing.expectEqualStrings("55,500,default,501,81,501,get,ab-42,502,call,ab-42,4,77,502,56,503", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.integer_projections > 300);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
    try std.testing.expect(vm.stats.reconstructed_frames >= 2);
}

test "SSA single bit predicates compare bounded exponents and keep numeric outliers in the region" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function flags(s,x){s.calls=Math.max(0,s.calls+1);return (x&4)!==0}
        \\function neg(s,x){s.n=Math.max(0,s.n+1);if((x&128)===0)return 9;return 2}
        \\function batch(s,x,n){let a,b;for(let i=0;i<n;i++){a=flags(s,x);b=neg(s,x)}return +a+b}
        \\let s={calls:0,n:0},log=[];
        \\log.push(batch(s,5,400));
        \\for(let x of [0,1,3.99999,4,4.99,7.99,8,12,127,128,255,256,-0,-1,-128,-132,2**35+132,2**63+4096,Infinity,NaN]){
        \\  log.push(batch(s,x,1))
        \\}
        \\let y={valueOf(){log.push(s.calls,s.n);return 132}};
        \\log.push(batch(s,y,1),s.calls,s.n);
        \\try{batch(s,Symbol(),1)}catch(e){log.push(e.name,s.calls,s.n)}
        \\log.join()
    , "single-bit-predicates.js");
    try std.testing.expectEqualStrings("10,9,9,9,10,10,10,9,10,10,2,3,9,9,3,2,10,3,9,9,9,421,420,421,421,3,421,421,TypeError,422,421", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 700);
    try std.testing.expect(vm.stats.ssa.word_tests >= 2);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA string range and trimming calls stop before coercion and replaced methods" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function part(s,x,y,state){
        \\  const a=s.trimStart().trimEnd();
        \\  state.n=Math.max(0,state.n+1);
        \\  const b=a.slice(x,y);
        \\  return b.trim()+":"+a.substring(y,1)+":"+a.substr(1,2)
        \\}
        \\function run(s,x,y,state,n){let r;for(let i=0;i<n;i++)r=part(s,x,y,state);return r}
        \\const s=" \nA🐋BCD\t ",state={n:0},log=[];
        \\log.push(run(s,1,4,state,350),run(s,-3,undefined,state,1));
        \\const k={valueOf(){log.push("coerce",state.n);return 3}};
        \\log.push(run(s,k,5,state,1));
        \\try{run(s,Symbol(),5,state,1)}catch(e){log.push(e.name,state.n)}
        \\const old=String.prototype.slice;
        \\String.prototype.slice=function(x,y){log.push(this.length,x,y,state.n);return " replaced "};
        \\log.push(run(s,1,3,state,1));
        \\String.prototype.slice=old;
        \\log.join()
    , "inline-string-range.js");
    const utf8 = try @import("text.zig").utf8(vm.scratch.allocator(), result.bytes());
    try std.testing.expectEqualStrings("🐋B:🐋B:🐋,BCD:A:🐋,coerce,352,BC:🐋BC:🐋,TypeError,353,6,1,3,354,replaced:🐋:🐋", utf8);
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.inline_bailouts >= 3);
}

test "SSA joins keep the numeric guard when one incoming edge bypasses the conversion" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function merge(m,x,y,s) {
        \\  s.n=Math.max(0,s.n);
        \\  let z;
        \\  if(m===1){s.n=Math.max(x,1);z=x}
        \\  else if(m===2){s.n=Math.max(y,2);z=y}
        \\  else z=x;
        \\  return z*3;
        \\}
        \\function run(m,x,y,s,n){let r;for(let i=0;i<n;i++)r=merge(m,x,y,s);return r}
        \\const s={n:0},log=[];
        \\for(let j=0;j<3;j++)run(j,2,5,s,2);
        \\log.push(run(1,2,5,s,400),run(2,2,5,s,1),s.n);
        \\const bad={valueOf(){log.push("convert",s.n);return 4}};
        \\log.push(run(0,bad,5,s,1),s.n);
        \\log.join()
    , "joins-keep-the.js");
    try std.testing.expectEqualStrings("6,15,5,convert,5,12,5", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.inline_bailouts == 1);
}

test "SSA register and stack copies preserve tagged cycles through a late getter exit" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function shift(s,steps){
        \\  let a=s.a,b=s.b,c=s.c,d=s.d,e=s.e,f=s.f,g=s.g,h=s.h,i=s.i,j=s.j,k=s.k,l=s.l,m=s.m;
        \\  for(let j0=0;j0<steps;j0++){
        \\    let tmp=a;
        \\    a=b;b=c;c=d;d=e;e=f;f=g;g=h;h=i;i=j;j=k;k=l;l=m;m=tmp;
        \\  }
        \\  s.writes++;
        \\  s.box.check;
        \\  s.a=a;s.b=b;s.c=c;s.d=d;s.e=e;s.f=f;s.g=g;s.h=h;s.i=i;s.j=j;s.k=k;s.l=l;s.m=m;
        \\  return a;
        \\}
        \\function run(s,n,count){let x;for(let i=0;i<count;i++)x=shift(s,n);return x}
        \\const obj={},s={a:-0,b:obj,c:NaN,d:Infinity,e:"s",f:true,g:false,h:null,i:undefined,j:-42,k:1.5,l:22,m:23,writes:0,box:{check:0}},log=[];
        \\function check(){log.push(s.a,s.b,s.c,s.d,s.e,s.f,s.g,s.h,s.i,s.j,s.k,s.l,s.m,Object.is(s.a,-0),s.b===obj,s.writes)}
        \\run(s,3,403);
        \\check();
        \\Object.defineProperty(s.box,"check",{get(){log.push("get",s.writes)}});
        \\log.push(run(s,11,1));check();
        \\log.join()
    , "register-and-stack.js");
    try std.testing.expectEqualStrings("0,[object Object],NaN,Infinity,s,true,false,,,-42,1.5,22,23,true,true,403,get,404,22,22,23,0,[object Object],NaN,Infinity,s,true,false,,,-42,1.5,false,false,404", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA joins preserve repeated values across a parallel swap and a late getter exit" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function choose(s,flag) {
        \\  const x=s.x,y=s.y;
        \\  let a,b,c;
        \\  if(flag){a=x;b=y;c=x}
        \\  else{a=y;b=x;c=y}
        \\  s.count=Math.max(0,s.count+1);
        \\  const z=s.box.value;
        \\  s.a=a;s.b=b;s.c=c;
        \\  return z;
        \\}
        \\function run(s,flag,n){let x;for(let i=0;i<n;i++)x=choose(s,flag);return x}
        \\const s={x:{},y:-0,count:0,a:null,b:null,c:null,box:{value:42}},log=[];
        \\function test(flag,n){log.push(run(s,flag,n),s.count,s.a===s.c,s.b===s.x,Object.is(s.c,-0))}
        \\test(true,1);test(false,1);test(true,400);test(false,1);
        \\Object.defineProperty(s.box,"value",{get(){log.push("get",s.count);return -1}});
        \\test(false,1);
        \\log.join()
    , "joins-preserve-repeated.js");
    try std.testing.expectEqualStrings("42,1,true,false,false,42,2,true,true,true,42,402,true,false,false,42,403,true,true,true,get,404,-1,404,true,true,true", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.inline_bailouts == 1);
}

test "SSA Math call guards the live numeric target and the forwarded call function" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[],s={count:0};
        \\function compute(f,a,b,s){
        \\    s.count++;
        \\    const v=f.call(null,a,b);
        \\    s.count++;
        \\    return v+2;
        \\}
        \\function run(f,a,b,s){return compute(f,a,b,s)}
        \\for(let i=0;i<420;i++)run(Math.imul,i,3,s);
        \\log.push(run(Math.max,6,4,s),s.count);
        \\let arg={valueOf(){log.push("convert",s.count);return 5}};
        \\log.push(run(Math.imul,arg,2,s),s.count);
        \\Math.imul.call=function(t,a,b){
        \\    log.push(t===null,this===Math.imul,a,b,s.count);
        \\    return a-b;
        \\};
        \\log.push(run(Math.imul,11,5,s),s.count);
        \\log.join()
    , "math-call-guards.js");
    try std.testing.expectEqualStrings("8,842,convert,843,12,844,true,true,11,5,845,8,846", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.math_invocations > 300);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA bound numeric guards keep the wrapper and private prefix through recovery" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[],s={n:0,b:0,c:0};
        \\function pair(f,g,h,x,s){
        \\    s.n++;
        \\    let a=f(x), b=g(), c=h(-x);
        \\    s.b=b;s.c=c;return a;
        \\}
        \\function run(f,g,h,x,s){return pair(f,g,h,x,s)}
        \\const mul=Math.imul.bind(null,3), neg=Math.min.bind(null,-0,+0), abs=Math.abs.bind(null);
        \\for(let i=0;i<420;i++)run(mul,neg,abs,i,s);
        \\log.push(run(mul,neg,abs,4,s),Object.is(s.b,-0),s.c);
        \\const b=Math.imul.bind(null,-4);
        \\log.push(run(b,neg,abs,7,s),s.n);
        \\const first={valueOf(){log.push("first",s.n);return 7}};
        \\const second={valueOf(){log.push("second",s.n);return 3}};
        \\log.push(run(Math.imul.bind(null,first),neg,abs,second,s));
        \\const fail={valueOf(){log.push("throw",s.n);throw 19}};
        \\try{run(Math.imul.bind(null,fail),neg,abs,second,s)}catch(e){log.push(e)}
        \\log.join()
    , "bound-numeric-guards.js");
    try std.testing.expectEqualStrings("12,true,4,-28,422,first,423,second,423,second,423,21,throw,424,19", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.math_invocations > 1000);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA pure expressions reuse dominating nested results and keep each observable conversion" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let s={ticks:0,prior:0},log=[];
        \\function scale(x,y){return Math.sqrt(x*x)+Math.sin(y)+(x+y)}
        \\function outer(x,y,k,s){
        \\    const value=scale(x,y);
        \\    s.ticks++;
        \\    s.prior=value;
        \\    const again=scale(x,y);
        \\    return (again-value)+(k+1);
        \\}
        \\function run(x,y,k,s){return outer(x,y,k,s)}
        \\for(let i=0;i<460;i++)run(i,0,1,s);
        \\log.push(run(9,0,8,s),s.ticks,s.prior);
        \\let key={valueOf(){log.push("input",s.ticks,s.prior);return 42}};
        \\log.push(run(-5,0,key,s));
        \\let v={valueOf(){log.push(s.ticks);return 6}};
        \\log.push(run(v,0,1,s),s.ticks,s.prior);
        \\log.join()
    , "pure-expressions-reuse.js");
    try std.testing.expectEqualStrings("9,461,18,input,462,0,43,462,462,462,463,463,463,2,463,12", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 350);
    try std.testing.expect(vm.stats.ssa.expressions_removed >= 6);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
}

test "SSA expression reuse cannot cross disjoint predecessors or loop iterations" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let s={calls:0,a:0,b:0},log=[];
        \\function loop(x,n,s){
        \\    let total=0;
        \\    for(let i=0;i<n;i++){
        \\        if(i&1)s.a=(x+i)/(x-i);
        \\        else s.b=(x+i)/(x-i);
        \\        ++s.calls;
        \\        total+=(x+i)/(x-i);
        \\    }
        \\    return total;
        \\}
        \\function run(x,n,s){return loop(x,n,s)}
        \\for(let i=0;i<410;i++)run(4,3,s);
        \\log.push(run(3,3,s),s.calls,s.a,s.b,run(-0,2,s),run(1,2,s),s.calls);
        \\let key={valueOf(){log.push("k",s.calls);return 4}};
        \\log.push(run(key,1,s),s.calls);
        \\log.join()
    , "expression-reuse-cannot.js");
    try std.testing.expectEqualStrings("8,1233,2,5,NaN,Infinity,1237,k,1237,k,1237,k,1238,k,1238,1,1238", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA reused conditions select both proven directions without crossing a two-arm join" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[],s={a:0,b:0,v:0};
        \\function bump(x,y,s){
        \\    if(x<y){
        \\        ++s.a;
        \\        if(x<y)s.v+=2;
        \\        else s.v+=17;
        \\    }else{
        \\        ++s.b;
        \\        if(x<y)s.v+=19;
        \\        else s.v+=3;
        \\    }
        \\    if(x<y)s.v+=5;
        \\    else s.v+=7;
        \\    return s.v;
        \\}
        \\function run(x,y,s){s.a=Math.abs(s.a);return bump(x,y,s)}
        \\for(let i=0;i<430;i++)run(i&1,1,s);
        \\log.push(run(0,1,s),run(NaN,1,s),run(-0,0,s),s.a,s.b);
        \\let count=0,key={valueOf(){
        \\    log.push("key",s.v);
        \\    if(++count===3)throw s.v;
        \\    return count&1;
        \\}};
        \\try{run(key,1,s)}catch(e){log.push(e,s.a,s.b,s.v)}
        \\log.join()
    , "reused-conditions-select.js");
    try std.testing.expectEqualStrings("3662,3672,3682,216,217,key,3682,key,3682,key,3701,3701,216,218,3701", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.branches_threaded >= 2);
    try std.testing.expect(vm.stats.ssa.expressions_removed >= 2);
}

test "SSA repeated predicates across calls preserve the first branch exit and prior stores" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let s={n:0,v:0},log=[];
        \\function first(x,y,a){return x===y?a.left:a.right}
        \\function second(x,y,a){return x===y?a.right:a.left}
        \\function read(x,y,a,s){
        \\    s.n++;
        \\    const v=first(x,y,a);
        \\    s.v=v;
        \\    return v+second(x,y,a);
        \\}
        \\function run(x,y,a,s){s.n=Math.abs(s.n);return read(x,y,a,s)}
        \\const p={left:3,right:4};
        \\for(let i=0;i<447;i++){
        \\    if(i===446)Object.defineProperty(p,"right",{get(){log.push("getter",s.n,s.v);throw s.n}});
        \\    try{
        \\        let result=run(i,i===445?0:i,p,s);
        \\        if(i>=445)log.push(result,s.n,s.v);
        \\    }catch(e){log.push(e,s.v)}
        \\}
        \\log.join()
    , "repeated-predicates-across.js");
    try std.testing.expectEqualStrings("7,446,4,getter,447,3,447,3", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.branches_threaded > 0);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA wide mask paths preserve flags and resume only for tagged conversions" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function bit(s){s.visits=Math.max(0,s.visits+1);return (s.x&4)!==0}
        \\function both(s){let b=bit(s);if((s.y&8)===0)return b?1:2;return b?3:4}
        \\function repeat(s,n){let t=0;for(let i=0;i<n;i++)t+=both(s);return t}
        \\let s={visits:0,x:5.1,y:2.1},events=[repeat(s,400)];
        \\for(let n of [3.9,4,7.99,8,12,-12,-8,-1,NaN,Infinity,2**44+8,2**63+2048]){
        \\  s.x=n;s.y=n;events.push(repeat(s,1))
        \\}
        \\let v={valueOf(){events.push(s.visits);return 12}};
        \\s.x=v;s.y=v;events.push(repeat(s,1),s.visits);
        \\try{s.y=Symbol();repeat(s,1)}catch(e){events.push(e.name,s.visits)}
        \\events.join()
    , "wide-mask-paths.js");
    try std.testing.expectEqualStrings("400,2,1,1,4,3,1,4,3,2,2,4,2,413,413,3,413,414,TypeError,414", result.bytes());
    try std.testing.expect(vm.stats.ssa.word_tests >= 2);
    try std.testing.expect(vm.stats.ssa_hits > 370);
    try std.testing.expect(vm.stats.inline_bailouts == 2);
}

test "SSA dominating null tests survive nested stores and recover on a changed getter" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function examine(s,x){s.n=Math.max(0,s.n+1);if(x==null)return -1;return x.value}
        \\function dispatch(s,x){if(x==null)return examine(s,x)-1;return examine(s,x)+2}
        \\function batch(s,x,n){let t=0;for(let i=0;i<n;i++)t+=dispatch(s,x);return t}
        \\let s={n:0},x={value:3},events=[];
        \\events.push(batch(s,x,420),batch(s,null,2),batch(s,undefined,3),s.n);
        \\Object.defineProperty(x,"value",{get(){events.push(s.n);return -1}});
        \\events.push(batch(s,x,3),s.n);
        \\events.join()
    , "dominating-null-tests.js");
    try std.testing.expectEqualStrings("2100,-4,-6,425,426,427,428,3,428", result.bytes());
    try std.testing.expect(vm.stats.ssa.expressions_removed >= 2);
    try std.testing.expect(vm.stats.ssa.branches_threaded >= 2);
    try std.testing.expect(vm.stats.ssa_hits > 350);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA mask fallthrough keeps exact identity through large values and late coercion" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function skip(o){return (o.state&4)!==0 || o.state===2}
        \\function step(o,s){
        \\    s.n=Math.max(0,s.n+1);
        \\    if(skip(o))return 5;
        \\    if(o.state===3)return 7;
        \\    return 9;
        \\}
        \\function run(o,s){return step(o,s)}
        \\const o={state:2},s={n:0},log=[];
        \\for(let i=0;i<500;i++){
        \\    o.state=i&7;
        \\    run(o,s);
        \\}
        \\for(const x of [2,4,3,2.0000000000000004,-8,-4,8,12,16,0,-0,NaN,Infinity,2**32+2]){
        \\    o.state=x;
        \\    log.push(run(o,s));
        \\}
        \\o.state={valueOf(){log.push("coerce",s.n);return 4}};
        \\log.push(run(o,s),s.n);
        \\log.join()
    , "mask-fallthrough-keeps.js");
    try std.testing.expectEqualStrings("5,5,7,9,9,5,9,5,9,9,9,9,9,9,coerce,515,5,515", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 400);
    try std.testing.expect(vm.stats.ssa.word_tests > 0);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA RegExp calls after an inlined scan can finish before scratch cleanup" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function consume(o,n) { for(let i=0;i<n;i++)o.total++; return o.s }
        \\function match(o,n,a,b) {
        \\    const v=consume(o,n);
        \\    a.test(v);
        \\    return b.test(v);
        \\}
        \\function run(o,n,a,b){return match(o,n,a,b)}
        \\const o={s:"abab",total:0},log=[],a=/^(?:a|ab|b)+$/,b=/^(ab)+$/;
        \\let x;
        \\for(let k=0;k<460;k++)x=run(o,2,a,b);
        \\log.push(x,o.total);
        \\b.exec=function(name){log.push(name,o.total);return null};
        \\log.push(run(o,3,a,b),o.total);
        \\log.join()
    , "regex-tests-after.js");
    try std.testing.expectEqualStrings("true,920,abab,923,false,923", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 400);
    try std.testing.expect(vm.stats.ssa_disabled == 0);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA RegExp calls after an inner scan still need a safepoint on outer loop repeats" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    _ = try vm.eval(
        \\function add(o,n) { for(let i=0;i<n;i++)o.total++; return o.s }
        \\function repeat(o,n,a) {
        \\    let hits=0;
        \\    for(let i=0;i<n;i++){
        \\        const text=add(o,2);
        \\        if(a.test(text))hits++;
        \\    }
        \\    return hits;
        \\}
        \\function run(o,n,a){return repeat(o,n,a)}
        \\const o={s:"abab",total:0},log=[],a=/^(ab)+$/;
        \\let x;
        \\for(let k=0;k<460;k++)x=run(o,3,a);
    , "regexp-outer-loop.js");
    // This check must precede the independent override of exec.
    try std.testing.expect(vm.stats.inline_bailouts > 0);
    try std.testing.expect(vm.stats.reconstructed_frames > 0);
    const result = try vm.eval(
        \\log.push(x,o.total);
        \\a.exec=function(name){log.push(name,o.total);return null};
        \\log.push(run(o,2,a),o.total);
        \\log.join()
    , "regexp-outer-late.js");
    try std.testing.expectEqualStrings("3,2760,abab,2762,abab,2764,0,2764", result.bytes());
}

test "SSA partial decision trees inline trained builtin branches and preserve changed method dispatch" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[];
        \\const value=/ab/;
        \\function score(s){
        \\    if(s==null)return 0;
        \\    if(value.test(s))return 1;
        \\    return -1;
        \\}
        \\function run(s){return score(s)}
        \\let q=0;
        \\for(let i=0;i<700;i++)q+=run(i%5?"aba":"x");
        \\log.push(q,run(null),run("ba"));
        \\value.exec=function(x){log.push("exec",x);throw "stop"};
        \\try{run("abc")}catch(e){log.push(e)}
        \\delete value.exec;
        \\value.test=function(x){log.push("test",x);return 1};
        \\log.push(run("b"));
        \\log.join("|")
    , "partial-decision-trees.js");
    try std.testing.expectEqualStrings("420|0|-1|exec|abc|stop|test|b|1", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 570);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA excludes null after arithmetic and preserves unordered comparisons" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function project(x){
        \\  const n=x-0;
        \\  return n===false ? 8 : n==null ? 9 : n===n ? n : 7;
        \\}
        \\function sum(n,x){
        \\  let total=0;
        \\  for(let i=0;i<n;++i) total+=project(x);
        \\  return total;
        \\}
        \\function call(x, n){return sum(n,x)}
        \\for(let i=0;i<700;++i) call(i,4);
        \\let seen=0;
        \\[call(-0,1),call(NaN,1),call(null,1),call(undefined,1),call(true,1),
        \\ call({valueOf(){++seen;return 4}},1),seen].join()
    , "compare.js");
    try std.testing.expectEqualStrings("0,7,0,7,1,4,1", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits >= 100);
    try std.testing.expect(vm.stats.ssa.expressions_removed >= 2);
    try std.testing.expect(vm.stats.ssa.branches_threaded >= 1);
}
