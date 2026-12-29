//! Guarded arrays, indexed access, collections and views.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const recovery = @import("jit_resume.zig");
const V = bc.Value;

test "SSA element forwarding kills aliased values while keeping bounds and respects setters" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const init = try vm.eval(
        \\function write(a,b,i){
        \\  const x=a[i];
        \\  b[i]=11;
        \\  const y=a[i];
        \\  a[i]=x+1;
        \\  return x*100+y*10+a[i];
        \\}
        \\function run(a,b,i){return write(a,b,i)}
        \\let a=[0,0],b=[1,1],r,seen=[];
        \\for(let j=0;j<400;j++){a[1]=2;r=run(a,b,1)}
        \\[r,run(a,a,1),a[1]].join()
    , "alias.js");
    try std.testing.expectEqualStrings("223,414,4", init.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 100);
    try std.testing.expect(vm.stats.ssa.bounds_removed >= 2);
    const base = vm.stats.inline_bailouts;
    const update = try vm.eval(
        \\Object.defineProperty(b,1,{set(v){seen.push(v);a[1]=7}});
        \\const x=run(a,b,1);
        \\Object.freeze(b);
        \\const y=run(a,Object.freeze([0,4]),1);
        \\[x,y,a[1],seen].join()
    , "change.js");
    try std.testing.expectEqualStrings("475,556,6,11", update.bytes());
    try std.testing.expect(vm.stats.inline_bailouts >= base + 2);
}

test "SSA insertion restores live values and leaves observable holes to baseline" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function put(o,a,i,v){
        \\  let x=o.x+2;
        \\  o.n++;
        \\  a[i]=v;
        \\  return x+a[i]+o.n;
        \\}
        \\function nested(o,a,i,v){return put(o,a,i,v)+o.x}
        \\const state={x:4,n:0};
        \\let a,res,trace="";
        \\for(let j=0;j<400;j++){a=new Array(4);res=nested(state,a,2,j)}
        \\[res,state.n,a.length,0 in a,1 in a,a[2],3 in a].join()
    , "insert.js");
    try std.testing.expectEqualStrings("809,400,4,false,false,399,false", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 100);
    try std.testing.expect(vm.stats.indexed_insertions > 100);
    const before = vm.stats.inline_bailouts;
    const filled = try vm.eval(
        \\delete a[2];
        \\[nested(state,a,2,5),a[2],state.n].join()
    , "fill.js");
    try std.testing.expectEqualStrings("416,5,401", filled.bytes());
    try std.testing.expectEqual(before, vm.stats.inline_bailouts);
    const fallback = try vm.eval(
        \\const b=new Array(4);
        \\const p=Object.create(Array.prototype);
        \\Object.defineProperty(p,2,{get(){trace+="g";return 7},set(v){trace+="s"+v}});
        \\Object.setPrototypeOf(b,p);
        \\const x=nested(state,b,2,9);
        \\const y=nested(state,Object.preventExtensions(new Array(4)),2,10);
        \\const c=new Array(4);const z=nested(state,c,-1,3);
        \\[x,y,z,state.n,trace,b.hasOwnProperty(2),c.length,c[-1]].join()
    , "observable.js");
    try std.testing.expectEqualStrings("419,NaN,417,404,s9g,false,4,3", fallback.bytes());
    try std.testing.expect(vm.stats.inline_bailouts >= before + 2);
}

test "SSA array calls kill length and bounds proofs on aliases and restore zero payloads" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function change(a,b,x){
        \\  const n=a.length, before=a[1];
        \\  const removed=b.pop();
        \\  const after=a[1], size=a.length;
        \\  const pushed=b.push(x);
        \\  return before+removed+after+a[1]+size+n+pushed;
        \\}
        \\function run(a,b,x){return change(a,b,x)}
        \\const a=[1,2], b=[3,4];
        \\let last;
        \\for(let i=0;i<400;i++)last=run(a,b,0);
        \\[last,b].join()
    , "array-calls.js");
    try std.testing.expectEqualStrings("12,3,0", warm.bytes());
    try std.testing.expect(vm.stats.ssa_array_calls > 500);
    const before = vm.stats.inline_bailouts;
    const alias = try vm.eval(
        \\[run(a,a,9),a].join()
    , "alias.js");
    try std.testing.expectEqualStrings("NaN,1,9", alias.bytes());
    try std.testing.expectEqual(before + 1, vm.stats.inline_bailouts);
    const guards = try vm.eval(
        \\const trace=[];
        \\const c=[1,2];
        \\Object.defineProperty(c,1,{configurable:true,get(){trace.push("read");return 3}});
        \\const fromGetter=run(a,c,4);
        \\const d=[2,3];
        \\d.push=function(x){trace.push(x);return 8};
        \\const shadowed=run(a,d,7);
        \\try{run(a,Object.freeze([1,2]),4)}catch(e){trace.push(e.name)}
        \\[fromGetter,shadowed,c,d,trace].join()
    , "observable.js");
    try std.testing.expectEqualStrings("36,42,1,4,2,read,7,TypeError", guards.bytes());
}

test "SSA push preserves young references across collection and exits before an indexed setter" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{ .gc_interval = 11 });
    defer vm.deinit();
    const warm = try vm.eval(
        \\function add(o,x){const size=o.a.push(x);return size+o.a.length}
        \\function outer(o,x){return add(o,x)}
        \\let o={a:[]}, last;
        \\for(let i=0;i<500;i++)last=outer(o,{i});
        \\last
    , "push.js");
    try std.testing.expectEqual(@as(f64, 1000), warm.asNum());
    try std.testing.expect(vm.stats.ssa_array_calls > 100);
    try vm.collect();
    const check = try vm.eval(
        \\let ok=true;
        \\for(let i=0;i<500;i++)if(o.a[i].i!==i)ok=false;
        \\let hits=0;
        \\const p=Object.create(Array.prototype);
        \\Object.defineProperty(p,500,{set(v){hits+=v.i}});
        \\Object.setPrototypeOf(o.a,p);
        \\[ok,outer(o,{i:7}),hits,o.a.hasOwnProperty(500)].join()
    , "observe.js");
    try std.testing.expectEqualStrings("true,1002,7,false", check.bytes());
}

test "SSA fixed views guard widths, displacements and floating bit patterns" {
    if (!bc.supported) return error.SkipZigTest;
    for ([_][]const u8{ "Uint8", "Int8", "Uint16", "Int16", "Uint32", "Int32", "Float32", "Float64" }) |name| {
        const program = try std.mem.concat(std.testing.allocator, u8, &.{
            "const T=", name, "Array;",
            \\function update(v,i,x){const old=v[i];v[i]=x;return v[i]+old}
            \\function run(v,i,x){return update(v,i,x)}
            \\const b=new ArrayBuffer(56);
            \\const v=new T(b,8,4), out=[];
            \\for(let i=0;i<350;i++)run(v,1,i);
            \\for(let n of [0,-0,NaN,-Infinity,Infinity,1.1,-4.5,4294967295,2**65+8192]){
            \\  out.push(run(v,1,n),v[1],Object.is(v[1],-0))
            \\}
            \\const bytes=new Uint8Array(b);
            \\out.push(bytes[7],bytes[8],bytes[48]);
            \\bytes.fill(255);
            \\out.push(run(v,0,4),v[0]);
            \\out.join()
        });
        defer std.testing.allocator.free(program);
        var ref = try rt.Engine.init(std.testing.allocator, .{ .jit = .off });
        defer ref.deinit();
        var vm = try rt.Engine.init(std.testing.allocator, .{});
        defer vm.deinit();
        const expected = try ref.eval(program, "view.js");
        const result = try vm.eval(program, "view.js");
        try std.testing.expectEqualStrings(expected.bytes(), result.bytes());
        try std.testing.expect(vm.stats.ssa_hits > 150);
        try std.testing.expect(vm.stats.ssa.bounds_removed >= 2);
    }
}

test "SSA view stores invalidate aliases and guard detached and immutable buffers before effects" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function mix(o,a,b,i,x){
        \\  "use strict";
        \\  o.count++;
        \\  let old=a[i];b[i]=x;
        \\  return old*100+a[i];
        \\}
        \\function run(o,a,b,i,x){return mix(o,a,b,i,x)}
        \\const o={count:0}, buf=new ArrayBuffer(32);
        \\let a=new Uint16Array(buf,4,3), b=new Uint8Array(3);
        \\a[0]=5;
        \\for(let i=0;i<400;i++)run(o,a,b,0,7);
        \\const alias=new Uint8Array(buf,4,3);
        \\[run(o,a,alias,-0,9),o.count,a[0]].join()
    , "alias.js");
    try std.testing.expectEqualStrings("509,401,9", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 200);
    const exits = vm.stats.inline_bailouts;
    const changes = try vm.eval(
        \\let events=[];
        \\const v={valueOf(){events.push("convert");return 11}};
        \\events.push(run(o,a,alias,0,v));
        \\const immutable=new Uint8Array(buf.sliceToImmutable());
        \\try{run(o,a,immutable,0,3)}catch(e){events.push(e.name)}
        \\events.push(run(o,a,b,1.5,42));
        \\events.push(run(o,a,b,NaN,42));
        \\const moved=buf.transfer();
        \\events.push(run(o,a,b,0,33),b[0],o.count);
        \\events.join()
    , "detach.js");
    try std.testing.expectEqualStrings("convert,911,TypeError,NaN,NaN,NaN,33,406", changes.bytes());
    try std.testing.expect(vm.stats.inline_bailouts >= exits + 3);
}

test "SSA cold indexed operations resume before ToPropertyKey and train the consuming instruction" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function work(o,a,i,rare){
        \\  o.n++;
        \\  if(rare)return a[i]+o.n;
        \\  return o.marker[0]+o.n;
        \\}
        \\function run(o,a,i,rare){return work(o,a,i,rare)}
        \\const o={n:0,marker:[1]}, a=[5,7];
        \\for(let i=0;i<400;i++)run(o,a,0,false);
        \\o.n
    , "indexed.js");
    try std.testing.expectEqual(@as(f64, 400), warm.asNum());
    try std.testing.expect(vm.stats.ssa_hits > 100);
    const before = vm.stats.inline_bailouts;
    const late = try vm.eval(
        \\let calls=0;
        \\const k={toString(){calls++;return "1"}};
        \\[run(o,a,k,true),calls,o.n].join()
    , "key.js");
    try std.testing.expectEqualStrings("408,1,401", late.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > before);
}

test "SSA joins keep unrelated loads and bounds but invalidate aliasing writes in either arm" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function update(o,p,a,b,v,w,i,x){
        \\  const before=o.left+o.right+a[i]+v[i];
        \\  if(x===1)p.left=11;
        \\  else if(x===2)b[i]=12;
        \\  else if(x===3)w[i]=13;
        \\  else p.other=42;
        \\  return before+o.left+o.right+a[i]+v[i];
        \\}
        \\function run(o,p,a,b,v,w,x){return update(o,p,a,b,v,w,0,x)}
        \\const o={left:1,right:2,other:3}, p={left:1,right:2,other:3};
        \\const a=[4], b=[6], v=new Uint16Array([8]), w=new Uint16Array([10]);
        \\let result;
        \\for(let i=0;i<400;i++)result=run(o,p,a,b,v,w,i%4);
        \\result
    , "join-effects.js");
    try std.testing.expectEqual(@as(f64, 30), warm.asNum());
    try std.testing.expect(vm.stats.ssa_hits > 200);
    try std.testing.expect(vm.stats.ssa.loads_removed >= 1);
    try std.testing.expect(vm.stats.ssa.bounds_removed >= 2);
    const late = try vm.eval(
        \\const u=new Uint16Array(v.buffer);
        \\[run(o,o,a,b,v,w,1),run(o,p,a,a,v,w,2),run(o,p,a,b,v,u,3)].join()
    , "join-aliases.js");
    try std.testing.expectEqualStrings("40,58,71", late.bytes());
}

test "SSA joins invalidate dense bounds and length after a possible resize" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function test(a,b,x){
        \\  const old=a[1], len=a.length;
        \\  if(x)b.pop();
        \\  return len*100+a.length*10+old+a[1];
        \\}
        \\function run(a,b,x){return test(a,b,x)}
        \\const a=[0,3];
        \\let r;
        \\for(let i=0;i<400;i++)r=run(a,[0,5],i%2);
        \\r
    , "possible-pop.js");
    try std.testing.expectEqual(@as(f64, 226), warm.asNum());
    try std.testing.expect(vm.stats.ssa_hits > 100);
    const alias = try vm.eval(
        \\const b=[1,2,3];
        \\[run(b,b,true),b.length,run(a,a,true),a.length].join()
    , "alias-pop.js");
    try std.testing.expectEqualStrings("324,2,NaN,1", alias.bytes());
}

test "SSA builtin reads exit on proxied arrays and changed strict tail targets after one write" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function check(o,v){"use strict";o.n++;return Array.isArray(v)}
        \\function batch(o,v,n){let r;for(let i=0;i<n;i++)r=check(o,v);return r}
        \\const o={n:0},a=[];
        \\[batch(o,a,400),batch(o,3,1),batch(o,null,1),o.n].join()
    , "array-brand.js");
    try std.testing.expectEqualStrings("true,false,false,402", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 200);
    const exits = vm.stats.inline_bailouts;
    const late = try vm.eval(
        \\const pair=Proxy.revocable(a,{}),log=[];
        \\log.push(batch(o,pair.proxy,1));
        \\pair.revoke();
        \\try{batch(o,pair.proxy,1)}catch(e){log.push(e.name,o.n)}
        \\const saved=Array.isArray;
        \\Array.isArray=function(v){log.push(this===Array,v===a);return "new"};
        \\log.push(batch(o,a,1),o.n);
        \\Array.isArray=saved;
        \\log.join()
    , "array-brand-miss.js");
    try std.testing.expectEqualStrings("true,TypeError,404,true,true,new,405", late.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > exits);
}

test "SSA builtin reads recheck live Map and Set receivers, values and methods" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function lookup(o,k){
        \\  o.calls++;
        \\  const v=o.map.get(k);
        \\  return o.map.has(k)&&o.set.has(k)?v:-1
        \\}
        \\function run(o,k,n){let v;for(let i=0;i<n;i++)v=lookup(o,k);return v}
        \\const o={map:new Map(),set:new Set(),calls:0},key={};
        \\o.map.set(key,37).set(0,5).set(NaN,8);
        \\o.set.add(key).add(-0).add(NaN);
        \\[run(o,key,400),run(o,-0,1),run(o,NaN,1),run(o,{},1)].join()
    , "map-lookup.js");
    try std.testing.expectEqualStrings("37,5,8,-1", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 200);
    try vm.collect();
    const late = try vm.eval(
        \\o.map.set(key,41);
        \\const log=[run(o,key,1)];
        \\o.set.delete(key);
        \\log.push(run(o,key,1));
        \\o.set.add(key);
        \\const get=Map.prototype.get;
        \\Map.prototype.get=function(k){log.push(o.calls,k===key);return 12};
        \\log.push(run(o,key,1));
        \\Map.prototype.get=get;
        \\o.map=Object.create(Map.prototype);
        \\try{run(o,key,1)}catch(e){log.push(e.name,o.calls)}
        \\log.join()
    , "map-lookup-miss.js");
    try std.testing.expectEqualStrings("41,-1,406,true,12,TypeError,407", late.bytes());
}

test "SSA builtin reads preserve symbol keys and exit before own-key coercion and Proxy traps" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function check(s,o,k){s.count++;return Object.hasOwn(o,k)&&Object.prototype.hasOwnProperty.call(o,k)}
        \\function run(s,o,k,n){let v;for(let i=0;i<n;i++)v=check(s,o,k);return v}
        \\const sym=Symbol("x"),s={count:0},o={x:2,[sym]:3};
        \\[run(s,o,"x",400),run(s,o,sym,1),run(s,o,"y",1)].join()
    , "own.js");
    try std.testing.expectEqualStrings("true,true,false", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 200);
    const late = try vm.eval(
        \\const log=[];
        \\const proxy=new Proxy(o,{getOwnPropertyDescriptor(t,k){log.push(k,s.count);return Reflect.getOwnPropertyDescriptor(t,k)}});
        \\const k={toString(){log.push("key");return "x"}};
        \\log.push(run(s,proxy,k,1),s.count);
        \\log.join()
    , "own-miss.js");
    try std.testing.expectEqualStrings("key,x,403,key,x,403,true,403", late.bytes());
}

test "SSA tiny indexed leaves inline varying inputs and recover at inherited properties" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\const token=function rawValue(a){return a[1]};
        \\function run(a,b,n){let v;for(let i=0;i<n;i++)v=token(i&1?a:b);return v}
        \\const a=[0,"ok"],b=[0,17],log=[];
        \\run(a,b,400)
    , "leaf.js");
    try std.testing.expectEqualStrings("ok", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    const exits = vm.stats.inline_bailouts;
    try vm.collect();
    const after = try vm.eval(
        \\b.length=1;
        \\log.push(run(a,b,1),run(a,b,2));
        \\Object.setPrototypeOf(b,{get 1(){log.push(this===b);throw "stop"}});
        \\try{run(a,b,2)}catch(e){log.push(e)}
        \\log.push(run(a,new Proxy(a,{get(t,k){log.push(k);return 8}}),1));
        \\log.join()
    , "leaf-exit.js");
    try std.testing.expectEqualStrings(",ok,true,stop,1,8", after.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > exits);
}

test "SSA metadata exits before detached reads, repeated shadows and throwing getters" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function size(v,s){s.n++;return v.length+v.byteLength+v.byteOffset+v.length+(v.buffer===s.buf?1:0)}
        \\function run(v,n){let result;for(let i=0;i<n;i++)result=size(v,s);return result}
        \\const buf=new ArrayBuffer(64),s={n:0,buf},a=new Uint16Array(buf,8,6),log=[];
        \\run(a,400)
    , "inline-view.js");
    try std.testing.expectEqual(33, warm.asNum());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    const exits = vm.stats.inline_bailouts;
    try vm.collect();
    const after = try vm.eval(
        \\log.push(run(new BigUint64Array(buf,16,2),1));
        \\buf.transfer();log.push(run(a,1));
        \\const b=new Uint8Array(5);
        \\Object.defineProperty(b,"length",{get(){log.push("length",s.n);return 2},configurable:true});
        \\log.push(run(b,1));delete b.length;
        \\Object.defineProperty(Uint8Array.prototype,"byteLength",{get(){log.push("throw",this===b,s.n);throw "stop"}});
        \\try{run(b,1)}catch(e){log.push(e)}
        \\log.push(s.n);log.join()
    , "inline-view-exit.js");
    try std.testing.expectEqualStrings("37,1,length,403,length,403,9,throw,true,404,stop,404", after.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > exits);
}

test "SSA metadata reloads resizable lengths after baseline recovery" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function size(v){return v.length+v.byteLength}
        \\function run(v,n){let result;for(let i=0;i<n;i++)result=size(v);return result}
        \\run(new Uint32Array(9),400)
    , "fixed-view.js");
    try std.testing.expectEqual(45, warm.asNum());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    const exits = vm.stats.inline_bailouts;
    const after = try vm.eval(
        \\const b=new ArrayBuffer(32,{maxByteLength:64}),v=new Uint16Array(b,4);
        \\const log=[run(v,1)];
        \\b.resize(10);log.push(run(v,1));
        \\b.resize(2);log.push(run(v,1));log.join()
    , "vary-view.js");
    try std.testing.expectEqualStrings("42,9,0", after.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > exits);
}

test "SSA typed slices materialize independent copies and resume before observable conversions and species" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function clip(t,a,b,s){s.n++;return t.slice(a,b)}
        \\function run(t,a,b,n){let result;for(let i=0;i<n;i++)result=clip(t,a,b,s);return result}
        \\const source=new Int16Array([0,-4,3,8,7,9,12]),v=source.subarray(1,6),s={n:0},log=[];
        \\const got=run(v,-4.5,-1,400);got[0]=122;
        \\[got.join("/"),got.buffer===v.buffer,v[1],got.byteOffset,s.n].join()
    , "typed-slice.js");
    try std.testing.expectEqualStrings("122/8/7,false,3,0,400", warm.bytes());
    try std.testing.expect(vm.stats.array_copies > 300);
    try std.testing.expect(vm.stats.ssa_hits > 300);
    const exits = vm.stats.inline_bailouts;
    try vm.collect();
    const after = try vm.eval(
        \\log.push(run(v,Infinity,0,1).length,run(v,NaN,2,1).join("/"));
        \\const a={valueOf(){log.push("start",s.n);v[1]=77;return 1}};
        \\const b={valueOf(){log.push("end",s.n);return 3}};
        \\log.push(run(v,a,b,1).join("/"));
        \\v.constructor={get [Symbol.species](){log.push("species",s.n);return Uint32Array}};
        \\const custom=run(v,1,3,1);log.push(custom instanceof Uint32Array,custom.join("/"));
        \\v.constructor={get [Symbol.species](){log.push("throw",s.n);throw "stop"}};
        \\try{run(v,0,1,1)}catch(e){log.push(e)}
        \\source.buffer.transfer();
        \\try{run(v,a,b,1)}catch(e){log.push(e.name)}
        \\log.push(s.n);log.join()
    , "typed-slice-exits.js");
    try std.testing.expectEqualStrings("0,-4/3,start,403,end,403,77/8,species,404,true,77/8,throw,405,stop,TypeError,406", after.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > exits);
}

test "typed slice guards copy exact bits, handle shared sources and observe resizes before species" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function clip(t,a,b){return t.slice(a,b)}
        \\const bits=new Uint32Array([0,0x7fc0beef,0x80000000,0x3f800000]);
        \\const v=new Float32Array(bits.buffer,4),log=[];
        \\for(let i=0;i<400;i++)clip(v,0,2);
        \\const out=new Uint32Array(clip(v,undefined,Infinity).buffer);
        \\log.push(out[0].toString(16),out[1].toString(16),out[2].toString(16));
        \\const shared=new Uint8Array(new SharedArrayBuffer(4));shared[1]=76;
        \\log.push(clip(shared,1)[0],clip(new BigInt64Array([3n,4n]),-1)[0]);
        \\const buf=new ArrayBuffer(16,{maxByteLength:32}),t=new Uint8Array(buf);
        \\t.fill(7);const shrink={valueOf(){buf.resize(3);return 1}};
        \\log.push(clip(t,shrink,5).join("/"));log.join()
    , "typed-slice-bits.js");
    try std.testing.expectEqualStrings("7fc0beef,80000000,3f800000,76,4,7/7/0/0", result.bytes());
    try std.testing.expect(vm.stats.array_copies >= 300);
}

test "SSA typed slice method checks the live descriptor and keeps the evaluated receiver on an exit" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const initial = try vm.eval(
        \\function small(v,s){s.n++;return v.slice(0,1)}
        \\function run(v,n){let r;for(let i=0;i<n;i++)r=small(v,s);return r}
        \\const x=new Uint8Array([10,20]),s={n:0},log=[];
        \\run(x,400)[0]
    , "slice-method.js");
    try std.testing.expectEqual(10, initial.asNum());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    const exits = vm.stats.inline_bailouts;
    const changed = try vm.eval(
        \\const shared=Object.getPrototypeOf(Uint8Array.prototype);
        \\shared.slice=function(a,b){log.push("method",this===x,s.n,a,b);return 9};
        \\log.push(run(x,1));
        \\Object.defineProperty(Uint8Array.prototype,"slice",{get(){log.push("get",this===x,s.n);throw "stop"}});
        \\try{run(x,1)}catch(e){log.push(e)}
        \\log.push(s.n);log.join()
    , "slice-method-edit.js");
    try std.testing.expectEqualStrings("method,true,401,0,1,9,get,true,402,stop,402", changed.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > exits);
}

test "SSA fixed indices guard signed zero and resume changed array keys before observable reads" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\var index=-0;
        \\const log=[],o={ticks:0,visits:0,a:[2,4],v:new Uint8Array([6,9])};
        \\function step(o){o.visits++;o.v[1]=o.a[index]+o.v[0];return o.v[1]}
        \\function run(o,n){o.ticks++;let sum=0;while(n>0){n--;sum+=step(o)}return sum}
        \\function loop(o,n){return run(o,n)}
        \\let x=0;
        \\for(let i=0;i<450;i++)x=loop(o,2);
        \\log.push(x,o.ticks,o.visits,1/index);
        \\index=1;log.push(loop(o,2),o.ticks,o.visits);
        \\index=0.5;o.a[index]=23;log.push(loop(o,1),o.visits);
        \\index=-0.5;o.a[index]=3;log.push(loop(o,1),o.visits);
        \\index=0;
        \\Object.defineProperty(o.a,"0",{get(){log.push("getter",o.visits);return 13}});
        \\log.push(loop(o,1),o.ticks,o.visits);
        \\log.join()
    , "fixed-indices-guard.js");
    try std.testing.expectEqualStrings("16,450,900,-Infinity,20,451,902,29,903,9,904,getter,905,19,454,905", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 350);
    try std.testing.expect(vm.stats.ssa.hoisted > 0);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
}

test "SSA fixed indices preserve numeric edge cases in the recovery source" {
    const Source = recovery.Source;
    for ([_]f64{ -0.0, 0, 7, 2147483648, 4294967294 }) |n| {
        const v = V.num(n);
        const s = Source{ .literal = v };
        try std.testing.expectEqual(@as(u32, @intFromFloat(n)), s.fixedIndex().?);
        try std.testing.expectEqual(v.bits, s.literal.bits);
    }
    for ([_]V{ V.undef, V.nil, V.no, V.nan, V.num(-1), V.num(1.25), V.num(4294967295), V.num(std.math.inf(f64)) }) |v|
        try std.testing.expect((Source{ .literal = v }).fixedIndex() == null);
    try std.testing.expect((Source{ .input = 0 }).fixedIndex() == null);
}

test "SSA descending bounds across calls preserve inherited holes and setter effects" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function write(a,v,high){a[1]=v[1]+high;return a[0]+a[1]+v[0]}
        \\function work(s,a,v){
        \\  s.n++;
        \\  const high=a[3]+v[3];
        \\  s.visits++;
        \\  return write(a,v,high);
        \\}
        \\function run(s,a,v){return work(s,a,v)}
        \\const log=[],s={n:0,visits:0},v=new Int32Array([2,3,4,5]);
        \\const a=[7,8,9,10],proto=Object.create(Array.prototype);
        \\Object.setPrototypeOf(a,proto);
        \\let val;
        \\for(let i=0;i<460;i++)val=run(s,a,v);
        \\log.push(val,a[1],s.n,s.visits);
        \\Object.defineProperty(proto,"0",{get(){log.push("get0",s.visits);return 17}});
        \\delete a[0];log.push(run(s,a,v));
        \\Object.defineProperty(proto,"1",{
        \\  set(x){log.push("put",x,s.n,this===a)},
        \\  get(){log.push("get1",s.visits);return 21}
        \\});
        \\delete a[1];log.push(run(s,a,v),Object.hasOwn(a,1));
        \\log.push(run(s,[5,6,7,8],new Int32Array(2)),s.n,s.visits);
        \\log.join()
    , "descending-bounds-across.js");
    try std.testing.expectEqualStrings("27,18,460,460,get0,461,37,put,18,462,true,get0,462,get1,462,40,false,NaN,463,463", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.bounds_removed >= 4);
    try std.testing.expect(vm.stats.inline_bailouts >= 3);
    try std.testing.expect(vm.stats.reconstructed_frames >= 4);
}

test "SSA masked index bounds retain hole checks and the original conversion count" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\const log=[],s={n:0,m:0};
        \\function pick(a,v,i){return a[i&7]+v[i>>>29]}
        \\function work(s,a,v,i){
        \\  s.n++;
        \\  const upper=a[7]+v[7];
        \\  s.m++;
        \\  return upper+pick(a,v,i);
        \\}
        \\function run(s,a,v,i){return work(s,a,v,i)}
        \\const a=[2,3,5,7,11,13,17,19],v=new Uint8Array([1,2,3,4,5,6,7,8]);
        \\const proto=Object.create(Array.prototype);
        \\Object.setPrototypeOf(a,proto);
        \\let sum=0;
        \\for(let i=0;i<500;i++)sum+=run(s,a,v,i);
        \\log.push(sum,s.n,s.m);
        \\for(const i of [-1,-2,2**33+4,3.9,-0,NaN,Infinity])log.push(run(s,a,v,i));
        \\Object.defineProperty(proto,"3",{get(){log.push("hole",s.n,s.m);return 29}});
        \\delete a[3];log.push(run(s,a,v,3));
        \\log.push(run(s,a,v,{valueOf(){log.push("coerce",s.m);return 6}}),s.n,s.m);
        \\log.join()
    , "masked-index-bounds.js");
    try std.testing.expectEqualStrings("18791,500,500,54,52,39,35,30,30,30,hole,508,508,57,coerce,509,coerce,509,45,509,509", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 350);
    try std.testing.expect(vm.stats.ssa.bounds_removed >= 2);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
    try std.testing.expect(vm.stats.reconstructed_frames >= 4);
}

test "SSA collection updates keep live iterators and resume after an insertion before a changed method" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function update(m,s,key,value,state){
        \\  state.calls++;
        \\  let prev=m.get(key);
        \\  let a=m.set(key,value);
        \\  let b=s.add(key);
        \\  let x=m.get(key);
        \\  return a===m && b===s && s.has(key) && x===value && prev!==x
        \\}
        \\function erase(m,s,key,state){
        \\  state.deletes++;
        \\  let p=m.delete(key),q=s.delete(key);
        \\  return p===q && !m.has(key) && !s.has(key)
        \\}
        \\function batch(m,s,state,n){let ok=true;
        \\  for(let i=0;i<n;i++){
        \\    ok=update(m,s,i,i+10,state)&&ok;
        \\    if(i>=4)ok=erase(m,s,i-4,state)&&ok
        \\  }
        \\  return ok
        \\}
        \\let m=new Map,s=new Set,state={calls:0,deletes:0},log=[];
        \\log.push(batch(m,s,state,400),m.size,s.size,state.calls,state.deletes);
        \\let it=m.keys(),jt=s.values();
        \\log.push(it.next().value,jt.next().value);
        \\log.push(batch(m,s,state,180),state.calls,state.deletes);
        \\log.push([...it].join("/"),[...jt].join("/"));
        \\s.add=function(k){log.push(k,state.calls,m.get(k));throw 9};
        \\try{batch(m,s,state,1)}catch(e){log.push(e,state.calls,m.size,s.size)}
        \\log.join()
    , "collection-updates-keep.js");
    try std.testing.expectEqualStrings("true,4,4,400,396,396,396,true,580,572,397/398/399/176/177/178/179,397/398/399/176/177/178/179,0,581,10,9,581,9,8", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 1000);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA dense index fusion resumes before key coercion and preserves prior writes" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function take(o,a,k){
        \\  o.calls=Math.max(0,o.calls+1);
        \\  return a[k];
        \\}
        \\function access(o,a,k,n){let r;for(let i=0;i<n;i++)r=take(o,a,k);return r}
        \\const a=[7,8],s={calls:0},log=[];
        \\a["1.25"]=12;a["-1"]=14;a.NaN=16;a.Infinity=18;
        \\const symbol=Symbol();a[symbol]=22;
        \\log.push(access(s,a,1,400),access(s,a,-0,1));
        \\const key={toString(){log.push("key",s.calls);return "1"}};
        \\log.push(access(s,a,key,1));
        \\for(const k of [1.25,-1,NaN,Infinity,"1",1n,symbol])log.push(access(s,a,k,1));
        \\log.push(s.calls);
        \\log.join()
    , "dense-index-fusion.js");
    try std.testing.expectEqualStrings("8,7,key,402,8,12,14,16,18,8,8,22,409", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
    try std.testing.expect(vm.stats.ssa.guards_removed > 0);
}

test "SSA array copies preserve distinct results through a late index conversion and species getter" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[],s={n:0,part:null,rev:null},items=[1,2,3,4];
        \\function copies(list,s,index){
        \\    s.n++;
        \\    const part=list.slice(0,3);
        \\    s.part=part;
        \\    const more=part.concat([7,8]);
        \\    const rev=more.toReversed();
        \\    s.rev=rev;
        \\    return Array.from(rev.with(index,91)).toSpliced(2,1,42,43);
        \\}
        \\function run(a,s,index){return copies(a,s,index)}
        \\for(let i=0;i<430;i++)run(items,s,1);
        \\log.push(run(items,s,1).join(":"),s.part.join(":"),s.rev.join(":"),s.n);
        \\const index={valueOf(){log.push("index",s.n,s.rev[1]);s.rev[1]=77;return 0}};
        \\log.push(run(items,s,index).join(":"),s.n);
        \\let input=[5,6,7];
        \\Object.defineProperty(input,"constructor",{get(){
        \\    log.push("species",s.n);return Array;
        \\}});
        \\log.push(run(input,s,2).join(":"),s.n);
        \\try{run(items,s,99)}catch(e){log.push(e.name,s.n,s.part[1])}
        \\log.join()
    , "array-copies-preserve.js");
    try std.testing.expectEqualStrings("8:91:42:43:2:1,1:2:3,8:7:3:2:1,431,index,432,7,91:77:42:43:2:1,432,species,433,8:7:42:43:6:5,433,RangeError,434,2", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa_array_calls > 2000);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA array shifts and splices invalidate aliases and resume before observable conversions" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[],s={n:0,prior:null};
        \\function move(a,b,index,s){
        \\    s.n++;
        \\    let start=a[0],len=a.length;
        \\    b.unshift(11);
        \\    b.copyWithin(0,index,3);
        \\    let mid=a[0],out=a.shift();
        \\    const taken=b.splice(1,1,17);
        \\    s.prior=taken;
        \\    return start+len+mid+out+taken[0]+a.length+a[1];
        \\}
        \\function run(a,b,index,s){return move(a,b,index,s)}
        \\for(let i=0;i<430;i++){let a=[1,2,3,4];run(a,a,1,s)}
        \\let a=[1,2,3,4];
        \\log.push(run(a,a,1,s),a.join(":"),s.prior[0],s.n);
        \\let index={valueOf(){log.push("key",s.n,a.length,a[0]);return 2}};
        \\log.push(run(a,a,index,s),a.join(":"),s.prior[0],s.n);
        \\try{run(a,a,{valueOf(){throw a.length}},s)}catch(e){log.push(e,a.join(":"),s.n)}
        \\log.join()
    , "array-shifts-and.js");
    try std.testing.expectEqualStrings("30,2:17:3:4,2,431,key,432,5,11,78,2:17:3:4,17,432,5,11:2:17:3:4,433", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa_array_calls > 1400);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA array moves across a join invalidate presence proofs when an alias copies a hole" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[],s={v:0,n:0};
        \\function change(a,b,move,s){
        \\    s.n++;
        \\    s.v=a[0];
        \\    if(move)b.copyWithin(0,1,2);
        \\    else b.reverse();
        \\    return a[0];
        \\}
        \\function run(a,b,m,s){return change(a,b,m,s)}
        \\for(let i=0;i<430;i++){let a=[i,i+1];run(a,a,(i&1)===0,s)}
        \\let a=[7,,9];
        \\log.push(run(a,a,true,s)===undefined,0 in a,s.v,s.n);
        \\a=[8,9,,];
        \\log.push(run(a,a,false,s)===undefined,0 in a,s.v,s.n);
        \\log.join()
    , "array-moves-across.js");
    try std.testing.expectEqualStrings("true,false,7,431,true,false,8,432", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa_array_calls > 300);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA array copy tail reads check the current length and reject holes after loop effects" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[],s={calls:0};
        \\function change(src,n,s){
        \\    const a=src.slice();
        \\    for(let i=0;i<n;i++){a.unshift(i);a.shift()}
        \\    s.calls++;
        \\    return a[3];
        \\}
        \\function run(a,n,s){return change(a,n,s)}
        \\const a=[4,5,6,7];
        \\for(let i=0;i<400;i++) run(a,4,s);
        \\log.push(run(a,2,s),run([2,3,4,,],5,s)===undefined,run([1],1,s)===undefined,s.calls);
        \\log.join()
    , "array-copy-tail.js");
    try std.testing.expectEqualStrings("7,true,true,403", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
}

test "SSA array method guards lift on a stable receiver and resume before a changed prototype getter" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[],s={n:0,v:0};
        \\function move(src,n,s){
        \\    const a=src.slice();
        \\    for(let i=0;i<n;i++){
        \\        s.n++;
        \\        a.unshift(i);
        \\        a.copyWithin(1,0,2);
        \\        s.v=a.shift();
        \\        a.splice(2,1,5);
        \\    }
        \\    return a[2];
        \\}
        \\function run(a,n,s){return move(a,n,s)}
        \\let a=[1,2,3,4];
        \\for(let i=0;i<400;i++)run(a,5,s);
        \\const desc=Object.getOwnPropertyDescriptor(Array.prototype,"copyWithin");
        \\let seen="";
        \\Object.defineProperty(Array.prototype,"copyWithin",{configurable:true,get(){
        \\    seen+=this.length+":"+s.n+"|";
        \\    return desc.value;
        \\}});
        \\let empty,changed;
        \\try{empty=run(a,0,s);changed=run(a,3,s)}
        \\finally{Object.defineProperty(Array.prototype,"copyWithin",desc)}
        \\log.push(empty,changed,seen,s.n,s.v,a.join(":"));
        \\log.join()
    , "array-method-guards.js");
    try std.testing.expectEqualStrings("3,5,5:2001|5:2002|5:2003|,2003,2,1:2:3:4", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.hoisted >= 8);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA enumerated read uses the validated cursor and exits before proxy or getter effects" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function scan(o, s) {
        \\    let n = 0;
        \\    s.opens += 1;
        \\    for (let key in o) {
        \\        s.reads += 1;
        \\        n += o[key];
        \\    }
        \\    return n;
        \\}
        \\function run(o, s) { return 10 + scan(o, s); }
        \\const o = {a:1, b:2, c:3}, s = {opens:0, reads:0}, log = [];
        \\for (let i = 0; i < 600; i++) run(o, s);
        \\log.push(run(o, s), s.opens, s.reads);
        \\Object.defineProperty(o, "b", {enumerable:true, get() {
        \\    log.push("get", s.reads);
        \\    delete o.c;
        \\    return 5;
        \\}});
        \\log.push(run(o, s), s.opens, s.reads);
        \\const p = new Proxy({q:7}, {
        \\    ownKeys(t) { log.push("own", s.opens); return ["q"]; },
        \\    get(t, k) { log.push("throw", s.reads); throw 17; }
        \\});
        \\try { run(p, s); } catch(e) { log.push(e, s.opens, s.reads); }
        \\log.push(run({8:2, 10:3, x:4}, s), s.reads);
        \\log.join()
    , "enumerated-read-uses.js");
    try std.testing.expectEqualStrings("16,601,1803,get,1805,16,602,1805,own,603,throw,1806,17,603,1806,19,1809", result.bytes());
    try std.testing.expect(vm.stats.ssa_enumerations > 300);
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.runtime_key_hits < 150);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
    try std.testing.expect(vm.stats.reconstructed_frames > 0);
}

test "SSA enumerated read keeps a separate lookup for another receiver and respects aliasing" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function scan(obj, other, s) {
        \\    let n = 0;
        \\    for (let k in obj) {
        \\        s.steps++;
        \\        n += obj[k] + other[k] + obj[k];
        \\    }
        \\    return n;
        \\}
        \\function run(obj, other, s) { return 1 + scan(obj, other, s); }
        \\const s = {steps:0}, log = [];
        \\const a = {a:2,b:3,c:4,d:5,e:6}, b = {a:5,b:4,c:3,d:2,e:1};
        \\for (let i = 0; i < 600; i++) run(a,b,s);
        \\log.push(run(a,b,s),s.steps);
        \\log.push(run(b,a,s),s.steps);
        \\log.push(run(b,b,s),s.steps);
        \\const c = {e:6,d:7,c:8,b:9,a:10};
        \\log.push(run(c,b,s),run(b,c,s),s.steps);
        \\Object.defineProperty(b,"c",{get() {
        \\    log.push("read", s.steps);
        \\    a.c = 42;
        \\    delete a.d;
        \\    return 9;
        \\}});
        \\log.push(run(a,b,s),s.steps);
        \\log.join()
    , "enumerated-read-keeps.js");
    try std.testing.expectEqualStrings("56,3005,51,3010,46,3015,96,71,3025,read,3028,88,3029", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa_enumerations > 300);
    try std.testing.expect(vm.stats.runtime_key_hits > 1000);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA enumerated read observes a preceding field update and layout transition" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function visit(obj, s) {
        \\    let sum = 0;
        \\    for (let k in obj) {
        \\        s.steps++;
        \\        obj.tag = s.steps;
        \\        sum += obj[k];
        \\    }
        \\    return sum;
        \\}
        \\function run(obj, s) { return visit(obj, s) + 10; }
        \\const s = {steps:0}, log = [];
        \\for (let i = 0; i < 600; i++) run({a:1,b:2,tag:3},s);
        \\const a = {a:1,b:2,tag:3}, b = {a:4,b:5,c:6,d:7};
        \\log.push(run(a,s),a.tag,s.steps);
        \\log.push(run(b,s),b.tag,s.steps);
        \\log.join()
    , "enumerated-read-observes.js");
    try std.testing.expectEqualStrings("1816,1803,1803,32,1807,1807", result.bytes());
    try std.testing.expect(vm.stats.ssa_enumerations > 300);
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.reconstructed_frames > 0);
}

test "SSA dense read forwards tagged values and resumes before a missing element" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function pick(s,a,i){s.n++;let v=a[i];return v==null?11:v.x}
        \\function run(s,a,i){return pick(s,a,i)}
        \\let a=[null,void 0,{x:7},{x:9}],s={n:0},sum=0,log=[];
        \\for(let i=0;i<1400;i++) sum+=run(s,a,i&3);
        \\log.push(sum,run(s,a,2),s.n);
        \\Object.defineProperty(a[2],"x",{get(){log.push("field",s.n);return 5}});
        \\log.push(run(s,a,2),s.n);
        \\delete a[1];
        \\Object.setPrototypeOf(a,Object.create(Array.prototype,{"1":{get(){log.push("hole",s.n);throw 5}}}));
        \\try{run(s,a,1)}catch(e){log.push(e,s.n)}
        \\log.join()
    , "dense-read-forwards.js");
    try std.testing.expectEqualStrings("13300,7,1401,field,1402,5,1402,hole,1403,5,1403", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
}

test "SSA barriered named stores preserve the saved RHS through a nullish test" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function save(o,src,i){o.n++;let v=src[i];o.last=v;return v==null?7:v.x}
        \\function run(o,v,i){return save(o,v,i)}
        \\let o={n:0,last:null},row=[{x:11},null,void 0,false,0,{x:8}],log=[],sum=0;
        \\for(let i=0;i<1400;i++)sum+=run(o,row,i&1);
        \\log.push(sum,run(o,row,2),run(o,row,3),run(o,row,4),run(o,row,5),o.n,o.last.x);
        \\Object.defineProperty(o,"last",{set(v){log.push("set",o.n,v.x);throw 6}});
        \\try{run(o,row,0)}catch(e){log.push(e,o.n)}
        \\log.join()
    , "barriered-named-stores.js");
    try std.testing.expectEqualStrings("12600,7,,,8,1404,8,set,1405,11,6,1405", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA integral keys retain independent bounds and precise exit positions across mixed receivers" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function sum(o,k){o.n++;let t=o.a[k];o.tag=t;let u=o.b[k];o.n++;return t+u+o.c[k]}
        \\function run(o,k){return sum(o,k)}
        \\let o={n:0,tag:0},a=[5,9,7,6],b=new Uint16Array([2,4,6,8]),c=[30,40,50,60],s=0,log=[];
        \\o.a=a;o.b=b;o.c=c;
        \\for(let i=0;i<1200;i++)s+=run(o,i&3);
        \\log.push(s,run(o,-0));o.b=b.subarray(0,1);log.push(run(o,2),o.n,o.tag);o.b=b;
        \\c.length=2;
        \\Object.defineProperty(c,2,{get(){log.push("get",o.n,o.tag);throw 17}});
        \\try{run(o,2)}catch(e){log.push(e,o.n)}
        \\let key={valueOf(){throw 8},toString(){log.push("key",o.n);return "1"}};
        \\log.push(run(o,key),o.n,run(o,0.5),o.n);
        \\log.join()
    , "integral-keys-retain.js");
    try std.testing.expectEqualStrings("68100,37,NaN,2404,7,get,2406,7,17,2406,key,2407,key,2407,key,2408,53,2408,NaN,2410", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
}

test "SSA typed index conversion absorbs the adjacent guard and resumes before key coercion" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function read(o,k){o.first++;let t=o.view[k];o.second++;return t+o.array[k]}
        \\function run(o,k){return read(o,k)}
        \\let o={first:0,second:0,view:new Float64Array([1.5,4.5]),array:[7,8]},log=[],sum=0;
        \\for(let i=0;i<1200;i++)sum+=run(o,i&1);
        \\log.push(sum,run(o,-0),o.first,o.second);
        \\let key={toString(){log.push("key",o.first,o.second);return "1"}};
        \\log.push(run(o,key),o.first,o.second);
        \\for(let k of [0.5,NaN,-1,Infinity,2**64])log.push(run(o,k));
        \\try{run(o,{toString(){log.push("throw",o.first,o.second);throw 77}})}catch(e){log.push(e,o.first,o.second)}
        \\log.join()
    , "typed-index-conversion.js");
    try std.testing.expectEqualStrings("12600,8.5,1201,1201,key,1202,1201,key,1202,1202,12.5,1202,1202,NaN,NaN,NaN,NaN,NaN,throw,1208,1207,77,1208,1207", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA missing keyed reads keep independent caller literals and resume before a changed prototype" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let out=[];
        \\function select(t,o,k){
        \\    t.n=t.n+1;
        \\    let v=o[k];
        \\    if(v==null)return -2;
        \\    return v;
        \\}
        \\function sum(t,o){
        \\    return select(t,o,"x")+select(t,o,"b")+select(t,o,"y")+select(t,o,"a");
        \\}
        \\let t={n:0}, o={a:7,b:9};
        \\for(let i=0;i<30;i++){select(t,o,"a");select(t,o,"b")}
        \\let total=0;
        \\for(let i=0;i<1600;i++)total+=sum(t,o);
        \\out.push(total,t.n);
        \\let p={get x(){out.push("x",t.n);return 32}};
        \\Object.setPrototypeOf(o,p);
        \\out.push(sum(t,o),t.n);
        \\Object.defineProperty(p,"y",{get(){out.push("y",t.n);throw 52}});
        \\try{sum(t,o)}catch(e){out.push(e,t.n)}
        \\Object.setPrototypeOf(o,null);
        \\o.x=29;
        \\out.push(sum(t,o),t.n);
        \\out.join("|")
    , "missing-keyed-reads.js");
    try std.testing.expectEqualStrings("19200|6460|x|6461|46|6464|x|6465|y|6467|52|6467|43|6471", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 5100);
    try std.testing.expect(vm.stats.missing_hits > 2500);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA dictionary absence retries refresh an exact revision after a full lookup" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let out=[], s={n:0};
        \\function item(s,o,k){s.n++;let value=o[k];if(value==null)return -1;return value}
        \\function f(s,o){return item(s,o,"none")+item(s,o,"a")+item(s,o,"other")+item(s,o,"b")}
        \\function make(i){
        \\    let o={a:5,b:i};
        \\    Object.defineProperty(o,"visible",{get(){throw "unused"}});
        \\    return o;
        \\}
        \\let o={a:5,b:7},q=0;
        \\for(let i=0;i<60;i++){item(s,o,"a");item(s,o,"b")}
        \\for(let i=0;i<13;i++){
        \\    o=make(i);
        \\    for(let j=0;j<180;j++)q+=f(s,o);
        \\}
        \\out.push(q,s.n);
        \\Object.defineProperty(o,"none",{get(){out.push(s.n);this.other=31;return 11}});
        \\out.push(f(s,o),s.n);
        \\o=make(7);
        \\Object.setPrototypeOf(o,{get other(){out.push(s.n);throw "end"}});
        \\try{f(s,o)}catch(e){out.push(e,s.n)}
        \\out.join("|")
    , "dictionary-absence-retries.js");
    try std.testing.expectEqualStrings("21060|9480|9481|59|9484|9487|end|9487", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 3950);
    try std.testing.expect(vm.stats.missing_hits > 3700);
    try std.testing.expect(vm.stats.ssa_disabled < 4);
    try std.testing.expect(vm.stats.inline_bailouts > 12);
}

test "SSA absence revision survives a callee reset and detaches on active caller retirement" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{ .dialect = .{ .d8 = true, .native_syntax = true } });
    defer vm.deinit();
    const top = try vm.eval(
        \\function ask(o,k){return read(o,k || "absent")}
        \\const log=[], obj={a:3,b:5};
        \\Object.defineProperty(obj,"w",{get(){throw 7}});
        \\ask
    , "caller.js");
    const code = @import("heap.zig").Object.from(top).functionCode().?;
    _ = try vm.eval(
        \\function read(o,k){let v=o[k];return v==null ? 11 : v}
        \\let warm={a:1,b:2};
        \\for(let i=0;i<50;i++){read(warm,"a");read(warm,"b")}
        \\for(let i=0;i<800;i++)ask(obj,null)
    , "lookup.js");
    const r = code.inline_retry orelse return error.MissingRetry;
    const cell = r.absence orelse return error.MissingAbsence;
    try std.testing.expect(cell.path.layout == null and cell.path.own != 0);
    _ = try vm.eval("%ClearFunctionFeedback(read)", "clear-callee.js");
    try vm.collect();
    const hits = vm.stats.ssa_hits;
    try std.testing.expectEqual(11, (try vm.eval("ask(obj,null)", "again.js")).asNum());
    try std.testing.expect(vm.stats.ssa_hits > hits);
    const result = try vm.eval(
        \\let key={toString(){log.push("key");return "a"}};
        \\log.push(ask(obj,key));
        \\Object.defineProperty(obj,"absent",{get(){log.push("getter");%ClearFunctionFeedback(ask);return 20}});
        \\log.push(ask(obj,null));log.join()
    , "clear-caller.js");
    try std.testing.expectEqualStrings("key,3,getter,20", result.bytes());
    try std.testing.expect(code.optimized == null and r.absence == null and r.target == null);
    try vm.collect();
}

test "SSA own-property queries reuse trained keyed slots only behind both live builtin identities" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let out=[],o={a:3,b:4},s={n:0};
        \\function read(s,o,k){
        \\    s.n=Math.max(0,s.n+1);
        \\    const v=o[k];
        \\    if(v==null)return 0;
        \\    if(Object.prototype.hasOwnProperty.call(o,k))return v;
        \\    return -1;
        \\}
        \\function visit(s,o,k){return read(s,o,k)}
        \\let n=0;
        \\for(let i=0;i<820;i++)n+=visit(s,o,i%2?"a":"b");
        \\out.push(n,s.n);
        \\const old=Object.prototype.hasOwnProperty;
        \\Object.prototype.hasOwnProperty=function(k){out.push("own",s.n,k,this.a);return false};
        \\out.push(visit(s,o,"a"),s.n);
        \\Object.prototype.hasOwnProperty=old;
        \\old.call=function(v,k){out.push("override",v.b,k,s.n);throw "stop"};
        \\try{visit(s,o,"b")}catch(e){out.push(e,s.n)}
        \\delete old.call;
        \\let p=Object.create(o);
        \\out.push(visit(s,p,"b"),s.n);
        \\Object.defineProperty(o,"a",{get(){out.push("get",s.n);return 8}});
        \\out.push(visit(s,o,"a"),s.n);
        \\out.join("|")
    , "own-property-queries-reuse.js");
    try std.testing.expectEqualStrings("2870|820|own|821|a|3|-1|821|override|4|b|822|stop|822|-1|823|get|824|8|824", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 650);
    try std.testing.expect(vm.stats.ssa.loads_removed > 0);
    try std.testing.expect(vm.stats.ssa.branches_threaded > 0);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA own named slots prove presence for static and instance checks until a method changes" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[],s={n:0},o={a:undefined,b:5};
        \\function has(s,o){
        \\    s.n++;
        \\    const v=o.a;
        \\    if(!Object.hasOwn(o,"a"))return -1;
        \\    if(o.hasOwnProperty("a"))return v===undefined?2:v;
        \\    return -2;
        \\}
        \\function visit(s,o){return has(s,o)}
        \\let n=0;
        \\for(let i=0;i<520;i++)n+=visit(s,o);
        \\log.push(n,s.n);
        \\const saved=Object.hasOwn;
        \\Object.hasOwn=function(t,key){log.push(key,s.n);return false};
        \\log.push(visit(s,o),s.n);
        \\Object.hasOwn=saved;
        \\o.hasOwnProperty=function(key){log.push("self",key,s.n);return false};
        \\log.push(visit(s,o),s.n);
        \\delete o.hasOwnProperty;
        \\Object.defineProperty(o,"a",{configurable:true,get(){delete this.a;log.push("get",s.n);return 12}});
        \\log.push(visit(s,o),s.n,visit(s,Object.create({a:3})),s.n);
        \\log.join("|")
    , "own-named-slots.js");
    try std.testing.expectEqualStrings("1040|520|a|521|-1|521|self|a|522|-2|522|get|523|-1|523|-1|524", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 350);
    try std.testing.expect(vm.stats.ssa.loads_removed >= 2);
    try std.testing.expect(vm.stats.ssa.branches_threaded >= 2);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA own checks distinguish a negative lookup from a present undefined slot" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[],s={n:0},o={a:undefined,b:7};
        \\function item(s,o,k){
        \\    s.n++;
        \\    const v=o[k];
        \\    if(Object.hasOwn(o,k))return v===undefined?2:v;
        \\    return -1;
        \\}
        \\function sum(s,o){return item(s,o,"none")+item(s,o,"a")+item(s,o,"b")}
        \\for(let i=0;i<60;i++){item(s,o,"a");item(s,o,"b")}
        \\let n=0;
        \\for(let i=0;i<740;i++)n+=sum(s,o);
        \\log.push(n,s.n);
        \\o.none=undefined;
        \\log.push(sum(s,o),s.n);
        \\delete o.none;
        \\Object.setPrototypeOf(o,{none:9});
        \\log.push(sum(s,o),s.n);
        \\Object.defineProperty(o,"none",{get(){log.push("get",s.n);return 11}});
        \\log.push(sum(s,o),s.n);
        \\log.join("|")
    , "own-checks-distinguish.js");
    try std.testing.expectEqualStrings("5920|2340|11|2343|8|2346|get|2347|20|2349", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 1500);
    try std.testing.expect(vm.stats.missing_hits > 500);
    try std.testing.expect(vm.stats.ssa.loads_removed > 0);
    try std.testing.expect(vm.stats.ssa.branches_threaded > 0);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA membership restores the operator before traps and observable key conversion" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function contains(o,k,s) {
        \\    s.n++;
        \\    return k in o
        \\}
        \\function query(o,k,s){return contains(o,k,s)}
        \\const s={n:0}, proto={},o=Object.create(proto),log=[];
        \\o.a=undefined;
        \\Object.defineProperty(proto,"b",{get(){throw 999}});
        \\for(let i=0;i<500;i++)query(o,["a","b","c"][i%3],s);
        \\function test(v,k){
        \\    try{log.push(query(v,k,s))}
        \\    catch(e){log.push(e.name||e)}
        \\    log.push(s.n)
        \\}
        \\test(o,"a");test(o,"b");test(o,"c");
        \\const sym=Symbol("key");proto[sym]=true;test(o,sym);
        \\const proxy=new Proxy({},{has(t,k){log.push("has",k,s.n);return k==="p"}});
        \\Object.setPrototypeOf(proto,proxy);
        \\test(o,"b");test(o,"p");
        \\const key={[Symbol.toPrimitive](){log.push("key",s.n);return "p"}};
        \\test(o,key);test(null,key);
        \\test(o,{toString(){throw 41}});
        \\log.join("|")
    , "membership-restores-the.js");
    try std.testing.expectEqualStrings("true|501|true|502|false|503|true|504|true|505|has|p|506|true|506|key|507|has|p|507|true|507|TypeError|508|41|509", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 350);
    try std.testing.expect(vm.stats.reconstructed_frames > 0);
}

test "SSA membership reuses a checked keyed read and distinguishes an inherited getter" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function line(o,k,s){
        \\    const value=o[k];
        \\    if(k in o)s.n++;
        \\    return value;
        \\}
        \\function apply(o,k,s){return line(o,k,s)}
        \\const s={n:0},o={a:undefined,b:2},log=[];
        \\for(let i=0;i<600;i++)apply(o,i&1?"a":"b",s);
        \\log.push(apply(o,"a",s),s.n);
        \\const parent={get a(){log.push("read",s.n);delete this.b;return 12}};
        \\delete o.a;
        \\Object.setPrototypeOf(o,parent);
        \\log.push(apply(o,"a",s),s.n,apply(o,"b",s),s.n);
        \\log.join("|")
    , "membership-reuses-a.js");
    try std.testing.expectEqualStrings("|601|read|601|12|602||602", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 400);
    try std.testing.expect(vm.stats.ssa.loads_removed > 0);
}

test "SSA membership completes the trained arm of a partial decision tree" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function present(o,k){return o!=null&&typeof o==="object"&&(k in o)}
        \\function check(o,k){return present(o,k)}
        \\const o={a:1},log=[];
        \\for(let i=0;i<640;i++)check(i%7?o:null,i%2?"a":"b");
        \\log.push(check(o,"a"),check(o,"b"),check(null,"a"),check(1,"a"));
        \\Object.setPrototypeOf(o,new Proxy({},{has(t,k){log.push(k);return true}}));
        \\log.push(check(o,"b"));
        \\log.join("|")
    , "membership-completes-the.js");
    try std.testing.expectEqualStrings("true|false|false|false|b|true", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 350);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA paired array wrappers preserve object identity and resume after a committed push" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\class Stack{
        \\  constructor(values){this.values=values}
        \\  add(x){return this.values.push(x)}
        \\  remove(){return this.values.pop()}
        \\}
        \\function batch(s,x,n){
        \\  let y, size;
        \\  for(let i=0;i<n;i++){size=s.add(x);y=s.remove()}
        \\  return y
        \\}
        \\function wrap(s,x,n){return batch(s,x,n)}
        \\let item={}, a=[], s=new Stack(a), log=[];
        \\for(let j=0;j<100;j++)wrap(s,j,25);
        \\log.push(wrap(s,item,70)===item,a.length,wrap(s,undefined,50)===undefined,a.length);
        \\a.length=9;
        \\log.push(wrap(s,item,20)===item,a.length,0 in a);
        \\const pop=Array.prototype.pop;
        \\try{
        \\  Array.prototype.pop=function(){
        \\    log.push(this===a,this.length,this[this.length-1]===item);
        \\    throw 73
        \\  };
        \\  wrap(s,item,1)
        \\}catch(e){log.push(e)}
        \\finally{Array.prototype.pop=pop}
        \\log.push(a.length,a.pop()===item,a.length);
        \\log.join()
    , "paired-array-wrappers.js");
    try std.testing.expectEqualStrings("true,0,true,0,true,9,false,true,10,true,73,10,true,9", result.bytes());
    try std.testing.expect(vm.stats.ssa_array_calls > 300);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
    try std.testing.expect(vm.stats.reconstructed_frames > 1);
}

test "SSA spare capacity pushes respect inherited setters growth and read only lengths" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\class Stack{
        \\  constructor(values){this.a=values}
        \\  add(x){return this.a.push(x)}
        \\}
        \\function append(s,x,n){
        \\  let total=0;
        \\  for(let i=0;i<n;i++)total+=s[i&1].add(x);
        \\  return total
        \\}
        \\function run(s,x,n){return append(s,x,n)}
        \\let a=[], b=[], stacks=[new Stack(a),new Stack(b)], log=[], token={};
        \\for(let i=0;i<150;i++)run(stacks,i,18);
        \\log.push(run(stacks,token,3),a.length,b.length,a[1351]===token,b[1350]===token);
        \\a.length=17;
        \\let seen=0;
        \\Object.defineProperty(Array.prototype,"17",{configurable:true,
        \\  set(x){if(this===a&&x===token)seen++}
        \\});
        \\try{log.push(run(stacks,token,1),seen,Object.hasOwn(a,17),a.length)}
        \\finally{delete Array.prototype[17]}
        \\Object.defineProperty(b,"length",{writable:false});
        \\try{run(stacks,token,2)}catch(e){log.push(e instanceof TypeError)}
        \\log.push(a.length,b.length,a[18]===token);
        \\log.join()
    , "spare-capacity-pushes.js");
    try std.testing.expectEqualStrings("4054,1352,1351,true,true,18,1,false,18,true,19,1351,true", result.bytes());
    try std.testing.expect(vm.stats.ssa_spare_pushes > 500);
    try std.testing.expect(vm.stats.ssa_array_calls > vm.stats.ssa_spare_pushes);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA forwarded loop targets keep array receiver proof indices and resume before a frozen write" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\class Stack {
        \\ constructor(a){this.a=a}
        \\ add(x){return this.a.push(x)}
        \\}
        \\function work(){
        \\  let n=0;
        \\  const s=this.stacks;
        \\  for(let i=0;i<18;i++)n+=s[i&1].add(i);
        \\  return n
        \\}
        \\const log=[],s=new Stack([]),o={work,stacks:[s,s]};
        \\for(let i=0;i<82;i++){
        \\  if(i===81)Object.freeze(s.a);
        \\  try{
        \\    const total=o.work();
        \\    if(i===80)log.push(total,s.a.length,s.a[1457])
        \\  }catch(e){log.push(e instanceof TypeError,s.a.length)}
        \\}
        \\log.join()
    , "forwarded-loop-targets.js");
    try std.testing.expectEqualStrings("26091,1458,17,true,1458", result.bytes());
    try std.testing.expect(vm.stats.ssa_spare_pushes > 300);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA ordered offsets of a masked stride keep per-slot hole checks across calls" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function pick(a,v,i) {
        \\  const j=(i&7)*4, k=(i>>>29)<<2;
        \\  return a[j+3]+a[j+2]+a[j]+v[k+3]+v[k+1]+v[k]
        \\}
        \\function work(s,a,v,i){ s.n++; return pick(a,v,i); }
        \\function run(s,a,v,i){return work(s,a,v,i)}
        \\const a=[],v=new Uint8Array(32),s={n:0}, log=[];
        \\for(let i=0;i<32;i++){a.push(i+1); v[i]=i+1}
        \\let sum=0;
        \\for(let i=0;i<500;i++)sum+=run(s,a,v, i*536870913);
        \\log.push(sum,s.n);
        \\for(const i of [-1,NaN,-0,3.2,2**40+7,Infinity]) log.push(run(s,a,v,i));
        \\const p=Object.create(Array.prototype);
        \\Object.setPrototypeOf(a,p);
        \\Object.defineProperty(p,"6",{get(){log.push("six",s.n);return 100}});
        \\delete a[6];log.push(run(s,a,v,1));
        \\log.push(run(s,a,v,{valueOf(){log.push("key",s.n);return 2}}),s.n);
        \\log.join()
    , "ordered-offsets-of.js");
    try std.testing.expectEqualStrings("49308,500,183,15,15,51,99,15,six,507,120,key,508,key,508,39,508", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits >= 350);
    try std.testing.expect(vm.stats.ssa.bounds_removed >= 4);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
    try std.testing.expect(vm.stats.reconstructed_frames >= 4);
}

test "SSA unsigned indices share displacement bounds until a typed receiver changes" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function read(src, dst, keys) {
        \\  const k=keys[0]*4;
        \\  return src[k+3]+src[k+1]+src[k]+dst[k+3]+dst[k+2]+dst[k]
        \\}
        \\function run(s,src,dst,keys){s.n++;return read(src,dst,keys)}
        \\function top(s,src,dst,keys){return run(s,src,dst,keys)}
        \\const s={n:0},a=[],v=new Uint16Array(32),key=new Uint8Array(1),out=[];
        \\for(let i=0;i<32;i++){a[i]=i;v[i]=i*3}
        \\let t=0;
        \\for(let i=0;i<500;i++){key[0]=i&7;t+=top(s,a,v,key)}
        \\out.push(t,s.n);
        \\key[0]=255;
        \\out.push(top(s,a,v,key));
        \\out.push(top(s,a,v,new Int8Array([-1])));
        \\out.push(top(s,a,v,new Float32Array([1.125])));
        \\key[0]=2;
        \\Object.defineProperty(a,9,{get(){out.push("get",s.n);return 99}});
        \\out.push(top(s,a,v,key),s.n);
        \\out.join()
    , "unsigned-indices-share.js");
    try std.testing.expectEqualStrings("93116,500,NaN,NaN,NaN,get,504,205,504", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits >= 350);
    try std.testing.expect(vm.stats.ssa.bounds_removed >= 4);
}

test "SSA scaled keys require a bound large enough for the final displacement" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function pick(a,v,i) {
        \\  const k=((i&7)+1)*2;
        \\  return a[16]+v[16]+a[k]+v[k]+a[k+1]+v[k+1]
        \\}
        \\function sum(a,v,i){ return pick(a,v,i) }
        \\function run(a,v,i){return sum(a,v,i)}
        \\const a=[],v=new Uint16Array(18),out=[];
        \\for(let i=0;i<18;i++){a[i]=i;v[i]=i*3}
        \\let t=0;
        \\for(let i=0;i<500;i++) t+=run(a,v,i);
        \\out.push(t);
        \\a.length=17;
        \\out.push(run(a,v,7));
        \\Object.defineProperty(a,17,{get(){out.push("last");return 190}});
        \\out.push(run(a,v,7),run(a,v,6));
        \\out.join()
    , "scaled-keys-require.js");
    try std.testing.expectEqualStrings("69872,NaN,last,369,180", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits >= 350);
    try std.testing.expect(vm.stats.ssa.bounds_removed >= 2);
}

test "numeric keys on a nullish base throw at the same bytecode in every tier" {
    for ([_]bc.Mode{ .off, .baseline, .auto, .optimized }) |mode| {
        if (!bc.supported and mode != .off) continue;
        var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = mode });
        defer vm.deinit();
        const result = try vm.eval(
            \\"use strict";
            \\let reached=0, failures=0, mismatches=[];
            \\function read(v,k){return v[k]}
            \\function remove(v,k){return delete v[k]}
            \\function update(v,k){return v[k]++}
            \\function write(v,k){return v[k]=++reached}
            \\for(let i=0;i<300;i++){
            \\    let x={name:10};
            \\    read(x,"name");write(x,"name");update(x,"name");remove(x,"name");
            \\}
            \\for(const base of [null,undefined])for(const k of [0,-0,4294967294]){
            \\    for(const f of [read,write,remove,update]){
            \\        try{f(base,k)}catch(e){
            \\            failures++;
            \\            if(!(e instanceof TypeError)||e.message!=="Cannot access property of null or undefined")
            \\                mismatches.push(f.name,k,e.message)
            \\        }
            \\    }
            \\}
            \\[failures,reached,...mismatches].join("|")
        , "nullish-numeric-key.js");
        try std.testing.expectEqualStrings("24|306", result.bytes());
        if (mode == .optimized) try std.testing.expect(vm.stats.optimized_entries > 0);
    }
}

test "array expressions publish the previous store and resume once before a getter" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function scale(s,n) {
        \\    let sum=0;
        \\    for (let i=0; i<n; ++i) {
        \\        const j=i&3;
        \\        s.dst[j]=(s.src[j]+s.bias)*2;
        \\        sum += s.dst[j];
        \\    }
        \\    return sum;
        \\}
        \\const a=[1,2,3,4], b=new Int32Array(4);
        \\const state={src:a,dst:b,bias:1}, log=[];
        \\log.push(scale(state,600));
        \\b[0]=0;
        \\Object.defineProperty(a,1,{get(){log.push("read",b[0]);return 10;}});
        \\log.push(scale(state,4),b.join());
        \\log.join()
    , "array-expressions.js");
    try std.testing.expectEqualStrings("4200,read,4,44,4,22,8,10", result.bytes());
    try std.testing.expect(vm.stats.expression_runs > 400);
    try std.testing.expect(vm.stats.expression_exits > 0);
}

test "SSA private work lists expire across collection and escape intact on bailout" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const first = try vm.eval(
        \\function Stack(){ this.items = new Array(); }
        \\Stack.prototype.add = function (x) { this.items.push(x); };
        \\Stack.prototype.get = function () { return this.items.pop(); };
        \\Stack.prototype.more = function () { return this.items.length; };
        \\function total(n, a, b) {
        \\    const work = new Stack();
        \\    work.add(a);
        \\    work.add(b);
        \\    let result = 0;
        \\    while (work.more()) result += work.get().value * n;
        \\    return result;
        \\}
        \\const a = {value: 5}, b = {value: 17};
        \\function round(n) {
        \\    let sum = 0;
        \\    for (let i = 0; i < n; i++) sum += total(i % 5, a, b);
        \\    return sum;
        \\}
        \\round(600)
    , "private.js");
    try std.testing.expectEqual(@as(f64, 26400), first.asNum());
    const hits = vm.stats.ssa_reused_arrays;
    try std.testing.expect(hits > 450);
    try vm.collect();
    const again = try vm.eval("round(600)", "after-gc.js");
    try std.testing.expectEqual(@as(f64, 26400), again.asNum());
    try std.testing.expect(vm.stats.ssa_reused_arrays > hits + 450);
    const result = try vm.eval(
        \\let exposed;
        \\const saved = Stack.prototype.get;
        \\Stack.prototype.get = function () {
        \\    if (!exposed) exposed = this;
        \\    return this.items.pop();
        \\};
        \\round(1);
        \\Stack.prototype.get = saved;
        \\exposed.items.push({value: 41});
        \\[round(700), exposed.items.length, exposed.items[0].value].join()
    , "escape.js");
    try std.testing.expectEqualStrings("30800,1,41", result.bytes());
}
