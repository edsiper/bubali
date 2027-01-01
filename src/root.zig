//! Public embedding API for Bubali.
const std = @import("std");
const vm = @import("vm.zig");
pub const wasm = @import("wasm.zig");
pub const syntax = @import("syntax.zig");
pub const HostFunction = vm.HostFunction;
pub const isCallable = @import("operations.zig").callable;
pub const Engine = vm.Engine;
pub const Shell = @import("shell.zig").Shell;
pub const SharedBuffer = @import("shared.zig").Block;
pub const Realm = vm.Realm;
pub const Options = vm.Options;
pub const Permissions = @import("limits.zig").Permissions;
/// Run untrusted scripts in a separate process. See SECURITY.md.
pub const sandbox = @import("sandbox.zig");
pub const fromUtf8 = @import("text.zig").fromUtf8;
pub const systemLocale = @import("locale.zig").systemLocale;
pub const Stats = vm.Stats;
pub const Error = vm.Error;
pub const SnapshotError = @import("snapshot.zig").Error;
pub const snapshot_version = @import("snapshot/format.zig").version;
pub const snapshot_max_bytes = @import("snapshot/format.zig").max_bytes;
pub const Value = @import("value.zig").Value;
pub const JitMode = @import("bytecode.zig").Mode;
pub const jit_supported = @import("bytecode.zig").supported;

test {
    _ = @import("wasm.zig");
    _ = @import("wasm/emit_simd.zig");
    _ = syntax;
    _ = @import("parser.zig");
    _ = @import("syntax_tree.zig");
    _ = @import("syntax_arena.zig");
    _ = @import("positions.zig");
    _ = @import("compiler.zig");
    _ = @import("jit.zig");
    _ = @import("jit_resume.zig");
    _ = @import("jit_inline.zig");
    _ = @import("jit_switch.zig");
    _ = @import("jit_background_test.zig");
    _ = @import("jit_inline_calls_test.zig");
    _ = @import("jit_inline_indexed_test.zig");
    _ = @import("jit_inline_loops_test.zig");
    _ = @import("jit_inline_objects_test.zig");
    _ = @import("jit_inline_values_test.zig");
    _ = @import("arena.zig");
    _ = @import("jit_literal.zig");
    _ = @import("jit_literal_test.zig");
    _ = @import("jit_pattern.zig");
    _ = @import("jit_rows.zig");
    _ = @import("pattern_first.zig");
    _ = @import("heap.zig");
    _ = @import("heap_budget_test.zig");
    _ = @import("limits.zig");
    _ = @import("limits_test.zig");
    _ = @import("sandbox.zig");
    _ = @import("bigint.zig");
    _ = @import("metered_search.zig");
    _ = @import("heap_policy_test.zig");
    _ = @import("lazy_test.zig");
    _ = @import("record_test.zig");
    _ = @import("snapshot_test.zig");
    _ = @import("intl_order.zig");
    _ = @import("conformance_test.zig");
}

test "JavaScript source reaches native code, changes type and resumes" {
    var engine = try Engine.init(std.testing.allocator, .{ .threshold = 3 });
    defer engine.deinit();
    const result = try engine.eval(
        \\let calls = 0;
        \\function add(x, y) { calls++; return x + y; }
        \\let total = 0;
        \\for (let i = 0; i < 50; i++) total = add(total, i);
        \\add('answer=', total) + ':' + calls;
    , "tiers.js");
    try std.testing.expectEqualStrings("answer=1225:51", result.bytes());
    if (jit_supported) {
        try std.testing.expect(engine.stats.optimized_entries > 0);
        try std.testing.expect(engine.stats.loop_transfers > 0);
        try std.testing.expect(engine.stats.deoptimizations > 0);
        try std.testing.expectEqual(0, engine.stats.interpreted_entries);
    }
}

test "optimized register loops preserve comparisons and can fall back" {
    if (!jit_supported) return error.SkipZigTest;
    var vm_instance = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer vm_instance.deinit();
    const value = try vm_instance.eval(
        \\function series(n) {
        \\  let sum = 0;
        \\  for (let i = n; i >= 1; i--) sum += i * i;
        \\  return sum;
        \\}
        \\function step(start, end) {
        \\  let x = start, y = end;
        \\  while (x < end) { x += 0.5; y = y * 2 + x; }
        \\  return y;
        \\}
        \\[series(100),series("4"),series(NaN),step(0,2),step(5,1)].join();
    , "register-loop.js");
    try std.testing.expectEqualStrings("338350,30,0,45,1", value.bytes());
    // series is compiled a second time after the string guard failure.
    try std.testing.expectEqual(3, vm_instance.stats.register_loops);
    try std.testing.expectEqual(4, vm_instance.stats.register_loop_entries);
    try std.testing.expect(vm_instance.stats.deoptimizations != 0);
}

test "scaled running sums preserve signed zero and accept changing factors in register loops" {
    for ([_]JitMode{ .off, .auto, .optimized }) |mode| {
        if (mode != .off and !jit_supported) continue;
        var engine = try Engine.init(std.testing.allocator, .{ .jit = mode, .threshold = 4 });
        defer engine.deinit();
        const value = try engine.eval(
            \\function left(a,k,t,n) {
            \\  for(let i=0;i<n;i++) t=k*(t+a[i]);
            \\  return t;
            \\}
            \\function right(a,k,t,n) {
            \\  for(let i=0;i<n;i++) t=(t-a[i])*k;
            \\  return t;
            \\}
            \\const a=new Float64Array(64).fill(1);
            \\for (let j=0;j<80;j++) { left(a,1,0,64); right(a,1,0,64) }
            \\const result=[left(a,1,0,64),right(a,1,0,64),left(a,2,0,5),
            \\  right(a,-2,0,3),left(a,-1,2,1),right(a,0.5,0,2),
            \\  left(a,NaN,0,1),right(a,Infinity,0,1),left(a,0,Infinity,1)];
            \\a.fill(-0);
            \\result.push(Object.is(left(a,1,-0,64),-0));
            \\a.fill(0);
            \\result.push(Object.is(right(a,1,-0,64),-0));
            \\let conversions=0;
            \\result.push(left(a,{valueOf(){conversions++;return 2}},1,4),conversions);
            \\result.join()
        , "scale.js");
        try std.testing.expectEqualStrings("64,-64,62,6,-3,-0.75,NaN,-Infinity,NaN,true,true,16,4", value.bytes());
        if (mode != .off) try std.testing.expect(engine.stats.register_loop_entries >= 100);
    }
}

test "fuel limits apply to optimized loops" {
    var instance = try Engine.init(std.testing.allocator, .{ .jit = if (jit_supported) .optimized else .off, .fuel = 10 });
    defer instance.deinit();
    try std.testing.expectError(error.ExecutionLimit, instance.eval(
        "function spin(n){let x=0;while(x<n)x++;return x;} spin(1000)",
        "fuel.js",
    ));
    try std.testing.expectEqual(0, instance.stats.register_loop_entries);
}

test "a changed arithmetic site reoptimizes without repeating side effects" {
    if (!jit_supported) return error.SkipZigTest;
    var instance = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer instance.deinit();
    const result = try instance.eval(
        \\let calls=0;
        \\function f(x) { calls++; return 1+x; }
        \\f(3);
        \\for(let k=0;k<10;k++) f("x");
        \\[f("last"),calls].join(":");
    , "reopt.js");
    try std.testing.expectEqualStrings("1last:12", result.bytes());
    try std.testing.expectEqual(1, instance.stats.deoptimizations);
    try std.testing.expectEqual(3, instance.stats.optimized_compilations);
}

test "native property caches follow receiver layouts and changing descriptors" {
    if (!jit_supported) return error.SkipZigTest;
    var instance = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer instance.deinit();
    const result = try instance.eval(
        \\function read(o) { return o.x; }
        \\function write(o,v) { "use strict"; o.x=v; }
        \\const a = {x: 1}, b = {x: 2}, c = {z:0,x:3};
        \\const log = [read(a),read(b),read(c),read(c)];
        \\write(a,10); write(b,20); log.push(read(b));
        \\for (let i=0;i<100;i++) b["k"+i]=i;
        \\log.push(read(b));
        \\let calls=0;
        \\Object.defineProperty(b,"x",{get(){return ++calls},set(v){calls+=v}});
        \\log.push(read(b)); write(b,3); log.push(read(b));
        \\delete b.x; Object.setPrototypeOf(b,{x:9}); log.push(read(b));
        \\write(a,4); Object.freeze(a);
        \\try{ write(a,5); } catch (e) {log.push(e.name);}
        \\log.push(read(a)); log.join();
    , "property.js");
    try std.testing.expectEqualStrings("1,2,3,3,20,20,1,5,9,TypeError,4", result.bytes());
    try std.testing.expect(instance.stats.property_hits >= 3);
}

test "native element access preserves holes, keys, proxies and array bounds" {
    if (!jit_supported) return error.SkipZigTest;
    var instance = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer instance.deinit();
    const result = try instance.eval(
        \\let a=[1,2,3], log=[];
        \\function get(a,k) {return a[k];}
        \\function put(a,k,v) {"use strict";a[k]=v;}
        \\put(a,0,5);log.push(get(a,0),get(a,-0));
        \\delete a[1]; Object.setPrototypeOf(a,{1:42});
        \\log.push(get(a,1)); put(a,1,8); log.push(get(a,1));
        \\for (let k of [-1,1.25,NaN,Infinity,4294967295]) { put(a,k,9);log.push(get(a,k)); }
        \\log.push(a.length); a.length=1;log.push(get(a,2)===undefined);
        \\Object.freeze(a);
        \\try { put(a,0,11); }catch(e) {log.push(e.name);}
        \\let p=new Proxy(a,{get(o,k){return typeof k}});
        \\log.push(get(p,3)); log.join();
    , "elements.js");
    try std.testing.expectEqualStrings("5,5,42,8,9,9,9,9,9,3,true,TypeError,string", result.bytes());
    try std.testing.expect(instance.stats.element_hits >= 4);
}

test "tiering a recursive call with a type change keeps the caller image alive" {
    if (!jit_supported) return error.SkipZigTest;
    var instance = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer instance.deinit();
    const v = try instance.eval(
        \\function walk(n,x) {
        \\  let k=x+1;
        \\  if(n===0)return k;
        \\  return walk(n-1,n===1?"x":x)+k;
        \\}
        \\walk(4,1)+"|"+walk(2,2);
    , "recursive.js");
    try std.testing.expectEqualStrings("x12222|x133", v.bytes());
}

test "functions reenter their own realm and share well-known symbols" {
    var engine = try Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const other = try engine.createRealm();
    const home = engine.enterRealm(other);
    const f = try engine.eval(
        \\let value=3;
        \\function next() { return [value++, Symbol.iterator, globalThis]; }
        \\next
    , "other.js");
    _ = engine.enterRealm(home);
    try engine.builtin(engine.globalObject(), "foreign", f);
    try engine.builtin(engine.globalObject(), "other", other.global);
    try engine.collect();
    const result = try engine.eval(
        \\let value=9, r=foreign();
        \\[r[0],foreign()[0],value, r instanceof Array, r instanceof other.Array,
        \\ r[1] === Symbol.iterator,r[2]===other, other.Object!==Object].join()
    , "main.js");
    try std.testing.expectEqualStrings("3,4,9,false,true,true,true,true", result.bytes());
}

test "module imports share cells and cycles see hoisted functions in all tiers" {
    for ([_]JitMode{ .off, .auto, .baseline, .optimized }) |tier| {
        if (!jit_supported and tier != .off and tier != .auto) continue;
        var engine = try Engine.init(std.testing.allocator, .{ .jit = tier, .threshold = 2 });
        defer engine.deinit();
        _ = try engine.compileModule(
            \\import { start } from "./main.mjs";
            \\export let count=start();
            \\export function advance() { return ++count; }
        , "memory/counter.mjs");
        _ = try engine.compileModule(
            \\export {count as value,advance} from './counter.mjs';
        , "memory/index.mjs");
        _ = try engine.compileModule(
            \\import * as counter from "./index.mjs";
            \\export function start(){return 3;}
            \\for (let i=0;i<30;i++) counter.advance();
            \\import * as imported from './counter.mjs';
            \\export const result=[this,imported.count,counter.value,imported.advance===counter.advance,
            \\ Object.getPrototypeOf(imported)===null, Reflect.set(counter,"value",0)].join();
            \\export {value} from './index.mjs';
        , "memory/main.mjs");
        const ns = try engine.evalModule(
            \\const imported=await import("./main.mjs");
            \\export const result=imported.result, value=imported.value;
        , "memory/entry.mjs");
        try engine.collect();
        try std.testing.expect((try engine.get(ns, "result")).isString());
        try std.testing.expectEqualStrings(",33,33,true,true,false", (try engine.get(ns, "result")).bytes());
        try std.testing.expectEqual(33, (try engine.get(ns, "value")).asNum());
        if (jit_supported and tier != .off) try std.testing.expect(engine.stats.native_entries > 0);
    }
}

test "link errors do not run the body, dynamic import rejects missing modules" {
    var engine = try Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    _ = try engine.compileModule("export let a=1; globalThis.seen=true;", "a.mjs");
    const invalid = try engine.compileModule("import {missing} from './a.mjs';", "invalid.mjs");
    try std.testing.expectError(error.Exception, engine.linkModule(invalid));
    try std.testing.expect((try engine.get(engine.globalObject(), "seen")).is(Value.undef));
    const ns = try engine.evalModule(
        \\let caught=false;
        \\try { await import('./not-registered'); } catch(e) {caught=e instanceof TypeError;}
        \\export {caught};
    , "main.mjs");
    try std.testing.expect((try engine.get(ns, "caught")).is(Value.yes));
}

test "waiting for one's own async cycle leaves the root promise pending" {
    var engine = try Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    _ = try engine.compileModule("import './main.mjs'; export const x=42;", "leaf.mjs");
    const code = try engine.compileModule("import './leaf.mjs'; await import('./leaf.mjs');", "main.mjs");
    const promise = try engine.run(code);
    try std.testing.expect(@import("promises.zig").isPromise(promise));
    try std.testing.expect(code.module.?.state == .waiting);
}

test "cleanup works across return, continue, throw and generator suspension" {
    for ([_]JitMode{ .off, .auto, .optimized }) |tier| {
        if (!jit_supported and tier == .optimized) continue;
        var engine = try Engine.init(std.testing.allocator, .{ .jit = tier });
        defer engine.deinit();
        const result = try engine.eval(
            \\const log=[];
            \\function resource(i) {return {[Symbol.dispose](){log.push(i)}};}
            \\function* values() {try {yield 1; yield 2;} finally {log.push("iterator");}}
            \\function f() {using a=resource("a"); for(let i of values()) {
            \\  using b=resource(i); if(i===1)continue; return 9;
            \\}}
            \\log.push(f());
            \\function* suspended(){using r=resource(4); yield 5;}
            \\let g=suspended();log.push(g.next().value,g.return(6).value);
            \\try {using d={[Symbol.dispose](){throw "cleanup"}}; throw undefined;}
            \\catch(e) {log.push(e.name,e.error,e.suppressed===undefined);}
            \\log.join();
        , "cleanup.js");
        try std.testing.expectEqualStrings("1,2,iterator,a,9,4,5,6,SuppressedError,cleanup,true", result.bytes());
    }
}

test "guarded inline calls in numeric loops retain correct fallback behavior" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 3 });
    defer e.deinit();
    const value = try e.eval(
        \\function sum(f,n){let s=0;for(let i=1;i<=n;i++)s+=f(i);return s}
        \\function score(x){return x*x+2*x-1}
        \\let log=[sum(score,10000)], calls=0;
        \\log.push(sum(x=>{calls++;return x},10),calls);
        \\const proxy=new Proxy(score,{apply(f,t,args){calls++;return args[0]}});
        \\log.push(sum(proxy,20),calls);
        \\function globalSum(n){let s=0;for(let i=1;i<=n;i++)s+=custom(i);return s}
        \\this.custom=score;
        \\log.push(globalSum(100));
        \\Object.defineProperty(this,"custom",{get(){calls++;return x=>2*x}});
        \\log.push(globalSum(10),calls);
        \\function make(f){return function(n){let s=0;for(let i=0;i<n;i++)s+=f(i);return s}}
        \\log.push(make(score)(10),make(x=>3*x)(10));
        \\log.join();
    , "inline.js");
    try std.testing.expectEqualStrings("333483335000,55,10,210,30,348350,110,40,365,135", value.bytes());
    try std.testing.expect(e.stats.inline_hits >= 10000);
    try std.testing.expect(e.stats.register_loop_entries >= 3);
    try std.testing.expectEqual(0, e.stats.interpreted_entries);
}

test "inline calls guard numeric values, target identity and abrupt completions" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer e.deinit();
    const value = try e.eval(
        \\function f(x){return -x}
        \\function run(fn,x){return fn(x)}
        \\let log=[run(f,4),run(f,9),Object.is(run(f,0),-0),isNaN(run(f,NaN))];
        \\let calls=0;
        \\log.push(run(f,{valueOf(){calls++;return 4}}),calls,run(x=>x+3,2));
        \\try{run(null,2)}catch(e){log.push(e.name)}
        \\function recur(fn,x){return fn(x)}
        \\log.push(recur(f,1),recur(f,2),run(f,8n));
        \\log.join();
    , "inline-guards.js");
    try std.testing.expectEqualStrings("-4,-9,true,true,-4,1,5,TypeError,-1,-2,-8", value.bytes());
    try std.testing.expect(e.stats.inline_hits >= 4);
}

test "SSA loop updates respect snapshots and simultaneous moves" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer e.deinit();
    const value = try e.eval(
        \\function rotate(n,a,b,c){let tmp=0;while(n>0){tmp=a;a=b;b=c;c=tmp;n--}return [a,b,c].join()}
        \\function series(n){let a=2,b=-3;for(let i=0;i<n;i++){a=(a+b)*(a+b)-a*b;b=b/2+a/4}return [a,b].join()}
        \\[rotate(17,2,3,5),rotate(0,2,3,5),series(2)].join();
    , "moves.js");
    try std.testing.expectEqualStrings("5,2,3,2,3,5,50.8125,12.828125", value.bytes());
    try std.testing.expectEqual(3, e.stats.register_loop_entries);
}

test "computed references preserve evaluation order and convert their key once" {
    var instance = try Engine.init(std.testing.allocator, .{ .jit = if (jit_supported) .optimized else .off });
    defer instance.deinit();
    const value = try instance.eval(
        \\const obj={}, log=[], key={toString(){log.push("key");return "x"}};
        \\obj[key]=(log.push("rhs"),1);
        \\obj[key]+=(log.push("add"),3);
        \\obj[key]++;
        \\try{null[key]++}catch(e){log.push(e.name)}
        \\log.push(obj.x);
        \\log.join();
    , "keys.js");
    try std.testing.expectEqualStrings("rhs,key,key,add,key,TypeError,5", value.bytes());
}

test "read sites stabilize across numeric views and preserve the first failing iteration" {
    if (!jit_supported) return error.SkipZigTest;
    for ([_]JitMode{ .auto, .optimized }) |tier| {
        var engine = try Engine.init(std.testing.allocator, .{ .jit = tier });
        defer engine.deinit();
        const script =
            \\function pair(a,i){return a[i]+a[(i+1)&15]}
            \\function total(a,n){
            \\  let sum=0;
            \\  for(let i=0;i<n;i++)sum+=pair(a,i&15);
            \\  return sum;
            \\}
            \\let dense=Array.from({length:16},(_,i)=>i+1);
            \\let arrays=[dense,...[Uint8Array,Int8Array,Uint16Array,Int16Array,
            \\   Uint32Array,Int32Array,Float32Array,Float64Array].map(c=>new c(dense))];
            \\function all(){
            \\  let r=0;
            \\  for(const a of arrays)r+=total(a,4096);
            \\  return r;
            \\}
            \\all();all();all()
        ;
        try std.testing.expectEqual(17 * 4096.0 * 9, (try engine.eval(script, "views.js")).asNum());
        const before = engine.stats;
        try std.testing.expect(before.element_recompiles > 0);
        try std.testing.expectEqual(17 * 4096.0 * 9, (try engine.eval("all()", "repeat.js")).asNum());
        try std.testing.expectEqual(before.element_recompiles, engine.stats.element_recompiles);
        try std.testing.expect(engine.stats.register_loop_entries - before.register_loop_entries < 20);
        try std.testing.expect(engine.stats.element_hits - before.element_hits >= 4096 * 9 * 2);
        const value = try engine.eval(
            \\function scan(dst,src,order){
            \\  for(let i=0;i<order.length;i++)dst[i]+=src[order[i]]
            \\}
            \\const order=Array.from({length:128},(_,i)=>i&15);
            \\let dst=new Array(128).fill(0),seen=0;
            \\scan(dst,dense,order);
            \\Object.defineProperty(dense,"7",{get(){++seen;throw Error("stop")}});
            \\try{scan(dst,dense,order)}catch(e){}
            \\[dst[0],dst[6],dst[7],dst[8],seen].join()
        , "stop.js");
        try std.testing.expectEqualStrings("2,14,8,9,1", value.bytes());
    }
}

test "direct calls preserve captures, tail transfers, handlers and changed targets" {
    if (!jit_supported) return error.SkipZigTest;
    var engine = try Engine.init(std.testing.allocator, .{ .jit = .optimized, .max_call_depth = 12 });
    defer engine.deinit();
    const result = try engine.eval(
        \\"use strict";
        \\function recur(k,total){return k===0?total:recur(k-1,total+k)}
        \\function make(base){
        \\  let i=base;
        \\  return function(k){
        \\    if(k<0)throw i;
        \\    ++i;
        \\    return recur(k,i);
        \\  };
        \\}
        \\function run(f,n){try{return f(n)+1}catch(e){return "threw "+e}}
        \\const p=make(2), q=make(9);
        \\[run(p,200),run(q,10),run(q,-1),run(p,-1),run(x=>x*2,7)].join()
    , "direct.js");
    try std.testing.expectEqualStrings("20104,66,threw 10,threw 3,15", result.bytes());
    try std.testing.expect(engine.stats.direct_calls >= 4);
    try std.testing.expect(engine.stats.tail_calls >= 2);
    try std.testing.expectEqual(0, engine.register_top);
    try std.testing.expectEqual(0, engine.call_depth);
}

test "strict mutual tail calls use a bounded stack and retain argument values" {
    var instance = try Engine.init(std.testing.allocator, .{ .max_call_depth = 8 });
    defer instance.deinit();
    const value = try instance.eval(
        \\"use strict";
        \\function left(n, x) {return n===0?x:right(n-1,x+n)}
        \\function right(n,x) {return left(n-1,x+n)}
        \\left(10000,0);
    , "tail.js");
    try std.testing.expectEqual(50005000.0, value.asNum());
    try std.testing.expectEqual(10000, instance.stats.tail_calls);
}

test "arrow constructors, eval closures and cached template identities survive collection" {
    var instance = try Engine.init(std.testing.allocator, .{});
    defer instance.deinit();
    _ = try instance.eval(
        \\function tag(s){return s}
        \\function site(){return tag`a${1}b`}
        \\function factory(n){return eval("let x=n;()=>++x")}
        \\const a=factory(1),b=factory(5),t=site();
        \\let capture;
        \\class A{constructor(x){this.x=x}}
        \\class B extends A{constructor(){capture=()=>this;(()=>super(7))()}}
        \\const obj=new B;
    , "sites.js");
    try instance.collect();
    const value = try instance.eval("[site()===t,Object.isFrozen(t.raw),a(),b(),a(),capture()===obj,obj.x].join()", "again.js");
    try std.testing.expectEqualStrings("true,true,2,6,3,true,7", value.bytes());
}

test "long microtask chains retain only the active job and pending callbacks" {
    var engine = try Engine.init(std.testing.allocator, .{ .gc_interval = 107 });
    defer engine.deinit();
    const result = try engine.eval(
        \\let n = 0, seen = 0;
        \\function tick() {
        \\  if (++n < 8000) queueMicrotask(tick);
        \\}
        \\queueMicrotask(tick);
        \\Promise.resolve().then(() => { seen = n; });
        \\({done: true})
    , "queued.js");
    try std.testing.expect(result.isObject());
    try std.testing.expect(engine.jobs.buffer.len < 64);
    try std.testing.expectEqual(0, engine.jobs.len);
    try std.testing.expectEqual(8000, (try engine.eval("seen === 1 && n", "check.js")).asNum());
}

test "a failed job leaves already queued and newly queued reactions in FIFO order" {
    var engine = try Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    try std.testing.expectError(error.Exception, engine.eval(
        \\let order = [];
        \\queueMicrotask(() => {
        \\  order.push(1);
        \\  Promise.resolve(3).then(n => order.push(n));
        \\  for (let n = 4; n < 128; n++) queueMicrotask(() => order.push(n));
        \\  throw "stop";
        \\});
        \\Promise.resolve(2).then(n => order.push(n));
    , "enqueue.js"));
    try std.testing.expectEqualStrings("stop", @import("promises.zig").takeException(&engine).bytes());
    try std.testing.expectEqual(126, engine.jobs.len);
    try engine.collect();
    try engine.drainJobs();
    const ordered = try engine.eval("order.length === 127 && order.every((n, i) => n === i + 1)", "order.js");
    try std.testing.expect(ordered.is(Value.yes));
}

test "weak handles clear before finalization and unregister cancels queued cleanup" {
    var vm_instance = try Engine.init(std.testing.allocator, .{});
    defer vm_instance.deinit();
    const value = try vm_instance.eval(
        \\const log=[], registry=new FinalizationRegistry(v=>log.push(v.label)), token={};
        \\function make(){
        \\ const a={}, b=Symbol("second");
        \\ registry.register(a,{label:"first"});
        \\ registry.register(b,{label:"second"},token);
        \\ return [new WeakRef(a),new WeakRef(b)];
        \\}
        \\const refs=make();
        \\refs.every(r=>r.deref()!==undefined);
    , "weak.js");
    try std.testing.expect(value.is(Value.yes));
    try vm_instance.collect();
    try std.testing.expectEqual(1, vm_instance.finalizers.items.len);
    try std.testing.expectEqual(0, vm_instance.jobs.len);
    const done = try vm_instance.eval("registry.unregister(token)&&refs.every(r=>r.deref()===undefined)", "check.js");
    try std.testing.expect(done.is(Value.yes));
    try std.testing.expectEqualStrings("first", (try vm_instance.eval("log.join()", "held.js")).bytes());
    try vm_instance.collect();
    try std.testing.expectEqual(0, vm_instance.finalizers.items.len);
    try std.testing.expectEqual(0, vm_instance.jobs.len);
}

test "decorator initializers compose, auto-accessors have private storage and metadata" {
    var instance = try Engine.init(std.testing.allocator, .{});
    defer instance.deinit();
    const result = try instance.eval(
        \\let log=[],add;
        \\function field(v,c) {c.metadata.key=c.name; add=c.addInitializer; add(function(){log.push(this.x)});return x=>x*4}
        \\function plus(v,c){return x=>x+3}
        \\function method(fn,c){c.addInitializer(()=>log.push('method'));return function(){return fn.call(this)+1}}
        \\function acc({get}){return {get(){return get.call(this)*2},init(value){return value+1}}}
        \\function cls(C,ctx){ctx.addInitializer(()=>log.push("class"))}
        \\@cls class A { @field @plus x=2; @acc accessor y=3; @method f(){return this.x+this.y} }
        \\const a=new A; log.push(a.f(),A[Symbol.metadata].key);
        \\try{add(()=>{})}catch(e){log.push(e.name)}
        \\try{Object.getOwnPropertyDescriptor(A.prototype,"y").get.call({})}catch(e){log.push(e.name)}
        \\log.join();
    , "classes.js");
    try std.testing.expectEqualStrings("class,method,11,20,x,TypeError,TypeError", result.bytes());
}

test "a shared block outlives its original wrapper and supports atomic updates across engines" {
    const block = blk: {
        var owner = try Engine.init(std.testing.allocator, .{});
        defer owner.deinit();
        break :blk try owner.shareBuffer(try owner.eval("new SharedArrayBuffer(4,{maxByteLength:8})", "share.js"));
    };
    defer block.release();
    const Worker = struct {
        fn run(shared: *SharedBuffer, success: *bool) void {
            var instance = Engine.init(std.heap.smp_allocator, .{}) catch return;
            defer instance.deinit();
            const wrapper = instance.importSharedBuffer(shared) catch return;
            instance.put(instance.globalObject(), "buffer", wrapper) catch return;
            _ = instance.eval(
                \\const view = new Int32Array(buffer);
                \\for(let i=0;i<4000;i++) Atomics.add(view,0,1);
                \\buffer.grow(8);
                \\Atomics.store(view,1,42);
            , "worker.js") catch return;
            success.* = true;
        }
    };
    var instance = try Engine.init(std.testing.allocator, .{});
    defer instance.deinit();
    try instance.put(instance.globalObject(), "buffer", try instance.importSharedBuffer(block));
    _ = try instance.eval("const view = new Int32Array(buffer);", "main.js");
    var success = false;
    {
        const worker = try std.Thread.spawn(.{ .stack_size = 16 * 1024 * 1024 }, Worker.run, .{ block, &success });
        defer worker.join();
        _ = try instance.eval("for(let i=0;i<4000;i++) Atomics.add(view,0,1);", "main.js");
    }
    try std.testing.expect(success);
    try std.testing.expectEqualStrings("8,8000,42", (try instance.eval("[view.byteLength,...view].join()", "result.js")).bytes());
}

test "async atomics preserve FIFO order across collections, time out, and respect nonblocking agents" {
    var instance = try Engine.init(std.testing.allocator, .{ .can_block = false, .io = std.testing.io });
    defer instance.deinit();
    _ = try instance.eval(
        \\const view=new Int32Array(new SharedArrayBuffer(8)),log=[];
        \\try { Atomics.wait(view,0,0,0); } catch(e) { log.push(e.name); }
        \\for(let i=0;i<3;i++) Atomics.waitAsync(view,0,0).value.then(s=>log.push(i+s));
        \\log.push(Atomics.notify(view,0,2));
    , "queue.js");
    try instance.collect();
    _ = try instance.eval("Atomics.waitAsync(view,1,0,1).value.then(s=>log.push(s))", "timeout.js");
    while (instance.hasPendingTimers()) try instance.waitForEvents(100);
    try std.testing.expectEqualStrings("TypeError,2,0ok,1ok,timed-out", (try instance.eval("log.join()", "result.js")).bytes());
    try std.testing.expectEqual(1, instance.waiters.items.len);
}

test "date offset and local fields use the same historical zone precision" {
    var instance = try Engine.init(std.testing.allocator, .{ .time_zone = "America/Costa_Rica", .io = std.testing.io });
    defer instance.deinit();
    try std.testing.expect((try instance.eval("const d=new Date(1899,11); d.getTime()-d.getTimezoneOffset()*60000===Date.UTC(1899,11)", "zone.js")).is(Value.yes));
}

test "collector reclaims discarded source units and protects released code used by closures" {
    var vm1 = try Engine.init(std.testing.allocator, .{ .threshold = 2 });
    defer vm1.deinit();
    const code = try vm1.compile(
        \\(function(a) { return (b) => a+b; })(20)
    , "host.js");
    try vm1.collect();
    const closure = try vm1.run(code);
    try vm1.retain(closure);
    vm1.releaseCode(code);
    for (0..32) |i| {
        var buf: [64]u8 = undefined;
        const src = try std.fmt.bufPrint(&buf, "1+{d}", .{i});
        _ = try vm1.eval(src, "repeated.js");
        try vm1.collect();
        try std.testing.expectEqual(1, vm1.programs.items.len);
    }
    try std.testing.expect((try vm1.call(closure, Value.undef, &.{Value.int(22)})).is(Value.int(42)));
    vm1.release(closure);
    try vm1.collect();
    try std.testing.expectEqual(0, vm1.programs.items.len);
    try std.testing.expectEqual(33, vm1.stats.programs_freed);
    try std.testing.expectEqual(0, vm1.stats.program_bytes);
    try std.testing.expectError(error.SyntaxError, vm1.eval("if(x {", "bad.js"));
    try vm1.collect();
    try std.testing.expect(std.mem.find(u8, vm1.diagnostic.message, "Expected") != null);
}

test "literal strings, patterns, named bindings and arbitrary eval closures survive unit collection" {
    var vm1 = try Engine.init(std.testing.allocator, .{ .threshold = 2 });
    defer vm1.deinit();
    _ = try vm1.eval("let longLivedName = 123;", "lexical.js");
    try vm1.collect();
    try std.testing.expectEqual(0, vm1.programs.items.len);
    _ = try vm1.eval("var pattern=/ab+c/g;", "pattern.js");
    _ = try vm1.eval("var str='abbc';", "str.js");
    _ = try vm1.eval(
        \\var saved=(function(a){return eval("()=>a + longLivedName")})(5);
        \\var gen=Function("return 7");
        \\var template=()=>((x)=>x)`value`;
    , "dynamic.js");
    const template = try vm1.eval("template()", "identity.js");
    try vm1.retain(template);
    for (0..4) |i| {
        _ = try vm1.eval("pattern.lastIndex=0; [pattern.test(str),saved(),gen()].join()", "use.js");
        try vm1.collect();
        try std.testing.expectEqualStrings("true,128,7", vm1.last_result.bytes());
        try std.testing.expect((try vm1.eval("template()", "identity.js")).is(template));
        if (i == 0) vm1.release(template);
    }
    _ = try vm1.eval("pattern=str=saved=gen=template=null;", "release.js");
    try vm1.collect();
    // RegExp.input still exposes the last successful match's subject.
    try std.testing.expectEqual(1, vm1.programs.items.len);
    try std.testing.expectEqualStrings("str.js", vm1.programs.items[0].filename);
    _ = try vm1.eval("new RegExp('x').test(String.fromCharCode(120))", "end.js");
    try vm1.collect();
    try std.testing.expectEqual(0, vm1.programs.items.len);
}

test "live inline caches trace target code and keys from other compilation units" {
    var vm1 = try Engine.init(std.testing.allocator, .{ .threshold = 1 });
    defer vm1.deinit();
    _ = try vm1.eval("var invoke=(f,x)=>f(x), lookup=(obj,k)=>obj[k];", "caller.js");
    _ = try vm1.eval("invoke(x=>x+1,42);lookup({answer:1},'answer');", "target.js");
    try vm1.collect();
    _ = try vm1.eval("for(let i=0;i<20;i++){if(invoke(x=>x*2,i)!==i*2) throw 1}", "new.js");
    try vm1.collect();
    const s = try vm1.eval("lookup({answer:7,other:42},'other')", "key.js");
    try std.testing.expect(s.is(Value.int(42)));
    _ = try vm1.eval("lookup=invoke=null", "end.js");
    try vm1.collect();
    try std.testing.expectEqual(0, vm1.programs.items.len);
}

test "timer roots cover active arguments, pending callbacks and async collection" {
    var machine = try Engine.init(std.testing.allocator, .{ .io = std.testing.io });
    defer machine.deinit();
    var shell = Shell{ .started = std.Io.Clock.awake.now(std.testing.io), .expose_gc = true };
    defer shell.deinit(&machine);
    try shell.install(&machine);
    const n = machine.retained.items.len;
    _ = try machine.eval(
        \\let sum = 0, runs = 0, collected = false;
        \\(function () {
        \\  const ids = [];
        \\  for (let i = 0; i < 96; ++i) {
        \\    ids.push(setTimeout((v, w) => {
        \\      if (i % 16 === 0) gc();
        \\      sum += v.i + w[0] + i;
        \\    }, 0, {i}, [i]));
        \\  }
        \\  for (let i = 1; i < ids.length; i += 2) clearTimeout(ids[i]);
        \\  gc({execution: "async"}).then(() => collected = true);
        \\  const id = setInterval(function (extra) {
        \\    gc();
        \\    runs += extra.n;
        \\    queueMicrotask(() => { clearInterval(id); gc(); });
        \\  }, 0, {n: 7});
        \\})();
    , "timer-roots.js");
    try std.testing.expectEqual(n, machine.retained.items.len);
    try machine.collect();
    try shell.runEvents(&machine);
    try std.testing.expectEqual(0, shell.timers.count());
    try std.testing.expect(machine.native_roots == null);
    try std.testing.expectEqual(n, machine.retained.items.len);
    const result = try machine.eval("[sum, runs, collected].join()", "result.js");
    try std.testing.expectEqualStrings("6768,7,true", result.bytes());
}

test "shell retains scheduled callbacks and roots until microtask checkpoints" {
    var machine = try Engine.init(std.testing.allocator, .{ .io = std.testing.io, .track_rejections = true });
    defer machine.deinit();
    var shell = Shell{ .started = std.Io.Clock.awake.now(std.testing.io) };
    defer shell.deinit(&machine);
    try shell.install(&machine);
    _ = try machine.eval(
        \\let log=[];
        \\Promise.resolve().then(()=>log.push(0));
        \\const first=setTimeout(()=>log.push("cancelled"),0);
        \\clearTimeout(first);
        \\setTimeout(obj=>{log.push(obj.k);queueMicrotask(()=>log.push(2));},0,{k:1});
        \\const interval=setInterval(()=>{log.push(3);clearInterval(interval)},0);
        \\const p=Promise.reject("caught");
        \\setTimeout(()=>p.catch(()=>log.push(4)),0);
        \\globalThis.onerror=(msg,src,line,col,e)=>{log.push(e.message);return true};
        \\setTimeout(()=>{throw new Error("ok")},0);
        \\const other=Realm.create();
        \\Realm.eval(other, "setTimeout(()=>{globalThis.x=Realm.current()},0)");
    , "events.js");
    try machine.collect();
    try shell.runEvents(&machine);
    try std.testing.expect(machine.takeUnhandledRejection() == null);
    const result = try machine.eval("log.concat(Realm.eval(other,'x')).join(',')", "result.js");
    try std.testing.expectEqualStrings("0,1,2,3,4,ok,1", result.bytes());
    _ = try machine.eval("Promise.resolve().then(()=>{throw {code:42}})", "failure.js");
    try machine.collect();
    const reason = machine.takeUnhandledRejection().?;
    try std.testing.expectEqual(@as(f64, 42), (try machine.get(reason, "code")).asNum());
    try std.testing.expect(machine.takeUnhandledRejection() == null);
    try std.testing.expectError(error.Terminated, machine.eval("try{quit(7)}catch(e){throw e}", "quit.js"));
    try std.testing.expectEqual(@as(?u8, 7), shell.exit_code);
}

test "literal arrays detach on mutation and keep source constants alive across GC" {
    for ([_]JitMode{ .off, .baseline, .auto, .optimized }) |mode| {
        if (!jit_supported and mode != .off) continue;
        var engine = try Engine.init(std.testing.allocator, .{ .jit = mode, .threshold = 2 });
        defer engine.deinit();
        _ = try engine.eval(
            \\function make(){return [11,22,33,44,55]}
            \\function set(a,v){a[1]=v}
            \\function fill(a){for(let i=0;i<a.length;i++) a[i]=i}
            \\let untouched=make();
            \\for(let i=0;i<50;i++){
            \\    set(make(),i);
            \\    fill(make());
            \\}
            \\let a=make(),b=make(),c=make(),d=make(),e=make();
            \\a[1]=9; delete b[1]; c.length=1; c.length=3;
            \\Object.defineProperty(d,"0",{get(){return -1}});
            \\Object.freeze(e);set(e,77);
            \\let hold=eval("['value', , true,null]");
        , "cow.js");
        try engine.collect();
        const result = try engine.eval("[untouched,a,b,c,d,e,hold].join('/');", "check.js");
        try std.testing.expectEqualStrings("11,22,33,44,55/11,9,33,44,55/11,,33,44,55/11,,/-1,22,33,44,55/11,22,33,44,55/value,,true,", result.bytes());
    }
}

test "ordinary slots expand, change descriptors, and retain the ordering of deleted and re-added keys" {
    var engine = try Engine.init(std.testing.allocator, .{ .threshold = 1 });
    defer engine.deinit();
    _ = try engine.eval(
        \\function read(o){return o.k0.value+o.k1}
        \\function write(o,n){o.k1=n}
        \\function create(){return {k0:{value:7},k1:3}}
        \\let a=create(), b=create();
        \\for(let i=0;i<80;i++){
        \\    write(a,i);if(read(a)!==7+i)throw i;
        \\    a["n"+i]={value:i};
        \\}
        \\delete a.k1;
        \\Object.defineProperty(a,'k1',{get(){return 37},enumerable:true});
        \\Object.freeze(b);
        \\write(b,42);
    , "layout.js");
    try engine.collect();
    const result = try engine.eval("[read(a),read(b),a.n79.value,Object.keys(a).at(-1)].join(',')", "read.js");
    try std.testing.expectEqualStrings("44,10,79,k1", result.bytes());
}

test "long concatenations preserve shared prefixes, branches and UTF-16 indexes after collection" {
    for ([_]JitMode{ .off, .baseline, .auto, .optimized }) |mode| {
        if (!jit_supported and mode != .off) continue;
        var engine = try Engine.init(std.testing.allocator, .{ .jit = mode, .threshold = 2 });
        defer engine.deinit();
        _ = try engine.eval(
            \\let prefix="🙂".repeat(65);
            \\let value=prefix+"a", more=value.concat("b");
            \\let branch=value+"xyz";
            \\for(let i=0;i<256;i++)more+="🏔";
            \\let first=more[511];
            \\value=null;
        , "grow.js");
        try engine.collect();
        const result = try engine.eval(
            \\let copy=prefix.concat("new");
            \\[copy.slice(-4).charCodeAt(0),prefix.length,branch.slice(-4),more.length,
            \\ more.slice(130,134), first===more.at(511),more.codePointAt(512)].join('/')
        , "check.js");
        try std.testing.expectEqualStrings("56898/130/axyz/644/ab🏔/true/127956", try engine.valueText(engine.temp(), result));
    }
}

test "console routes errors, converts arguments before writing, and releases timer labels" {
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var errors = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer errors.deinit();
    var machine = try Engine.init(std.testing.allocator, .{ .output = &output.writer, .error_output = &errors.writer });
    defer machine.deinit();
    _ = try machine.eval(
        \\try {console.assert(false,"bad",{toString(){throw 3}})} catch(e) {print(e)}
        \\print(123n,Symbol('message'));
        \\printErr('warn');
        \\console.error('error',4);
        \\console.time('start');console.timeEnd('start');console.time('active');
    , "console.js");
    try std.testing.expect(std.mem.startsWith(u8, output.written(), "3\n123 message\nconsole.timeEnd: start, "));
    try std.testing.expectEqualStrings("warn\nconsole.error: error 4\n", errors.written());
    try std.testing.expectEqual(1, machine.realm.console.timers.count());
}

test "string and Math intrinsics in register loops check descriptors and primitive arguments" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer e.deinit();
    const result = try e.eval(
        \\function scan(s){let t=0;for(let i=0;i<s.length;i++) t+=s.charCodeAt(i)+s.codePointAt(i);return t}
        \\function calc(a,b){
        \\    let x=0;
        \\    for(let i=0;i<a.length;i++)x+=Math.imul(Math.sqrt(a[i]),Math.max(b,Math.floor(i/2)));
        \\    return x;
        \\}
        \\const a=[1,4,9,16,25,36];
        \\const out=[scan("abcd"),calc(a,1),scan("🙂")];
        \\let calls=0;
        \\const original=Math.sqrt;
        \\Object.defineProperty(Math,"sqrt",{get(){calls++;return original}});
        \\out.push(calc(a,1),calls);
        \\String.prototype.charCodeAt=function(){calls++;return 1};
        \\out.push(scan("ab"),calls);
        \\out.join("/")
    , "intrinsics.js");
    try std.testing.expectEqualStrings("788/32/297731/32/6/197/8", result.bytes());
    try std.testing.expect(e.stats.inline_sites >= 6);
    try std.testing.expect(e.stats.inline_hits >= 32);
    try std.testing.expect(e.stats.register_loop_entries >= 2);
}

test "parallel array indexes, captured bounds and multiple stores resume without replay" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer e.deinit();
    const result = try e.eval(
        \\function make(n,delta){
        \\    return function(a,b,c){
        \\        let j=1;
        \\        for(let i=0;i<n;i++){
        \\            a[i]+=delta;
        \\            b[i]=a[i]+c[j++]+c[j-1];
        \\        }
        \\        return j;
        \\    }
        \\}
        \\let a=Array(10).fill(0),b=a.slice(),c=Array(12).fill(9),reads=0;
        \\Object.defineProperty(c,6,{get(){reads++;return 1}});
        \\let pos=make(10,1)(a,b,c);
        \\let out=[pos,a.join(""),b[5],b[7],reads];
        \\let x=Array(6).fill(1);
        \\make(5,2)(x,x,x);
        \\out.push(x.join(""));
        \\out.join("/")
    , "stores.js");
    try std.testing.expectEqualStrings("11/1111111111/3/19/2/555551", result.bytes());
    try std.testing.expect(e.stats.register_loop_entries >= 2);
}

test "numeric array callbacks run as register loops and discard speculative results on a guard miss" {
    if (!jit_supported) return error.SkipZigTest;
    var engine = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer engine.deinit();
    const value = try engine.eval(
        \\const a=[0,1,2,3,4,5,6,7,8,9,10,11];
        \\function total(k){
        \\    return a.map(x=>x+k).filter(x=>(x&1)===0).reduce((s,x,i)=>s+x+i,0);
        \\}
        \\let calls=0;
        \\const add=x=>x+2;
        \\let first=total(1), second=total(2);
        \\let ascending=a.map((x,i)=>x===i);
        \\const ans=a.reduce((x,y)=>x+y);
        \\a[9]={valueOf(){calls++;return 20}};
        \\const changed=a.map(add);
        \\delete a[9];
        \\const hole=a.map(add);
        \\[first,second,ascending.every(Boolean),ans,changed[9],calls,9 in hole].join();
    , "array-callbacks.js");
    try std.testing.expectEqualStrings("57,57,true,66,22,1,false", value.bytes());
    try std.testing.expectEqual(6, engine.stats.callback_loops);
    try std.testing.expectEqual(71, engine.stats.callback_items);
    try std.testing.expectEqual(0, engine.stats.interpreted_entries);
}

test "collection compaction retains iterators across a tracing collection" {
    var engine = try Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    _ = try engine.eval(
        \\const m=new Map();
        \\for(let i=0;i<200;i++)m.set(i,i);
        \\let keys=m.keys();
        \\for(let i=0;i<20;i++)keys.next();
    , "collection-create.js");
    try engine.collect();
    const result = try engine.eval(
        \\for(let i=0;i<160;i++)m.delete(i);
        \\m.set(250,'ok');
        \\[keys.next().value,m.size].join();
    , "collection-mutate.js");
    try std.testing.expectEqualStrings("160,41", result.bytes());
    _ = try engine.eval("keys=null;", "collection-release.js");
    try engine.collect();
    const final_result = try engine.eval("m.set(300,1); m", "collection-compact.js");
    const obj = @import("heap.zig").Object.from(final_result);
    try std.testing.expectEqual(84, obj.itemSlice().len);
}

test "numeric loops project object fields across different shapes and stop before getters" {
    if (!jit_supported) return error.SkipZigTest;
    var engine = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer engine.deinit();
    const value = try engine.eval(
        \\function score(rows,out) {
        \\    let s=0;
        \\    for(let i=0;i<rows.length;i++){
        \\        const point=rows[i];
        \\        let x=point.x;
        \\        const y=point.y;
        \\        if(x>3)x+=y;
        \\        const result=x+y;
        \\        out[i]=result;
        \\        s+=result;
        \\    }
        \\    return s;
        \\}
        \\let rows=Array.from({length:80},(_,i)=>i%2?{x:i,y:1}:{k:true,y:1,x:i});
        \\let out=Array(80).fill(0), calls=0;
        \\const a=score(rows,out),b=score(rows,out);
        \\rows[54]={get x(){calls++;return 1},y:2};
        \\const c=score(rows,out);
        \\[a,b,c,out[54],calls].join()
    , "point.js");
    try std.testing.expectEqualStrings("3316,3316,3263,3,1", value.bytes());
    try std.testing.expect(engine.stats.register_loop_entries >= 3);
    try std.testing.expect(engine.stats.element_hits >= 400);
}

test "polymorphic native caches keep four independent object offsets" {
    if (!jit_supported) return error.SkipZigTest;
    var engine = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer engine.deinit();
    const value = try engine.eval(
        \\const rows=[{x:1},{a:2,x:2},{a:1,b:3,x:3},{a:2,b:1,c:3,x:4}];
        \\function bump(o) {return ++o.x}
        \\let s=0;
        \\for(let i=0;i<100;i++)s+=bump(rows[i%4]);
        \\s;
    , "shapes.js");
    try std.testing.expectEqual(1550.0, value.asNum());
    try std.testing.expect(engine.stats.property_hits >= 192);
}

test "shell file access, interactive input and opt-in output use the configured directory" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.writeFile(io, .{ .sub_path = "code.js", .data = "var result=40+2;" });
    try dir.dir.writeFile(io, .{ .sub_path = "invalid.js", .data = "var = ;" });
    var input = std.Io.Reader.fixed("hello\r\n\n🌿");
    var output = std.Io.Writer.Allocating.init(a);
    defer output.deinit();
    var machine = try Engine.init(a, .{ .io = io, .output = &output.writer });
    defer machine.deinit();
    var shell = Shell{ .started = std.Io.Clock.awake.now(io), .file_dir = dir.dir, .input = &input, .allow_write = true };
    defer shell.deinit(&machine);
    try shell.install(&machine);
    const result = try machine.eval(
        \\const log=[readline(),readline(),readline(),typeof readline()];
        \\load("code.js");
        \\log.push(result,d8.file.exists("code.js"),d8.file.exists("missing"));
        \\write("answer",result);print("!");
        \\try{d8.file.execute("invalid.js")}catch(e){log.push(e.name)}
        \\writeFile("file.bin",new Uint8Array([5,6,7,8]).subarray(1,3));
        \\log.push(new Uint8Array(readbuffer("file.bin")).join(),
        \\         read("file.bin","binary").byteLength,read("code.js"));
        \\log.join("|")
    , "files.js");
    try std.testing.expectEqualStrings("hello||🌿|undefined|42|true|false|SyntaxError|6,7|2|var result=40+2;", try machine.valueText(machine.temp(), result));
    try std.testing.expectEqualStrings("answer 42!\n", output.written());
}

test "shell realm lifecycle, retained shared values, performance marks and animation callbacks" {
    const io = std.testing.io;
    var machine = try Engine.init(std.testing.allocator, .{ .io = io });
    defer machine.deinit();
    var shell = Shell{ .started = std.Io.Clock.awake.now(io) };
    defer shell.deinit(&machine);
    try shell.install(&machine);
    _ = try machine.eval(
        \\const r=Realm.createAllowCrossRealmAccess();
        \\Realm.shared=[Realm.eval(r,"Realm.current()"),typeof writeFile];
        \\Realm.eval(r,"var x=1");
        \\Realm.navigateSameOrigin(r);
        \\Realm.shared.push(Realm.eval(r,"typeof x"));
        \\const gone=Realm.create();Realm.dispose(gone);
        \\try{Realm.eval(gone,"1")}catch(e){Realm.shared.push(e.name)}
        \\const m=performance.mark("hello");
        \\Realm.shared.push(m.entryType,performance.measure("same","hello","hello").duration);
        \\cancelAnimationFrame(requestAnimationFrame(()=>Realm.shared.push("cancelled")));
        \\requestAnimationFrame(time=>Realm.shared.push(typeof time));
        \\Realm.switch(r);
    , "switch.js");
    try machine.collect();
    try shell.runEvents(&machine);
    const result = try machine.eval("Realm.shared.concat(Realm.current()).join()", "other.js");
    try std.testing.expectEqualStrings("1,undefined,undefined,Error,mark,0,number,1", result.bytes());
}

test "structured clone preserves identity, sparse entries and view tracking, and transfers atomically" {
    const io = std.testing.io;
    var machine = try Engine.init(std.testing.allocator, .{ .io = io });
    defer machine.deinit();
    var shell = Shell{ .started = std.Io.Clock.awake.now(io) };
    defer shell.deinit(&machine);
    try shell.install(&machine);
    const result = try machine.eval(
        \\const b=new ArrayBuffer(4,{maxByteLength:20}), v=new Uint8Array(b,1);
        \\v[1]=42;
        \\const a=[v,,b,v,new Map(),new Set(),-123456789123456789123456789n,"\ud800🤖"];
        \\a[4].set(a,v);a[5].add(a);a.extra=new TypeError("loop",{cause:a});
        \\let attempts=0;
        \\try{structuredClone(a,{transfer:[b,b]})}catch{if(!b.detached)attempts++}
        \\try{structuredClone({x:()=>{}},{transfer:[b]})}catch{if(!b.detached)attempts++}
        \\const copy=structuredClone(a,{transfer:[b]});
        \\const c=d8.serializer.deserialize(d8.serializer.serialize(copy));
        \\c[2].resize(11);
        \\[attempts,b.detached,c[0].length,c[0][1],c[0]===c[3],c[0].buffer===c[2],
        \\ 1 in c,c[4].get(c)===c[0],c[5].has(c),c[6]===a[6],c[7]===a[7],
        \\ c.extra instanceof TypeError,c.extra.cause===c].join();
    , "clone.js");
    try std.testing.expectEqualStrings("2,true,10,42,true,true,false,true,true,true,true,true,true", result.bytes());
}

test "worker isolates, shared blocks, message order and a microtask checkpoint after each event" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const io = std.testing.io;
    var machine = try Engine.init(std.testing.allocator, .{ .io = io });
    defer machine.deinit();
    var shell = Shell{ .started = std.Io.Clock.awake.now(io) };
    defer shell.deinit(&machine);
    try shell.install(&machine);
    _ = try machine.eval(
        \\const result=[], shared=new Int32Array(new SharedArrayBuffer(4));
        \\const w=new Worker(function(n) {
        \\  postMessage("ready");
        \\  onmessage=({data:m})=>{
        \\    Atomics.add(m.shared,0,n);
        \\    m.bytes[0]+=n;
        \\    postMessage(m,[m.bytes.buffer]);
        \\    postMessage(m.bytes.byteLength);
        \\    close();
        \\  };
        \\},{type:"function",arguments:[9]});
        \\result.push(w.getMessage());
        \\const msg={shared,bytes:new Uint8Array([33])};msg.self=msg;
        \\w.postMessage(msg,[msg.bytes.buffer]);
        \\result.push(msg.bytes.byteLength);
        \\w.onmessage=({data:m})=>{
        \\  result.push(typeof m==="object" ? m.self===m && m.bytes[0] : m);
        \\  Promise.resolve().then(()=>result.push("job"));
        \\};
    , "workers.js");
    try machine.collect();
    try shell.runEvents(&machine);
    const result = try machine.eval("w.terminateAndWait();result.concat(Atomics.load(shared,0)).join()", "reply.js");
    try std.testing.expectEqualStrings("ready,0,42,job,0,job,9", result.bytes());
}

test "workers continue after exceptions and stop during blocking waits" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const io = std.testing.io;
    var machine = try Engine.init(std.testing.allocator, .{ .io = io });
    defer machine.deinit();
    var shell = Shell{ .started = std.Io.Clock.awake.now(io) };
    defer shell.deinit(&machine);
    try shell.install(&machine);
    const result = try machine.eval(
        \\const w=new Worker(function(){
        \\  onerror=()=>{throw Error("handler")};
        \\  onmessage=({data})=>{
        \\    if(data===0)throw Error("bad");
        \\    postMessage(data.answer);
        \\    Atomics.wait(new Int32Array(new SharedArrayBuffer(4)),0,0);
        \\  };
        \\  throw Error("initial");
        \\},{type:"function"});
        \\w.postMessage({get answer(){w.postMessage(0);return 42;}});
        \\const r=w.getMessage();
        \\w.terminateAndWait();
        \\w.terminate();
        \\r===42 && w.getMessage()===undefined;
    , "wait.js");
    try std.testing.expect(result.is(Value.yes));
}

test "the short string cache shares content but holds no strong references" {
    var engine = try Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    try engine.collect();
    const baseline = engine.heap.live;
    const a = try engine.str("abc");
    const b = try engine.str("abc");
    try std.testing.expect(a.is(b));
    try engine.retain(a);
    try engine.collect();
    try std.testing.expectEqual(baseline + 1, engine.heap.live);
    try std.testing.expectEqualStrings("abc", a.bytes());
    engine.release(a);
    try engine.collect();
    try std.testing.expectEqual(baseline, engine.heap.live);
    for (engine.heap.small_strings) |cached| try std.testing.expect(cached == null);
    const c = try engine.str("abc");
    try std.testing.expectEqualStrings("abc", c.bytes());
}

test "binary module imports, mutable exported globals and source identities" {
    for ([_]JitMode{ .off, .baseline, .auto, .optimized }) |tier| {
        if (!jit_supported and tier != .off) continue;
        var engine = try Engine.init(std.testing.allocator, .{ .jit = tier, .threshold = 2 });
        defer engine.deinit();
        _ = try engine.compileModule("export function report(x){ globalThis.received=x }", "memory/foo");
        const source = try engine.registerWasmModule(@embedFile("wasm/testdata/simple.wasm"), "memory/simple.wasm");
        const ns = try engine.evalModule(
            \\import source m from "./simple.wasm";
            \\import {add, count, mem} from "./simple.wasm";
            \\import * as ns from "./simple.wasm";
            \\const i = WebAssembly.namespaceInstance(ns);
            \\i.exports.count.value=90;
            \\for (let j=0;j<10;++j) add(j,33);
            \\export const values=[count,ns.count,new Int32Array(mem.buffer)[0],globalThis.received,
            \\  ns===await import(m),i.exports.add===add,m===await import.source("./simple.wasm")].join();
            \\export {m};
        , "memory/main.mjs");
        try engine.collect();
        try std.testing.expect((try engine.get(ns, "m")).is(source));
        try std.testing.expectEqualStrings("100,100,42,42,true,true,true", (try engine.get(ns, "values")).bytes());
        if (tier == .off) try std.testing.expectEqual(0, engine.stats.wasm_entries) else {
            try std.testing.expect(engine.stats.wasm_compilations > 0);
            try std.testing.expect(engine.stats.wasm_entries > 0);
        }
    }
}

test "Wasm optimizer inlines pure calls, swaps and spills live numeric results" {
    for ([_]JitMode{ .off, .baseline, .auto, .optimized }) |tier| {
        if (!jit_supported and tier != .off) continue;
        var engine = try Engine.init(std.testing.allocator, .{ .jit = tier });
        defer engine.deinit();
        const source = try engine.registerWasmModule(@embedFile("wasm/testdata/inline.wasm"), "inline.wasm");
        try engine.builtin(engine.globalObject(), "m", source);
        const result = try engine.eval(
            \\let f=new WebAssembly.Instance(m).exports;
            \\[...f.loop(9999),...f.swap(8n,-7n),...f.wide(-1n,2)].join()
        , "inline.js");
        try std.testing.expectEqualStrings("14997,15000,4999.5,-7,8,0,1,2,3,4,-4611686018427387904,2,4,6,8,10,0", result.bytes());
        if (tier == .optimized) {
            try std.testing.expectEqual(3, engine.stats.wasm_entries);
            try std.testing.expectEqual(0, engine.stats.wasm_interpreter_steps);
            try std.testing.expectEqual(2, engine.stats.wasm_inline_sites);
            try std.testing.expect(engine.stats.wasm_register_values >= 8);
            try std.testing.expectEqual(1, engine.stats.wasm_register_loops);
            try std.testing.expect(engine.stats.wasm_folded >= 2);
        } else if (tier == .auto) {
            try std.testing.expect(engine.stats.wasm_inline_sites >= 1);
            try std.testing.expect(engine.stats.wasm_entries < 100);
        } else try std.testing.expectEqual(0, engine.stats.wasm_inline_sites);
    }
}

test "a Wasm SIMD loop runs in a single native region and checks memory edges" {
    for ([_]JitMode{ .off, .baseline, .optimized }) |tier| {
        if (!jit_supported and tier != .off) continue;
        var engine = try Engine.init(std.testing.allocator, .{ .jit = tier });
        defer engine.deinit();
        const source = try engine.registerWasmModule(@embedFile("wasm/testdata/vector.wasm"), "vector.wasm");
        try engine.builtin(engine.globalObject(), "m", source);
        const result = try engine.eval(
            \\const {mix,read}=new WebAssembly.Instance(m).exports;
            \\mix(10000).join()
        , "vector.js");
        try std.testing.expectEqualStrings("50005001,50005002,50005003,50005004", result.bytes());
        if (tier == .off) {
            try std.testing.expectEqual(0, engine.stats.wasm_entries);
            try std.testing.expect(engine.stats.wasm_interpreter_steps >= 10000);
        } else {
            try std.testing.expectEqual(1, engine.stats.wasm_entries);
            try std.testing.expectEqual(0, engine.stats.wasm_interpreter_steps);
            try std.testing.expect(engine.stats.wasm_simd_instructions >= 9);
        }
        const bounds = try engine.eval(
            \\let traps=0;
            \\for(const address of [65521,-1]){
            \\  try{read(address)}catch(err){if(err instanceof WebAssembly.RuntimeError)++traps}
            \\}
            \\[traps,read(65520)].join()
        , "bounds.js");
        try std.testing.expectEqualStrings("2,0", bounds.bytes());
    }
}

test "active WebAssembly traces caller prefixes and typed current operands" {
    for ([_]JitMode{ .off, .baseline, .optimized }) |tier| {
        if (!jit_supported and tier != .off) continue;
        var engine = try Engine.init(std.testing.allocator, .{ .jit = tier });
        defer engine.deinit();
        const source = try engine.registerWasmModule(@embedFile("wasm/testdata/live.wasm"), "live.wasm");
        try engine.builtin(engine.globalObject(), "m", source);
        const result = try engine.eval(
            \\let id=0;
            \\const [a,b,bits,c,d,e]=new WebAssembly.Instance(m,{env:{create:()=>({id:++id})}}).exports.keep(24000);
            \\[a.id,b.id,BigInt.asUintN(64,bits).toString(16),c.id,d.id,e.id].join()
        , "active.js");
        try std.testing.expectEqualStrings("2,5,fffb000000001234,4,3,1", result.bytes());
        try std.testing.expect(engine.stats.wasm_collections >= 3);
    }
}

test "suspended WebAssembly retains live references and resumes across collections" {
    for ([_]JitMode{ .off, .optimized }) |tier| {
        if (!jit_supported and tier != .off) continue;
        var engine = try Engine.init(std.testing.allocator, .{ .jit = tier });
        defer engine.deinit();
        const source = try engine.registerWasmModule(@embedFile("wasm/testdata/suspend.wasm"), "suspend.wasm");
        try engine.builtin(engine.globalObject(), "m", source);
        _ = try engine.eval(
            \\let seq=0, answer, resume, fail;
            \\let f=new WebAssembly.Instance(m,{env:{
            \\  next:new WebAssembly.Suspending(x=>new Promise((y,n)=>{resume=y;fail=n})),
            \\  create:()=>({id:seq++}),pair:new WebAssembly.Suspending(async()=>[7,8n]),
            \\  js:WebAssembly.JSTag
            \\}}).exports;
            \\WebAssembly.promising(f.mixed)(17).then(([a,b,c,d,e])=>answer=[a.id,b,c.id,d,e].join());
        , "start.js");
        try engine.collect();
        _ = try engine.eval("resume(20)", "step1.js");
        try engine.collect();
        _ = try engine.eval("resume(22)", "step2.js");
        try engine.collect();
        try std.testing.expectEqualStrings("1,42,0,7,8", (try engine.eval("answer", "test.js")).bytes());
        _ = try engine.eval("WebAssembly.promising(f.catch)().then(x=>answer=x);fail('rejected');", "reject.js");
        try std.testing.expectEqualStrings("rejected", (try engine.eval("answer", "test.js")).bytes());
        try std.testing.expectEqual(4, engine.stats.wasm_suspensions);
        try std.testing.expectEqual(4, engine.stats.wasm_resumptions);
        _ = try engine.eval("WebAssembly.promising(f.tail)(3);resume=fail=null;f=null;", "abandon.js");
        try engine.collect();
    }
}

test "cloning shared linear memories preserves aliasing and growth" {
    const io = std.testing.io;
    var engine = try Engine.init(std.testing.allocator, .{ .io = io });
    defer engine.deinit();
    var shell = Shell{ .started = std.Io.Clock.awake.now(io) };
    defer shell.deinit(&engine);
    try shell.install(&engine);
    const module = try engine.registerWasmModule(@embedFile("wasm/testdata/simple.wasm"), "simple.wasm");
    try engine.builtin(engine.globalObject(), "mod", module);
    const v = try engine.eval(
        \\let m=new WebAssembly.Memory({initial:1,maximum:5,shared:true});
        \\const v=new Uint32Array(m.buffer), b=m.buffer;
        \\const [buf,copy,view,again,x,y]=structuredClone([b,m,v,m,mod,mod]);
        \\const alias=buf===copy.buffer && buf===view.buffer && again===copy;
        \\const size=copy.grow(1);
        \\const growable=structuredClone(m.toResizableBuffer());
        \\growable.grow(3*65536);
        \\Atomics.store(view,0,42);
        \\[alias,size,b.byteLength,copy.buffer.byteLength,m.buffer.byteLength,v[0],
        \\  x===y,x!==mod,WebAssembly.Module.exports(x).length].join();
    , "clone.js");
    try std.testing.expectEqualStrings("true,1,65536,196608,196608,42,true,true,3", v.bytes());
}

test "structured stack traces are lazy, respect strict frames and include Wasm byte offsets" {
    var engine = try Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const src = try engine.registerWasmModule(@embedFile("wasm/testdata/simple.wasm"), "simple.wasm");
    try engine.builtin(engine.globalObject(), "mod", src);
    _ = try engine.eval(
        \\let calls=0;
        \\function here(){"use strict"; throw Error("bad");}
        \\const {add}=new WebAssembly.Instance(mod,{foo:{report:here}}).exports;
        \\function invoke(){return add(4,5)}
        \\let ex;
        \\try { invoke() } catch(e){ex=e}
    , "frames.js");
    try engine.collect();
    const result = try engine.eval(
        \\Error.prepareStackTrace=(err,frames)=>{ ++calls;return frames; };
        \\const frames=ex.stack, same=frames===ex.stack;
        \\const wasm=frames[1];
        \\function top(){let obj={};Error.captureStackTrace(obj,top);return obj;}
        \\const cap=top();
        \\Error.stackTraceLimit=0;
        \\const empty=Error().stack;
        \\[same,frames.map(f=>f.getFunctionName()).join(),wasm.getPosition()>0,
        \\  wasm.getLineNumber(),wasm.toString().includes('wasm-function[1]'),
        \\  frames[2].getThis()===undefined,frames[2].getFunction()===undefined,
        \\  cap.stack.length,empty.length,calls].join();
    , "format.js");
    try std.testing.expectEqualStrings("true,here,f,invoke,,true,2,true,true,true,1,0,3", result.bytes());
}

test "wide integer loops commit all carried locals before a signed overflow exit" {
    if (!jit_supported) return error.SkipZigTest;
    var engine = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer engine.deinit();
    const result = try engine.eval(
        \\function tally(x,y,n){
        \\    let i=0;
        \\    for(;i<n;i++){y++;x+=2n;}
        \\    return [i,x,y];
        \\}
        \\const top=1n<<255n;
        \\const [i,x,y]=tally(top-9n,10n,20);
        \\[i,x-top,y,...tally(-5n,8n,16)].join()
    , "carry.js");
    try std.testing.expectEqualStrings("20,31,30,16,27,24", result.bytes());
    try std.testing.expectEqual(20, engine.stats.bigint_iterations);
    try std.testing.expectEqual(1, engine.stats.bigint_exits);
    try std.testing.expectEqual(2, engine.stats.bigint_loop_entries);
}

test "shifted map keys and ordered deletions survive a native range update" {
    if (!jit_supported) return error.SkipZigTest;
    var engine = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer engine.deinit();
    const result = try engine.eval(
        \\function block(m,k,n){
        \\    for(let i=0;i<n;i++)m.set(i+k,i);
        \\    let total=0;
        \\    for(let j=0;j<n;j++)total+=m.get(j+k);
        \\    return total;
        \\}
        \\const m=new Map(), it=m.keys();
        \\const a=block(m,-50,100),b=block(m,-10,80);
        \\m.delete(-50);m.set(-50,20);m.set(-0,18);
        \\[a,b,m.size,m.get(0),m.get(-50),it.next().value,[...it].at(-1)].join()
    , "shifted-map.js");
    try std.testing.expectEqualStrings("4950,3160,120,18,20,-49,-50", result.bytes());
    try std.testing.expectEqual(180, engine.stats.collection_writes);
    try std.testing.expect(engine.stats.register_loop_entries >= 4);
}

test "conditional object receivers preserve updates and reject aliasing and getters" {
    if (!jit_supported) return error.SkipZigTest;
    var engine = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer engine.deinit();
    const result = try engine.eval(
        \\function step(a,b,n){
        \\    let sum=0;
        \\    for(let i=0;i<n;i++){
        \\        const point=(i&1)===0?a:b;
        \\        point.x+=point.y;
        \\        sum+=point.x;
        \\    }
        \\    return sum;
        \\}
        \\const a={x:1,y:1},b={y:2,x:3};
        \\let hits=0;
        \\const c={x:0,get y(){hits++;return 1}};
        \\[step(a,b,4),a.x,b.x,step(a,a,4),a.x,step(a,c,4),hits].join()
    , "conditional-objects.js");
    try std.testing.expectEqualStrings("17,3,7,22,7,20,2", result.bytes());
    try std.testing.expectEqual(1, engine.stats.register_loop_entries);
}

test "deferred string appends publish their prefix before an observable read" {
    if (!jit_supported) return error.SkipZigTest;
    var engine = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer engine.deinit();
    const result = try engine.eval(
        \\function list(a,out){
        \\    for(let i=0;i<a.length;i++)out.push("v="+a[i]);
        \\    return out.join("+").toUpperCase();
        \\}
        \\let n=0,a=[1,-0,5,8,9],out=[];
        \\Object.defineProperty(a,3,{get(){n+=out.length;out.push("x");return "ß"}});
        \\[list(a,out),n].join();
    , "appends.js");
    try std.testing.expectEqualStrings("V=1+V=0+V=5+X+V=SS+V=9,3", result.bytes());
    try std.testing.expectEqual(3, engine.stats.array_appends);
}

test "escape analysis of matches preserves lastIndex, captures and observable calls" {
    if (!jit_supported) return error.SkipZigTest;
    var engine = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer engine.deinit();
    const result = try engine.eval(
        \\function scan(re,s){
        \\    let m,t=0,n=0;
        \\    while((m=re.exec(s))!==null){
        \\        t+=Number(m[2])+m[1].length;
        \\        n+=m.index;
        \\    }
        \\    return [t,n,m===null,re.lastIndex,RegExp.$1,RegExp.$2].join();
        \\}
        \\const re=/([a-z]+)=(\d+)/g;
        \\const s="aa=15,b=7";
        \\const a=scan(re,s);
        \\let visits=0;
        \\Object.defineProperty(re,"exec",{get(){visits++;return RegExp.prototype.exec}});
        \\[a,scan(re,s),visits].join();
    , "captures.js");
    try std.testing.expectEqualStrings("25,6,true,0,b,7,25,6,true,0,b,7,3", result.bytes());
    try std.testing.expectEqual(1, engine.stats.regexp_loops);
    try std.testing.expectEqual(2, engine.stats.regexp_matches);
}

test "a global binding cache follows its realm and invalidates on lexical and descriptor changes" {
    if (!jit_supported) return error.SkipZigTest;
    var engine = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer engine.deinit();
    const code = try engine.compile("x+=1;x", "increment.js");
    defer engine.releaseCode(code);
    _ = try engine.eval("globalThis.x=4;", "first.js");
    try std.testing.expectEqual(5.0, (try engine.run(code)).asNum());
    try std.testing.expectEqual(6.0, (try engine.run(code)).asNum());
    const other = try engine.createRealm();
    const original = engine.enterRealm(other);
    _ = try engine.eval("let x=25;", "second.js");
    try std.testing.expectEqual(26.0, (try engine.run(code)).asNum());
    _ = engine.enterRealm(original);
    try std.testing.expectEqual(7.0, (try engine.run(code)).asNum());
    _ = try engine.eval("let x=77;", "shadow.js");
    try std.testing.expectEqual(78.0, (try engine.run(code)).asNum());
    try std.testing.expectEqual(7.0, (try engine.get(engine.globalObject(), "x")).asNum());
    _ = try engine.eval("eval('let ignored=3');", "eval.js");
    try std.testing.expectEqual(79.0, (try engine.run(code)).asNum());
    try std.testing.expect(engine.stats.global_hits >= 4);
}

test "typeof reuses initialized globals only while the realm and binding match" {
    if (!jit_supported) return error.SkipZigTest;
    var engine = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer engine.deinit();
    const code = try engine.compile("typeof item", "type.js");
    defer engine.releaseCode(code);
    try std.testing.expectEqualStrings("undefined", (try engine.run(code)).bytes());
    _ = try engine.eval("globalThis.item = true", "install.js");
    try std.testing.expectEqualStrings("boolean", (try engine.run(code)).bytes());
    const hits = engine.stats.global_hits;
    try std.testing.expectEqualStrings("boolean", (try engine.run(code)).bytes());
    try std.testing.expect(engine.stats.global_hits > hits);
    const other = try engine.createRealm();
    const original = engine.enterRealm(other);
    try std.testing.expectEqualStrings("undefined", (try engine.run(code)).bytes());
    _ = try engine.eval("let item = 31", "declare.js");
    try std.testing.expectEqualStrings("number", (try engine.run(code)).bytes());
    _ = engine.enterRealm(original);
    try std.testing.expectEqualStrings("boolean", (try engine.run(code)).bytes());
    _ = try engine.eval("let item = 'local'", "shadow.js");
    try std.testing.expectEqualStrings("string", (try engine.run(code)).bytes());
}

test "strict global references resolve before RHS evaluation and search the prototype chain" {
    // ECMA-262 AssignmentEvaluation and PutValue preserve the original
    // reference. HasBinding on the object environment uses HasProperty.
    for ([_]JitMode{ .off, .auto, .optimized }) |mode| {
        if (!jit_supported and mode == .optimized) continue;
        var engine = try Engine.init(std.testing.allocator, .{ .jit = mode });
        defer engine.deinit();
        const value = try engine.eval(
            \\"use strict";
            \\function change(){late=(globalThis.late=2);}
            \\function inherited(){fromProto=55;return fromProto}
            \\let count=0;
            \\for(let i=0;i<80;i++){
            \\    delete globalThis.late;
            \\    try{change()}catch(e){if(e instanceof ReferenceError)count++}
            \\}
            \\Object.defineProperty(Object.prototype,"fromProto",{value:99,writable:true,configurable:true});
            \\[count,late,fromProto,inherited(),Object.hasOwn(globalThis,"fromProto")].join();
        , "global-references.js");
        try std.testing.expectEqualStrings("80,2,99,55,true", value.bytes());
    }
}

test "prototype loads guard receiver layout, property storage and prototype identity" {
    if (!jit_supported) return error.SkipZigTest;
    var engine = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer engine.deinit();
    const result = try engine.eval(
        \\const p={x:2}, o=Object.create(p), a=Object.setPrototypeOf([],p);
        \\function read(x){return x.x}
        \\function sum(){let t=0;for(let i=0;i<64;i++)t+=read(o)+read(a);return t}
        \\function warm(x){let t=0;for(let i=0;i<64;i++)t+=read(x);return t}
        \\const result=[warm(o),warm(a)];
        \\p.x=3;
        \\o.x=4;
        \\result.push(sum());
        \\for(let i=0;i<250;++i)p["long"+i]=i;
        \\result.push(warm(a));
        \\Object.setPrototypeOf(a,{x:7});
        \\result.push(warm(a));
        \\delete o.x;
        \\let calls=0;
        \\Object.defineProperty(p,"x",{get(){calls++;return 11}});
        \\result.push(sum(),calls);
        \\result.join();
    , "prototype.js");
    try std.testing.expectEqualStrings("128,128,448,192,448,1152,64", result.bytes());
    try std.testing.expect(engine.stats.prototype_hits >= 200);
}

test "inlined methods forward updated slots and replay only before any store" {
    if (!jit_supported) return error.SkipZigTest;
    var engine = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer engine.deinit();
    const result = try engine.eval(
        \\"use strict";
        \\class P{
        \\    constructor(x){this.x=x}
        \\    step(y){this.x+=y;return this.x}
        \\    replace(y){const t=this.x;this.x=y;return t}
        \\    check(o){this.x++;return o.y+1}
        \\}
        \\const p=new P(0), data={y:1};
        \\function twice(p){return p.step(2)}
        \\function take(p,v){return p.replace(v)}
        \\function test(p,o){return p.check(o)}
        \\for(let i=0;i<100;i++){twice(p);take(p,p.x+1);test(p,data)}
        \\let count=0;
        \\const a=test(p,{get y(){count++;return p.x}});
        \\const b=test(p,{y:{valueOf(){count++;return p.x}}});
        \\const c=take(p,"tagged");
        \\const d=take(p,{});
        \\[a,b,c,d,count].join();
    , "methods.js");
    try std.testing.expectEqualStrings("402,403,402,tagged,2", result.bytes());
    try std.testing.expect(engine.stats.inline_hits >= 290);
}

test "inlined constructors allocate once and check inherited setters at every depth" {
    if (!jit_supported) return error.SkipZigTest;
    var engine = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer engine.deinit();
    const result = try engine.eval(
        \\class Pair{constructor(x,y){this.x=x;this.y=y;this.sum=this.x+this.y}}
        \\let last;
        \\for(let i=0;i<100;i++)last=new Pair(i,2);
        \\function make(i){return new Pair(i,5)}
        \\for(let i=0;i<100;i++)make(i);
        \\let visits=0;
        \\const p=Object.create(null);
        \\Object.setPrototypeOf(Pair.prototype,p);
        \\const before=make(3);
        \\Object.defineProperty(p,"x",{set(v){visits++;this.value=v*2},get(){return this.value},configurable:true});
        \\const after=make(3);
        \\delete p.x;
        \\[last.sum,before.sum,after.sum,make(3).sum,visits].join();
    , "constructors.js");
    try std.testing.expectEqualStrings("101,8,11,8,1", result.bytes());
    try std.testing.expect(engine.stats.constructor_hits >= 196);
}

test "stores to fields of array elements publish only successful loop iterations" {
    if (!jit_supported) return error.SkipZigTest;
    var engine = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer engine.deinit();
    const value = try engine.eval(
        \\function update(a){
        \\    let sum=0;
        \\    for(let i=0;i<a.length;i++){
        \\        const item=a[i];
        \\        item.x+=2;
        \\        item.y+=item.z;
        \\        sum+=item.x+item.y;
        \\    }
        \\    return sum;
        \\}
        \\const a=Array.from({length:200},()=>({x:1,y:2,z:3}));
        \\const first=update(a);
        \\let seen;
        \\Object.defineProperty(a[150],"z",{get(){seen=[a[149].x,a[150].x,a[151].x];return 5}});
        \\[first,update(a),seen,a[150].x,a[151].x].join();
    , "members.js");
    try std.testing.expectEqualStrings("1600,2602,5,5,3,5,5", value.bytes());
    try std.testing.expect(engine.stats.register_loop_entries >= 2);
    try std.testing.expect(engine.stats.property_hits >= 2000);
}

test "builtin identity guards handle rebinding and exceptional receivers" {
    if (!jit_supported) return error.SkipZigTest;
    var engine = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer engine.deinit();
    const value = try engine.eval(
        \\const m=new Map();
        \\function insert(o,k){o.set(k,Math.sqrt(16));return o.get(k)}
        \\function read(s,i){return s.charCodeAt(i)}
        \\function swap(a,v){a.push(v);return a.pop()}
        \\let sum=0;
        \\for(let i=0;i<50;i++)sum+=insert(m,i)+read("A",0)+swap([],2);
        \\let count=0;
        \\const sqrt=Math.sqrt;
        \\Math.sqrt=()=>7;
        \\const replaced=insert(m,-0);
        \\Object.defineProperty(Math,"sqrt",{get(){count++;return sqrt}});
        \\const back=insert(m,0);
        \\Object.defineProperty(m,"get",{get(){count++;return function(k){return k+1}}});
        \\const own=insert(m,88);
        \\try{swap(Object.freeze([]),1)}catch(e){if(e instanceof TypeError)count++}
        \\[sum,replaced,back,own,count].join();
    , "builtin-guards.js");
    try std.testing.expectEqualStrings("3550,7,4,89,4", value.bytes());
    try std.testing.expect(engine.stats.inline_hits >= 290);
}

test "grammar boundaries for heritage, super, for-of, property names and octal integers" {
    var engine = try Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    for ([_][]const u8{
        "class A extends B{constructor(){new super()}}",
        "class A extends !b{}",
        "class A extends b++{}",
        "for(let.a of []){}",
        "async function f(){for await(let.a of []){}}",
        "'use strict'; ({'\\1':0})",
        "class C{'\\8'(){}}",
        "01e2",
        "012.5",
        "00.1",
        "01..key",
    }) |bad| try std.testing.expectError(error.SyntaxError, engine.compile(bad, "invalid.js"));
    for ([_][]const u8{
        "class A extends B{constructor(){new super.x()}}",
        "class A extends (b?c:d){}",
        "class A extends (!b){}",
        "for((let).a of []){}",
        "for(let.a in []){}",
        "for(l\\u0065t.a of []){}",
        "({'\\1':0})",
        "08.5",
        "09e2",
        "01.a",
    }) |valid| engine.releaseCode(try engine.compile(valid, "valid.js"));
    const value = try engine.eval("[010.toString(), 008.75, 009e2].join()", "octal.js");
    try std.testing.expectEqualStrings("8,8.75,900", value.bytes());
}

test "nested element guards preserve conditional reads and incremental writes" {
    if (!jit_supported) return error.SkipZigTest;
    var engine = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer engine.deinit();
    const value = try engine.eval(
        \\function visit(a){
        \\    let sum=0;
        \\    for(const row of a){
        \\        row.seen+=1;
        \\        if(row.meta.bits[1])sum+=row.data[0].cost;
        \\    }
        \\    return sum;
        \\}
        \\const a=Array.from({length:100},(_,i)=>({seen:0,meta:{bits:[0,i%2===0]},data:[{cost:2}]}));
        \\const original=visit(a);
        \\const second=visit(a);
        \\let trace=[];
        \\Object.defineProperty(a[23],"data",{get(){throw Error("unreachable")}});
        \\Object.defineProperty(a[76].meta.bits,"1",{get(){
        \\    trace.push(a[75].seen,a[76].seen,a[77].seen);
        \\    throw 77;
        \\}});
        \\try{visit(a)}catch(e){trace.push(e)}
        \\[original,second,trace,a[76].seen,a[77].seen].join();
    , "nested.js");
    try std.testing.expectEqualStrings("100,100,3,3,2,77,3,2", value.bytes());
    try std.testing.expect(engine.stats.register_loop_entries >= 3);
    try std.testing.expect(engine.stats.register_loop_entries < 25);
}

test "series reductions prove exactness before committing any loop variable" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer e.deinit();
    const computed = try e.eval(
        \\function red(n){
        \\    let a=1,b=2,c=0,i=0;
        \\    for(;i<n;i++){
        \\        a+=3;
        \\        b+=a;
        \\        c+=b+i*i;
        \\    }
        \\    return [a,b,c,i];
        \\}
        \\function calc(x,n,delta){
        \\    for(let i=0;i<n;i++)x+=delta;
        \\    return x;
        \\}
        \\function descending(n){
        \\    let out=0;
        \\    for(let i=n;i>=0;i-=2)out+=i;
        \\    return out;
        \\}
        \\[red(500),calc(1,500,5),descending(1000)].join();
    , "exact.js");
    try std.testing.expectEqualStrings("1501,376252,104543500,500,2501,250500", computed.bytes());
    try std.testing.expectEqual(3, e.stats.series_loops);
    try std.testing.expectEqual(1501, e.stats.series_iterations);
    const fallback = try e.eval(
        \\let observed=0;
        \\const obj={valueOf(){++observed;return 3}};
        \\[calc(2,500,0.5),calc(9007199254740992,500,1),
        \\ Object.is(calc(-0,500,-0),-0),calc(1,55,obj),observed].join();
    , "checked.js");
    try std.testing.expectEqualStrings("252,9007199254740992,true,166,55", fallback.bytes());
    try std.testing.expectEqual(3, e.stats.series_loops);
}

test "minor GC preserves new edges from promoted objects, closures, caches and weak tables" {
    for ([_]JitMode{ .off, .baseline, .optimized }) |mode| {
        if (!jit_supported and mode != .off) continue;
        var e = try Engine.init(std.testing.allocator, .{ .jit = mode });
        defer e.deinit();
        _ = try e.eval(
            \\const o={x:null}, a=[null], proto={}, dict=Object.defineProperty({},"p",{value:null,writable:true});
            \\const wk=new WeakMap(), key={}, m=new Map([[1,0],[2,1]]), iter=m.keys();
            \\class Box { #v; set(x){this.#v=x} get(){return this.#v} }
            \\const box=new Box();
            \\function cell(){ let v;return [x=>v=x,()=>v]; }
            \\const [set,get]=cell();
            \\function assign(obj,v){obj.x=v}
            \\function write(i){
            \\    assign(o,{i}); a[0]={i}; box.set({i}); set({i}); dict.p={i};
            \\    wk.set(key,{i}); Object.setPrototypeOf(proto,{v:{i}});
            \\    Array.sample={i}; Array.prototype.sample={i};
            \\}
            \\for(let i=0;i<10;i++)write(i);
            \\iter.next();
        , "tenure.js");
        try e.collect();
        try std.testing.expect(e.heap.canCollectYoung());
        for (0..4) |k| {
            _ = try e.eval("write(42); m.delete(1);m.set(3,2);", "write.js");
            e.heap.threshold = e.heap.live;
            try e.safepoint();
            try std.testing.expectEqual(k + 1, e.heap.minor_collections);
            const v = try e.eval(
                \\[o.x,a[0],box.get(),get(),dict.p,wk.get(key),proto.v,Array.sample,Array.prototype.sample]
                \\    .map(o=>o.i).join();
            , "read.js");
            try std.testing.expectEqualStrings("42,42,42,42,42,42,42,42,42", v.bytes());
        }
        try e.collect();
        try std.testing.expectEqual(0, e.heap.minors_since_major);
        const keys = try e.eval("Array.from(iter).join();", "iterator.js");
        try std.testing.expectEqualStrings("2,3", keys.bytes());
    }
}

test "unreachable old graphs survive nursery GC only until a full collection" {
    var e = try Engine.init(std.testing.allocator, .{});
    defer e.deinit();
    _ = try e.eval("let list=Array.from({length:1000},(_,i)=>({i}));", "keep.js");
    try e.collect();
    _ = try e.eval("list=null;", "drop.js");
    e.heap.threshold = e.heap.live;
    try e.safepoint();
    try std.testing.expectEqual(1, e.heap.minor_collections);
    const before = e.heap.live;
    try e.collect();
    try std.testing.expect(e.heap.live + 1000 <= before);
}

test "vectorized pairs keep reduction order, scalar tails, aliases and holes" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer e.deinit();
    const result = try e.eval(
        \\function copy(x,y,n){for(let i=0;i<n;i++)y[i]=x[i]*2+1}
        \\function dot(x,y,n){let total=0;for(let i=0;i<n;i++)total+=x[i]*y[i];return total}
        \\const x=Float64Array.from({length:101},(_,i)=>i);
        \\const y=new Float64Array(101);
        \\for(let i=0;i<6;i++){copy(x,y,101);dot(x,y,101)}
        \\const ordered=dot(Float64Array.of(1e30,1,-1e30,1),new Float64Array(4).fill(1),4);
        \\[y[100],dot(x,y,101),ordered].join();
    , "pairs.js");
    try std.testing.expectEqualStrings("201,681750,1", result.bytes());
    try std.testing.expect(e.stats.vector_iterations >= 1000);
    const before = e.stats.vector_iterations;
    const alias = try e.eval(
        \\const bytes=new Float64Array(9).fill(1);
        \\copy(bytes.subarray(0,8),bytes.subarray(1),8);
        \\bytes.join();
    , "alias.js");
    try std.testing.expectEqualStrings("1,3,7,15,31,63,127,255,511", alias.bytes());
    try std.testing.expectEqual(before, e.stats.vector_iterations);
    const hole = try e.eval(
        \\function shift(a){for(let i=0;i<a.length;i++)a[i]+=1}
        \\let a=Array(8).fill(0);
        \\shift(a);
        \\let trace=[];
        \\Object.defineProperty(a,"5",{get(){trace.push([a[4],a[6]]);throw "hole"}});
        \\try{shift(a)}catch(e){trace.push(e)}
        \\[a[0],a[1],a[2],a[3],trace].join();
    , "hole.js");
    try std.testing.expectEqualStrings("2,2,2,2,2,1,hole", hole.bytes());
    try std.testing.expectEqual(before + 12, e.stats.vector_iterations);
}

test "native singleton comparisons keep the exceptional HTMLDDA semantics" {
    var engine = try Engine.init(std.testing.allocator, .{ .jit = if (jit_supported) .optimized else .off });
    defer engine.deinit();
    const special = try engine.htmlDDA(struct {
        fn call(_: *Engine, _: Value, _: []const Value) Error!Value {
            return Value.undef;
        }
    }.call);
    try engine.builtin(engine.globalObject(), "special", special);
    const result = try engine.eval(
        \\function test(o){return o==null && !(o!=null) && o!==null && o!==false && !o && (o??42)===o;}
        \\let reads = 0;
        \\const holder = {get child() { ++reads; return {value: special}; }};
        \\function left(o){return null == o.child.value && null !== o.child.value && false !== o.child.value}
        \\test(special) && !test({}) && !test(null) && left(holder) && reads === 3;
    , "special.js");
    try std.testing.expect(result.is(Value.yes));
}

test "interpreter profiles still count register operations and branches" {
    const Op = @import("bytecode.zig").Op;
    var engine = try Engine.init(std.testing.allocator, .{ .jit = .off, .profile = true });
    defer engine.deinit();
    const result = try engine.eval(
        \\function sum(n) { return n === 0 ? 1 : n + sum(n - 1) }
        \\sum(2)
    , "profile-registers.js");
    try std.testing.expect(result.is(Value.int(4)));
    for (engine.profiles.items) |entry| {
        if (!std.mem.eql(u8, entry.name, "sum")) continue;
        try std.testing.expectEqual(3, entry.calls);
        try std.testing.expectEqual(0, entry.native);
        try std.testing.expectEqual(3, entry.helpers[@backingInt(Op.argument)]);
        try std.testing.expect(entry.helpers[@backingInt(Op.read_local)] >= 3);
        try std.testing.expectEqual(3, entry.helpers[@backingInt(Op.if_true)] + entry.helpers[@backingInt(Op.if_false)]);
        return;
    }
    return error.MissingProfile;
}

test "profile survives a code release and collection" {
    var engine = try Engine.init(std.testing.allocator, .{ .profile = true });
    defer engine.deinit();
    _ = try engine.eval("function sample(x) { return x.x } sample({x:5});", "timing.js");
    _ = try engine.eval("sample=null; 0;", "clear.js");
    try engine.collect();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try engine.writeProfile(&out.writer);
    try std.testing.expect(std.mem.find(u8, out.written(), "timing.js:1 sample") != null);
    try std.testing.expect(engine.sample == null);
}

test "optimized arguments forwarding checks function identity and preserves escapes" {
    var engine = try Engine.init(std.testing.allocator, .{ .jit = if (jit_supported) .optimized else .off, .gc_interval = 2 });
    defer engine.deinit();
    const result = try engine.eval(
        \\const ctor=function Pair(a,b){this.n=a+b;};
        \\const x={f(a,b){return a+b;},g(){return this.f.apply(this,arguments);}};
        \\function explicit(){return Reflect.apply(x.f,null,arguments)}
        \\function create(){return Reflect.construct(ctor,arguments)}
        \\const n=x.g(2,3)+explicit(4,5)+create(1,4).n;
        \\x.f.apply=function(self,list){return list[1];};
        \\n*10+x.g(3,7)
    , "forward.js");
    try std.testing.expectEqual(197, result.asNum());
    if (jit_supported) try std.testing.expectEqual(3, engine.stats.forwarded_arguments);
}

test "polymorphic paths and field transitions invalidate after a descriptor change" {
    var engine = try Engine.init(std.testing.allocator, .{ .threshold = 2, .gc_interval = 32 });
    defer engine.deinit();
    const result = try engine.eval(
        \\const p={x:5},mid=Object.create(p);
        \\function read(v){return v.x}
        \\function write(v,x){v.x=x}
        \\let sum=0;
        \\for(let i=0;i<100;++i){
        \\  if(i===50) Object.defineProperty(p,"x",{get(){return 1},set(v){this.y=2*v}});
        \\  const v=Object.create(mid);
        \\  sum+=read(v); write(v,i); sum+=v.y||v.x;
        \\}
        \\sum
    , "paths.js");
    try std.testing.expectEqual(8975, result.asNum());
    try std.testing.expect(engine.stats.path_hits > 0);
    try std.testing.expect(engine.stats.transition_hits > 0);
}

test "computed field additions reuse names across collections and recheck inherited setters" {
    var engine = try Engine.init(std.testing.allocator, .{ .threshold = 2, .gc_interval = 17 });
    defer engine.deinit();
    const before = try engine.eval(
        \\const p = {};
        \\function write(n) {
        \\  const key = "field" + (n % 3);
        \\  const o = Object.create(p);
        \\  o[key] = n;
        \\  return Object.hasOwn(o, key) ? o[key] : -1;
        \\}
        \\function run() {
        \\  let sum = 0;
        \\  for (let i = 0; i < 96; ++i) sum += write(i);
        \\  return sum;
        \\}
        \\run()
    , "add.js");
    try std.testing.expectEqual(4560, before.asNum());
    const hits = engine.stats.transition_hits;
    try std.testing.expect(hits > 0);
    try engine.collect();
    const after = try engine.eval(
        \\let received = 0;
        \\Object.defineProperty(p, "field1", {set(x) {received += x}});
        \\run()
    , "setter.js");
    try std.testing.expectEqual(3008, after.asNum());
    try std.testing.expect(engine.stats.transition_hits > hits);
    try std.testing.expectEqual(1520, (try engine.eval("received", "check.js")).asNum());
}

test "hot polymorphic calls preserve exceptions and restore all frame state" {
    var engine = try Engine.init(std.testing.allocator, .{ .threshold = 2 });
    defer engine.deinit();
    const v = try engine.eval(
        \\function sometimes(x){if (x%2) throw x; return x;}
        \\function next(x){try{return +x + 1;}finally{}}
        \\function run(fn,x){try {return fn(x);} catch(e) {return -e;}}
        \\let n=0;for(let i=0;i<160;i++)n+=run(i%3 ? sometimes : next, i);
        \\n
    , "dispatch.js");
    var total: i32 = 0;
    for (0..160) |i| {
        const x: i32 = @intCast(i);
        total += if (i % 3 == 0) x + 1 else if (i % 2 == 1) -x else x;
    }
    try std.testing.expect(v.is(Value.int(total)));
    try std.testing.expect(engine.frame == null and engine.register_top == 0 and engine.call_depth == 0);
    if (jit_supported) try std.testing.expect(engine.stats.fast_calls > 20);
}

test "four inline targets survive release of their original programs" {
    if (!jit_supported) return;
    var engine = try Engine.init(std.testing.allocator, .{ .threshold = 3 });
    defer engine.deinit();
    _ = try engine.eval("let a=[x=>x+1]; function run(i){return a[i%4](i)}", "caller.js");
    _ = try engine.eval("a.push(x=>x-1)", "one.js");
    _ = try engine.eval("a.push(x=>x*2)", "two.js");
    _ = try engine.eval("a.push(x=>x/2)", "three.js");
    const v = try engine.eval("let total=0;for(let i=0;i<1000;i++)total+=run(i);total", "driver.js");
    var expected: f64 = 0;
    for (0..1000) |i| {
        const x: f64 = @floatFromInt(i);
        expected += switch (i % 4) {
            0 => x + 1,
            1 => x - 1,
            2 => x * 2,
            else => x / 2,
        };
    }
    try std.testing.expectEqual(expected, v.asNum());
    try std.testing.expect(engine.stats.inline_hits > 950);
    _ = try engine.eval("a.splice(1,3); a.push(x=>x+200,x=>x+300,x=>x+400);0", "other.js");
    try engine.collect();
    const after = try engine.eval("run(2)+run(3)", "reuse.js");
    try std.testing.expectEqual(705, after.asNum());
}

test "literal property site specializes a live slot and upgrades on a new layout" {
    if (!jit_supported) return;
    var engine = try Engine.init(std.testing.allocator, .{ .threshold = 4, .gc_interval = 16 });
    defer engine.deinit();
    const value = try engine.eval(
        \\const a={x:null}, b={y:1,x:2};let total=0;
        \\for(let i=0;i<1000;i++){
        \\    const item=i<300?a:b;
        \\    item.x={i};
        \\    total+=item.x.i;
        \\    if(i===600) Object.defineProperty(b,"x",{get(){return {i:1}}, set(v){}});
        \\}
        \\total
    , "fixed.js");
    try std.testing.expectEqual(180699, value.asNum());
    try std.testing.expect(engine.stats.shape_sites >= 3);
}

test "parallel array builders publish matching prefixes before a failed guard" {
    if (!jit_supported) return error.SkipZigTest;
    var engine = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer engine.deinit();
    const result = try engine.eval(
        \\function fill(n,src,a,b,c,d,e,f){
        \\    for(let i=0;i<n;i++)a[i]=b[i]=c[i]=d[i]=e[i]=f[i]=src[i]+2;
        \\}
        \\let a=[],b=[],c=new Array(8),d=[],e=[],f=[],src=[0,1,2,3,4,5,6,7],seen;
        \\Object.defineProperty(src,5,{get(){
        \\    seen=[a.length,b.length,c.length,4 in c,5 in c,d[4],e[4],f[4]].join();
        \\    throw 1;
        \\}});
        \\try{fill(8,src,a,b,c,d,e,f)}catch(_){}
        \\[seen,a[4],b[4],c[4],f[4]].join()
    , "parallel.js");
    try std.testing.expectEqualStrings("5,5,8,true,false,6,6,6,6,6,6,6", result.bytes());
    try std.testing.expectEqual(6, engine.stats.array_builds);
    try std.testing.expectEqual(30, engine.stats.array_appends);
}

test "spilled arithmetic resumes at a failing read with the previous complete iteration" {
    if (!jit_supported) return error.SkipZigTest;
    const program =
        \\function run(a,b,n,dst) {
        \\    var a1=0,a2=0,a3=0,a4=0,a5=0,a6=0,a7=0,a8=0,a9=0,a10=0;
        \\    var b1=0,b2=0,b3=0,b4=0,b5=0,b6=0,b7=0,b8=0,b9=0,b10=0;
        \\    var left=2,right=3,tmp=0,t=0;
        \\    for(var i=0;i<n;i++){
        \\        a1=a[i]+1; a2=a1+2; a3=a2+3; a4=a3+4; a5=a4+5;
        \\        a6=a5+6; a7=a6+7; a8=a7+8; a9=a8+9; a10=a9+10;
        \\        b1=a1*a3; b2=a2*a4; b3=a3*a5; b4=a4*a6; b5=a5*a7;
        \\        b6=a6*a8; b7=a7*a9; b8=a8*a10; b9=a9*a1; b10=a10*a2;
        \\        tmp=left; left=right; right=tmp;
        \\        t+=b1+b2+b3+b4+b5+b6+b7+b8+b9+b10;
        \\        dst[i]=t+b[i]+left;
        \\    }
        \\    return [t,left,right,tmp,a1,b10].join();
        \\}
        \\let dst=[],a=[1,2,3,4,5], b=[6,7,8,9,10], seen=[];
        \\Object.defineProperty(b,3,{get(){seen.push(dst.length,dst[2]);return 20}});
        \\[run(a,b,a.length,dst),dst.join(),seen.join()].join("/");
    ;
    var reference = try Engine.init(std.testing.allocator, .{ .jit = .off });
    defer reference.deinit();
    const expected = try reference.eval(program, "reference.js");
    var engine = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer engine.deinit();
    const actual = try engine.eval(program, "spills.js");
    try std.testing.expectEqualStrings(expected.bytes(), actual.bytes());
    // Three elements precede the accessor, then the backedge enters the
    // native loop again for the last element.
    try std.testing.expect(engine.stats.spill_loop_entries >= 2);
    try std.testing.expectEqual(4, engine.stats.array_appends);
}

test "locale collation honors canonical equivalents before contractions and Jamo search" {
    var engine = try Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const result = try engine.eval(
        \\const sv=new Intl.Collator("sv");
        \\const cs=new Intl.Collator("cs");
        \\const phone=new Intl.Collator("de-u-co-phonebk",{sensitivity:"base"});
        \\const lead=new Intl.Collator("ko-u-co-searchjl",{sensitivity:"base"});
        \\const ko=new Intl.Collator("ko",{usage:"search"});
        \\const n=new Intl.Collator("zh-TW",{numeric:true});
        \\[sv.compare("O\u0344","Ö\u0301"),sv.compare("O\u0344","O"),cs.compare("ch","h"),
        \\phone.compare("Ö","oe"),lead.compare("각","ᄀ"),ko.compare("각","가ᄀ"),
        \\ko.compare("ᄓ","ᄂᄀ"),n.compare("12","０２５"),n.resolvedOptions().collation,
        \\sv.compare("å".repeat(1200),"a\u030a".repeat(1200))].join()
    , "locale-order.js");
    try std.testing.expectEqualStrings("0,1,1,0,0,0,0,-1,stroke,0", result.bytes());
}

test "collection reports distinguish generations without call profiling" {
    var engine = try Engine.init(std.testing.allocator, .{ .gc_stats = true, .gc_interval = 32, .jit = .off });
    defer engine.deinit();
    const result = try engine.eval(
        \\let values=Array.from({length:120},(_,i)=>({i}));
        \\for(let i=0;i<900;++i) values[i%120].obj={value:i};
        \\values[0].obj.value;
    , "gc-profile.js");
    try std.testing.expectEqual(@as(f64, 840), result.asNum());
    try engine.collect();
    const counts = engine.gc_profile;
    try std.testing.expect(counts.major.count >= 1 and counts.minor.count >= 1);
    try std.testing.expectEqual(engine.heap.collections, counts.major.count + counts.minor.count);
    try std.testing.expectEqual(engine.heap.freed, counts.major.freed + counts.minor.freed);
    try std.testing.expect(engine.profiles.items.len == 0);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try counts.writeReport(&out.writer);
    try std.testing.expect(std.mem.find(u8, out.written(), "[gc] major count=") != null);
}

test "initializer guards survive program collection, receiver changes and apply replacement" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .optimized, .gc_interval = 13 });
    defer e.deinit();
    _ = try e.eval(
        \\function Make(){this.init.apply(this,arguments)}
        \\Make.prototype.init=function(a,b){if(!a)a=5;this.a=a;this.b=b?b:6;this.v=this.a+this.b};
    , "inner.js");
    const sum = try e.eval(
        \\function create(a,b){return new Make(a,b)}
        \\let s=0;for(let i=0;i<100;i++)s+=create(i,2).v;s;
    , "outer.js");
    try std.testing.expectEqual(@as(f64, 5155), sum.asNum());
    const fast = e.stats.forwarded_constructors;
    try std.testing.expect(fast > 80);
    try e.collect();
    const result = try e.eval(
        \\let n=0;const init=Make.prototype.init;
        \\init.apply=function(o,a){n++;o.v=a[0]+100};
        \\let a=create(3,1).v;
        \\delete init.apply;
        \\Object.defineProperty(Make.prototype,"init",{get(){n++;return init}});
        \\let b=create(2,2).v;
        \\[a,b,n].join()
    , "replace.js");
    try std.testing.expectEqualStrings("103,4,2", result.bytes());
    try std.testing.expectEqual(fast, e.stats.forwarded_constructors);
    _ = try e.eval("create=null;Make=null;", "clear.js");
    try e.collect();
}

test "live constructor slots revalidate method, apply, prototype and inherited setters" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 5, .gc_interval = 29 });
    defer e.deinit();
    const warm = try e.eval(
        \\function Create(){this.initialize.apply(this,arguments)}
        \\function init(x){this.x=x}
        \\Create.prototype.initialize=init;
        \\function use(x){return new Create(x).x}
        \\let r=[];
        \\for(let i=0;i<400;i++)r[0]=use(i);
        \\r[0]
    , "warm.js");
    try std.testing.expectEqual(@as(f64, 399), warm.asNum());
    try std.testing.expect(e.stats.forwarded_constructors > 100);
    try e.collect();
    const live = try e.eval(
        \\Create.prototype.initialize=function(x){this.x=x+30};
        \\r.push(use(1));
        \\Create.prototype.initialize=init;
        \\r.push(use(2));
        \\const originalApply=Function.prototype.apply;
        \\Function.prototype.apply=function(o,a){o.x=a[0]+40};
        \\r.push(use(3));
        \\Function.prototype.apply=originalApply;
        \\r.push(use(4));
        \\Create.prototype={initialize:function(x){this.x=x*10}};
        \\r.push(use(5));
        \\Create.prototype={initialize:init};
        \\r.push(use(6));
        \\r.join()
    , "replace.js");
    try std.testing.expectEqualStrings("399,31,2,43,4,50,6", live.bytes());
    try e.collect();
    const changed = try e.eval(
        \\let calls=0;
        \\Object.defineProperty(Create.prototype,'x',{set(v){calls++;this.y=2*v},get(){return this.y}});
        \\r.push(use(7),calls);
        \\Object.defineProperty(Create.prototype,'initialize',{get(){calls++;throw 'stale'}});
        \\try{use(8)}catch(err){r.push(err,calls)}
        \\r.slice(-4).join()
    , "changed.js");
    try std.testing.expectEqualStrings("14,1,stale,2", changed.bytes());
}

test "host locale, best fit data, and the realm's private default formatters" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("fr-CA", try systemLocale(a, "fr_CA.UTF-8"));
    try std.testing.expectEqualStrings("en-US", try systemLocale(a, "C.UTF-8"));
    try std.testing.expectEqualStrings("sr-Latn-RS", try systemLocale(a, "sr_Latn_RS@latin"));
    var e = try Engine.init(std.testing.allocator, .{ .locale = "tr", .time_zone = "UTC", .gc_interval = 8 });
    defer e.deinit();
    const result = try e.eval(
        \\const key = (l,localeMatcher) => new Intl.NumberFormat(l,{localeMatcher}).resolvedOptions().locale;
        \\[key("co"),key("co","lookup"),key("bjn"),key(["bjn","de"]),key("co-u-nu-arab"),
        \\ Intl.NumberFormat.supportedLocalesOf(["crs","xx","co"]).join(),
        \\ Intl.NumberFormat.supportedLocalesOf("co",{localeMatcher:"lookup"}).length,
        \\ "i".toLocaleUpperCase()].join("|")
    , "languages.js");
    try std.testing.expectEqualStrings("fr|tr|ms-ID|de|fr-u-nu-arab|crs,co|0|İ", result.bytes());
    _ = try e.eval(
        \\function defaults() {
        \\ const d=new Date(0);
        \\ return ["a".localeCompare("b"),(1.5).toLocaleString(),d.toLocaleDateString(),
        \\  d.toLocaleTimeString(),d.toLocaleString()].join("|");
        \\}
        \\let before=defaults();
    , "defaults.js");
    try e.collect();
    const again = try e.eval(
        \\let hits=0;
        \\const opts={get sensitivity(){hits++;return "base"}};
        \\for(let i=0;i<100;i++)"a".localeCompare("A",undefined,opts);
        \\hits===100 && before===defaults()
    , "cached.js");
    try std.testing.expect(again.is(Value.yes));
}

test "calendar links, proleptic eras and extension fallback" {
    var e = try Engine.init(std.testing.allocator, .{ .time_zone = "UTC" });
    defer e.deinit();
    const result = try e.eval(
        \\const dates=Intl.DateTimeFormat;
        \\const f=new dates("ar",{timeZone:"UTC",calendar:"islamic",era:"short",year:"numeric"});
        \\const era=d=>f.formatToParts(new Date(Date.UTC(d,1,1))).find(p=>p.type==="era").value;
        \\[f.resolvedOptions().calendar,era(600)!==era(800),
        \\ ...["Zulu","GMT","America/Nuuk"].map(timeZone=>new dates("en",{timeZone}).resolvedOptions().timeZone),
        \\ new dates("de-u-22300-true-x-true").resolvedOptions().locale].join()
    , "dates.js");
    try std.testing.expectEqualStrings("islamic-tbla,true,Zulu,GMT,America/Nuuk,de", result.bytes());
}

test "native characters reload Latin-1 results across collections" {
    if (!jit_supported) return error.SkipZigTest;
    var engine = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer engine.deinit();
    const out = try engine.eval(
        \\function single(s,i) { return s.charAt(i) + s.at(-1-i) }
        \\function heat(s) {
        \\  let result;
        \\  for(let i=0;i<500;i++) result=single(s,i & 1);
        \\  return result
        \\}
        \\[heat("ab"),heat("\x80\xff"),single("abc",1.75)].join()
    , "characters.js");
    try std.testing.expectEqualStrings("ba,ÿ\u{80},bb", out.bytes());
    try std.testing.expect(engine.stats.character_hits > 1800);
    try std.testing.expect(engine.heap.small_strings[255] != null);
    try engine.collect();
    try std.testing.expect(engine.heap.small_strings[255] == null);
    const hits = engine.stats.character_hits;
    const again = try engine.eval(
        \\[heat("\x80\xff"),single("abc",NaN),single("abc",Infinity),
        \\ single("\ud83d\ude00",0).codePointAt(0)].join()
    , "collected.js");
    try std.testing.expectEqualStrings("ÿ\u{80},aa,undefined,128512", again.bytes());
    try std.testing.expect(engine.stats.character_hits - hits > 900);
}

test "inlined character wrappers share bounds feedback and recover separately" {
    if (!jit_supported) return error.SkipZigTest;
    var vm_instance = try Engine.init(std.testing.allocator, .{ .threshold = 500, .dialect = .{ .native_syntax = true } });
    defer vm_instance.deinit();
    const out = try vm_instance.eval(
        \\function read(s, i) { return s.charCodeAt(i) }
        \\function f(s, i) { return read(s, i) }
        \\function g(s, i) { return read(s, i) }
        \\function optimized(fn) {return %GetOptimizationStatus(fn) & 8}
        \\f("xyz",0);g("xyz",1);
        \\%OptimizeFunctionOnNextCall(f);
        \\%OptimizeFunctionOnNextCall(g);
        \\let x=[f("xyz",2),g("abc",0),optimized(f),optimized(g)];
        \\x.push(f("xyz",4),optimized(f),g("abc",3),optimized(g));
        \\%OptimizeFunctionOnNextCall(f);
        \\x.push(f("abc",4),optimized(f),f("xyz",1.75),optimized(f));
        \\%OptimizeFunctionOnNextCall(f);
        \\x.push(f("xyz",1.75),optimized(f));
        \\x.join();
    , "shared-read.js");
    try std.testing.expectEqualStrings("122,97,8,8,NaN,0,NaN,0,NaN,8,121,0,121,8", out.bytes());
    try std.testing.expectEqual(4, vm_instance.stats.character_wrappers);
    const replaced = try vm_instance.eval(
        \\let calls=0, method=String.prototype.charCodeAt;
        \\Object.defineProperty(String.prototype,"charCodeAt",{get(){calls++;return method}});
        \\[f("xyz",{valueOf(){calls++;return 0}}),calls].join()
    , "changed-lookup.js");
    try std.testing.expectEqualStrings("120,2", replaced.bytes());
    try std.testing.expectEqual(4, vm_instance.stats.character_wrappers);
}

test "native UTF-16 reads use bounded windows cleared at collection" {
    if (!jit_supported) return error.SkipZigTest;
    var engine = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer engine.deinit();
    const out = try engine.eval(
        \\function read(s,i) { return s.codePointAt(i)+s.charCodeAt(i) }
        \\let s="π".repeat(255)+"\ud800\udc00Ω\udbff";
        \\for(let i=0;i<600;i++) read(s,255);
        \\[read(s,255),read(s,256),read(s,258),read(s,257)].join()
    , "wide.js");
    try std.testing.expectEqualStrings("120832,112640,112638,1874", out.bytes());
    try std.testing.expect(engine.stats.character_hits > 1000);
    try std.testing.expect(engine.characters.key != null);
    try engine.collect();
    try std.testing.expect(engine.characters.key == null and engine.characters.hint == null);
    try std.testing.expectEqual(@as(f64, 120832), (try engine.eval("read(s,255)", "again.js")).asNum());
}

test "register loops guard separate code point and code unit views" {
    if (!jit_supported) return error.SkipZigTest;
    var engine = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer engine.deinit();
    _ = try engine.eval(
        \\function unicodeScan(s) {
        \\    let sum=0;
        \\    for(let i=0;i<s.length;i++)sum+=s.charCodeAt(i)+s.codePointAt(i);
        \\    return sum;
        \\}
        \\unicodeScan("abcd");
    , "scan.js");
    const before = engine.stats.register_loop_entries;
    const answer = try engine.eval(
        \\[unicodeScan("🙂"),unicodeScan("π"),unicodeScan("A\ud800B"),unicodeScan("🙂")].join()
    , "wide-scan.js");
    try std.testing.expectEqualStrings("297731,1920,110854,297731", answer.bytes());
    try std.testing.expect(engine.stats.register_loop_entries >= before + 4);
    try engine.collect();
    for (&engine.text_regions) |*region| try std.testing.expect(region.key == null);
    const result = try engine.eval(
        \\let calls=0;
        \\String.prototype.codePointAt=()=>{calls++;return 1};
        \\[unicodeScan("ππ"),calls].join()
    , "after.js");
    try std.testing.expectEqualStrings("1922,2", result.bytes());
}

test "nested functions allocate property feedback only on their first entry" {
    var engine = try Engine.init(std.testing.allocator, .{ .jit = if (jit_supported) .optimized else .off, .gc_interval = 1 });
    defer engine.deinit();
    const code = try engine.compile(
        \\function dormant(o,k) { return o.value + offset + (k===undefined ? 0 : o[k]) }
        \\function active(o) { return o.name }
        \\active({name:'ready'})
    , "feedback.js");
    defer engine.releaseCode(code);
    const unit = code.owner.?;
    try std.testing.expectEqual(0, unit.references.items.len);
    try std.testing.expectEqualStrings("ready", (try engine.run(code)).bytes());
    try std.testing.expectEqual(0, code.children[0].globals.len);
    try std.testing.expectEqual(0, code.children[0].heat);
    for (code.children[0].insts) |ins| try std.testing.expect(ins.cache() == null);
    const initial = unit.references.items.len;
    try std.testing.expect(initial > 0);
    try engine.collect();
    try std.testing.expectEqual(7.0, (try engine.eval("var offset=3; dormant({value:4})", "wake.js")).asNum());
    try std.testing.expect(code.children[0].globals.len > 0);
    // Both caches were installed, but only the computed key may refer
    // to a literal in another program.
    var cached: usize = 0;
    for (code.children[0].insts) |ins| cached += @intFromBool(ins.cache() != null);
    try std.testing.expectEqual(2, cached);
    try std.testing.expectEqual(initial + 1, unit.references.items.len);
    const dynamic = unit.references.items[initial];
    try std.testing.expect(dynamic.e == 0 and dynamic.cache() != null);
    try engine.collect();
    try std.testing.expectEqual(8.0, (try engine.eval("dormant({value:5})", "again.js")).asNum());
    try std.testing.expectEqual(10.0, (try engine.eval("dormant({value:1, extra:6}, 'extra')", "key.js")).asNum());
    try std.testing.expectEqual(initial + 1, unit.references.items.len);
    const entry = dynamic.cache().?.entries[0];
    try std.testing.expect(entry.shape != 0);
    try engine.collect();
    const foreign = Value{ .bits = entry.key };
    try std.testing.expectEqualStrings("extra", foreign.bytes());
}

test "partial inlining returns on pure paths and restarts before any effects" {
    if (!jit_supported) return error.SkipZigTest;
    var vm_instance = try Engine.init(std.testing.allocator, .{ .jit = .optimized, .gc_interval = 32 });
    defer vm_instance.deinit();
    const result = try vm_instance.eval(
        \\let changes=0, reads=0, args=0, coercions=0;
        \\function classify(n) {
        \\  if(n<2)return n===1;
        \\  if(n<=5)return false;
        \\  if(n>=9)return true;
        \\  changes++;return false;
        \\}
        \\function use(n){return classify(n)}
        \\const object={tag:1,check(x){if(this.tag!==x)return 1;changes++;return 0}};
        \\function check(x){return object.check((args++,x))}
        \\let hits=0;
        \\for(let i=0;i<100;i++){if(use(i%10))hits++;hits+=check(2)}
        \\check(1);
        \\Object.defineProperty(object,'tag',{get(){reads++;return 2}});
        \\check(2);check(1);
        \\const value={valueOf(){coercions++;return 5}};
        \\use(value);
        \\[hits,changes,reads,args,coercions].join()
    , "decisions.js");
    try std.testing.expectEqualStrings("120,32,2,103,2", result.bytes());
    try std.testing.expect(vm_instance.stats.decision_hits >= 166);
    try std.testing.expectEqual(0, vm_instance.stats.fallbacks);
}

test "type comparisons preserve global resolution, proxies and TDZ" {
    inline for (.{ JitMode.off, JitMode.baseline, JitMode.optimized }) |tier| {
        if (tier != .off and !jit_supported) continue;
        var e = try Engine.init(std.testing.allocator, .{ .jit = tier, .gc_interval = 1 });
        defer e.deinit();
        const result = try e.eval(
            \\let calls=0;
            \\const obj={get key(){calls++;return 4}};
            \\const p=Proxy.revocable(()=>1,{});
            \\p.revoke();
            \\const log=[];
            \\function num(x){return typeof x === 'number'}
            \\for(let i=0;i<15;i++)num(i);
            \\with(obj)log.push("number"==typeof key,typeof key,typeof nowhere);
            \\try { log.push(typeof later==="unknown");let later } catch(e){log.push(e.name)}
            \\log.push(typeof p.proxy==="function",typeof null!=="null",num(NaN),num('1'),calls);
            \\log.join()
        , "types.js");
        try std.testing.expectEqualStrings("true,number,undefined,ReferenceError,true,true,true,false,2", result.bytes());
        if (tier == .optimized) try std.testing.expect(e.stats.decision_hits > 10);
    }
}

test "unroll conditional arithmetic without assuming the entry phase or receiver identity" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer e.deinit();
    const result = try e.eval(
        \\function run(a,b,i,end) {
        \\    let sum=0;
        \\    for(; i<end; i++) {
        \\        let x = (i & 1) === 0 ? a : b;
        \\        x.v += x.w;
        \\        sum += x.v;
        \\    }
        \\    return [sum,i,a.v,b.v].join();
        \\}
        \\run({v:1,w:2},{w:3,v:10},1,6);
    , "odd.js");
    try std.testing.expectEqualStrings("56,6,5,19", result.bytes());
    try std.testing.expectEqual(5, e.stats.unrolled_iterations);
    const even = try e.eval("run({v:0,w:1},{w:1,v:1},2,5)", "even.js");
    try std.testing.expectEqualStrings("5,5,2,2", even.bytes());
    try std.testing.expectEqual(8, e.stats.unrolled_iterations);
    const alias = try e.eval("const x={v:0,w:1};run(x,x,0,8)", "shared.js");
    try std.testing.expectEqualStrings("36,8,8,8", alias.bytes());
    const fraction = try e.eval("run({v:0,w:1},{w:1,v:1},2.5,5)", "fractions.js");
    try std.testing.expectEqualStrings("5,5.5,2,2", fraction.bytes());
    try std.testing.expectEqual(8, e.stats.unrolled_iterations);
}

test "weak indexes survive promotion and converge before dead owners are recycled" {
    var e = try Engine.init(std.testing.allocator, .{});
    defer e.deinit();
    try e.collect();
    const tables = e.heap.weak_tables.items.len;
    const refs = e.heap.weak_references.items.len;
    _ = try e.eval(
        \\let second=new WeakMap(), first=new WeakMap(), present=new WeakSet(), start={}, handles;
        \\function populate() {
        \\    const middle=Symbol(), end={value:71};
        \\    second.set(middle,end); first.set(start,middle); present.add(end);
        \\    handles=[new WeakRef(middle),new WeakRef(end)];
        \\}
        \\function churn(){
        \\    for(let i=0;i<40;i++) {
        \\        const a={}, b={};
        \\        new WeakSet([b]); new WeakMap([[a,b]]); new WeakRef(a);
        \\        new FinalizationRegistry(()=>{}).register(b,a);
        \\    }
        \\}
        \\populate(); churn(); void 0;
    , "owners.js");
    try e.collect();
    try std.testing.expectEqual(tables + 3, e.heap.weak_tables.items.len);
    try std.testing.expectEqual(refs + 2, e.heap.weak_references.items.len);
    for (0..3) |_| {
        _ = try e.eval("populate(); churn(); void 0", "young.js");
        e.heap.threshold = e.heap.live;
        try e.safepoint();
        const result = try e.eval(
            \\(() => present.has(handles[1].deref()) &&
            \\    handles[0].deref() === first.get(start) && second.get(first.get(start)).value === 71)()
        , "linked.js");
        try std.testing.expect(result.is(Value.yes));
        try e.collect();
        try std.testing.expectEqual(tables + 3, e.heap.weak_tables.items.len);
        try std.testing.expectEqual(refs + 2, e.heap.weak_references.items.len);
    }
    _ = try e.eval("start=null", "unlink.js");
    try e.collect();
    try std.testing.expect((try e.eval("handles.every(r=>r.deref()===undefined)", "clear.js")).is(Value.yes));
    _ = try e.eval("handles=present=first=second=null", "drop.js");
    try e.collect();
    try std.testing.expectEqual(tables, e.heap.weak_tables.items.len);
    try std.testing.expectEqual(refs, e.heap.weak_references.items.len);
}

test "Wasm self calls keep live operands and restart pure functions on depth overflow" {
    for ([_]JitMode{ .off, .baseline, .auto, .optimized }) |tier| {
        if (!jit_supported and tier != .off) continue;
        var engine = try Engine.init(std.testing.allocator, .{ .jit = tier });
        defer engine.deinit();
        const source = try engine.registerWasmModule(@embedFile("wasm/testdata/recursive.wasm"), "recursive.wasm");
        try engine.builtin(engine.globalObject(), "m", source);
        const result = try engine.eval(
            \\const f = new WebAssembly.Instance(m).exports;
            \\[f.branch(12), f.mix(9,123456789123n,-8n), f.down(17)].join()
        , "recursive.js");
        try std.testing.expectEqualStrings("1,-493827156469,158", result.bytes());
        if (tier == .optimized) {
            try std.testing.expectEqual(3, engine.stats.wasm_recursive_entries);
            try std.testing.expectEqual(0, engine.stats.wasm_interpreter_steps);
        }
        try std.testing.expectEqual(2855, (try engine.eval("f.down(75)", "deep.js")).asNum());
        if (tier == .optimized) try std.testing.expect(engine.stats.wasm_recursive_exits != 0);
        if (tier == .baseline or tier == .off) try std.testing.expectEqual(0, engine.stats.wasm_recursive_entries);
        const entries = engine.stats.wasm_recursive_entries;
        const exits = engine.stats.wasm_recursive_exits;
        const impure = try engine.eval("[f.impure(83),f.calls.value].join()", "side-effects.js");
        try std.testing.expectEqualStrings("84,84", impure.bytes());
        try std.testing.expectEqual(entries, engine.stats.wasm_recursive_entries);
        try std.testing.expectEqual(exits, engine.stats.wasm_recursive_exits);
    }
}

test "Wasm recursive results respect the argument, width and remaining depth" {
    if (!jit_supported) return error.SkipZigTest;
    var engine = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer engine.deinit();
    const source = try engine.registerWasmModule(@embedFile("wasm/testdata/memo.wasm"), "memo.wasm");
    try engine.builtin(engine.globalObject(), "m", source);
    const out = try engine.eval(
        \\const {stride, wide, depth, change} = new WebAssembly.Instance(m).exports;
        \\[stride(33), wide(10), change(10), depth(63)].join()
    , "memo.js");
    try std.testing.expectEqualStrings("16,3779571223061,55,63", out.bytes());
    const functions = @import("wasm/store.zig").module(source).functions;
    for (functions[0..3]) |f| try std.testing.expect(f.recursive_memo);
    try std.testing.expect(!functions[3].recursive_memo);
    try std.testing.expectEqual(4, engine.stats.wasm_recursive_entries);
    try std.testing.expectEqual(0, engine.stats.wasm_recursive_exits);
    try std.testing.expectEqual(66, (try engine.eval("depth(100)", "exhaust.js")).asNum());
    try std.testing.expectEqual(1, engine.stats.wasm_recursive_exits);
}

test "Wasm address guards restart before the first store on the trapping iteration" {
    if (!jit_supported) return error.SkipZigTest;
    var engine = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer engine.deinit();
    const source = try engine.registerWasmModule(@embedFile("wasm/testdata/memory-loop.wasm"), "memory-loop.wasm");
    try engine.builtin(engine.globalObject(), "m", source);
    const out = try engine.eval(
        \\const {memory, visit, widths} = new WebAssembly.Instance(m).exports;
        \\let trapped = false;
        \\try {visit(65528,10)} catch(e) {trapped = e instanceof WebAssembly.RuntimeError}
        \\[trapped,new Uint8Array(memory.buffer,65528).join(),widths(10,101,-1n).join()].join();
    , "guards.js");
    try std.testing.expectEqualStrings("true,10,9,8,7,6,0,0,0,-1,255,-1,65535,-1,4294967295,-1,-1,-3.25,1.5", out.bytes());
    try std.testing.expectEqual(2, engine.stats.wasm_memory_loops);
    const steps = engine.stats.wasm_interpreter_steps;
    try std.testing.expect(steps > 0);
    const ok = try engine.eval("memory.grow(1);visit(65528,10)", "grown.js");
    try std.testing.expectEqual(95, ok.asNum());
    try std.testing.expectEqual(steps, engine.stats.wasm_interpreter_steps);
}

test "Wasm unsigned loop bounds cover the carried address and the entire access" {
    if (!jit_supported) return error.SkipZigTest;
    var engine = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer engine.deinit();
    const source = try engine.registerWasmModule(@embedFile("wasm/testdata/loop-conditions.wasm"), "loop-conditions.wasm");
    try engine.builtin(engine.globalObject(), "m", source);
    const end = try engine.eval(
        \\const memory = new WebAssembly.Memory({initial:1, maximum:2});
        \\const {bounded, beyond, unrelated, shared, wide} =
        \\    new WebAssembly.Instance(m, {env: {memory}}).exports;
        \\bounded(65528)
    , "bounded.js");
    try std.testing.expectEqual(65532, end.asNum());
    try std.testing.expectEqual(1, engine.stats.wasm_memory_loops);
    try std.testing.expect(engine.stats.wasm_folded >= 2);
    try std.testing.expectEqual(0, engine.stats.wasm_interpreter_steps);
    const out = try engine.eval(
        \\let caught = 0;
        \\for (const [fn,p] of [[bounded,65535], [beyond,65530], [unrelated,65530]]) {
        \\    try { fn(p) } catch (e) { if (e instanceof WebAssembly.RuntimeError) ++caught; }
        \\}
        \\[caught, new Uint8Array(memory.buffer,65528).join(), shared(17), wide(2147483640n)].join()
    , "boundary.js");
    try std.testing.expectEqualStrings("3,1,1,7,7,6,0,0,1,16,2147483648", out.bytes());
    try std.testing.expectEqual(3, engine.stats.wasm_memory_loops);
    try std.testing.expectEqual(65533, (try engine.eval("memory.grow(1);beyond(65530)", "grow.js")).asNum());
}

test "Wasm JS import specializations check the live instance and call depth" {
    if (!jit_supported) return error.SkipZigTest;
    var engine = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer engine.deinit();
    const source = try engine.registerWasmModule(@embedFile("wasm/testdata/imports.wasm"), "imports.wasm");
    try engine.builtin(engine.globalObject(), "m", source);
    const value = try engine.eval(
        \\function instance(op) { return new WebAssembly.Instance(m, {env: {op}}).exports }
        \\let op = (x,y) => (x + y*y)|0, first = instance(op);
        \\[first.pair(7, 9), first.constant(), first.fold(1, 512)].join();
    , "compile.js");
    try std.testing.expectEqualStrings("88,-2147483648,44870401", value.bytes());
    try std.testing.expectEqual(3, engine.stats.wasm_import_sites);
    try std.testing.expectEqual(3, engine.stats.wasm_import_entries);
    try std.testing.expectEqual(0, engine.stats.wasm_interpreter_steps);
    const other = try engine.eval(
        \\const second = instance((x,y) => x-y);
        \\[second.pair(1,2),second.constant(),second.fold(20,5),first.fold(20,5)].join()
    , "reuse.js");
    try std.testing.expectEqualStrings("-1,1,5,75", other.bytes());
    const n = engine.stats.wasm_import_entries;
    try std.testing.expectEqual(4, n);
    const depth = engine.options.max_call_depth;
    engine.options.max_call_depth = 1;
    const bounded = try engine.eval("try {first.pair(1,2)} catch(e) {e.name}", "budget.js");
    engine.options.max_call_depth = depth;
    try std.testing.expectEqualStrings("RangeError", bounded.bytes());
    try std.testing.expectEqual(n, engine.stats.wasm_import_entries);
    _ = try engine.eval("op.changed = true; first.pair(1,2); op = first = null", "invalidate.js");
    try std.testing.expectEqual(n, engine.stats.wasm_import_entries);
    try engine.collect();
    const output = try engine.eval(
        \\let visits = 0;
        \\let third = instance((x,y) => {visits++; if(y===2) throw 'stop'; return x*y;});
        \\let message;
        \\try {third.fold(1, 5)} catch(e) {message=e}
        \\[message,visits,second.fold(7, 3)].join()
    , "replacement.js");
    try std.testing.expectEqualStrings("stop,4,1", output.bytes());
    try std.testing.expectEqual(n, engine.stats.wasm_import_entries);
}

test "typed element sites recheck kind, buffer, integer key and input conversions" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer e.deinit();
    _ = try e.eval(
        \\function read(a, k) {return a[k]}
        \\function write(a, k, x) {'use strict'; a[k] = x}
        \\const b = new ArrayBuffer(16), a = new Uint16Array(b, 4, 3);
        \\for(let j=0;j<12;++j) {write(a, 1, j); read(a, 1)}
    , "warm.js");
    const n = e.stats.typed_hits;
    try std.testing.expect(n > 0);
    const out = try e.eval(
        \\write(a, -0, -2.5);
        \\[read(a,0),read(a,1),read(a,2),new Uint16Array(b).join()].join();
    , "direct.js");
    try std.testing.expectEqualStrings("65534,11,0,0,0,65534,11,0,0,0,0", out.bytes());
    try std.testing.expectEqual(n + 4, e.stats.typed_hits);
    const miss = try e.eval(
        \\const frozenView = new Uint16Array(b.sliceToImmutable());
        \\let threw = false;
        \\try {write(frozenView,3,99)} catch(err) {threw = err instanceof TypeError}
        \\const old = read(new Int16Array(b),2);
        \\const transferred = b.transfer();
        \\let effects = 0;
        \\write(a,1,{ valueOf(){ effects++; return 525; } });
        \\[threw,old,read(a,1),effects,frozenView[3]].join();
    , "edge.js");
    try std.testing.expectEqualStrings("true,-2,,1,11", miss.bytes());
    try std.testing.expectEqual(n + 4, e.stats.typed_hits);
}

test "inlined bindings reload captures and guard moving globals" {
    if (!jit_supported) return error.SkipZigTest;
    var engine = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer engine.deinit();
    const value = try engine.eval(
        \\let bias = 3;
        \\function make(offset) {
        \\    return { f(x){return x + offset + bias}, change(y){offset = y} };
        \\}
        \\function apply(f,x){return f(x)}
        \\let a = make(11), b = make(24), total = 0;
        \\for(let i=0;i<100;i++) total += apply(i&1?a.f:b.f, i);
        \\total;
    , "closures.js");
    try std.testing.expectEqual(7000, value.asNum());
    try std.testing.expect(engine.stats.binding_hits > 150);
    try engine.collect();
    const result = try engine.eval(
        \\let one,two,three,four,five,six,seven,eight,nine,ten;
        \\bias=19; a.change(-17);
        \\[apply(a.f,21), apply(b.f, -1), apply(a.f,'s')].join()
    , "moved.js");
    try std.testing.expectEqualStrings("23,42,s-1719", result.bytes());
}

test "inherited ICs check each live link and the final descriptor after collection" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .optimized, .gc_interval = 16 });
    defer e.deinit();
    const first = try e.eval(
        \\function read(v) {return v.f}
        \\let root={f:7}, step=Object.create(root), mid=Object.create(step), child=Object.create(mid);
        \\let own={f:1}, sum=0;
        \\for(let i=0;i<200;++i)sum+=read(i%2?child:own);
        \\sum;
    , "chains.js");
    try std.testing.expectEqual(800, first.asNum());
    try std.testing.expect(e.stats.path_hits >= 90);
    try std.testing.expect(e.stats.prototype_hits >= 90);
    try e.collect();
    const next = try e.eval(
        \\let checks=[];
        \\root.f=3; checks.push(read(child));
        \\step.f=11; checks.push(read(child)); delete step.f;
        \\mid.f=13; checks.push(read(child)); delete mid.f;
        \\for(let i=0;i<100;i++)root["p"+i]=i;
        \\checks.push(read(child));
        \\let count=0;
        \\Object.defineProperty(root,"f",{get(){count++;return this===child?15:0}});
        \\checks.push(read(child),count);
        \\Object.setPrototypeOf(step,{f:17}); root=null;
        \\checks.push(read(child));
        \\Object.setPrototypeOf(mid, null); checks.push(read(child));
        \\checks.join();
    , "mutate.js");
    try std.testing.expectEqualStrings("3,11,13,3,15,1,17,", next.bytes());
    try e.collect();
    const replaced = try e.eval(
        \\Object.setPrototypeOf(mid, Object.create({f:21}));
        \\[read(child),read(own)].join()
    , "replace.js");
    try std.testing.expectEqualStrings("21,1", replaced.bytes());
}

test "early exits publish only complete iterations and retain scalar effects" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .optimized, .gc_interval = 40 });
    defer e.deinit();
    const result = try e.eval(
        \\function mismatch(a,b,start,end) {
        \\    for (let i=start; i<end; i++) if (a[i] !== b[i]) return i;
        \\    return -1;
        \\}
        \\let a = new Uint16Array(129), b = new Uint16Array(129), t=0;
        \\for(let i=0;i<25;i++) t+=mismatch(a,b,1,129);
        \\t;
    , "scan.js");
    try std.testing.expectEqual(-25, result.asNum());
    try std.testing.expect(e.stats.scan_iterations >= 20 * 128);
    const before = e.stats.scan_iterations;
    const mismatch = try e.eval(
        \\b[88]=1;
        \\let r=mismatch(a,b,1,129);
        \\b[0]=1;
        \\[r,Object.is(mismatch(a,b,-0,129),-0),mismatch(a,b,89,123)].join()
    , "offsets.js");
    try std.testing.expectEqualStrings("88,true,-1", mismatch.bytes());
    try std.testing.expectEqual(before + 80 + 32, e.stats.scan_iterations);
    const count = e.stats.element_hits;
    const res = try e.eval(
        \\function first(a, limit) {
        \\    let sum=0;
        \\    for (let i=0; i<a.length; i++) {
        \\        sum+=a[i];
        \\        if(a[i]>limit) return [sum,i];
        \\    }
        \\    return [sum,-1];
        \\}
        \\let xs = new Array(301).fill(2);
        \\for(let k=0;k<30;k++) first(xs,4);
        \\xs[203]=7;
        \\first(xs,4).join()
    , "exit.js");
    try std.testing.expectEqualStrings("413,203", res.bytes());
    try std.testing.expect(e.stats.element_hits - count >= 300 * 20);
    const events = try e.eval(
        \\let hits = 0;
        \\Object.defineProperty(xs,64,{get(){++hits;return 9}});
        \\[first(xs,4),hits].join();
    , "getter.js");
    try std.testing.expectEqualStrings("137,64,2", events.bytes());
}

test "numeric decision arms reload bindings and call observable fallbacks once" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer e.deinit();
    const out = try e.eval(
        \\let mask=7, hits=0, gets=0;
        \\function other(x){++hits;return x+10}
        \\function make(offset) {
        \\    return function (item, cb) {
        \\        let x = (item.inner.x & mask) - offset;
        \\        if(x>0) return x*2;
        \\        return cb(x);
        \\    }
        \\}
        \\let a=make(1), b=make(2);
        \\function run(f,obj){return f(obj,other)}
        \\let obj={inner:{x:7}}, n=0;
        \\for(let j=0;j<200;++j)n+=run(j&1?a:b,obj);
        \\n;
    , "branched.js");
    try std.testing.expectEqual(2200, out.asNum());
    try std.testing.expect(e.stats.decision_hits >= 190);
    try std.testing.expect(e.stats.binding_hits >= 380);
    try e.collect();
    const next = try e.eval(
        \\let m1,m2,m3,m4,m5,m6,m7,m8;
        \\mask=2;
        \\let first=run(a,obj), second=run(b,obj);
        \\Object.defineProperty(obj.inner,"x",{get(){++gets;return {valueOf(){++gets;return 3}}}});
        \\[first,second,run(b,obj),hits,gets].join();
    , "mutation.js");
    try std.testing.expectEqualStrings("2,10,10,2,2", next.bytes());
}

test "known call entries follow the actual closure and resume exceptions" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 4, .gc_interval = 12 });
    defer e.deinit();
    const first = try e.eval(
        \\function factory(seed) {
        \\    return function(x,y) {
        \\        let total=0;
        \\        for(let k=0;k<4;++k) total+=seed+k;
        \\        if(x<0) throw new Error("caught "+seed);
        \\        return total+x+y;
        \\    };
        \\}
        \\let a=factory(1), b=factory(4), sum=0;
        \\function here(f,n) { try {return f(n,7)} catch (e){return e.message} }
        \\for(let i=0;i<200;++i)sum+=here(i&1?a:b,i);
        \\sum;
    , "known.js");
    try std.testing.expectEqual(24500, first.asNum());
    try std.testing.expect(e.stats.known_calls > 190);
    try e.collect();
    const result = try e.eval(
        \\let count=0;
        \\const p = new Proxy(a,{apply(f,ctx,args){count++;return Reflect.apply(f,ctx,args)}});
        \\[here(b,-1),here(a,-3),here(b,0),here(p,2),count,here((x,y)=>x*y,9)].join()
    , "changed.js");
    try std.testing.expectEqualStrings("caught 4,caught 1,29,19,1,63", result.bytes());
    try std.testing.expectEqual(0, e.call_depth);
    try std.testing.expectEqual(0, e.register_top);
    try std.testing.expect(e.frame == null);
}

test "missing properties guard all links and the final null prototype" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer e.deinit();
    const got = try e.eval(
        \\let top=Object.create(null), middle=Object.create(top), obj=Object.create(middle);
        \\function read(x){return x.missing}
        \\let n=0;
        \\for(let j=0;j<150;++j)n+=read(obj)===undefined;
        \\n;
    , "absence.js");
    try std.testing.expectEqual(150, got.asNum());
    try std.testing.expect(e.stats.missing_hits >= 140);
    try e.collect();
    const result = try e.eval(
        \\let out=[read(obj)], count=0;
        \\Object.setPrototypeOf(top,{missing:5});out.push(read(obj));
        \\Object.setPrototypeOf(top,null);out.push(read(obj));
        \\middle.missing=9;out.push(read(obj)); delete middle.missing;
        \\out.push(read(obj));obj.missing=13;out.push(read(obj));delete obj.missing;
        \\Object.defineProperty(middle,"missing",{get(){count++;return this===obj?18:24}});
        \\out.push(read(obj),count);
        \\out.join()
    , "present.js");
    try std.testing.expectEqualStrings(",5,,9,,13,18,1", result.bytes());
}

test "comparison branches preserve unordered comparisons and result values" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .optimized, .gc_interval = 12 });
    defer e.deinit();
    const out = try e.eval(
        \\function eq(v) {
        \\    if (v === 0) return "zero";
        \\    if (v == null) return "empty";
        \\    return v + 1;
        \\}
        \\function test(a,b) {
        \\    let s = a === b && 5;
        \\    if (a < b) return [s,"lt"].join();
        \\    if (a >= b) return [s,"ge"].join();
        \\    return [s,"nan"].join();
        \\}
        \\[eq(-0),eq("4"),eq(undefined),eq(8),test(2,2),test(NaN,2),test(-1,0)].join("|")
    , "flags.js");
    try std.testing.expectEqualStrings("zero|41|empty|9|5,ge|false,nan|false,lt", out.bytes());
    try std.testing.expect(e.stats.branch_sites >= 4);
}

test "an unordered numeric branch keeps NaN in native code and retries coercion once" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer e.deinit();
    const less = try e.eval(
        \\function less(a, b) {
        \\    if (a < b) return 1;
        \\    return 0;
        \\}
        \\less
    , "numeric-branch.js");
    try e.retain(less);
    defer e.release(less);
    const first = try e.call(less, Value.undef, &.{ Value.int(1), Value.int(2) });
    try std.testing.expect(first.is(Value.int(1)) and e.stats.branch_sites > 0);
    const before = e.stats.deoptimizations;
    const nan = Value.num(std.math.nan(f64));
    const left = try e.call(less, Value.undef, &.{ nan, Value.int(2) });
    const right = try e.call(less, Value.undef, &.{ Value.int(1), nan });
    try std.testing.expect(left.is(Value.int(0)) and right.is(Value.int(0)));
    try std.testing.expectEqual(before, e.stats.deoptimizations);

    const input = try e.eval(
        \\var conversions = 0;
        \\({ valueOf() { ++conversions; return -1; } })
    , "numeric-conversion.js");
    const coerced = try e.call(less, Value.undef, &.{ input, Value.int(0) });
    try std.testing.expect(coerced.is(Value.int(1)));
    try std.testing.expect((try e.eval("conversions", "count.js")).is(Value.int(1)));
    try std.testing.expect(e.stats.deoptimizations > before);
}

test "minor GC remembers old functions and new class fields only on mutation" {
    const Object = @import("heap.zig").Object;
    for ([_]JitMode{ .off, .optimized }) |mode| {
        if (!jit_supported and mode != .off) continue;
        var e = try Engine.init(std.testing.allocator, .{ .jit = mode });
        defer e.deinit();
        const ctor = try e.eval(
            \\function maker(x) { return v => x = v || x; }
            \\let closures = Array.from({length:200}, (_,i) => maker({i}));
            \\let tag = a => a;
            \\function literal(){return tag`ok`}
            \\class C { n = closures[100]().i; }
            \\C
        , "functions.js");
        try e.collect();
        const obj = Object.from(ctor);
        try std.testing.expect(obj.flags.clean);
        _ = try e.eval(
            \\C.f=()=>({answer:17});
            \\Object.defineProperty(C,"x",{get(){return closures[1]().i}});
            \\Object.setPrototypeOf(C,{marker:{i:6}});
            \\closures[1]({i:5});
            \\let saved=literal();
        , "write-functions.js");
        try std.testing.expect(!obj.flags.clean);
        e.heap.threshold = e.heap.live;
        try e.safepoint();
        try std.testing.expectEqual(1, e.heap.minor_collections);
        // The new method stays young for one more cycle.
        try std.testing.expect(!obj.flags.clean);
        e.heap.threshold = e.heap.live;
        try e.safepoint();
        try std.testing.expectEqual(2, e.heap.minor_collections);
        const first = try e.eval(
            \\[C.f().answer,C.x,C.marker.i,new C().n,literal()===saved].join()
        , "read-functions.js");
        try std.testing.expectEqualStrings("17,5,6,100,true", first.bytes());
        try e.collect();
        try std.testing.expect(obj.flags.clean);
        _ = try e.eval("closures[100]({i:54});", "cell.js");
        try std.testing.expect(obj.flags.clean);
        e.heap.threshold = e.heap.live;
        try e.safepoint();
        try std.testing.expectEqual(3, e.heap.minor_collections);
        try e.collect();
        const next = try e.eval("[C.x,new C().n,literal()===saved].join()", "read-after-major.js");
        try std.testing.expectEqualStrings("5,54,true", next.bytes());
    }
}

const managed_extra = @import("execution.zig").managed_start - 64;

test "deep calls preserve GC roots and restore the call stack after errors" {
    // Go the same distance past the start of the managed stack in every build.
    const extra = managed_extra;
    const top = 280 + extra;
    const caught = 190 + extra;
    const sums = [_]usize{ 2 + top * (top + 1) / 2, 41 + caught * (caught + 1) / 2 - 80 * 81 / 2 };
    var buffer: [80]u8 = undefined;
    const want = try std.fmt.bufPrint(&buffer, "{d},{d},RangeError,4097", .{ sums[0], sums[1] });
    for ([_]JitMode{ .off, .baseline, .auto, .optimized }) |mode| {
        if (!jit_supported and mode != .off) continue;
        var engine = try Engine.init(std.testing.allocator, .{ .jit = mode, .max_call_depth = 330 + extra, .gc_interval = 56 });
        defer engine.deinit();
        _ = try engine.eval(std.fmt.comptimePrint("var extra={d}", .{extra}), "extra.js");
        const out = try engine.eval(
            \\let count=0;
            \\function dive(n,cb) {
            \\   let saved={n};
            \\   try {
            \\     if (n===0) return cb();
            \\     let value=dive(n-1,cb);
            \\     return value+saved.n;
            \\   } catch(e) {
            \\     if(n===80 && e.tag) return e.tag;
            \\     throw e;
            \\   } finally { count++; }
            \\}
            \\let first=dive(280+extra,()=>2), second=dive(190+extra,()=>{throw {tag:41}}), kind;
            \\try{dive(501+extra,()=>0)}catch(e){kind=e.name}
            \\[first,second,kind,dive(90,()=>2)].join();
        , "deep.js");
        try std.testing.expectEqualStrings(want, out.bytes());
        try std.testing.expect(engine.stats.heap_calls > 270);
        try std.testing.expect(engine.frame == null);
        try std.testing.expectEqual(0, engine.managed_depth);
        try std.testing.expectEqual(0, engine.call_depth);
        try std.testing.expectEqual(0, engine.register_top);
        try engine.collect();
        try std.testing.expect((try engine.eval("count", "after.js")).asNum() > 800);
        if (mode != .off) try std.testing.expectEqual(0, engine.stats.interpreted_entries);
    }
}

test "deep calls charge fuel without retaining suspended parents" {
    var engine = try Engine.init(std.testing.allocator, .{ .fuel = 156 + 2 * managed_extra });
    defer engine.deinit();
    // Compilation has a cost too. Measure only the calls here.
    const code = try engine.compile("function f(n){let y=f(n+1);return y+n} f(1)", "deep-fuel.js");
    defer engine.releaseCode(code);
    engine.renewFuel();
    try std.testing.expectError(error.ExecutionLimit, engine.run(code));
    try std.testing.expect(engine.stats.heap_calls > 20);
    try std.testing.expect(engine.frame == null);
    try std.testing.expectEqual(0, engine.managed_depth);
    try std.testing.expectEqual(0, engine.call_depth);
    try std.testing.expectEqual(0, engine.register_top);
}

test "realm detachment preserves private bindings across navigation and collection" {
    const io = std.testing.io;
    var machine = try Engine.init(std.testing.allocator, .{ .io = io, .dialect = .{ .d8 = true }, .threshold = 3 });
    defer machine.deinit();
    var shell = Shell{ .started = std.Io.Clock.awake.now(io) };
    defer shell.deinit(&machine);
    try shell.install(&machine);
    _ = try machine.eval(
        \\let id=Realm.createAllowCrossRealmAccess(), g=Realm.global(id);
        \\let [read,inc,external]=Realm.eval(id,
        \\   "var n=12; [()=>n,()=>++n,()=>globalThis.n]");
        \\for(let i=0;i<40;i++){read();external()}
    , "live.js");
    try machine.collect();
    const detached = try machine.eval(
        \\Realm.detachGlobal(id);
        \\let msg;try{external()}catch(e){msg=e.message}
        \\[msg,read(),inc(),Realm.owner(g),Object.getPrototypeOf(g)===null,Realm.global(id)===g].join();
    , "detach.js");
    try std.testing.expectEqualStrings("no access,12,13,,true,true", detached.bytes());
    machine.heap.threshold = machine.heap.live;
    try machine.safepoint();
    _ = try machine.eval(
        \\Realm.navigate(id);
        \\Realm.eval(id,"var n=31");
    , "navigate.js");
    try machine.collect();
    const after = try machine.eval(
        \\let denied;try { g.n } catch(e){denied=e.message}
        \\[denied, Realm.global(id)===g, Realm.owner(g)===id, Realm.eval(id,"n"), read(),inc()].join();
    , "after.js");
    try std.testing.expectEqualStrings("no access,true,true,31,13,14", after.bytes());
}

test "Function call forwarding rechecks the callee, depth, captured state and receiver" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 4, .gc_interval = 11 });
    defer e.deinit();
    const first = try e.eval(
        \\function factory(v){return function(a,b){"use strict";if(a<0)throw v;return this.x+a+b+v;}}
        \\function via(fn,r,x,y){try{return fn.call(r,x,y)}catch(err){return "caught "+err}}
        \\let a=factory(1),b=factory(3),r={x:4},sum=0;
        \\for(let i=0;i<300;i++)sum+=via(i&1?a:b,r,i,2);
        \\sum;
    , "forward.js");
    try std.testing.expectEqual(47250, first.asNum());
    try std.testing.expect(e.stats.forwarded_calls > 250);
    try e.collect();
    const changed = try e.eval(
        \\const proxy = new Proxy(b,{apply(t,r,args){return 2*Reflect.apply(t,r,args);}});
        \\let out=[via(b,r,-1,2),via(proxy,r,3,7),via((x,y)=>x-y,r,7,3),via(b,r,3,7)];
        \\a.call=function(self,x,y){return self.x*x*y};
        \\out.push(via(a,r,3,7));delete a.call;
        \\out.push(via(a,r,3,7));out.join();
    , "forward-change.js");
    try std.testing.expectEqualStrings("caught 3,34,4,17,84,15", changed.bytes());
    try std.testing.expectEqual(0, e.call_depth);
    try std.testing.expectEqual(0, e.register_top);
}

test "countdown loops commit only finished iterations before getters and preserve fuel limits" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .optimized, .threshold = 2 });
    defer e.deinit();
    const result = try e.eval(
        \\function add(data,p,n){
        \\    let s=0;
        \\    try{do{s+=data[p++];}while(--n);}
        \\    catch(e){return [s,p,n,e].join();}
        \\    return [s,p,n].join();
        \\}
        \\const data=Array(512).fill(3);
        \\for(let i=0;i<64;i++)add(data,20,213);
        \\add(data,13,457)
    , "countdown.js");
    try std.testing.expectEqualStrings("1371,470,0", result.bytes());
    try std.testing.expect(e.stats.countdown_entries >= 64);
    const changed = try e.eval(
        \\let hits=0;
        \\Object.defineProperty(data,330,{get(){hits++;throw "stop";}});
        \\[add(data,19,376),add(data,330,0),add(data,330,-5),add(data,330,1.3),hits].join("/")
    , "countdown-bailout.js");
    try std.testing.expectEqualStrings("933,331,65,stop/0,331,0,stop/0,331,-5,stop/0,331,1.3,stop/4", changed.bytes());
    var bounded = try Engine.init(std.testing.allocator, .{ .jit = .optimized, .fuel = 11 });
    defer bounded.deinit();
    try std.testing.expectError(error.ExecutionLimit, bounded.eval("function f(n){let s=0;do{s+=n}while(--n);return s} f(4000)", "bounded.js"));
    try std.testing.expectEqual(0, bounded.stats.countdown_entries);
}

test "async GC frees a completed generator frame before resolving its promise" {
    const io = std.testing.io;
    var machine = try Engine.init(std.testing.allocator, .{ .io = io, .track_rejections = true });
    defer machine.deinit();
    var shell = Shell{ .started = std.Io.Clock.awake.now(io), .expose_gc = true };
    defer shell.deinit(&machine);
    try shell.install(&machine);
    _ = try machine.eval(
        \\function* stream(x) { yield x; return 7 }
        \\const iterator=stream({token:12}), weak=new WeakRef(iterator.next().value);
        \\if(iterator.next().value!==7) throw Error("return");
        \\let observed="before";
        \\gc({type:"major",execution:"async"}).then(()=>{
        \\  observed=[weak.deref()===undefined, iterator.next().done, iterator.return(9).value].join(",");
        \\});
        \\clearTimeout(0);
    , "stream.js");
    try std.testing.expectEqualStrings("before", (try machine.eval("observed", "before.js")).bytes());
    const before = machine.heap.collections;
    try shell.runEvents(&machine);
    try std.testing.expect(machine.heap.collections > before);
    try std.testing.expect(machine.takeUnhandledRejection() == null);
    try std.testing.expectEqualStrings("true,true,9", (try machine.eval("observed", "after.js")).bytes());
}

test "shell profiler retains a listener and records the JS caller of explicit samples" {
    const io = std.testing.io;
    var machine = try Engine.init(std.testing.allocator, .{ .io = io, .dialect = .{ .d8 = true } });
    defer machine.deinit();
    var shell = Shell{ .started = std.Io.Clock.awake.now(io) };
    defer shell.deinit(&machine);
    try shell.install(&machine);
    _ = try machine.eval(
        \\let profiles=[];
        \\d8.profiler.setOnProfileEndListener(s=>{
        \\  profiles.push(JSON.parse(s));
        \\  if(profiles.length===1) console.profile();
        \\});
        \\Error.stackTraceLimit=0;
        \\console.profile();
    , "setup.js");
    try machine.collect();
    const answer = try machine.eval(
        \\function café() { d8.profiler.triggerSample(); }
        \\café(); café(); console.profileEnd();
        \\café(); console.profileEnd(); console.profileEnd();
        \\profiles.map(p=>{
        \\  const f=p.nodes.find(n=>n.callFrame.functionName==="café");
        \\  if(!f || f.callFrame.url!=="recording.js" || p.samples.length!==p.timeDeltas.length ||
        \\     p.endTime<p.startTime || !p.timeDeltas.every(t=>t>=0)) return -1;
        \\  const target=p.nodes.find(n=>f.children.includes(n.id) && n.callFrame.functionName==="triggerSample");
        \\  return p.samples.filter(i=>i===target.id).length;
        \\}).join(",");
    , "recording.js");
    try std.testing.expectEqualStrings("2,1", answer.bytes());
    // Discarding a realm with an open profile must free its sample arena.
    _ = try machine.eval("console.profile()", "abandoned.js");
}

test "d8 stack accessors follow the target realm and survive collection" {
    const io = std.testing.io;
    var machine = try Engine.init(std.testing.allocator, .{ .io = io, .dialect = .{ .d8 = true } });
    defer machine.deinit();
    var shell = Shell{ .started = std.Io.Clock.awake.now(io) };
    defer shell.deinit(&machine);
    try shell.install(&machine);
    _ = try machine.eval(
        \\const dest={}, r=Realm.create();
        \\Realm.eval(r,"(function hidden(obj){Error.captureStackTrace(obj)})")(dest);
        \\Error.prepareStackTrace=(_,sites)=>sites;
        \\const e=new Error("text",{cause:4});
    , "cross.js");
    try machine.collect();
    const result = try machine.eval(
        \\const frames=dest.stack;
        \\const getter=o=>Object.getOwnPropertyDescriptor(o,"stack").get;
        \\const flags=[frames.length>0, frames.every(f=>f.getThis()===undefined &&
        \\  f.getFunction()===undefined && f.getFunctionName()===null), getter(e)===getter(dest)];
        \\delete Error.prepareStackTrace;
        \\e.stack=81;
        \\flags.push(getter(e)===getter(dest),e.stack,Object.keys(e).length,Object.getOwnPropertyNames(e).join(":"));
        \\flags.join(",");
    , "accessor.js");
    try std.testing.expectEqualStrings("true,true,true,true,81,0,stack:message:cause", result.bytes());
}

test "omitting native hit counters keeps optimized code and side exits active" {
    if (!jit_supported) return error.SkipZigTest;
    for ([_]bool{ false, true }) |enabled| {
        var machine = try Engine.init(std.testing.allocator, .{ .inline_counters = enabled, .jit = .optimized });
        defer machine.deinit();
        const result = try machine.eval(
            \\function reduce(a,n){let s=0,i=0; do{s+=a[i++]}while(--n);return s}
            \\const a=Array(260).fill(3);
            \\for(let j=0;j<80;j++) reduce(a,230);
            \\let reads=0;
            \\Object.defineProperty(a,170,{get(){reads++;return 9}});
            \\[reduce(a,220),reads].join()
        , "counters.js");
        try std.testing.expectEqualStrings("666,1", result.bytes());
        try std.testing.expect(machine.stats.optimized_entries > 0);
        try std.testing.expectEqual(enabled, machine.stats.countdown_entries > 0);
        try std.testing.expectEqual(0, machine.stats.fallbacks);
    }
}

test "nested substring views trace their flat source across major and minor collections" {
    const S = @import("value.zig").String;
    var machine = try Engine.init(std.testing.allocator, .{ .gc_interval = 32 });
    defer machine.deinit();
    const source = try machine.eval(
        \\const spans=[];
        \\let big="π😀Q".repeat(500);
        \\for (let i=0; i<250; ++i) {
        \\  big=big.slice(1,-1);
        \\  if (i%51===0) spans.push(big);
        \\}
        \\spans.push(big.slice(0,72));
        \\big;
    , "spans.js");
    const s = source.ptr(S);
    try std.testing.expect(s.header.kind == .substring);
    try std.testing.expect(s.storage.view.root.header.kind == .string);
    try std.testing.expectEqual(250, s.storage.view.start);
    try std.testing.expectEqual(1500, s.length);
    try machine.collect();
    for (0..s.length + 1) |i| {
        const pos = s.offset(i);
        try std.testing.expectEqual(i, s.unitsBefore(pos));
    }
    const small = try machine.eval("spans.at(-1)", "token.js");
    try std.testing.expect(small.ptr(S).header.kind == .string);
    const view = try machine.eval(
        \\let key="abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ".slice(14,-13);
        \\key
    , "literal.js");
    try std.testing.expect(view.ptr(S).header.kind == .substring);
    try std.testing.expect(view.ptr(S).storage.view.root.header.kind == .literal);
    _ = try machine.eval("big=null;spans.length=0;0", "other.js");
    try machine.collect();
    try std.testing.expectEqualStrings("opqr", (try machine.eval("key.substring(0,4)", "key.js")).bytes());
    _ = try machine.eval("key=null", "drop.js");
    try machine.collect();
    try std.testing.expectEqual(0, machine.programs.items.len);
}

test "polymorphic call sites enter each eligible optimized closure with the live receiver" {
    try exercisePolymorphicCalls(.stub);
}

test "polymorphic call sites inline both methods across scripts with the live receiver" {
    try exercisePolymorphicCalls(.inlined);
}

fn exercisePolymorphicCalls(comptime path: enum { stub, inlined }) !void {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 4 });
    defer e.deinit();
    // Reading a mapped argument keeps both methods on the known-call
    // path. Reading the formal directly allows the entire chain to inline.
    const arg = if (path == .stub) "arguments[0]" else "i";
    _ = try e.eval("function send(obj, i) { return obj.run(i, 4); }" ++
        "let left = { k:3, run(i, j) {" ++
        "    if(i < 0) throw new RangeError();" ++
        "    return this.k+" ++ arg ++ "+j;" ++
        "} };" ++
        "let right = { k:5, run(i, j) {" ++
        "    if(i < 0) throw new Error();" ++
        "    return this.k+" ++ arg ++ "*j;" ++
        "} };" ++
        "for(let i=0;i<80;i++) send(i%2 ? left : right, i);", "warm.js");
    try e.collect();
    const earlier = e.stats.known_calls;
    const hits = e.stats.ssa_hits;
    const answer = try e.eval(
        \\let sum=0;
        \\for (let i=0; i<200; ++i) sum += send(i%2 ? left : right, i);
        \\sum;
    , "two-targets.js");
    try std.testing.expectEqual(50800, answer.asNum());
    switch (path) {
        .stub => try std.testing.expect(e.stats.known_calls >= earlier + 390),
        .inlined => {
            try std.testing.expect(e.stats.ssa_hits >= hits + 195);
            try std.testing.expect(e.stats.known_calls - earlier < 5);
        },
    }
    const result = try e.eval(
        \\let count=0;
        \\const proxy = new Proxy(right.run, {apply(f, o, args) { count++; return Reflect.apply(f,o,args) }});
        \\let tmp = {k:11, run: proxy};
        \\let values = [send(tmp,2),count];
        \\tmp.run = function*(i,j){yield i+j};
        \\values.push(send(tmp,9).next().value);
        \\tmp.run = (i,j) => i-j;
        \\values.push(send(tmp,17));
        \\tmp.run = class C {};
        \\try { send(tmp, 1) } catch (e) { values.push(e.name) }
        \\try { send(left,-1) } catch(e) { values.push(e.name) }
        \\values.push(send(right, 5));
        \\values.join();
    , "misses.js");
    try std.testing.expectEqualStrings("19,1,13,13,TypeError,RangeError,25", result.bytes());
    try std.testing.expectEqual(0, e.call_depth);
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "optimized arrow entries load this and new.target from their live closures" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 4 });
    defer e.deinit();
    const call = try e.eval(
        \\function factory(key) {
        \\    this.key = key;
        \\    return x => {
        \\        try {
        \\            if (x < 0) throw new.target;
        \\            return this.key + x + (new.target === factory ? 100 : 0);
        \\        } catch (t) { return t === factory ? "new" : "call" }
        \\    };
        \\}
        \\let a = new factory(5), b = factory.call({}, 7), dst = { key:500 }, sum = 0;
        \\for (let i = 0; i < 200; ++i) {
        \\    dst.run = i % 2 ? b : a;
        \\    sum += dst.run(i);
        \\}
        \\sum
    , "optimized-arrows.js");
    try std.testing.expectEqual(31100, call.asNum());
    try std.testing.expect(e.stats.known_calls > 185);
    try e.collect();
    const answer = try e.eval(
        \\function go(f,n) { return f(n) }
        \\for(let i=0;i<40;i++) go(i%2 ? b : a,i);
        \\class Base { constructor() {this.key=41} }
        \\class Child extends Base {
        \\    constructor() {
        \\        const read = x => this.key + x;
        \\        let error;
        \\        try {go(read,0)} catch(e){error=e.name}
        \\        super();
        \\        this.answer=[error,go(read,1),go(a,-1),go(b,-1),go(a,1),go(b,1)];
        \\    }
        \\}
        \\new Child().answer.join()
    , "changed-arrows.js");
    try std.testing.expectEqualStrings("ReferenceError,42,new,call,106,8", answer.bytes());
    try std.testing.expectEqual(0, e.call_depth);
    try std.testing.expectEqual(0, e.register_top);
}

test "sweeping inline records respects mixed layouts, survivors and the nursery boundary" {
    const Object = @import("heap.zig").Object;
    var e = try Engine.init(std.testing.allocator, .{});
    defer e.deinit();
    try e.collect();
    const initial = e.heap.live;
    const proto = e.proto(.object);
    const anchor = try e.heap.plainRecord(proto);
    try e.retain(anchor);
    try e.collect();
    try std.testing.expectEqual(initial + 1, e.heap.live);
    try std.testing.expectEqual(e.heap.live, e.heap.old_count);
    try std.testing.expectEqual(&Object.from(anchor).header, e.heap.members[e.heap.old_count - 1]);
    // Leave the last allocated old object unmarked at the next minor GC.
    e.release(anchor);

    var roots: [8]Value = undefined;
    for (&roots, 0..) |*root, k| {
        for (0..257) |i| {
            // The private list lives in a separate pool. Break otherwise
            // consecutive runs with both a different pool and a large array.
            if (i == 90) _ = try e.array(&.{ Value.zero, Value.zero, Value.zero, Value.zero, Value.zero });
            const v = if (i == 45) try e.heap.plain(proto, .ordinary) else try e.heap.plainRecord(proto);
            const obj = Object.from(v);
            try obj.put(e.a, "x", .{ .value = Value.int(i + k) });
            if (i == 27 or i == 189) {
                for ([_][]const u8{ "a", "b", "c", "d" }) |key| try obj.put(e.a, key, .{ .value = v });
            }
            if (i == 35) _ = try obj.dictionaryStorage(e.a);
            if (i == 45) try obj.itemList().append(e.a, v);
            if (i == 113) {
                try e.retain(v);
                root.* = v;
            }
        }
    }
    const before = e.heap.freed;
    e.heap.threshold = e.heap.live;
    try e.safepoint();
    try std.testing.expectEqual(1, e.heap.minor_collections);
    try std.testing.expectEqual(257 * roots.len, e.heap.freed - before);
    try std.testing.expectEqual(initial + 1 + roots.len, e.heap.live);
    for (0..512) |_| _ = try e.heap.plainRecord(proto);
    try e.collect();
    try std.testing.expectEqual(initial + roots.len, e.heap.live);
    for (roots, 0..) |v, i| {
        try std.testing.expect((try e.get(v, "x")).is(Value.int(113 + i)));
        e.release(v);
    }
    try e.collect();
    try std.testing.expectEqual(initial, e.heap.live);
}

test "fresh literal batches preserve late property storage and young edges across collections" {
    const Object = @import("heap.zig").Object;
    var e = try Engine.init(std.testing.allocator, .{});
    defer e.deinit();
    const proto = e.proto(.object);
    var site = @import("bytecode.zig").Literal{ .names = &.{ "x", "y" }, .sparse_indices = false };
    const owner = try e.heap.plainRecord(proto);
    try e.retain(owner);
    try Object.from(owner).initLiteral(e.a, &site, &.{ Value.zero, Value.zero });
    try e.collect();
    const initial = e.heap.live;
    const n = 2801;
    var columns: [2 * n]Value = undefined;
    for (&columns, 0..) |*entry, i| entry.* = Value.int(i);
    var rows: [n]Value = undefined;
    for (0..5) |pass| {
        try e.heap.literalBatch(proto, &site, &columns, n, &rows);
        // Force different destruction paths on separate pages. The test
        // allocator will catch an external store lost in a bulk release.
        for ([_][]const u8{ "a", "b", "c" }) |key| try e.put(rows[701], key, rows[1]);
        _ = try Object.from(rows[1455]).dictionaryStorage(e.a);
        _ = try Object.from(rows[2360]).describeFields(e.a);
        try e.put(owner, "x", rows[pass + 41]);
        try e.put(rows[pass + 41], "y", rows[n - 2]);
        const before = e.heap.freed;
        e.heap.threshold = e.heap.live;
        try e.safepoint();
        try std.testing.expect(e.heap.freed >= before + n - 2);
        try std.testing.expect(e.heap.batch_nursery);
        const held = try e.get(owner, "x");
        // Each owner is replaced after a single cycle and stays young.
        try std.testing.expect(!Object.from(held).header.old);
        try std.testing.expectEqual(Value.int(pass + 41).bits, (try e.get(held, "x")).bits);
        const child = try e.get(held, "y");
        try std.testing.expectEqual(Value.int(2 * n - 2).bits, (try e.get(child, "y")).bits);
    }
    // A higher survival rate turns aging off again.
    try e.heap.literalBatch(proto, &site, &columns, n, &rows);
    const keep = try e.array(rows[0..1200]);
    try e.retain(keep);
    e.heap.threshold = e.heap.live;
    try e.safepoint();
    try std.testing.expect(!e.heap.batch_nursery);
    try std.testing.expectEqual(Value.int(825).bits, (try e.get(rows[825], "x")).bits);
    e.release(keep);
    // A fixed interval always wins, even when the whole batch dies.
    e.heap.target_interval = 500;
    try e.heap.literalBatch(proto, &site, &columns, n, &rows);
    e.heap.threshold = e.heap.live;
    try e.safepoint();
    try std.testing.expect(!e.heap.batch_nursery);
    try std.testing.expectEqual(e.heap.live + 500, e.heap.threshold);
    try e.collect();
    try std.testing.expectEqual(initial + 2, e.heap.live);
    e.release(owner);
}

test "d8 import attributes and inline modules preserve identity, source and evaluation order" {
    for ([_]JitMode{ .off, .baseline, .auto, .optimized }) |tier| {
        if (!jit_supported and tier != .off) continue;
        var e = try Engine.init(std.testing.allocator, .{ .jit = tier, .threshold = 2, .dialect = .{ .d8 = true } });
        defer e.deinit();
        const ns = try e.evalModule(
            \\import text from "data:text/javascript,hello/%20/../world" with {type:"text", extra:"x"};
            \\const spec="data:text/javascript,globalThis.times++;export const s='a/b/../🙂%20';export const url=import.meta.url;";
            \\globalThis.times=0;
            \\const a=await import(spec, {with:{other:"ok"}});
            \\const b=await import(spec);
            \\const c=await import("data:text/javascript,42", {with:{type:"json"}});
            \\let log=[];
            \\try {await import(spec,{with:{get a(){log.push("a");return 1},get b(){log.push("b");return "s"}}})}
            \\catch(e){log.push(e.name)}
            \\try {await import("https://example.invalid/test.mjs")}catch(e){log.push(e.name)}
            \\export const result=[a===b,times,a.url===spec,a.s==="a/b/../🙂%20",text,c.default,Object.keys(import.meta),...log].join();
        , "main.mjs");
        try e.collect();
        try std.testing.expectEqualStrings("true,1,true,true,hello/%20/../world,42,url,a,b,TypeError,Error", (try e.get(ns, "result")).bytes());
    }
}

test "for-in shares only the name snapshot and drops its weak reference at GC" {
    const iterator = @import("iterator.zig");
    const Object = @import("heap.zig").Object;
    var e = try Engine.init(std.testing.allocator, .{});
    defer e.deinit();
    const objects = try e.eval("globalThis.pair = [{a:1,b:2},{a:3,b:4}]", "names.js");
    const pair = Object.from(objects).itemSlice();
    const left = (try iterator.plainEnumeration(&e, pair[0])).?;
    const right = (try iterator.plainEnumeration(&e, pair[1])).?;
    const keys = Object.from(left).data.iterator.target;
    try std.testing.expect(keys.is(Object.from(right).data.iterator.target));
    try std.testing.expectEqualStrings("a", (try iterator.next(&e, left)).value.bytes());
    try std.testing.expectEqualStrings("a", (try iterator.next(&e, right)).value.bytes());
    try e.retain(right);
    defer e.release(right);
    try e.collect();
    for (e.heap.enumeration_keys) |slot| try std.testing.expect(slot.keys.is(Value.undef));
    try std.testing.expectEqualStrings("b", (try iterator.next(&e, right)).value.bytes());
    _ = try e.eval("Object.defineProperty(Object.prototype,'inherited',{value:5,configurable:true})", "hidden.js");
    try std.testing.expect(try iterator.plainEnumeration(&e, pair[0]) != null);
    _ = try e.eval("Object.defineProperty(Object.prototype,'inherited',{enumerable:true})", "reveal.js");
    try std.testing.expect(try iterator.plainEnumeration(&e, pair[1]) == null);
    _ = try e.eval("delete Object.prototype.inherited", "remove.js");
    try std.testing.expect(try iterator.plainEnumeration(&e, pair[1]) != null);
}

test "dense key names survive an active interval and leave the roots on idle or explicit GC" {
    const Object = @import("heap.zig").Object;
    var e = try Engine.init(std.testing.allocator, .{});
    defer e.deinit();
    try e.collect();
    const first = try e.eval(
        \\const view=new Uint16Array(1024);
        \\const saved=Object.keys(view);
        \\saved[511]="edited";
        \\saved
    , "index-names.js");
    const cache = e.index_keys;
    try std.testing.expect(cache.isObject() and !cache.is(first));
    try std.testing.expectEqual(1024, Object.from(cache).itemSlice().len);
    e.heap.threshold = e.heap.live;
    try e.safepoint();
    try std.testing.expect(e.index_keys.is(cache));
    try std.testing.expect(!e.index_keys_used);
    const again = try e.eval(
        \\const next=Object.keys(view.subarray(0,600));
        \\[saved[511],next[511],next[512],next[599],next.length].join()
    , "reuse.js");
    try std.testing.expectEqualStrings("edited,511,512,599,600", again.bytes());
    try std.testing.expect(e.index_keys.is(cache) and e.index_keys_used);
    for (0..2) |_| {
        e.heap.threshold = e.heap.live;
        try e.safepoint();
    }
    try std.testing.expect(e.index_keys.is(Value.undef));
    _ = try e.eval("Object.keys(view)", "repopulate.js");
    try std.testing.expect(e.index_keys.isObject());
    try e.collect();
    try std.testing.expect(e.index_keys.is(Value.undef));
    const kept = try e.eval("saved[1023] + '/' + next[599]", "retained.js");
    try std.testing.expectEqualStrings("1023/599", kept.bytes());
}

test "large enumerations share a bounded prefix and trace the rest with each result" {
    const Object = @import("heap.zig").Object;
    var e = try Engine.init(std.testing.allocator, .{});
    defer e.deinit();
    _ = try e.eval(
        \\const names=Object.keys(new Uint8Array(33000));
        \\const digits=Object.keys(new Array(33001).fill(0));
        \\names[32767]="a"; names[32768]="b";
    , "large-keys.js");
    try std.testing.expect(e.index_keys.isObject());
    try std.testing.expectEqual(32768, Object.from(e.index_keys).itemSlice().len);
    try e.collect();
    try std.testing.expect(e.index_keys.is(Value.undef));
    const after = try e.eval(
        \\[names.length,names[32767],names[32768],names[32999],
        \\ digits.length,digits[32767],digits[32768],digits[33000]].join()
    , "large-keys-retained.js");
    try std.testing.expectEqualStrings("33000,a,b,32999,33001,32767,32768,33000", after.bytes());
}

test "metered enumeration does not retain private index arrays" {
    for ([_]Options{ .{ .fuel = 100_000 }, .{ .max_heap_bytes = 16 * 1024 * 1024 } }) |options| {
        var e = try Engine.init(std.testing.allocator, options);
        defer e.deinit();
        const answer = try e.eval("Object.keys(new Uint8Array(513))[512]", "metered-keys.js");
        try std.testing.expectEqualStrings("512", answer.bytes());
        try std.testing.expect(e.index_keys.is(Value.undef));
    }
}

test "ordinary enumeration rechecks pending names in the active dialect" {
    for ([_]bool{ false, true }) |d8| {
        var e = try Engine.init(std.testing.allocator, .{ .dialect = .{ .d8 = d8 } });
        defer e.deinit();
        const result = try e.eval(
            \\Object.defineProperty(Object.prototype,"pending",{value:9,configurable:true});
            \\const log = [];
            \\for (const o of [{a:1,pending:2},{a:3,pending:4},new Proxy({a:5}, {})]) {
            \\    for (const k in o) {
            \\        log.push(k, o[k]);
            \\        if (k === "a" && o.a === 1) delete o.pending;
            \\        if (k === "a" && o.a === 3) Object.defineProperty(o,"pending",{enumerable:false});
            \\    }
            \\}
            \\log.join()
        , "pending-enumeration.js");
        try std.testing.expectEqualStrings(if (d8) "a,1,pending,9,a,3,pending,4,a,5" else "a,1,a,3,a,5", result.bytes());
    }
}

test "d8 deferred namespaces follow a changed prototype during enumeration" {
    for ([_]JitMode{ .off, .baseline, .auto, .optimized }) |tier| {
        if (!jit_supported and tier != .off) continue;
        var e = try Engine.init(std.testing.allocator, .{ .jit = tier, .threshold = 2, .dialect = .{ .d8 = true } });
        defer e.deinit();
        _ = try e.compileModule("globalThis.log.push('eval');export const second = 2;", "lazy.mjs");
        const ns = try e.evalModule(
            \\import defer * as lazy from "./lazy.mjs";
            \\globalThis.log=[];
            \\const obj={first:1,second:0};
            \\for(const key in obj) {
            \\  log.push(key);
            \\  if(key==="first") {delete obj.second;Object.setPrototypeOf(obj,lazy)}
            \\}
            \\export const trace=log.join();
        , "main.mjs");
        try std.testing.expectEqualStrings("first,eval,second", (try e.get(ns, "trace")).bytes());
    }
}

test "d8 source constructors survive a prototype edit and AbortJS escapes JavaScript handlers" {
    var e = try Engine.init(std.testing.allocator, .{ .dialect = .{ .d8 = true, .native_syntax = true, .source_phase_imports = true } });
    defer e.deinit();
    _ = try e.eval(
        \\const original = %GetAbstractModuleSource();
        \\original.prototype.constructor = 42;
    , "source-ctor.js");
    try e.collect();
    try std.testing.expect((try e.eval(
        \\original === %GetAbstractModuleSource() && Object.getPrototypeOf(WebAssembly.Module) === original
    , "source-ctor.js")).is(Value.yes));
    try std.testing.expectError(error.Terminated, e.eval("try { %AbortJS('halt'); } catch(e) {}", "abort.js"));
    try std.testing.expectEqual(0, e.call_depth);
    try std.testing.expectEqual(42, (try e.eval("6*7", "after.js")).asNum());
}

test "dynamic functions resolve imports relative to the creator after releasing its code" {
    for ([_]JitMode{ .off, .baseline, .auto, .optimized }) |tier| {
        if (!jit_supported and tier != .off) continue;
        var engine = try Engine.init(std.testing.allocator, .{ .jit = tier, .threshold = 1, .dialect = .{ .d8 = true } });
        defer engine.deinit();
        _ = try engine.compileModule("export const x=1;", "a/leaf.mjs");
        _ = try engine.compileModule("export const x=2;", "b/leaf.mjs");
        const code = try engine.compile(
            \\globalThis.factories = [
            \\  new Function("return import('./leaf.mjs')"),
            \\  new Function("return eval(\"import('./leaf.mjs')\")"),
            \\  eval("new Function(\"return import('./leaf.mjs')\")"),
            \\  new Function("return () => import('./leaf.mjs')")(),
            \\  new Function("return import('./leaf.mjs')\n//# sourceURL=virtual/leaf.js")
            \\];
        , "a/factory.js");
        _ = try engine.run(code);
        engine.releaseCode(code);
        try engine.collect();
        const ns = try engine.evalModule(
            \\let xs=[];
            \\for (const fn of factories) xs.push((await fn()).x);
            \\export const result=xs.join();
        , "b/entry.mjs");
        try std.testing.expectEqualStrings("1,1,1,1,1", (try engine.get(ns, "result")).bytes());
    }
}

test "collection scans publish each completed prefix before getters and conversions" {
    if (!jit_supported) return error.SkipZigTest;
    var engine = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer engine.deinit();
    const result = try engine.eval(
        \\function remove(m,keys) {
        \\  let n=0;
        \\  for (let i=0; i<keys.length; ++i) n += m.delete(keys[i]);
        \\  return n;
        \\}
        \\function total(m,keys) {
        \\  let n=0;
        \\  for (let i=0; i<keys.length; ++i) n += m.get(keys[i]) ?? 2;
        \\  return n;
        \\}
        \\let keys=["a","b","c","d","e"], s=new Set(keys), seen=[];
        \\let m=new Map(keys.map(k=>[k,1]));
        \\m.set("d",{valueOf(){seen.push("convert");m.get=()=>7;return 3}});
        \\seen.push(total(m,keys));
        \\Object.defineProperty(keys,2,{get(){
        \\  seen.push(s.size);
        \\  s.delete=function(k){ seen.push(k);return Set.prototype.delete.call(this,k) };
        \\  return "c";
        \\}});
        \\seen.push(remove(s,keys),s.size);
        \\seen.join()
    , "prefix.js");
    try std.testing.expectEqualStrings("convert,13,3,d,e,5,0", result.bytes());
    try std.testing.expectEqual(2, engine.stats.collection_scans);
    try std.testing.expectEqual(5, engine.stats.collection_probes);
    try std.testing.expectEqual(0, engine.stats.fallbacks);
}

test "collection scans validate index arithmetic, live iterators, bounds and fuel" {
    if (!jit_supported) return error.SkipZigTest;
    for ([_]u64{ 0, 10000 }) |fuel| {
        var engine = try Engine.init(std.testing.allocator, .{ .jit = .optimized, .fuel = fuel });
        defer engine.deinit();
        const result = try engine.eval(
            \\function total(m,a,n) {
            \\  let r=0;
            \\  for(let i=0;i<n;i++) r+=m.get(a[(3*i+1)%n]) || 5;
            \\  return r;
            \\}
            \\function has(m,a) {
            \\  let r=1;
            \\  for(let i=0;i<=6;i+=2) r-=m.has(a[i&3]);
            \\  return r;
            \\}
            \\function erase(m,a,n) {
            \\  for(let i=1;i<n;i+=2) m.delete(a[i]);
            \\}
            \\function withoutModulus(m,a) {
            \\  let n=0;
            \\  for(let i=0;i<2;i++) n+=m.has(a[i%0]);
            \\  return n;
            \\}
            \\const a=[NaN,"s",1n,{},-0,Symbol(),1.5,null], m=new Map(a.map((k,i)=>[k,i]));
            \\let iter=m.values(), result=[total(m,a,8),total(m,a,3),has(m,a),iter.next().value];
            \\erase(m,a,8);
            \\result.push([...iter].join("-"),m.size,withoutModulus(m,a));
            \\result.join()
        , "arithmetic.js");
        try std.testing.expectEqualStrings("33,3,-3,0,2-4-6,4,0", result.bytes());
        try std.testing.expectEqual(@as(u64, if (fuel == 0) 3 else 0), engine.stats.collection_scans);
        try std.testing.expectEqual(@as(u64, if (fuel == 0) 16 else 0), engine.stats.collection_probes);
    }
}

test "forwarded property reads preserve receivers through native calls and slow exits" {
    if (!jit_supported) return error.SkipZigTest;
    for ([_]bool{ false, true }) |counters| {
        var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 3, .inline_counters = counters });
        defer e.deinit();
        _ = try e.eval(
            \\let effects = [];
            \\const proto = {run(){ effects.push(this.x); return this.x }};
            \\const a = {__proto__:proto, x:4}, b = {__proto__:proto, x:8};
            \\const item = {next:a}, box = {item};
            \\function load(box){ return box.item.next.x }
            \\function invoke(box){ return box.item.next.run() }
            \\for (let i=0;i<12;i++){load(box);invoke(box)}
        , "warm.js");
        try std.testing.expect(e.stats.forwarded_reads >= 3);
        try e.collect();
        const actual = try e.eval(
            \\effects.length=0;
            \\const getter = { get item(){effects.push('getter');return {next:b}} };
            \\let first=load(getter), second=invoke(getter);
            \\Object.defineProperty(a, 'run', {get(){effects.push("method");item.next=b;return proto.run}});
            \\let third=invoke(box), fourth=load(box);
            \\try{load({item:null})}catch(e){effects.push(e.name)}
            \\[first,second,third,fourth,...effects].join()
        , "changed.js");
        try std.testing.expectEqualStrings("8,8,4,8,getter,getter,8,method,4,TypeError", actual.bytes());
        try std.testing.expectEqual(0, e.stats.fallbacks);
    }
}

test "typed condition assignments keep masked reads and updated values in order" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 3, .inline_counters = true });
    defer e.deinit();
    // Use Function.call so the caller cannot inline the entire comparison.
    const sum = try e.eval(
        \\function step(a,b,i,k){
        \\  if ((i=a[(i>>>k)&3]) === b[i&3]) return i;
        \\  return -i;
        \\}
        \\const a=new Uint16Array([2,3,0,1]), b=new Int32Array([0,1,2,3]);
        \\let total=0;
        \\for (let i=0;i<128;i++) total+=step.call(null,a,b,i,0);
        \\total
    , "masked.js");
    try std.testing.expectEqual(192, sum.asNum());
    try std.testing.expect(e.stats.typed_conditions > 100);
    const misses = try e.eval(
        \\let trace="";
        \\const k={valueOf(){trace+="k";return 0}};
        \\const t={get 2(){trace+="t";return 2}};
        \\let v=step(a,t,0,k);
        \\let w=step(a,t,0,0);
        \\b.buffer.transfer();
        \\[v,w,step(a,b,1,0),trace].join()
    , "miss.js");
    try std.testing.expectEqualStrings("2,2,-3,ktt", misses.bytes());
}

test "row loops restore the final indices and guard the entire output" {
    if (!jit_supported) return error.SkipZigTest;
    const program =
        \\function rows(a,b,n,p,x) {
        \\  var row,i,k,sum;
        \\  for(row=0;row<n;++row){
        \\    k=row*p;
        \\    sum=0;
        \\    for(i=0;i<32;i++){
        \\      sum=a[k]=x*(sum+b[k]);
        \\      ++k;
        \\    }
        \\  }
        \\  return [row,i,k,sum,a[31],a[303]].join();
        \\}
        \\let a=new Array(340).fill(0), b=new Array(340).fill(3);
        \\for(let j=0;j<40;j++)rows(a,b,9,34,j%2);
        \\rows(a,b,9,34,1)
    ;
    for ([_]JitMode{ .auto, .optimized }) |tier| {
        var e = try Engine.init(std.testing.allocator, .{ .jit = tier, .threshold = 3 });
        defer e.deinit();
        const result = try e.eval(program, "rows.js");
        try std.testing.expectEqualStrings("9,32,304,96,96,96", result.bytes());
        const count = e.stats.row_cells;
        try std.testing.expect(count >= 8 * 32);
        // A late hole must run the getter at the original position.
        const guarded = try e.eval(
            \\let seen=0;
            \\Object.defineProperty(b,261,{get(){seen+=a[260];return 7;}});
            \\a.fill(0);
            \\rows(a,b,9,34,1);
            \\[seen,a[261],a[269]].join()
        , "guard.js");
        try std.testing.expectEqualStrings("69,76,100", guarded.bytes());
        try std.testing.expectEqual(count, e.stats.row_cells);
        const view_count = e.stats.row_cells;
        const view = try e.eval(
            \\let values=new Float64Array(800);
            \\values.fill(2);
            \\const head=values.subarray(0,340), tail=values.subarray(400);
            \\for(let j=0;j<30;++j)rows(head,tail,8,34,1);
            \\rows(head,tail,8,34,1)
        , "views.js");
        try std.testing.expectEqualStrings("8,32,270,64,64,2", view.bytes());
        try std.testing.expect(e.stats.row_cells > view_count);
    }

    var bounded = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 2, .fuel = 1000 });
    defer bounded.deinit();
    try std.testing.expectError(error.ExecutionLimit, bounded.eval(program, "limit.js"));
    try std.testing.expectEqual(@as(u64, 0), bounded.stats.row_cells);

    var stop = std.atomic.Value(bool).init(false);
    var interruptible = try Engine.init(std.testing.allocator, .{ .jit = .optimized, .interrupt = &stop });
    defer interruptible.deinit();
    _ = try interruptible.eval(program, "interrupt.js");
    try std.testing.expectEqual(@as(u64, 0), interruptible.stats.row_cells);
}

test "counted typed spans preserve the stopping comparison and group boundary" {
    if (!jit_supported) return error.SkipZigTest;
    for ([_]bool{ false, true }) |counters| {
        var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 3, .inline_counters = counters });
        defer e.deinit();
        const end = try e.eval(
            \\function prefix(a,b,i,n) {
            \\  while(i<n && a[i]===b[i]) i++;
            \\  return i;
            \\}
            \\const a=new Uint16Array(123), b=new Uint16Array(123);
            \\for(let k=0;k<15;k++) prefix(a,b,0,123);
            \\b[89]=256;
            \\prefix(a,b,0,123)
        , "prefix.js");
        try std.testing.expectEqual(89, end.asNum());
        const n = e.stats.typed_spans;
        try std.testing.expect(n > 0);
        try std.testing.expect(e.stats.typed_pairs >= 90);
        const group = try e.eval(
            \\function block(a,i,j,n) {
            \\  do{}while(a[++i]===a[++j] && a[++i]===a[++j] &&
            \\           a[++i]===a[++j] && a[++i]===a[++j] && i<n);
            \\  return i*1000+j;
            \\}
            \\for(let k=0;k<15;k++) block(a,-1,59,50);
            \\let limit=block(a,-1,59,50);
            \\a[101]=7;
            \\[limit,block(a,-1,59,50),block(a,-1,59,5),block(a,-1,59,0)].join()
        , "block.js");
        try std.testing.expectEqualStrings("51111,41101,7067,3063", group.bytes());
        try std.testing.expect(e.stats.typed_spans > n);
        const fallback = try e.eval(
            \\const x=new Uint16Array(31), y=new Uint16Array(31);
            \\x[0]=1;
            \\let sign=Object.is(prefix(x,y,-0,100),-0);
            \\x[0]=0;
            \\let full=prefix(x,y,0,100);
            \\x.buffer.transfer();
            \\[sign,full,prefix(x,y,0,100),prefix([1,2,3],[1,2,5],0,3)].join()
        , "bounds.js");
        try std.testing.expectEqualStrings("true,100,0,2", fallback.bytes());
    }
}

test "counted typed copies observe overlap, unused remainders and the original bounds" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 3 });
    defer e.deinit();
    const result = try e.eval(
        \\function pair(d,i,s,j,n) {
        \\    do { d[i++]=s[j++]; d[i++]=s[j++]; n-=2; } while(n>1);
        \\    return [i,j,n].join();
        \\}
        \\const buf = Uint16Array.of(1,2,3,4,5,6,7);
        \\for(let k=0;k<50;k++) pair(buf,2,buf,0,5);
        \\pair(buf.subarray(2),0,buf.subarray(1),0,5)+" "+buf
    , "copy.js");
    try std.testing.expectEqualStrings("4,4,1 1,2,2,2,2,2,7", result.bytes());
    const copies = e.stats.typed_copies;
    try std.testing.expect(copies > 0);
    const exits = try e.eval(
        \\const out = new Uint16Array(4);
        \\const a = pair(out,0,buf,6,4)+" "+out;
        \\const b = pair(out,1,buf,1,0)+" "+out;
        \\const c = pair(out,0,Float64Array.of(3.75,8.25),0,2)+" "+out;
        \\[a,b,c].join("|")
    , "bounds.js");
    try std.testing.expectEqualStrings("4,10,0 7,0,0,0|3,3,-2 7,2,2,0|2,2,0 3,8,2,0", exits.bytes());
    try std.testing.expectEqual(copies, e.stats.typed_copies);
}

test "counted typed copies keep cancellation and fuel checks" {
    if (!jit_supported) return error.SkipZigTest;
    const source =
        \\function copy(a,i,b,j,n){while(n>0){a[i++]=b[j++]; --n} return i}
        \\const x=new Uint8Array(4096),y=new Uint8Array(4096);
        \\for(let k=0;k<8;k++) copy(x,0,y,0,4);
        \\copy(x,0,y,0,4096)
    ;
    var limited = try Engine.init(std.testing.allocator, .{ .jit = .optimized, .fuel = 512 });
    defer limited.deinit();
    try std.testing.expectError(error.ExecutionLimit, limited.eval(source, "bounded.js"));
    try std.testing.expectEqual(0, limited.stats.typed_copies);
    var stop = std.atomic.Value(bool).init(false);
    var e = try Engine.init(std.testing.allocator, .{ .jit = .optimized, .interrupt = &stop });
    defer e.deinit();
    try std.testing.expectEqual(4096, (try e.eval(source, "watch.js")).asNum());
    try std.testing.expectEqual(0, e.stats.typed_copies);
    stop.store(true, .release);
    try std.testing.expectError(error.ExecutionLimit, e.eval("copy(x,0,y,0,4096)", "stop.js"));
}

test "counted typed spans charge the normal backedges for bounded and interruptible engines" {
    if (!jit_supported) return error.SkipZigTest;
    const program =
        \\function prefix(a,b,i,n){while(i<n && a[i]===b[i]) i++;return i}
        \\let a=new Uint8Array(1024),b=new Uint8Array(1024);
        \\for(let k=0;k<12;++k) prefix(a,b,0,5);
        \\prefix(a,b,0,1024)
    ;
    var bounded = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 2, .fuel = 256 });
    defer bounded.deinit();
    try std.testing.expectError(error.ExecutionLimit, bounded.eval(program, "limit.js"));
    try std.testing.expectEqual(@as(u64, 0), bounded.stats.typed_spans);
    var stop = std.atomic.Value(bool).init(false);
    var interruptible = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 2, .interrupt = &stop });
    defer interruptible.deinit();
    const value = try interruptible.eval(program, "interrupt.js");
    try std.testing.expectEqual(1024, value.asNum());
    try std.testing.expectEqual(@as(u64, 0), interruptible.stats.typed_spans);
    stop.store(true, .release);
    try std.testing.expectError(error.ExecutionLimit, interruptible.eval("prefix(a,b,0,1024)", "cancel.js"));
}

test "uninitialized bindings retain decoded names across feedback resets and collection" {
    for ([_]JitMode{ .off, .baseline, .auto, .optimized }) |mode| {
        if (!jit_supported and mode != .off) continue;
        var engine = try Engine.init(std.testing.allocator, .{
            .jit = mode,
            .threshold = 2,
            .dialect = .{ .d8 = true, .native_syntax = true },
        });
        defer engine.deinit();
        _ = try engine.eval(
            \\function access(k) {
            \\  switch (k) {
            \\    case 0: let \u03a3 = 41; return \u03a3;
            \\    case 1: return \u03a3;
            \\    case 2: \u03a3 = 1;
            \\    case 3: return (()=>\u03a3)();
            \\    case 4: return (()=>{\u03a3 = 1})();
            \\  }
            \\}
            \\for (let i=0;i<12;++i) access(0);
            \\%ClearFunctionFeedback(access);
        , "define.js");
        try engine.collect();
        const value = try engine.eval(
            \\let errors = [];
            \\for (let i=1;i<=4;++i) {
            \\  try {access(i)} catch(e) {
            \\    if (e instanceof ReferenceError) errors.push(e.message);
            \\  }
            \\}
            \\errors.length === 4 && errors.every(m => m === "Cannot access 'Σ' before initialization")
        , "invoke.js");
        try std.testing.expect(value.is(Value.yes));
    }
}

test "derived constructor diagnostics never invoke an error operand's getters" {
    var engine = try Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const result = try engine.eval(
        \\let effects = 0;
        \\class Orphan extends null {}
        \\Object.defineProperty(Orphan, "name", {get(){effects++;}});
        \\let messages = [];
        \\try{new Orphan()}catch(e){messages.push(e.message)}
        \\Object.setPrototypeOf(Orphan, {get toString(){effects++}});
        \\try{new Orphan()}catch(e){messages.push(e.message)}
        \\[...messages,effects].join(",")
    , "construct.js");
    try std.testing.expectEqualStrings("Super constructor null of Orphan is not a constructor,Super constructor [object Object] of Orphan is not a constructor,0", result.bytes());
}

test "BigInt scalar operations guard both operands and resume once after a type change" {
    if (!jit_supported) return error.SkipZigTest;
    var engine = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 3, .inline_counters = true });
    defer engine.deinit();
    const actual = try engine.eval(
        \\function product(a,b) { return a*b }
        \\function quotient(a,b) { return a/b }
        \\let value=0n;
        \\for (let i=0; i<100; ++i) value+=product(7n,-11n)+quotient(-73n,9n);
        \\[value,product(18446744073709551615n,18446744073709551615n),quotient(-(1n<<63n),-1n)].join()
    , "scalar.js");
    try std.testing.expectEqualStrings("-8500,340282366920938463426481119284349108225,9223372036854775808", actual.bytes());
    try std.testing.expect(engine.stats.bigint_scalars > 180);
    const exits = engine.stats.deoptimizations;
    try engine.collect();
    const mixed = try engine.eval(
        \\let order="";
        \\const x={valueOf(){order+="x";return 6n}};
        \\const y={valueOf(){order+="y";return 4n}};
        \\let r=product(x,y);
        \\try{quotient(1n,0n)}catch(e){order+=e.name}
        \\[r,order,product(7,8),quotient(77n,5n)].join()
    , "mixed.js");
    try std.testing.expectEqualStrings("24,xyRangeError,56,15", mixed.bytes());
    try std.testing.expect(engine.stats.deoptimizations >= exits + 2);
    try std.testing.expectEqual(0, engine.stats.fallbacks);
}

test "integer state loops commit all writes together and resume before a failing iteration" {
    if (!jit_supported) return error.SkipZigTest;
    for ([_]bool{ false, true }) |counters| {
        var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 3, .inline_counters = counters });
        defer e.deinit();
        const trained = try e.eval(
            \\function step(s,k){
            \\  do{
            \\    if(s.i<k){
            \\      s.sum+=s.input[s.i];
            \\      s.output[s.i]=s.sum;
            \\      s.mirror[s.i]=s.sum+1;
            \\    }
            \\    ++s.i;
            \\  }while(--s.n!==0);
            \\  return s.sum;
            \\}
            \\let s={input:new Uint8Array([1,2,3,4,5]),output:new Uint16Array(5),mirror:new Int32Array(5),i:0,n:7,sum:0};
            \\for(let i=0;i<30;++i){s.sum=s.i=0;s.n=7;step(s,5)}
            \\[s.sum,s.output,s.mirror,s.i,s.n].join("/")
        , "step.js");
        try std.testing.expectEqualStrings("15/1,3,6,10,15/2,4,7,11,16/7/0", trained.bytes());
        try std.testing.expect(e.stats.state_loops > 0);
        try std.testing.expect(e.stats.state_iterations >= 7);
        const first = e.stats.state_exits;
        try e.collect();
        const short = try e.eval(
            \\s.sum=10;s.i=0;s.n=7;s.mirror=new Int32Array(3);
            \\[step(s,5),s.output,s.mirror,s.i,s.n].join("/")
        , "short.js");
        try std.testing.expectEqualStrings("25/11,13,16,20,25/12,14,17/7/0", short.bytes());
        try std.testing.expect(e.stats.state_exits > first);
        const second = e.stats.state_exits;
        const large = try e.eval(
            \\s.sum=2147483640;s.i=0;s.n=7;s.mirror=new Int32Array(5);
            \\[step(s,5),s.output,s.mirror,s.i,s.n].join("/")
        , "overflow.js");
        try std.testing.expectEqualStrings("2147483655/65529,65531,65534,2,7/2147483642,2147483644,2147483647,-2147483645,-2147483640/7/0", large.bytes());
        try std.testing.expect(e.stats.state_exits > second);
        const misses = e.stats.state_loops;
        const read = try e.eval(
            \\let reads=0,total=0;s.i=0;s.n=7;
            \\Object.defineProperty(s,"sum",{get(){++reads;return total},set(x){total=x}});
            \\[step(s,5),reads,s.i,s.n].join()
        , "getters.js");
        try std.testing.expectEqualStrings("15,16,7,0", read.bytes());
        try std.testing.expectEqual(misses, e.stats.state_loops);
        try std.testing.expectEqual(0, e.stats.fallbacks);
    }
}

test "integer state loops preserve signed conversions of shared unsigned loads" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 3 });
    defer e.deinit();
    const trained = try e.eval(
        \\function step(s,n) {
        \\    let i=0;
        \\    do {
        \\        s.x=s.a[i]|0;
        \\        s.y=s.a[i]^0;
        \\        s.z=s.a[i]>>0;
        \\        s.a[i]=(s.a[i]+1)|0;
        \\    } while (++i<n);
        \\    return [s.x,s.y,s.z,s.a[n-1]].join();
        \\}
        \\function state(n) { return {x:0,y:0,z:0,a:new Uint32Array(32).fill(n)} }
        \\for (let i=0;i<60;++i) step(state(i),32);
        \\step(state(0x80000000),32)
    , "unsigned.js");
    try std.testing.expectEqualStrings("-2147483648,-2147483648,-2147483648,2147483649", trained.bytes());
    try std.testing.expect(e.stats.state_loops > 0);
    try e.collect();
    const before = e.stats.state_iterations;
    const changed = try e.eval("step(state(0xffffffff),32)", "next.js");
    try std.testing.expectEqualStrings("-1,-1,-1,0", changed.bytes());
    try std.testing.expectEqual(32, e.stats.state_iterations - before);
}

test "integer state loops keep independent stores and values across a forward join" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 4 });
    defer e.deinit();
    const warm = try e.eval(
        \\function choose(src, dst, n) {
        \\    let i=0, x=0, delta=0, sum=0;
        \\    do {
        \\        x=src[i];
        \\        if ((x & 1) === 0) {
        \\            dst[i]=x+5;
        \\            delta=x;
        \\        } else {
        \\            dst[i]=x-7;
        \\            delta=0-x;
        \\        }
        \\        sum=(sum+delta)|0;
        \\    } while (++i<n);
        \\    return sum;
        \\}
        \\const src=new Uint16Array(256), dst=new Int16Array(256);
        \\for (let i=0;i<256;i++) src[i]=i;
        \\let total;
        \\for (let i=0;i<64;i++) total=choose(src,dst,256);
        \\[total,dst[0],dst[1],dst[254],dst[255]].join()
    , "joined.js");
    try std.testing.expectEqualStrings("-128,5,-6,259,248", warm.bytes());
    try e.collect();
    const before = e.stats;
    const full = try e.eval("choose(src,dst,256)", "full.js");
    try std.testing.expectEqual(-128, full.asNum());
    try std.testing.expectEqual(256, e.stats.state_iterations - before.state_iterations);
    try std.testing.expectEqual(before.state_shortcuts, e.stats.state_shortcuts);
    try std.testing.expectEqual(before.state_exits, e.stats.state_exits);
    const partial = try e.eval(
        \\dst.fill(0);
        \\[choose(src,dst.subarray(0,129),256),dst[127],dst[128],dst[129]].join()
    , "short.js");
    try std.testing.expectEqualStrings("-128,120,133,0", partial.bytes());
    try std.testing.expect(e.stats.state_exits > before.state_exits);
}

test "integer state loops guard inlined targets and refresh fixed views after collection" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 3 });
    defer e.deinit();
    const result = try e.eval(
        \\function add(s,x,y){return (x+y)&s.mask}
        \\function fold(f,s,n){
        \\  do{s.x=f(s,s.x,s.a[--n])}while(n);
        \\  return s.x;
        \\}
        \\let state={a:new Uint16Array(128).fill(7),mask:255,x:0};
        \\for(let i=0;i<30;++i){state.x=0;fold(add,state,128)}
        \\state.x
    , "fold.js");
    try std.testing.expectEqual(128, result.asNum());
    try std.testing.expect(e.stats.state_iterations >= 256);
    try e.collect();
    const before = e.stats.state_loops;
    const trained = try e.eval(
        \\state.a=new Uint16Array(135).fill(1).subarray(7);
        \\fold(add,state,128)
    , "fresh.js");
    try std.testing.expectEqual(0, trained.asNum());
    try std.testing.expect(e.stats.state_loops > before);
    const changed = try e.eval(
        \\let calls=0;
        \\let x=fold((s,x,y)=>{++calls;return x-y},state,128);
        \\state.a.buffer.transfer();
        \\[x,calls,fold(add,state,128)].join()
    , "changed.js");
    try std.testing.expectEqualStrings("-128,128,0", changed.bytes());
}

test "integer state loops honor native budget, fuel and cancellation" {
    if (!jit_supported) return error.SkipZigTest;
    const program =
        \\function count(a,n){let x=0; do{x+=a[0]}while(--n!==0);return x}
        \\const a=new Uint8Array([1]);
        \\for(let i=0;i<10;++i)count(a,8);
        \\count(a,1024)
    ;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 2 });
    defer e.deinit();
    try std.testing.expectEqual(1024, (try e.eval(program, "warm.js")).asNum());
    try std.testing.expect(e.stats.state_iterations >= 1024);
    const old = e.stats.state_exits;
    try std.testing.expectEqual(1048617, (try e.eval("count(a,1048617)", "budget.js")).asNum());
    try std.testing.expect(e.stats.state_exits > old);
    var bounded = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 2, .fuel = 256 });
    defer bounded.deinit();
    try std.testing.expectError(error.ExecutionLimit, bounded.eval(program, "limit.js"));
    try std.testing.expectEqual(0, bounded.stats.state_loops);
    var stop = std.atomic.Value(bool).init(false);
    var interruptible = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 2, .interrupt = &stop });
    defer interruptible.deinit();
    try std.testing.expectEqual(1024, (try interruptible.eval(program, "interrupt.js")).asNum());
    try std.testing.expectEqual(0, interruptible.stats.state_loops);
    stop.store(true, .release);
    try std.testing.expectError(error.ExecutionLimit, interruptible.eval("count(a,1024)", "cancel.js"));
}

test "global view guards invalidate dependent images on detach and leave unrelated code live" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 3 });
    defer e.deinit();
    const got = try e.eval(
        \\let buf=new ArrayBuffer(128);
        \\let values=new Int32Array(buf,8,20);
        \\var mirror=new Int32Array(buf,8,20);
        \\let other=new Uint16Array(12).fill(9);
        \\function read(i){return values[i]}
        \\function write(i,x){mirror[i]=x}
        \\function independent(i){return other[i]}
        \\for(let i=0;i<90;++i){write(i%20,i);read(i%20);independent(i%12)}
        \\[read(0),read(12),independent(5),new Int32Array(buf)[0]].join()
    , "watch.js");
    try std.testing.expectEqualStrings("80,72,9,0", got.bytes());
    try std.testing.expect(e.stats.view_sites >= 3);
    try e.collect();
    const before = e.stats.view_invalidations;
    _ = try e.eval("new ArrayBuffer(2).transfer();", "unrelated.js");
    try std.testing.expectEqual(before, e.stats.view_invalidations);
    const moved = try e.eval("let moved=buf.transfer();new Int32Array(moved)[2]", "transfer.js");
    try std.testing.expectEqual(80, moved.asNum());
    try std.testing.expectEqual(before + 2, e.stats.view_invalidations);
    const after = try e.eval(
        \\let prior=read(2);write(4,15);
        \\values=new Int32Array(moved,8,20);
        \\[prior,read(2),read(4),independent(5)].join()
    , "fresh.js");
    try std.testing.expectEqualStrings(",82,84,9", after.bytes());
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "global view guards resume once after coercion, a changed global, or an active transfer" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 3 });
    defer e.deinit();
    _ = try e.eval(
        \\var data=new Uint16Array(50).fill(11);
        \\function load(i){return data[i]}
        \\function store(i,x){data[i]=x}
        \\function move(stop){if(stop)data.buffer.transfer()}
        \\function both(stop){const a=data[0];move(stop);return [a,data[0]].join()}
        \\for(let i=0;i<45;++i){store(i,8);load(i);both(false)}
    , "initial.js");
    try std.testing.expect(e.stats.view_sites >= 4);
    const old = e.stats.deoptimizations;
    const effect = try e.eval(
        \\let log="";
        \\let k={toString(){log+="K";return "0"}};
        \\let x={valueOf(){log+="V";return 72}};
        \\store(k,x);[load(0),log,both(true)].join("/")
    , "key.js");
    try std.testing.expectEqualStrings("72/KV/72,", effect.bytes());
    try std.testing.expect(e.stats.deoptimizations > old);
    try std.testing.expect(e.stats.view_invalidations >= 2);
    const replaced = try e.eval(
        \\data=new Uint16Array(50).fill(17);
        \\function current(i){return data[i]}
        \\for(let i=0;i<45;++i)current(i);
        \\data=null
    , "replace.js");
    try std.testing.expect(replaced.is(Value.nil));
    try e.collect();
    const value = try e.eval(
        \\for(let i=0;i<80;++i)data=new Uint16Array(50).fill(i);
        \\[current(0),current(1.5),current(-1),load(2)].join()
    , "reuse.js");
    try std.testing.expectEqualStrings("79,,,79", value.bytes());
}

test "temporary array fusion keeps both exact and floating-point reductions in native code" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer e.deinit();
    const first = try e.eval(
        \\function reduce(n,b){
        \\  const records=[];
        \\  for(let i=0;i<n;++i)records.push({u:i+b,v:2*i});
        \\  let sum=0;
        \\  for(const p of records)sum+=p.v+p.u;
        \\  return sum;
        \\}
        \\reduce(512,1)
    , "reduce.js");
    try std.testing.expectEqual(392960, first.asNum());
    try std.testing.expectEqual(1, e.stats.fused_arrays);
    try std.testing.expectEqual(512, e.stats.virtual_objects);
    try std.testing.expectEqual(0, e.stats.array_appends);
    try std.testing.expectEqual(1, e.stats.series_loops);
    try e.collect();
    const more = try e.eval(
        \\function squares(n,b){
        \\  const values=[];
        \\  for(let i=2;i<=n;++i)values.push(i*b);
        \\  let sum=7;
        \\  for(const y of values)sum-=y*y;
        \\  return sum;
        \\}
        \\[reduce(511,0.5),squares(10,2),squares(2,0.5)].join()
    , "doubles.js");
    try std.testing.expectEqualStrings("391170.5,-1529,6", more.bytes());
    try std.testing.expectEqual(4, e.stats.fused_arrays);
    try std.testing.expectEqual(1023, e.stats.virtual_objects);
    try std.testing.expectEqual(0, e.stats.array_appends);
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "temporary array fusion respects values, next, push and indexed prototype accessors" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 3 });
    defer e.deinit();
    _ = try e.eval(
        \\function reduce(n,b){
        \\  const records=[];
        \\  for(let i=0;i<n;++i)records.push({u:i+b,v:2*i});
        \\  let sum=0;
        \\  for(const p of records)sum+=p.v+p.u;
        \\  return sum;
        \\}
        \\for(let j=0;j<32;++j)reduce(33,2);
    , "setup.js");
    const before = e.stats.virtual_objects;
    try std.testing.expect(before > 0);
    const dynamic = try e.eval(
        \\const original=Array.prototype.push;
        \\const values=Array.prototype[Symbol.iterator];
        \\const iter=Object.getPrototypeOf([][Symbol.iterator]()), next=iter.next;
        \\let saved,gets=0;
        \\Array.prototype.push=function(v){saved=this;v.u++;return original.call(this,v)};
        \\const a=reduce(4,1);
        \\Array.prototype.push=original;
        \\Array.prototype[Symbol.iterator]=function(){return values.call([{u:77,v:23}])};
        \\const b=reduce(4,1);
        \\Array.prototype[Symbol.iterator]=values;
        \\iter.next=function(){gets++;return next.call(this)};
        \\const c=reduce(4,1);
        \\iter.next=next;
        \\let diverted;
        \\Object.defineProperty(Array.prototype,"1",{configurable:true,get(){return {u:0,v:0}},set(v){diverted=v}});
        \\const d=reduce(4,1);
        \\delete Array.prototype[1];
        \\let calls=0;
        \\const x=reduce(4,{valueOf(){++calls;return 1}});
        \\[a,saved.length,saved[0].u,b,c,gets,d,diverted.u,x,calls].join()
    , "observable.js");
    try std.testing.expectEqualStrings("26,4,2,100,22,5,18,2,22,4", dynamic.bytes());
    try std.testing.expectEqual(before, e.stats.virtual_objects);
    const result = try e.eval("reduce(4,1)", "again.js");
    try std.testing.expectEqual(22, result.asNum());
    try std.testing.expectEqual(before + 4, e.stats.virtual_objects);
}

test "temporary array fusion leaves escaping values materialized and consumes normal fuel" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer e.deinit();
    const value = try e.eval(
        \\let keep;
        \\function materialize(n){
        \\  const a=[];
        \\  for(let i=0;i<n;++i)a.push({x:i});
        \\  keep=a;
        \\  let r=0;
        \\  for(const v of a)r+=v.x;
        \\  return r;
        \\}
        \\[materialize(8),keep[5].x,keep[5]===keep[4]].join()
    , "escape.js");
    try std.testing.expectEqualStrings("28,5,false", value.bytes());
    try std.testing.expectEqual(0, e.stats.fused_arrays);
    var limited = try Engine.init(std.testing.allocator, .{ .jit = .optimized, .fuel = 80 });
    defer limited.deinit();
    try std.testing.expectError(error.ExecutionLimit, limited.eval(
        \\function bounded(n){
        \\  const a=[];for(let i=0;i<n;++i)a.push({x:i});
        \\  let r=0;for(const v of a)r+=v.x;
        \\  return r;
        \\}
        \\bounded(128)
    , "fuel.js"));
    try std.testing.expectEqual(0, limited.stats.fused_arrays);
}

test "indexed array fusion requires matching counts and unmodified induction variables" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer e.deinit();
    const v = try e.eval(
        \\function dot(n,b){
        \\  const a=[];for(let i=0;i<n;++i)a.push({x:i+b,y:2*i});
        \\  let s=0;for(let j=0;j<n;++j){const v=a[j];s+=v.x+v.y}
        \\  return s;
        \\}
        \\function shifted(n,b){
        \\  const a=[];for(let i=1;i<=n;++i)a.push(i+b);
        \\  let s=7;for(let j=0;j<a.length;j++)s+=a[j]/b;
        \\  return s;
        \\}
        \\[dot(512,1),shifted(4,2)].join()
    , "indexed.js");
    try std.testing.expectEqualStrings("392960,16", v.bytes());
    try std.testing.expectEqual(2, e.stats.fused_arrays);
    try std.testing.expectEqual(512, e.stats.virtual_objects);
    try std.testing.expectEqual(1, e.stats.series_loops);
    const other = try e.eval(
        \\function half(n){
        \\  const a=[];for(let i=0;i<n;++i)a.push(i);
        \\  let s=0;for(let j=0;j<a.length;j+=2)s+=a[j];
        \\  return s;
        \\}
        \\function smaller(n){
        \\  const a=[];for(let i=0;i<=n;++i)a.push(i);
        \\  let s=0;for(let j=0;j<n;++j)s+=a[j];
        \\  return s;
        \\}
        \\function repeat(n){
        \\  const a=[];for(let i=0;i<n;++i)a.push(i);
        \\  let s=0;for(let j=0;j<a.length;++j)s+=a[1];
        \\  return s;
        \\}
        \\[half(8),smaller(8),repeat(8)].join()
    , "range.js");
    try std.testing.expectEqualStrings("12,28,8", other.bytes());
    try std.testing.expectEqual(2, e.stats.fused_arrays);
}

test "DataView specializations guard byte bounds, endianness and detached global receivers" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 3, .inline_counters = true });
    defer e.deinit();
    const result = try e.eval(
        \\const backing=new ArrayBuffer(24);
        \\let d=new DataView(backing,3,16);
        \\function read(i,little){return d.getUint32(i,little)}
        \\function write(i,x,little){d.setUint32(i,x,little)}
        \\function stage(i,x){d.setFloat64(i,x);return d.getFloat64(i)}
        \\for(let k=0;k<32;++k){write(1,k,true);read(1,true);stage(8,k)}
        \\write(1,0x12345678,true);
        \\[read(1,true).toString(16),read(1,false).toString(16),stage(8,-1.25),new Uint8Array(backing)[2]].join()
    , "view.js");
    try std.testing.expectEqualStrings("12345678,78563412,-1.25,0", result.bytes());
    try std.testing.expect(e.stats.data_view_hits > 100);
    try std.testing.expect(e.stats.view_sites >= 4);
    const at = e.stats.deoptimizations;
    const bad = try e.eval(
        \\let before=Array.from(new Uint8Array(backing)).join();
        \\let event;
        \\try{write(13,0,true)}catch(e){event=e.name}
        \\[event,before===Array.from(new Uint8Array(backing)).join()].join()
    , "bounds.js");
    try std.testing.expectEqualStrings("RangeError,true", bad.bytes());
    try std.testing.expect(e.stats.deoptimizations > at);
    try e.collect();
    const images = e.stats.view_invalidations;
    const moved = try e.eval(
        \\backing.transfer();
        \\try{read(1,true)}catch(e){e.name}
    , "detach.js");
    try std.testing.expectEqualStrings("TypeError", moved.bytes());
    try std.testing.expectEqual(images + 2, e.stats.view_invalidations);
}

test "DataView specializations preserve BigInt and conversion order across a resized buffer" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 3, .inline_counters = true });
    defer e.deinit();
    const values = try e.eval(
        \\let raw=new ArrayBuffer(32,{maxByteLength:64}),view=new DataView(raw,3);
        \\function read(d,i){return d.getBigUint64(i,true)}
        \\function write(d,i,v){d.setBigInt64(i,v,true)}
        \\for(let i=0;i<72;++i){write(view,1,-1n);read(view,1)}
        \\raw.resize(57);
        \\write(view,40,2n**137n+7n);
        \\[read(view,40),read(view,1)].join()
    , "wide.js");
    try std.testing.expectEqualStrings("7,18446744073709551615", values.bytes());
    try std.testing.expect(e.stats.data_view_hits > 120);
    try e.collect();
    const at = e.stats.deoptimizations;
    const result = try e.eval(
        \\let order="";
        \\const offset={valueOf(){order+="i";return 1}};
        \\const value={valueOf(){order+="v";raw.resize(4);return -5n}};
        \\try{write(view,offset,value)}catch(e){order+=e.name}
        \\let fake={getBigUint64(i,little){order+=little;return 99n}};
        \\[read(fake,0),order,raw.byteLength].join()
    , "convert.js");
    try std.testing.expectEqualStrings("99,ivRangeErrortrue,4", result.bytes());
    try std.testing.expect(e.stats.deoptimizations >= at + 2);
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "inlined accessor chains guard each receiver and method before key conversion" {
    if (!jit_supported) return error.SkipZigTest;
    for ([_]JitMode{ .auto, .optimized }) |tier| {
        var e = try Engine.init(std.testing.allocator, .{ .jit = tier });
        defer e.deinit();
        const check = try e.eval(
            \\class Box {
            \\  constructor(){this.values=[3,5,7]}
            \\  at(i){return this.values[i]}
            \\  size(){return this.values.length}
            \\}
            \\class List {
            \\  constructor(){this.box=new Box}
            \\  read(i){return this.box.at(i)}
            \\  count(){return this.box.size()}
            \\}
            \\const list=new List;
            \\function lookup(l,i){return l.read(i)}
            \\function count(l){return l.count()}
            \\let total=0;
            \\for(let j=0;j<600;j++) total+=lookup(list,j%count(list));
            \\total
        , "reads.js");
        try std.testing.expectEqual(@as(f64, 3000), check.asNum());
        try std.testing.expect(e.stats.accessor_hits > 1000);
        try e.collect();
        const changed = try e.eval(
            \\let countGet=0,order="";
            \\const key={toString(){order+="k";return "1"}};
            \\Object.defineProperty(list.box.values,1,{get(){order+="g";return 23}});
            \\const before=lookup(list,key);
            \\Box.prototype.at=function(i){countGet++;return this.values[2]+i};
            \\const after=lookup(list,8);
            \\Object.defineProperty(List.prototype,"read",{get(){countGet++;throw 11}});
            \\try {lookup(list,key)}catch(e){order+=e}
            \\[before,after,order,countGet].join()
        , "unwind.js");
        try std.testing.expectEqualStrings("23,15,kg11,2", changed.bytes());
    }
}

test "constant and relative argument indices preserve repeated loads, length uses, and holes" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{});
    defer e.deinit();
    const result = try e.eval(
        \\function fixed(a){return a[1]}
        \\function last(o){return o.data[o.data.length-1]}
        \\function from(a,i){return a[a.length-i]}
        \\function keep(a){const n=a.length;a[n-1];return n}
        \\let a=[3,5,7],obj={data:a},sum=0;
        \\for(let i=0;i<400;i++) sum+=fixed(a)+last(obj)+from(a,2)+keep(a);
        \\[sum,from(a,NaN),from(a,0.5),from(a,-1),from(a,1n.toString())].join();
    , "indices.js");
    try std.testing.expectEqualStrings("8000,,,,7", result.bytes());
    try std.testing.expect(e.stats.accessor_hits > 1000);
    const after = try e.eval(
        \\let calls=0;
        \\Object.defineProperty(obj,"data",{get(){return ++calls===1?[15,19]:[29]}});
        \\delete a[1];
        \\Object.setPrototypeOf(a,{get 1(){calls++;return 23}});
        \\[last(obj),fixed(a),calls].join()
    , "fallback.js");
    try std.testing.expectEqualStrings("15,23,3", after.bytes());
}

test "inlined identity checks swap known operands and replay conversions once" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 500, .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const result = try e.eval(
        \\function optimized(f) {return %GetOptimizationStatus(f)&8}
        \\function cmp(cond,a,b){if(!cond)return false; return a===b}
        \\function wrap(cond,b){return cmp(cond,42,b)}
        \\let count=0, obj={valueOf(){count++;return 3}},other={};
        \\%PrepareFunctionForOptimization(cmp);
        \\%PrepareFunctionForOptimization(wrap);
        \\cmp(true,obj,other);cmp(true,obj,obj);wrap(false,obj);
        \\%OptimizeFunctionOnNextCall(wrap);
        \\const out=[wrap(true,obj),optimized(wrap),wrap(true,42),optimized(wrap)];
        \\function same(a,b){return a==b}
        \\function callSame(a,b){return same(a,b)}
        \\%PrepareFunctionForOptimization(same);
        \\%PrepareFunctionForOptimization(callSame);
        \\same(obj,other);callSame(obj,obj);
        \\%OptimizeFunctionOnNextCall(callSame);
        \\out.push(callSame(obj,obj),optimized(callSame),callSame(obj,3),optimized(callSame),count);
        \\out.join();
    , "identity.js");
    try std.testing.expectEqualStrings("false,8,true,0,true,8,true,0,1", result.bytes());
    try std.testing.expectEqual(2, e.stats.decision_hits);
}

test "inline null comparisons distinguish HTMLDDA from nullish coalescing" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{});
    defer e.deinit();
    const special = try e.htmlDDA(struct {
        fn call(_: *Engine, _: Value, _: []const Value) Error!Value {
            return Value.undef;
        }
    }.call);
    try e.builtin(e.globalObject(), "special", special);
    const result = try e.eval(
        \\function empty(x){return null==x}
        \\function filled(x){return x!=null}
        \\function like(x){return x!=null && typeof x==="object"}
        \\function keep(x){return x??1}
        \\function run(x){return [empty(x),filled(x),like(x),keep(x)===x].join()}
        \\for(let i=0;i<250;i++) run({});
        \\[run(special),run(null),run(),run({}),run(0)].join(";");
    , "special.js");
    try std.testing.expectEqualStrings("true,false,false,true;true,false,false,false;true,false,false,false;false,true,true,true;false,true,false,true", result.bytes());
    try std.testing.expect(e.stats.decision_hits > 550);
}

test "grouped parameter copies preserve missing arguments and skip boxed bindings" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .optimized, .dialect = .{ .lazy = false } });
    defer e.deinit();
    const code = try e.compile(
        \\function plain(a,b,c,d,e){var blank,x=a;return [x,b,c,d,e,blank].join()}
        \\function mapped(a,b){arguments[0]=2;return a}
        \\function captured(a,b){return function(){return a}}
        \\function defaults(a,b=23){return b}
        \\[plain(1,2,3,4,5,6),plain(7,8,9),plain(1),plain(),mapped(0),captured(3)(),defaults()].join(":")
    , "params.js");
    defer e.releaseCode(code);
    const Params = @import("jit_parameters.zig");
    var joins: [128]bool = @splat(false);
    const plan = Params.analyze(code.children[0], &joins).?;
    try std.testing.expectEqual(5, plan.count);
    const body = code.children[0].insts;
    const scratch = body[plan.first].a;
    for (0..plan.count) |i| try std.testing.expectEqual(scratch, body[plan.first + 2 * i].a);
    try std.testing.expectEqual(scratch, body[plan.first + 2 * plan.count].a);
    for (code.children[1..]) |child| try std.testing.expect(Params.analyze(child, &joins) == null);
    joins[plan.first] = true;
    try std.testing.expect(Params.analyze(code.children[0], &joins) == null);
    try std.testing.expectEqualStrings("1,2,3,4,5,:7,8,9,,,:1,,,,,:,,,,,:2:3:23", (try e.run(code)).bytes());
}

test "nested branch paths validate the live target, lazy effects and call depth" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const warmed = try e.eval(
        \\let effects=0;
        \\function objectLike(x){return x!=null && typeof x==="object"}
        \\function special(x){return typeof x==="symbol" || (objectLike(x) && ++effects>0)}
        \\function ask(x){return special(x)}
        \\function run(x){if(x<0)return false;return ask(x)}
        \\let matched=0;
        \\for(let i=0;i<400;i++)matched+=special(i);
        \\%PrepareFunctionForOptimization(ask);
        \\ask(7);
        \\%OptimizeFunctionOnNextCall(ask);
        \\[matched,ask(9),effects].join()
    , "nested.js");
    try std.testing.expectEqualStrings("0,false,0", warmed.bytes());
    try std.testing.expect(e.stats.decision_hits > 300);
    try std.testing.expect(e.stats.inline_hits > 600);
    try e.collect();
    const normal = e.options.max_call_depth;
    e.options.max_call_depth = 2;
    const limited = try e.eval(
        \\let result;
        \\try{result=ask(5)}catch(err){result=err.name}
        \\result
    , "depth.js");
    e.options.max_call_depth = normal;
    try std.testing.expectEqualStrings("RangeError", limited.bytes());
    const after = try e.eval(
        \\let answers=[ask({}),ask(null),effects];
        \\objectLike=x=>{++effects;return false};
        \\answers.push(ask({}),effects);
        \\objectLike=x=>{++effects;throw 123};
        \\try{ask(4)}catch(err){answers.push(err,effects)}
        \\answers.push(ask(Symbol()),effects);
        \\answers.join()
    , "effects.js");
    try std.testing.expectEqualStrings("true,false,1,false,2,123,3,true,3", after.bytes());
}

test "dense search handles signed zeros, NaN, holes and out-of-range offsets" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const result = try e.eval(
        \\function find(a,x,i){return a.indexOf(x,i)}
        \\function rev(a,x){return a.lastIndexOf(x)}
        \\function has(a,x,i){return a.includes(x,i)}
        \\let a=[-0,NaN,,0,1,2,3,4,5,6,undefined,NaN,-0];
        \\for(let i=0;i<300;i++) {find(a,0,1);rev(a,0);has(a,NaN,0)}
        \\let out=[find(a,undefined,0),find(a,NaN,0),rev(a,+0),find(a,-0,1),has(a,undefined,2),has(a,NaN,-3)];
        \\out.push(%GetOptimizationStatus(find)&8,find(a,0,-2147483649),%GetOptimizationStatus(find)&8);
        \\let effects=0;
        \\let offset={valueOf(){effects++;a.length=1;return 1}};
        \\out.push(has(a,undefined,offset),effects);
        \\Object.setPrototypeOf(a,{__proto__:Array.prototype,get 2(){effects++;return 17}});
        \\a.length=5;
        \\out.push(find(a,17,0),rev(a,17),has(a,17,-3),effects);
        \\out.join();
    , "search.js");
    try std.testing.expectEqualStrings("10,-1,12,3,true,true,8,0,0,true,1,2,2,true,4", result.bytes());
    try std.testing.expect(e.stats.inline_hits > 700);
}

test "numeric push guards every input before the first append and remembers references" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .dialect = .{ .native_syntax = true }, .gc_interval = 64 });
    defer e.deinit();
    const result = try e.eval(
        \\function insert(a,x,y){return a.push(x,y)}
        \\let a=[];
        \\for(let i=0;i<300;i++) insert(a,i,i+0.5);
        \\let out=[%GetOptimizationStatus(insert)&8,insert(a,71,{key:"live"}),%GetOptimizationStatus(insert)&8,a[600],a[601].key];
        \\out.join();
    , "push.js");
    try std.testing.expectEqualStrings("8,602,0,71,live", result.bytes());
    try e.collect();
    const retained = try e.eval(
        \\let calls=0;
        \\Object.setPrototypeOf(a,{__proto__:Array.prototype,set 602(v){calls+=v}});
        \\[insert(a,4,5),a[601].key,calls,a[603]].join()
    , "guard.js");
    try std.testing.expectEqualStrings("604,live,4,5", retained.bytes());
    const mixed = try e.eval(
        \\function mixed(a,v){a.push(v);return a[0]}
        \\%PrepareFunctionForOptimization(mixed);
        \\mixed([],1);mixed([],{});
        \\%OptimizeFunctionOnNextCall(mixed);
        \\let value={};[mixed([],value)===value,%GetOptimizationStatus(mixed)&8].join()
    , "mixed.js");
    try std.testing.expectEqualStrings("true,8", mixed.bytes());
}

test "string search deopts before coercion and guards a borrowed method" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .dialect = .{ .native_syntax = true }, .gc_interval = 64 });
    defer e.deinit();
    const result = try e.eval(
        \\function suffix(s,n){return s.endsWith("a",n)}
        \\function borrowed(fn,s,k,n){return fn.call(s,k,n)}
        \\function index(s,k,n){return s.indexOf(k,n)}
        \\function last(s,k,n){return s.lastIndexOf(k,n)}
        \\let has=String.prototype.includes, s="a\u{1f431}a";
        \\for(let i=0;i<260;i++) {suffix(s,4); borrowed(has,s,"a",0);index(s,"a",0);last(s,"a")}
        \\let a=[suffix(s,1.5),suffix(s),index(s,"a",1),last(s,"a"),last(s,"",2),index(s,"\udc31",0)];
        \\a.push(borrowed(String.prototype.startsWith,s,"a",1),borrowed(has,s,"a",1));
        \\let order="";
        \\const subject={toString(){order+="s";return s}};
        \\const key={get [Symbol.match](){order+="m";return false},toString(){order+="k";return "a"}};
        \\const pos={valueOf(){order+="p";return 1}};
        \\a.push(%GetOptimizationStatus(borrowed)&8,borrowed(has,subject,key,pos),order,%GetOptimizationStatus(borrowed)&8);
        \\a.push(%GetOptimizationStatus(suffix)&8,suffix(s,2**32),%GetOptimizationStatus(suffix)&8);
        \\a.push(index(s,"a",pos),order,last(s,"a",NaN));
        \\a.join()
    , "string-search.js");
    try std.testing.expectEqualStrings("true,true,3,3,2,2,false,true,8,true,smkp,0,8,true,0,3,smkpp,3", result.bytes());
    try std.testing.expect(e.stats.inline_hits > 800);
}

test "string search leaves generic coercion, regexp and exceptions observable" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 3 });
    defer e.deinit();
    const result = try e.eval(
        \\function inc(s,k,n){return s.includes(k,n)}
        \\function extract(fn,s,n){return fn.call(s,"a",n)}
        \\function absent(s){return s.endsWith()}
        \\let text="0123\u{1f431}xy".repeat(60).slice(44,400);
        \\let target=String.prototype.includes;
        \\for(let i=0;i<140;i++) {inc(text,"x",1); extract(target,text,1); absent("xyz")}
        \\let out=[inc(text,"\ud831",0),absent("undefined"),absent("xundefined")];
        \\let n=0;
        \\const x={valueOf(){n++;throw 17}};
        \\try{inc(text,/x/,x)}catch(e){out.push(e.name,n)}
        \\try{extract(target,"a",x)}catch(e){out.push(e,n)}
        \\target.call=function(){return 31};
        \\out.push(extract(target,"a",0));
        \\delete target.call;
        \\out.push(extract(target,"a",0));
        \\out.join()
    , "string-errors.js");
    try std.testing.expectEqualStrings("false,true,true,TypeError,0,17,1,31,true", result.bytes());
}

test "global permission changes retire only optimized writers of that property" {
    if (!jit_supported) return error.SkipZigTest;
    var vm1 = try Engine.init(std.testing.allocator, .{ .dialect = .{ .native_syntax = true } });
    defer vm1.deinit();
    const answer = try vm1.eval(
        \\var x=0, y=0;
        \\let z=0;
        \\globalThis.z=11;
        \\function setX(n){x=n}
        \\function setY(n){y=n}
        \\function setZ(n){z=n}
        \\function getX(){return x}
        \\function status(f){return %GetOptimizationStatus(f)&8}
        \\for(let i=0;i<140;++i){setX(i);setY(i);setZ(i);getX()}
        \\%PrepareFunctionForOptimization(getX);
        \\%OptimizeFunctionOnNextCall(getX);
        \\getX();
        \\let a=[status(setX),status(setY),status(getX),status(setZ)];
        \\Object.defineProperty(globalThis,"x",{writable:false});
        \\a.push(status(setX),status(setY),status(getX),status(setZ));
        \\setX(200);setY(300);setZ(400);
        \\a.push(x,y,z,getX());
        \\Object.freeze(globalThis);
        \\a.push(status(setY),status(getX),status(setZ));
        \\setY(500);setZ(600);a.push(x,y,z,globalThis.z);
        \\a.join()
    , "globals-write.js");
    try std.testing.expectEqualStrings("8,8,8,8,0,8,8,8,139,300,400,139,0,8,8,139,300,600,11", answer.bytes());
    try std.testing.expect(vm1.stats.global_invalidations >= 2);
}

test "active stores recheck write permissions after callbacks and cache refreshes" {
    if (!jit_supported) return error.SkipZigTest;
    for ([_]JitMode{ .auto, .optimized }) |mode| {
        var engine = try Engine.init(std.testing.allocator, .{ .jit = mode, .threshold = 2 });
        defer engine.deinit();
        const result = try engine.eval(
            \\globalThis.active=0;
            \\let seen=[];
            \\function side(n){
            \\  if(n===-1) Object.defineProperty(globalThis,"active",{writable:false});
            \\  if(n===-2) Object.defineProperty(globalThis,"active",{get(){return 55},set(v){seen.push(v)}});
            \\  if(n===-3) delete globalThis.active;
            \\  return n;
            \\}
            \\function assign(n){"use strict"; active=side(n)+active}
            \\for(let i=0;i<140;++i) assign(1);
            \\try{assign(-1)}catch(e){seen.push(e.name)}
            \\seen.push(active);
            \\Object.defineProperty(globalThis,"active",{writable:true});
            \\for(let i=0;i<60;++i)assign(1);
            \\assign(-2);seen.push(active);
            \\try{assign(-3)}catch(e){seen.push(e.name)}
            \\seen.join()
        , "active-write.js");
        try std.testing.expectEqualStrings("TypeError,140,53,55,ReferenceError", result.bytes());
    }
}

test "fused dense access keeps a normalized key alive and observes the write barrier" {
    if (!jit_supported) return error.SkipZigTest;
    for ([_]bool{ false, true }) |counters| {
        var e = try Engine.init(std.testing.allocator, .{ .inline_counters = counters, .threshold = 5 });
        defer e.deinit();
        const value = try e.eval(
            \\function read(a,k){return a[k]}
            \\function put(a,k,v){"use strict";a[k]=v}
            \\function add(a,k,v){a[k]+=v}
            \\let xs=[4,5,6], events=[];
            \\for(let i=0;i<300;++i){put(xs,0,read(xs,-0));add(xs,1,1)}
            \\events.push(read(xs,1),xs[0]);
            \\add(xs,2,{valueOf(){events.push("rhs");return 7}});
            \\events.push(xs[2]);
            \\let key={toString(){events.push("key");return "2"}};
            \\events.push(read(xs,key));
            \\for(const k of [0.5,-0.5,-1,NaN,Infinity,4294967295]){put(xs,k,37);events.push(read(xs,k))}
            \\events.push(xs[0],xs.length);
            \\events.join()
        , "dense.js");
        try std.testing.expectEqualStrings("305,4,rhs,13,key,13,37,37,37,37,37,37,4,3", value.bytes());
        try std.testing.expect(e.stats.dense_sites >= 3);
        if (counters) try std.testing.expect(e.stats.element_hits > 700);
        try e.collect();
        _ = try e.eval("put(xs,0,{live:57})", "retain.js");
        e.heap.threshold = e.heap.live;
        const result = try e.eval(
            \\let writes=0;
            \\delete xs[1];
            \\Object.setPrototypeOf(xs,{get 1(){return 77},set 1(v){writes+=v}});
            \\put(xs,1,19);
            \\let log=[read(xs,0).live,read(xs,1),writes];
            \\Object.freeze(xs);
            \\try{put(xs,2,1)}catch(e){log.push(e.name)}
            \\log.push(xs[2]);
            \\log.join()
        , "dense-miss.js");
        try std.testing.expectEqualStrings("57,77,19,TypeError,13", result.bytes());
    }
}

test "canonical decimal keys preserve dense feedback without collapsing named keys" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const r = try e.eval(
        \\function read(a,i){return a[i]}
        \\function update(a,i,v){a[i]=v}
        \\let a=[1,2,3];
        \\for(let i=0;i<180;++i){update(a,1,read(a,1))}
        \\let log=[read(a,"1"),%GetOptimizationStatus(read)&8];
        \\update(a,"2",19);log.push(a[2],%GetOptimizationStatus(update)&8);
        \\for(const key of ["02","-0","2.0","4294967295","2e0","+2"," 2 "])update(a,key,key);
        \\let t=new Uint8Array([5,6]);
        \\for(const k of ["0","-0","01","1","1.0"]){update(t,k,27);log.push(read(t,k))}
        \\log.push(t[0],t[1],a.length,read(a,"-0"),read(a,0),read(a,"02"),a[2]);
        \\log.join()
    , "decimal-index.js");
    try std.testing.expectEqualStrings("2,8,19,8,27,,27,27,27,27,27,3,-0,1,02,19", r.bytes());
}

test "indexed prototype guards retire optimized hole reads and pushes" {
    if (!jit_supported) return error.SkipZigTest;
    var vm1 = try Engine.init(std.testing.allocator, .{ .threshold = 4, .dialect = .{ .native_syntax = true } });
    defer vm1.deinit();
    const result = try vm1.eval(
        \\function hole(a,i){return a[i]}
        \\function append(a,x){return a.push(x)}
        \\function other(a){return a[8]}
        \\function status(fn){return %GetOptimizationStatus(fn)&8}
        \\let proto=Object.create(Array.prototype), second=Object.create(Array.prototype);
        \\let a=Object.setPrototypeOf([1,,3],proto), b=Object.setPrototypeOf([],second);
        \\for(let i=0;i<120;++i) {hole(a,1); append(a,i); other(b)}
        \\let out=[status(hole),status(append),status(other),a.length,hole(a,1)];
        \\let writes=[];
        \\Object.defineProperty(proto,1,{get(){return 37}});
        \\out.push(status(hole),status(append),status(other),hole(a,1));
        \\Object.defineProperty(proto,a.length,{set(v){writes.push(v)}});
        \\out.push(append(a,71),writes.join(),Object.hasOwn(a,123));
        \\Array.prototype[8]=53;
        \\out.push(status(other),other(b));
        \\delete Array.prototype[8];
        \\out.join()
    , "guarded-holes.js");
    try std.testing.expectEqualStrings("8,8,8,123,,0,0,8,37,124,71,false,0,53", result.bytes());
    try std.testing.expect(vm1.stats.indexed_guards >= 3 and vm1.stats.indexed_guard_hits > 250);
}

test "indexed prototype guards respect setter insertion, proxies and prototype replacement" {
    if (!jit_supported) return error.SkipZigTest;
    var vm1 = try Engine.init(std.testing.allocator, .{ .threshold = 3, .gc_interval = 11 });
    defer vm1.deinit();
    const result = try vm1.eval(
        \\function fill(a,k,v) {a[k]=v}
        \\function fetch(a,i){return a[i]}
        \\function extend(a,k){a.push(k)}
        \\let changes=[], top=[], middle=Object.create(top);
        \\let a=Object.setPrototypeOf([1,,3],middle);
        \\for(let i=0;i<125;i++){delete a[1];fetch(a,1);fill(a,1,i)}
        \\delete a[1];
        \\Object.setPrototypeOf(top,{__proto__:Array.prototype,get 1(){return 17},set 1(x){changes.push(x)}});
        \\changes.push(fetch(a,1));fill(a,1,71);changes.push(Object.hasOwn(a,"1"));
        \\let p=new Proxy(top,{get(o,k,r){changes.push("get"+k);return Reflect.get(o,k,r)}});
        \\Object.setPrototypeOf(middle,p);
        \\changes.push(fetch(a,1));
        \\let parent=[],child=Object.setPrototypeOf([],parent);
        \\for(let i=0;i<100;i++){extend([],i);fetch(child,0)}
        \\extend(parent,34);changes.push(fetch(child,0));
        \\changes.join()
    , "guarded-setters.js");
    try std.testing.expectEqualStrings("17,71,false,get1,17,34", result.bytes());
}

test "retiring unreachable indexed code unlinks its guard before later mutation" {
    if (!jit_supported) return error.SkipZigTest;
    var vm1 = try Engine.init(std.testing.allocator, .{ .threshold = 2 });
    defer vm1.deinit();
    _ = try vm1.eval("globalThis.base=[]", "base.js");
    const hits = vm1.stats.indexed_guard_hits;
    for (0..6) |_| {
        const temporary = try vm1.compile(
            \\(function() {
            \\  let a=Object.setPrototypeOf([],base);
            \\  function read(i){return a[i]}
            \\  for(let i=0;i<100;++i)read(i)
            \\})();
        , "temporary.js");
        _ = try vm1.run(temporary);
        vm1.releaseCode(temporary);
        try vm1.collect();
        try std.testing.expect(vm1.realm.revision_watches == null);
    }
    try std.testing.expect(vm1.stats.indexed_guard_hits > hits);
    try std.testing.expectEqual(63.0, (try vm1.eval("base[3]=63;base[3]", "after.js")).asNum());
}

test "a fused read resumes past key coercion on deopt and preserves exception handlers" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .dialect = .{ .native_syntax = true }, .threshold = 4 });
    defer e.deinit();
    const result = try e.eval(
        \\function read(a,k){try{return a[k]}catch(e){return e.name || e}}
        \\let a=[1,,3], log=[];
        \\for(let i=0;i<200;i++){read(a,i%4);read(a,"1")}
        \\Object.defineProperty(a,"1",{get(){log.push("get");return 11}});
        \\let key={ [Symbol.toPrimitive](h){log.push(h);%DeoptimizeFunction(read);return "1"} };
        \\log.push(read(a,key));
        \\for(let i=0;i<120;i++)read(a,2);
        \\log.push(read(a,{toString(){log.push("throw");throw 71}}));
        \\log.push(read(null,{toString(){log.push("unexpected");return 1}}));
        \\log.push(read(new Proxy(a,{get(o,k){log.push(typeof k);throw 41}}),2));
        \\log.join()
    , "resume-key.js");
    try std.testing.expectEqualStrings("string,get,11,throw,71,TypeError,string,41", result.bytes());
    try std.testing.expect(e.stats.dense_sites != 0);
}

test "computed name guards retain literal programs but leave symbol descriptors weak" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4, .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const warm = try e.eval(
        \\function lookup(o,k){return o[k]}
        \\function field(o,k){return o[k]}
        \\function warm(){
        \\    const s=Symbol("v"),o={[s]:9}, p={v:11,w:12};
        \\    const refs=[new WeakRef(o),new WeakRef(s)];
        \\    for(let i=0;i<125;i++){
        \\        if(lookup(o,s)!==9 || field(p,"v")!==11) throw Error("miss");
        \\    }
        \\    o[s]=15;
        \\    if(lookup(o,s)!==15)throw Error("obsolete");
        \\    return refs;
        \\}
        \\let refs=warm();
        \\(%GetOptimizationStatus(lookup)&8) && (%GetOptimizationStatus(field)&8)
    , "warm.js");
    try std.testing.expect(warm.is(Value.int(8)));
    try std.testing.expect(e.stats.property_hits > 200 and e.stats.shape_sites >= 2);
    e.heap.threshold = e.heap.live;
    try e.safepoint();
    try e.collect();
    const after = try e.eval(
        \\if (refs.some(r=>r.deref()!==undefined)) throw Error("retained");
        \\const a=Symbol("v"), b=Symbol("v"), o={[a]:23,[b]:41};
        \\let trace=[];
        \\trace.push(lookup(o,b),lookup(o,a),lookup(o,"v"),field({w:19,v:14},"w"));
        \\Object.defineProperty(o,a,{get(){trace.push("getter");return 33}});
        \\trace.push(lookup(o,a)); delete o[a];trace.push(lookup(o,a));
        \\trace.join()
    , "later.js");
    try std.testing.expectEqualStrings("41,23,,19,getter,33,", after.bytes());
}

test "computed name guards preserve coercion and assignment state after deoptimization" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4, .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    _ = try e.eval("function add(o,k){return o[k]+=2} function read(o,k){return o[k]}", "target.js");
    _ = try e.eval(
        \\let x={named:0},log=[];
        \\for(let i=0;i<120;i++){add(x,"named");read(x,"named")}
    , "caller.js");
    try e.collect();
    const result = try e.eval(
        \\let k={ [Symbol.toPrimitive](h){log.push(h);%DeoptimizeFunction(add);return "named"} };
        \\log.push(add(x,k),x.named);
        \\Object.defineProperty(x,"named",{get(){log.push("get");return 55}});
        \\log.push(read(x,"named"));
        \\try { read(x,{toString(){throw 73}}) } catch(e) { log.push(e) }
        \\try { read(null,{toString(){log.push("unexpected");return "named"}}) } catch(e) { log.push(e.name) }
        \\log.join()
    , "change.js");
    try std.testing.expectEqualStrings("string,242,242,get,55,73,TypeError", result.bytes());
}

test "Math sites widen once and preserve the order and exceptions of conversions" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 8, .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const first = try e.eval(
        \\let trace=[], max=Math.max;
        \\function take(a,b){return max(a,b)}
        \\%PrepareFunctionForOptimization(take);
        \\take(2.5,4.5);
        \\%OptimizeFunctionOnNextCall(take);
        \\if (take(1.25,3.5)!==3.5 || !(%GetOptimizationStatus(take)&8)) throw Error("warm");
        \\const l={valueOf(){trace.push("L");return 12}},r={valueOf(){trace.push("R");return 5}};
        \\trace.push(take(l,r), %GetOptimizationStatus(take)&8);
        \\%OptimizeFunctionOnNextCall(take);
        \\trace.push(take(false,"17"),take(l,r),%GetOptimizationStatus(take)&8);
        \\try { take({valueOf(){trace.push("T");throw 88}},r) } catch (v) {trace.push(v)}
        \\try { take(2n,r) } catch(e) {trace.push(e.name)}
        \\trace.join()
    , "widen-math.js");
    try std.testing.expectEqualStrings("L,R,12,0,L,R,17,12,8,T,88,TypeError", first.bytes());
    const hits = e.stats.inline_hits;
    const out = try e.eval(
        \\let answer=0;
        \\for(let i=0;i<300;++i) answer+=take("0x2a",true);
        \\trace=[answer,Object.is(take(-0,"-0"),-0),take(NaN,true),take(null,false)];
        \\max=(a,b)=>"replaced";
        \\trace.push(take(4,5));
        \\trace.join()
    , "mixed-math.js");
    try std.testing.expectEqualStrings("12600,true,NaN,0,replaced", out.bytes());
    try std.testing.expect(e.stats.inline_hits - hits >= 300);
}

test "character wrappers inline receiver fields and retain effectful suffixes" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const a = try e.eval(
        \\let log=[];
        \\function next() {
        \\   var n=this.text.charCodeAt(this.pos);
        \\   if(n<=127 || n>=256) return n;
        \\   log.push(n);
        \\   return n+1;
        \\}
        \\function peek(s){return s.next()}
        \\function wide(s){return s.next()}
        \\let reader={text:"ab",pos:1,next};
        \\let large={x:0,y:1,z:2,more:0,text:"Xy",pos:0,next};
        \\let n=0;
        \\for(let i=0;i<180;i++)n+=peek(reader)+wide(large);
        \\n
    , "reader.js");
    try std.testing.expect(a.is(Value.int(180 * (98 + 88))));
    try std.testing.expect(e.stats.character_wrappers > 290);
    try e.collect();
    const out = try e.eval(
        \\reader.text="a\u007f\u0080\u00ff\u0100";
        \\log.push(peek(reader));
        \\for(let i=2;i<=5;i++){ reader.pos=i; log.push(peek(reader)) }
        \\large.pos=1.9;log.push(wide(large));
        \\large.pos={valueOf(){log.push("value");return 0}};
        \\log.push(wide(large));
        \\Object.defineProperty(reader,"pos",{get(){log.push("get");return 0}});
        \\log.push(peek(reader));
        \\let original=String.prototype.charCodeAt;
        \\String.prototype.charCodeAt=function(i){log.push("replaced");return 72};
        \\log.push(peek(reader));
        \\String.prototype.charCodeAt=original;
        \\log.join()
    , "suffix.js");
    try std.testing.expectEqualStrings("127,128,129,255,256,256,NaN,NaN,121,value,88,get,97,get,replaced,72", out.bytes());
}

test "character comparisons inline only proven forward branches" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const actual = try e.eval(
        \\let hits=0;
        \\function transform(c) { hits++; return -c }
        \\function ascii(s) { let c=s.charCodeAt(0); if(128>c)return c; return transform(c) }
        \\function cap(s) { const c=s.codePointAt(0); if(255<c)return transform(c); return c }
        \\function bad(s) { if(true) { x=s.charCodeAt(0);let x;return x } }
        \\function body(s){ return ascii(s) + cap(s) }
        \\function check(s){ try{return bad(s)}catch(e){return e.name} }
        \\for(let i=0;i<100;i++){ if(body("Z")!==180||check("Z")!=="ReferenceError")throw Error("warm") }
        \\[body("\u007f"),body("\u0080"),body("\u00ff"),body("\u0100"),body("\u{1f4d8}"),body(""),hits].join()
    , "character-range.js");
    try std.testing.expectEqualStrings("254,0,0,-512,-183573,NaN,7", actual.bytes());
    try std.testing.expect(e.stats.character_wrappers > 150);
}

test "terminal writes forward two inherited methods and recheck the realm and prototype path" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 6 });
    defer e.deinit();
    const warmed = try e.eval(
        \\globalThis.options={forward:1};
        \\const selectors={
        \\  source(){ return this.way==options.forward ? this.a : this.b },
        \\  target(){ return this.way==options.forward ? this.b : this.a }
        \\};
        \\const actions=Object.create(selectors);
        \\actions.copy=function(){ this.target().n=this.source().n };
        \\const item=Object.create(actions);
        \\item.a={n:0}; item.b={n:0}; item.way=0;
        \\for(let i=0;i<320;i++){
        \\  item.way=i&1; item.a.n=i; item.b.n=-i;
        \\  if(item.copy()!==undefined || item.a.n!==(i&1?i:-i) || item.a.n!==item.b.n)throw Error("wrong side")
        \\}
        \\item.a.n
    , "terminal.js");
    try std.testing.expect(warmed.is(Value.int(319)));
    // A single inline of the copy also eliminates both selector calls.
    try std.testing.expect(e.stats.inline_hits >= 850);
    try std.testing.expect(e.stats.decision_hits >= 280);
    try std.testing.expectEqual(0, e.stats.fallbacks);
    try e.collect();
    const after = try e.eval(
        \\item.a.n=1;item.b.n=8;options={forward:0};item.copy();
        \\const log=[item.a.n,item.b.n];
        \\let reads=0;
        \\Object.defineProperty(globalThis,"options",{get(){log.push("g");return {forward:++reads&1}}});
        \\item.a.n=3;item.b.n=9;item.copy();log.push(item.a.n,item.b.n);
        \\selectors.source=function(){log.push("replaced");return {n:21}};
        \\item.copy();log.push(item.a.n,item.b.n);
        \\Object.setPrototypeOf(actions,{get target(){log.push("getter");return function(){return this.a}},
        \\  source(){log.push("throw");throw 77}});
        \\try{item.copy()}catch(e){log.push(e,item.a.n,item.b.n)}
        \\log.join()
    , "terminal-effects.js");
    try std.testing.expectEqualStrings("8,8,g,g,3,9,g,replaced,3,21,getter,throw,77,3,21", after.bytes());
}

test "terminal writes preserve aliased return values and resume before conversions and setters" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const warmed = try e.eval(
        \\function exchange(o, before, x, flag){
        \\  "use strict";
        \\  const old=before.n;
        \\  if(flag===true) o.n=x; else o.m=x+1;
        \\  return old;
        \\}
        \\const one={n:0,m:0};
        \\for(let k=0;k<200;k++) {
        \\  if(exchange(one,one,k,true)!==(k?k-1:0)||exchange(one,one,k,false)!==k)throw Error("alias");
        \\}
        \\one.m
    , "exchange.js");
    try std.testing.expect(warmed.is(Value.int(200)));
    try std.testing.expect(e.stats.decision_hits > 300);
    try e.collect();
    _ = try e.eval(
        \\const events=[];
        \\events.push(exchange(one,one,{young:"kept"},true));
        \\const other={get n(){events.push("read");return 70}};
        \\const sink={set m(x){events.push("write",x);throw 6}};
        \\const operand={valueOf(){events.push("convert");return 16}};
        \\try{exchange(sink,other,operand,false)}catch(e){events.push(e)}
        \\try{exchange(Object.freeze({n:5}),other,9,true)}catch(e){events.push(e.name)}
    , "exchange-coercion.js");
    try e.collect();
    const result = try e.eval("events.concat(one.n.young,one.m).join()", "exchange-live.js");
    try std.testing.expectEqualStrings("199,read,convert,write,17,6,read,TypeError,kept,200", result.bytes());
}

test "only the private string in a non-suspending loop can grow in place" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const value = try e.eval(
        \\function build(parts) {
        \\  var s = "";
        \\  for (var i=0; i<parts.length; ++i) {
        \\    var t = parts[i];
        \\    if (t !== undefined) s += t;
        \\  }
        \\  return s;
        \\}
        \\const retained = [];
        \\for(let i=0; i<200; i++) retained.push(build(["a", "é", "中", "😀", "x".repeat(45)]));
        \\[retained[10].length, retained[3].slice(1,5), build(["a","b","X".repeat(130)]).length].join()
    , "build-string.js");
    // bytes() exposes the two CESU-8 surrogate encodings of the emoji.
    try std.testing.expectEqualStrings("50,é中\xed\xa0\xbd\xed\xb8\x80,132", value.bytes());
    try std.testing.expect(e.stats.string_appends > 500);
    const short = e.stats.string_appends;
    const long = try e.eval(
        \\const seed = "p".repeat(129);
        \\const text = build([seed, "x", ...Array(100).fill("中é")]);
        \\[text.length, text.slice(191,195), seed.length].join()
    , "long-string.js");
    try std.testing.expectEqualStrings("330,é中é中,129", long.bytes());
    try std.testing.expect(e.stats.string_appends >= short + 100);
    try e.collect();
    const hits = e.stats.string_appends;
    const observed = try e.eval(
        \\function log(parts) {
        \\  var s = "", a = [];
        \\  for(var i=0;i<parts.length;i++) {
        \\    var t = parts[i];
        \\    a.push(s);
        \\    s += t;
        \\  }
        \\  return a.join("|");
        \\}
        \\for(let i=0; i<200; i++) log(["A","B","C"]);
        \\[retained[17].length,log(["x","y","z"])].join()
    , "preserve-prefix.js");
    try std.testing.expectEqualStrings("50,|x|xy", observed.bytes());
    try std.testing.expectEqual(hits, e.stats.string_appends);
}

test "string runs publish the cursor and the current closure's captured string" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 5 });
    defer e.deinit();
    const result = try e.eval(
        \\function join(s,a){for(let i=0;i<a.length;++i)s+=a[i];return s}
        \\const a=["w","x","y","z","1","2","3","4"];
        \\for(let k=0;k<80;k++)join("",a);
        \\join("start",a)
    , "local-string.js");
    try std.testing.expectEqualStrings("startwxyz1234", result.bytes());
    const local = e.stats.string_runs;
    try std.testing.expect(local > 0);
    const callback = try e.eval(
        \\function make(s){return {write(v){null!==v&&(s+=v);return true},read(){return s}}}
        \\function send(out,parts,i){for(;i<parts.length-1;i++)out.write(parts[i]);return i}
        \\for(let k=0;k<80;k++)send(make(""),a,0);
        \\let b=make("b"),c=make("c");
        \\[send(b,a,1),b.read(),send(c,a,0),c.read()].join()
    , "string-closures.js");
    try std.testing.expectEqualStrings("7,bxyz123,7,cwxyz123", callback.bytes());
    try std.testing.expect(e.stats.string_runs > local);
    try e.collect();
    const advanced = try e.eval(
        \\const seen=[];
        \\a[5]={toString(){seen.push(c.read());c.write=x=>seen.push(x);return "!"}};
        \\[send(c,a,0),c.read(),seen.join("/")].join()
    , "string-exit.js");
    try std.testing.expectEqualStrings("7,cwxyz123wxyz1!,cwxyz123wxyz1/3", advanced.bytes());
    try e.collect();
    try std.testing.expectEqualStrings("cwxyz123wxyz1!", (try e.eval("c.read()", "after.js")).bytes());
    const before = e.stats.string_runs;
    const numeric = try e.eval(
        \\function numbers(a){let n=0;for(let i=0;i<a.length;i++)n+=a[i];return n}
        \\const ns = [1,2,3,4,5,6,7];
        \\for(let k=0;k<80;k++)numbers(ns);
        \\numbers(ns)
    , "number-run.js");
    try std.testing.expectEqual(28, numeric.asNum());
    try std.testing.expectEqual(before, e.stats.string_runs);
}

test "string runs accept small integers and preserve numeric addition at a mixed site" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 5 });
    defer e.deinit();
    const text = try e.eval(
        \\function fold(s,a){for(let i=0;i<a.length;i++)s+=a[i];return s}
        \\const pieces = [-1073741824, ":", 511, ":", 512, ":", 1073741823];
        \\for (let k=0;k<80;k++) fold("",pieces);
        \\fold("a",pieces)
    , "integer-run.js");
    try std.testing.expectEqualStrings("a-1073741824:511:512:1073741823", text.bytes());
    const runs = e.stats.string_runs;
    try std.testing.expect(runs > 0);
    const n = try e.eval("fold(10,[1,2,3,4,5,6,7])", "numeric-reduction.js");
    try std.testing.expectEqual(38, n.asNum());
    try std.testing.expectEqual(runs, e.stats.string_runs);
    const again = try e.eval(
        \\const values = ["é".repeat(124), 510, "😀", -1, 17, 42, -0, 0.5];
        \\const result = fold("",values);
        \\[result===values.join(""), result.length, result.codePointAt(127), result.slice(129)].join("|")
    , "wide-pieces.js");
    try std.testing.expectEqualStrings("true|139|128512|-1174200.5", again.bytes());
}

test "string runs keep metering and memory limits on the normal path" {
    if (!jit_supported) return error.SkipZigTest;
    const source =
        \\function join(a){let s="";for(let i=0;i<a.length;i++)s+=a[i];return s}
        \\const parts=["1","2","3","4","5","6"];
        \\for(let k=0;k<80;k++)join(parts);
        \\join(parts)
    ;
    var limited = try Engine.init(std.testing.allocator, .{ .threshold = 4, .fuel = 512 });
    defer limited.deinit();
    try std.testing.expectError(error.ExecutionLimit, limited.eval(source, "fuel.js"));
    try std.testing.expectEqual(0, limited.stats.string_runs);
    var capped = try Engine.init(std.testing.allocator, .{ .threshold = 4, .max_heap_bytes = 16 * 1024 * 1024 });
    defer capped.deinit();
    try std.testing.expectEqualStrings("123456", (try capped.eval(source, "capped.js")).bytes());
    try std.testing.expectEqual(0, capped.stats.string_runs);
}

test "character maps preserve UTF-16 positions, the last literal and the unprocessed suffix" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const output = try e.eval(
        \\function encode(s, i) {
        \\    let out="=", last="!", mark=0;
        \\    for (; i<s.length; ++i) {
        \\        switch(s.charCodeAt(i)) {
        \\            case 35: last="π"; break;
        \\            case 47: case 92: last=""; break;
        \\            default: continue;
        \\        }
        \\        if (mark!==i) out+=s.substring(mark,i);
        \\        mark=i+1;
        \\        out+=last;
        \\    }
        \\    return [out,last,mark,i].join("|");
        \\}
        \\for(let n=0;n<100;n++) encode("abc#/def",0);
        \\encode("#Ω#😀x#z",2)
    , "map.js");
    // Value.bytes() stores the two UTF-16 surrogates separately in CESU-8.
    try std.testing.expectEqualStrings("=#Ωπ\xed\xa0\xbd\xed\xb8\x80xπ|π|7|8", output.bytes());
    const maps = e.stats.string_maps;
    const units = e.stats.mapped_units;
    try std.testing.expect(maps > 0);
    const none = try e.eval("encode('x😀y',2)", "no-match.js");
    try std.testing.expectEqualStrings("=|!|0|4", none.bytes());
    try std.testing.expectEqual(maps + 1, e.stats.string_maps);
    try std.testing.expectEqual(units + 2, e.stats.mapped_units);
    const guarded = try e.eval(
        \\let calls=0;
        \\Object.defineProperty(String.prototype,"substring",{
        \\    get(){ calls++; return function(){return "?"} }
        \\});
        \\encode("ab#d/",0)+"|"+calls
    , "changed.js");
    try std.testing.expectEqualStrings("=?π?||5|5|2", guarded.bytes());
    try std.testing.expectEqual(maps + 1, e.stats.string_maps);
}

test "character maps honor execution and heap limits" {
    if (!jit_supported) return error.SkipZigTest;
    const source =
        \\function render(s) {
        \\    let out="", mark=0, piece;
        \\    for(let i=0; i<s.length; i++) {
        \\        switch(s.charCodeAt(i)) {
        \\            case 97: piece="A"; break;
        \\            default: continue;
        \\        }
        \\        out+=s.slice(mark,i);
        \\        mark=i+1;
        \\        out+=piece;
        \\    }
        \\    return out;
        \\}
        \\for(let n=0; n<80; n++) render("abcda");
        \\render("aaaa")
    ;
    var limited = try Engine.init(std.testing.allocator, .{ .threshold = 4, .fuel = 512 });
    defer limited.deinit();
    try std.testing.expectError(error.ExecutionLimit, limited.eval(source, "fuel.js"));
    try std.testing.expectEqual(0, limited.stats.string_maps);
    var capped = try Engine.init(std.testing.allocator, .{ .threshold = 4, .max_heap_bytes = 16 * 1024 * 1024 });
    defer capped.deinit();
    try std.testing.expectEqualStrings("AAAA", (try capped.eval(source, "capped.js")).bytes());
    try std.testing.expectEqual(0, capped.stats.string_maps);
}

test "chained additions grow only an unpublished temporary" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const result = try e.eval(
        \\let calls=0;
        \\function next(n) { ++calls; return String(n); }
        \\function join(a,b,n) { return a+b+"é"+next(n)+"."+next(n+1)+"!"; }
        \\const keys = new Map();
        \\for (let i=0; i<96; ++i) {
        \\  const a="x".repeat(i%40);
        \\  const value=join.call(null,a,"🙂",i);
        \\  const expected=[a,"🙂","é",i,".",i+1,"!"].join("");
        \\  if(value!==expected)throw Error("growth");
        \\  keys.set(value,i);
        \\}
        \\calls+":"+keys.get("🙂é80.81!")
    , "chained-additions.js");
    try std.testing.expectEqualStrings("192:80", result.bytes());
    try std.testing.expect(e.stats.string_appends > 80);
}

test "two short string additions commit a single result and guard before conversion" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const result = try e.eval(
        \\function suffix(a,b){return a+b+"!"}
        \\function join(a,b,c){return a+b+c}
        \\let long = "x".repeat(80), log = [];
        \\for(let i=0;i<200;i++) {
        \\  if(suffix.call(null,long,"é").length!==82)throw Error("suffix");
        \\  if(join.call(null,"a","😀","c").length!==4)throw Error("join");
        \\}
        \\let hits=0;
        \\let key = {[Symbol.toPrimitive](){hits++;return "foo"}};
        \\log.push(suffix(key,"bar"),join("a","b",key),hits,join(long,long,"x").length);
        \\try{join("a","b",Symbol())}catch(e){log.push(e.name)}
        \\log.push(join(1,2,"3"),suffix("",""));
        \\log.join()
    , "addition-pairs.js");
    try std.testing.expectEqualStrings("foobar!,abfoo,2,161,TypeError,33,!", result.bytes());
    try std.testing.expect(e.stats.string_pairs > 300);
}

test "boxed string addition watches receivers separately from primitive additions" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 5, .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const result = try e.eval(
        \\function join(a,b){return a+b}
        \\function reverse(a,b){return b+a}
        \\function raw(a,b){return a+b}
        \\function status(f){return %GetOptimizationStatus(f)&8}
        \\const w=new String("w"), x=new String("x");
        \\for(let i=0;i<200;i++){
        \\  if(join("a",w)!=="aw"||reverse("b",x)!=="xb"||raw("c","d")!=="cd")throw Error("bad sum")
        \\}
        \\const trace=[join(w,"a"),join(w,w),join("a","b"),status(join),status(reverse),status(raw)];
        \\w.valueOf=function(){trace.push("own");return "changed"};
        \\trace.push(status(join),status(reverse),status(raw),join("a",w));
        \\String.prototype.valueOf=function(){trace.push("prototype");return "custom"};
        \\trace.push(status(reverse),status(raw),reverse("b",x));
        \\trace.join()
    , "boxed-add.js");
    try std.testing.expectEqualStrings("wa,ww,ab,8,8,8,own,0,8,8,achanged,prototype,0,8,customb", result.bytes());
    try std.testing.expect(e.stats.string_adds > 510);
    try std.testing.expect(e.stats.unboxed_strings > 350);
}

test "boxed string addition checks both operands before any user conversion" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    _ = try e.eval(
        \\function add(a,b){return a+b}
        \\function other(a,b){return a+b}
        \\function test(a,b){return a+b}
        \\let a=new String("a"), b=new String("b");
        \\for(let i=0;i<100;i++){add(a,b);other(a,b);test(a,b)}
    , "add.js");
    try std.testing.expect(e.stats.unboxed_strings >= 500);
    try e.collect();
    const s = try e.eval(
        \\let log=[];
        \\const left={ [Symbol.toPrimitive](hint){log.push(hint); b.valueOf=()=>{log.push("second");return 3};return 7} };
        \\log.push(add(left,b));
        \\let p=new Proxy(a,{get(o,key){log.push(String(key));throw 8}});
        \\try{other(p,b)}catch(e){log.push(e)}
        \\Object.defineProperty(Object.prototype,Symbol.toPrimitive,{
        \\  configurable:true,get(){log.push("get");return function(){log.push("call");return 5}}
        \\});
        \\try { log.push(test(a,b)) } finally { delete Object.prototype[Symbol.toPrimitive] }
        \\log.join()
    , "add-effects.js");
    try std.testing.expectEqualStrings("default,second,10,Symbol(Symbol.toPrimitive),8,get,call,get,call,10", s.bytes());
}

test "boxed string additions release prototype watches with discarded code" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 3 });
    defer e.deinit();
    for (0..5) |_| {
        const code = try e.compile(
            \\(function(){
            \\  function add(a,b){return a+b}
            \\  for(let i=0;i<70;i++)if(add(new String("a"),"b")!=="ab")throw 1;
            \\})();
        , "discard-add.js");
        _ = try e.run(code);
        try std.testing.expect(e.realm.revision_watches != null);
        e.releaseCode(code);
        try e.collect();
        try std.testing.expect(e.realm.revision_watches == null);
    }
    try std.testing.expect(e.stats.unboxed_strings > 250);
}

test "series reductions guard object fields and commit all dependent sums together" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer e.deinit();
    const result = try e.eval(
        \\function change(p,n){
        \\  for(let i=0;i<n;i++)p.v=p.v+p.delta;
        \\  return p.v;
        \\}
        \\function run(p,q,n){
        \\  let total=0;
        \\  for(let i=0;i<n;i++){p.v+=p.delta;q.v+=p.v;total+=q.v}
        \\  return [p.v,q.v,total];
        \\}
        \\const obj={v:2,delta:3}, dest={v:1};
        \\const a=change(obj,100);obj.v=0;
        \\[a,run(obj,dest,100),obj.v,dest.v].join()
    , "field-series.js");
    try std.testing.expectEqualStrings("302,300,15151,515200,300,15151", result.bytes());
    try std.testing.expectEqual(2, e.stats.series_loops);
    try std.testing.expectEqual(200, e.stats.series_iterations);
    try e.collect();
    const check = try e.eval(
        \\let log=[];
        \\const same={v:0,delta:0};
        \\log.push(run(same,same,80));
        \\let reads=0, writes=0;
        \\let current=0;
        \\const accessor={get v(){reads++;return current},set v(x){writes++;current=x},delta:2};
        \\log.push(change(accessor,70),reads,writes);
        \\log.push(change({v:2,delta:.5},84));
        \\log.push(change(Object.freeze({v:2,delta:7}),96));
        \\log.push(change({v:9007199254740992,delta:1},74));
        \\log.push(Object.is(change({v:-0,delta:-0},100),-0));
        \\log.join()
    , "field-check.js");
    try std.testing.expectEqualStrings("0,0,0,140,71,70,44,2,9007199254740992,true", check.bytes());
    try std.testing.expectEqual(2, e.stats.series_loops);
}

test "series reductions reject partial field updates and observable counter coercions" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer e.deinit();
    const r = try e.eval(
        \\function add(a,b,n) {
        \\  "use strict";
        \\  for(let i=0;i<n;i++) {a.x+=i;b.x+=a.x}
        \\}
        \\let a={x:1},b={x:3};
        \\add(a,b,80);
        \\let out=[a.x,b.x];
        \\Object.freeze(b);
        \\a.x=7;
        \\try{add(a,b,100)}catch(e){out.push(e.name,a.x,b.x)}
        \\let count=0;
        \\let bound={valueOf(){count++;return 64}};
        \\b={x:1};add(a,b,bound);out.push(count,a.x,b.x);
        \\out.join()
    , "field-observable.js");
    try std.testing.expectEqualStrings("3161,85403,TypeError,7,85403,65,2023,44129", r.bytes());
    try std.testing.expectEqual(1, e.stats.series_loops);
}

test "memoized branching recursion checks the longest cached path against live depth" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer e.deinit();
    const result = try e.eval(
        \\function seq(n){return n<2?n:seq(n-1)+seq(n-2)}
        \\function reversed(n){return n<2?n:reversed(n-2)+reversed(n-1)}
        \\[seq(18),seq(19),seq(18),reversed(19)].join()
    , "branch-memo.js");
    try std.testing.expectEqualStrings("2584,4181,2584,4181", result.bytes());
    try std.testing.expect(e.stats.memo_hits > 25 and e.stats.recursive_hits < 100);
    try e.collect();
    e.options.max_call_depth = 15;
    const limited = try e.eval(
        \\let log=[];
        \\try{seq(18)}catch(e){log.push(e.name)}
        \\try{reversed(19)}catch(e){log.push(e.name)}
        \\log.push(seq(15),reversed(15));log.join()
    , "reduced.js");
    try std.testing.expectEqualStrings("RangeError,RangeError,610,610", limited.bytes());
    e.options.max_call_depth = 200;
    const rebound = try e.eval(
        \\let ref=seq;
        \\let uses=0;
        \\seq=x=>{++uses;return x-5};
        \\[ref(19),uses].join()
    , "rebound.js");
    try std.testing.expectEqualStrings("25,2", rebound.bytes());
}

test "memoized numeric calls distinguish exact floating keys, signed zeros and collisions" {
    if (!jit_supported) return error.SkipZigTest;
    for ([_]u64{ 0, 500000 }) |fuel| {
        var e = try Engine.init(std.testing.allocator, .{ .jit = .optimized, .fuel = fuel });
        defer e.deinit();
        const result = try e.eval(
            \\function pair(n) {
            \\  if (n>=12) return 1/n;
            \\  if (n>0) return pair(n-1)-pair(n-2);
            \\  return 1/n;
            \\}
            \\function fold(n) {return n<=0?n:(fold(n-1)^n)+(fold(n-2)|1)}
            \\let results=[];
            \\for(let i=0;i<24;i++){
            \\  for(const n of [0,-0,64,64.25,128,-64,Infinity,-Infinity,NaN]){
            \\    if(!Object.is(pair(n),1/n))throw Error("key");
            \\  }
            \\  if(fold(9)!==fold(9))throw Error("fold");
            \\}
            \\[pair(-0),pair(0),pair(1),pair(0.25),pair(1.5)].join()
        , "exact-keys.js");
        try std.testing.expectEqualStrings("-Infinity,Infinity,Infinity,-0.7619047619047619,0.6666666666666665", result.bytes());
        if (fuel == 0) try std.testing.expect(e.stats.memo_hits > 30) else try std.testing.expectEqual(0, e.stats.memo_hits);
    }
}

test "cold operations collect feedback before reoptimization and keep operands intact" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 32, .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const result = try e.eval(
        \\let events=[];
        \\function active(fn){return %GetOptimizationStatus(fn)&8}
        \\function plus(flag,x){if(flag)return 8;return x+3}
        \\%PrepareFunctionForOptimization(plus);
        \\plus(true,4);
        \\%OptimizeFunctionOnNextCall(plus);
        \\events.push(plus(true,4),active(plus));
        \\events.push(plus(false,5),active(plus));
        \\%OptimizeFunctionOnNextCall(plus);
        \\events.push(plus(false,6),active(plus));
        \\const rhs={valueOf(){events.push("convert");return 4}};
        \\function consume(o,which) {
        \\  if(which)return null;
        \\  try{return o.m(o.x)}catch(e){return e.message}
        \\}
        \\const object={
        \\  get m(){events.push("m");return function(x){events.push(x+1);throw Error("stop")}},
        \\  get x(){events.push("x");return rhs}
        \\};
        \\%PrepareFunctionForOptimization(consume);
        \\consume(object,true);
        \\%OptimizeFunctionOnNextCall(consume);
        \\consume(object,true);
        \\events.push(active(consume));
        \\events.push(consume(object,false),active(consume));
        \\events.join()
    , "cold.js");
    try std.testing.expectEqualStrings("8,8,8,0,9,8,8,m,x,convert,5,stop,0", result.bytes());
    try std.testing.expect(e.stats.cold_exits >= 2);
}

test "cold branch handling keeps direct optimized entries and unrecordable calls usable" {
    if (!jit_supported) return error.SkipZigTest;
    for ([_]JitMode{ .auto, .optimized }) |mode| {
        var e = try Engine.init(std.testing.allocator, .{ .jit = mode, .threshold = 5 });
        defer e.deinit();
        const result = try e.eval(
            \\const obj={valueOf(){return 4}};
            \\function plus(a,b){return a+b}
            \\function apply(fn,a){return fn(a)}
            \\const f=new Proxy(x=>x*3,{});
            \\let total=0;
            \\for(let k=0;k<320;++k)total+=plus(k,2)+apply(f,2);
            \\[total,plus(1,obj)].join()
        , "cold-direct.js");
        try std.testing.expectEqualStrings("53600,5", result.bytes());
        try std.testing.expectEqual(0, e.stats.cold_exits);
    }
}

test "checked word expressions reuse integer intermediates and resume on the first guard" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 6 });
    defer e.deinit();
    const value = try e.eval(
        \\function word(a,b) { return (((((((a + b) * 8) / 4) % 16) << 21) >> 2) | 19) ^ 4 }
        \\function shift(a,b) { return ((a>>>b)+44)&127 }
        \\function product(a,b) { return a*b }
        \\function quotient(a) { return (a|0)/8 }
        \\for(let i=1;i<=150;i++){
        \\    word.call(null,i,3);shift.call(null,i,i&3);
        \\    product.call(null,i,-2);quotient.call(null,i*8);
        \\}
        \\[word(7,3),shift(88,2),product(6,-8),quotient(-24)].join()
    , "word.js");
    try std.testing.expectEqualStrings("2097175,66,-48,-3", value.bytes());
    try std.testing.expect(e.stats.word_hits >= 500 and e.stats.word_chains >= 300);
    const wide = try e.eval(
        \\const state=[];
        \\const x={valueOf(){state.push("convert");return 10}};
        \\state.push(word(x,3),shift(-1,0),Object.is(product(0,-2),-0),quotient(3));
        \\state.join()
    , "widen.js");
    try std.testing.expectEqualStrings("convert,5242903,43,true,0.375", wide.bytes());
    try std.testing.expect(e.stats.word_exits >= 4);
}

test "checked word overflow exits preserve operands and signed zero" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 5 });
    defer e.deinit();
    const v = try e.eval(
        \\function a(x,y){return x+y}
        \\function b(x,y){return x-y}
        \\function c(x){return x*1024}
        \\function d(x){return x*0}
        \\function e(x,y){return x*y}
        \\function f(x){return x%16}
        \\function g(x){return (x+1)*8}
        \\function h(x){return (x-1)*-4}
        \\for(let n=1;n<=40;n++){
        \\    a.call(null,n,n);b.call(null,n,n);c.call(null,n);d.call(null,n);
        \\    e.call(null,n,n);f.call(null,n);g.call(null,n);h.call(null,n+1)
        \\}
        \\[a(2147483647,1),b(-2147483648,1),c(1e7),1/d(-1),1/e(-0,3),
        \\ 1/f(-32),g(268435455),1/h(1)].join()
    , "word-limits.js");
    try std.testing.expectEqualStrings("2147483648,-2147483649,10240000000,-Infinity,-Infinity,-Infinity,2147483648,-Infinity", v.bytes());
    try std.testing.expect(e.stats.word_hits >= 240);
    try std.testing.expect(e.stats.word_exits >= 7);
}

test "checked word division guards zero, overflow, signed zeros and fractions" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 5 });
    defer e.deinit();
    const result = try e.eval(
        \\const out=[];
        \\function probe(x,y,op){
        \\  const f=Function("a","b","return a"+op+"b");
        \\  for(let i=0;i<80;i++)f.call(null,i*8,4);
        \\  const r=f(x,y);
        \\  out.push(Object.is(r,-0)?"-0":r)
        \\}
        \\for(const op of ["/","%"]) for(const [x,y] of [
        \\  [1,0],[0,0],[0,-1],[-2147483648,-1],[-2147483648,-2],
        \\  [-2147483648,1],[3,2],[17,-7],[12,-3],[0.5,1],[2,Infinity]
        \\]) probe(x,y,op);
        \\out.join()
    , "word-div.js");
    try std.testing.expectEqualStrings("Infinity,NaN,-0,2147483648,1073741824,-2147483648,1.5,-2.4285714285714284,-4,0.5,0,NaN,NaN,0,-0,-0,-0,1,3,0,0.5,2", result.bytes());
    try std.testing.expect(e.stats.word_hits >= 1200 and e.stats.word_exits >= 12);
}

test "paired series handle both counter directions and degrees one through three" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer e.deinit();
    const v = try e.eval(
        \\function poly(a,b,c,n){
        \\    let x=c, i=a;
        \\    for(;i<=n;i+=b) x-=i*i+3*i-4;
        \\    return x+":"+i;
        \\}
        \\function line(first,stop,x){
        \\    let i=first;
        \\    for(;stop<i;i-=3)x+=i;
        \\    return x+":"+i;
        \\}
        \\function count(n,x,k){
        \\    let i=0;
        \\    for(;i<n;i++) x+=k;
        \\    return x+":"+i;
        \\}
        \\[poly(-211,3,41,274),line(247,-109,200),count(192,112,32767),
        \\ count(55,4503599627370496,-19),poly(4,1,0,10000)].join()
    , "pairs.js");
    try std.testing.expectEqualStrings("-3353359:275,8530:-110,6291376:192,4503599627369451:55,-333533309980:10001", v.bytes());
    try std.testing.expectEqual(5, e.stats.series_pairs);
    const ordinary = try e.eval(
        \\[count(31,34,5),count(32,-0,-0),count(100,0.5,3),
        \\ count(150,9007199254740992,1),count(65,11,0.25)].join()
    , "pairs-fallback.js");
    try std.testing.expectEqualStrings("189:31,0:32,300.5:100,9007199254740992:150,27.25:65", ordinary.bytes());
    try std.testing.expectEqual(5, e.stats.series_pairs);
}

test "arithmetic can consume missing elements without changing their tagged values" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 5 });
    defer e.deinit();
    const got = try e.eval(
        \\function sum(a,i,b,j){let x=a[i],y=b[j];let s=x+y;return [x===y,s,x===undefined,typeof y].join()}
        \\function scale(a,i,out) {const x=a[i];out[0]=x*3;return typeof x}
        \\let arr=[1.5,,2.5],out=[],answers=[];
        \\for(let i=0;i<100;i++){sum(arr,0,arr,2);scale(arr,0,out)}
        \\for(let i=0;i<80;i++){
        \\   sum(arr,1,arr,2);scale(arr,1,out);
        \\}
        \\answers.push(sum(arr,1,arr,1),sum(arr,1,arr,0),sum(arr,2,arr,3));
        \\answers.push(scale(arr,1,out),0 in out,Number.isNaN(out[0]));
        \\answers.join(";")
    , "numeric-holes.js");
    try std.testing.expectEqualStrings("true,NaN,true,undefined;false,NaN,true,number;false,NaN,false,undefined;undefined;true;true", got.bytes());
    try std.testing.expect(e.stats.undefined_arithmetic > 120);
    const other = try e.eval(
        \\let log=[];
        \\Object.defineProperty(arr,1,{configurable:true,get(){log.push(1);return "a"}});
        \\log.push(sum(arr,1,arr,2));
        \\Object.defineProperty(arr,1,{get(){log.push(2);return {valueOf(){log.push(3);return 9}}}});
        \\log.push(scale(arr,1,out),out[0]);log.join(";")
    , "numeric-getter.js");
    try std.testing.expectEqualStrings("1;false,a2.5,false,number;2;3;object;27", other.bytes());
}

test "terminal element returns admit bounded holes under indexed prototype guards" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 5 });
    defer e.deinit();
    const answer = try e.eval(
        \\function fetch(a,i){ return a[i] }
        \\let data=[17,,3.25], out=[];
        \\for(let i=0;i<50;i++) fetch(data,0);
        \\out.push(fetch(data,1),fetch(data,2),fetch(data,1));
        \\Array.prototype[1]=23;
        \\const after=fetch(data,1);
        \\delete Array.prototype[1];
        \\out.push(after,fetch(data,1));out.join()
    , "bounded-hole.js");
    try std.testing.expectEqualStrings(",3.25,,23,", answer.bytes());
    try std.testing.expectEqual(0, e.stats.element_return_exits);
    try std.testing.expect(e.stats.indexed_guard_hits > 0);
}

test "terminal element returns resume before a missing or converted key exactly once" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 6 });
    defer e.deinit();
    const got = try e.eval(
        \\function select(a,i){return a[i]}
        \\function read(a,i){return a[i]}
        \\let arr=[14,,42],log=[];
        \\for(let i=0;i<120;i++){select(arr,0);read(arr,2)}
        \\log.push(select(arr,0),select(arr,4),select(arr,2));
        \\for(let i=0;i<120;i++)select(arr,i%3);
        \\const k={toString(){log.push("key");return "1"}};
        \\Object.defineProperty(arr,1,{get(){log.push("get");return 55}});
        \\log.push(read(arr,k),select(arr,k));log.join()
    , "element-return.js");
    try std.testing.expectEqualStrings("14,,42,key,get,key,get,55,55", got.bytes());
    try std.testing.expectEqual(2, e.stats.element_return_exits);
}

test "fixed element reads guard captures, values, extents, and closure sharing" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 5 });
    defer e.deinit();
    const v = try e.eval(
        \\function first(a){return ()=>a[0]}
        \\function third(a){return ()=>a[2]}
        \\const x=[-0,1,2],y=[0,4,8],z=[1,2,3,4,5,6];
        \\const a=first(x),b=first(y),c=third(z);
        \\for(let i=0;i<80;i++){a.call(null);c.call(null)}
        \\let log=[1/a(),1/b(),1/a(),c()];
        \\z.length=3;
        \\log.push(c());
        \\x[0]=11;
        \\z[2]=13;
        \\log.push(a(),c());
        \\log.join()
    , "fixed.js");
    try std.testing.expectEqualStrings("-Infinity,Infinity,-Infinity,3,3,11,13", v.bytes());
    try std.testing.expect(e.stats.fixed_elements > 120);
    try std.testing.expect(e.stats.element_return_exits >= 2);
    try e.collect();
    const changed = try e.eval(
        \\let getter=0;
        \\Object.defineProperty(z,2,{get(){getter++;return 99}});
        \\delete x[0];Object.setPrototypeOf(x,{0:78});
        \\[c(),a(),getter].join()
    , "fixed-change.js");
    try std.testing.expectEqualStrings("99,78,1", changed.bytes());
}

test "fixed element reads recheck values changed by native stores and truncation" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 5 });
    defer e.deinit();
    const v = try e.eval(
        \\const p = [34,78,92];
        \\function getLast(){return p[2]}
        \\function put(a,i,v){a[i]=v}
        \\const other=[0,1,2];
        \\for(let i=0;i<100;i++){getLast();put(other,2,i)}
        \\let out=[getLast()];
        \\put(p,2,NaN);
        \\out.push(getLast());p.length=1;out.push(getLast());
        \\put(p,2,"value");out.push(getLast());out.join()
    , "stored.js");
    try std.testing.expectEqualStrings("92,NaN,,value", v.bytes());
    try std.testing.expect(e.stats.fixed_elements > 60);
    try std.testing.expect(e.stats.element_return_exits >= 1);
}

test "unchanged global writes guard the current slot, signed zero and observable setters" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 6, .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const answer = try e.eval(
        \\var z=0,o={},n=NaN;let x=3;
        \\function setZ(v){z=v}
        \\function setX(v){x=v}
        \\function setN(v){n=v}
        \\function setO(v){o=v}
        \\function optimized(f){return (%GetOptimizationStatus(f)&8)!==0}
        \\for(let i=0;i<120;i++){setZ(0);setX(3);setN(NaN);setO(o)}
        \\const log=[optimized(setZ),optimized(setX),optimized(setN),optimized(setO)];
        \\setZ(-0);setX(4);setN(2);
        \\const next={};setO(next);
        \\log.push(1/z,x,n,o===next,optimized(setZ),optimized(setX),optimized(setN),optimized(setO));
        \\for(let i=0;i<120;i++){setZ(i);setX(i);setN(i);setO({})}
        \\log.push(z,x,n,optimized(setZ),optimized(setX),optimized(setN),optimized(setO));log.join()
    , "unchanged.js");
    try std.testing.expectEqualStrings("true,true,true,true,-Infinity,4,2,true,false,false,false,false,119,119,119,true,true,true,true", answer.bytes());
    try std.testing.expect(e.stats.unchanged_writes > 400);
    const changed = try e.eval(
        \\globalThis.current=4;let calls=0,stores=0;
        \\function rhs(){calls++;return 4}
        \\function same(){return current=rhs()}
        \\for(let i=0;i<60;i++)same();
        \\Object.defineProperty(globalThis,"current",{configurable:true,set(x){stores+=x}});
        \\const v=same();
        \\Object.defineProperty(globalThis,"current",{value:5,writable:false});
        \\[v,same(),calls,stores,current].join()
    , "write-change.js");
    try std.testing.expectEqualStrings("4,4,62,4,5", changed.bytes());
}

test "grouped stores snapshot every input, forward local reads and preserve return identity" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 5 });
    defer e.deinit();
    const result = try e.eval(
        \\function rotate(r, forward) {
        \\    let saved=r.a;
        \\    if (forward) { r.a=r.b; r.b=r.c; r.c=saved; r.d=r.a; }
        \\    else { r.a=r.c; r.c=r.b; r.b=saved; r.d=r.b; }
        \\    return saved;
        \\}
        \\const row={a:"a",b:"b",c:"c",d:"d"};
        \\for(let i=0;i<200;i++){
        \\    if(rotate(row,true)!=="a" || row.d!=="b")throw Error("forward");
        \\    if(rotate(row,false)!=="b" || row.d!=="b")throw Error("back");
        \\}
        \\[row.a,row.b,row.c,row.d].join()
    , "rotate.js");
    try std.testing.expectEqualStrings("a,b,c,b", result.bytes());
    try std.testing.expect(e.stats.grouped_stores > 350);
    try e.collect();
    const after = try e.eval(
        \\const log=[];
        \\Object.defineProperty(row,"b",{get(){log.push("read");return "B"},set(v){log.push("write",v);throw "stop"}});
        \\try { rotate(row,true) }catch(e) {log.push(e,row.a,row.c,row.d)}
        \\log.join()
    , "rotate-replay.js");
    try std.testing.expectEqualStrings("read,write,c,stop,B,c,b", after.bytes());
}

test "grouped stores pass nested receivers and guard late targets before publishing any update" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 6 });
    defer e.deinit();
    const result = try e.eval(
        \\const child={n:0,change(x){this.n=x;return this}};
        \\const parent={child:child,prior:0,multi(x){this.prior=this.child.n;this.child.change(x);return this.child}};
        \\for(let i=1;i<=240;i++){
        \\    if(parent.multi(i)!==child || child.n!==i || parent.prior!==i-1)throw Error("nested")
        \\}
        \\parent.prior
    , "group-call.js");
    try std.testing.expect(result.is(Value.int(239)));
    try std.testing.expect(e.stats.grouped_stores > 200);
    try e.collect();
    const after = try e.eval(
        \\const log=[]; child.change=function(x){log.push(this===child,parent.prior,x);throw "changed"};
        \\try {parent.multi(321)} catch(err){log.push(err,child.n)}
        \\let prior=0;
        \\Object.defineProperty(parent,"prior",{set(v){log.push("setter",v);prior=v},get(){return prior}});
        \\try {parent.multi(99)} catch(err){log.push(err,child.n)}
        \\log.join()
    , "group-replay.js");
    try std.testing.expectEqualStrings("true,240,321,changed,240,setter,240,true,240,99,changed,240", after.bytes());
}

test "grouped stores respect same-key aliases and observe intervening accessors" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const result = try e.eval(
        \\function move(a,b,c){const old=b.x; a.x=c; a.y=b.x; return old;}
        \\const a={x:0,y:0}, b={x:90,y:0};
        \\for(let i=0;i<100;i++)move(a,b,i);
        \\const log=[move(a,a,41),a.x,a.y,move(a,b,23),a.x,a.y];
        \\const receiver=Object.create(a);
        \\log.push(move(a,receiver,21),a.x,a.y);
        \\Object.defineProperty(receiver,"x",{get(){log.push(a.x);return "g"}});
        \\log.push(move(a,receiver,4),a.x,a.y);log.join()
    , "group-shadow.js");
    try std.testing.expectEqualStrings("99,41,41,90,23,90,23,21,21,21,4,g,4,g", result.bytes());
}

test "cold handlers resume with the original exception, then stay optimized on another throw" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 32, .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const r = try e.eval(
        \\const token={}, events=[];
        \\function active(f){return %GetOptimizationStatus(f)&8}
        \\function mayThrow(x){events.push(x);if(x)throw token;return 14}
        \\function pick(x){try{return mayThrow(x)}catch(err){return err}}
        \\%PrepareFunctionForOptimization(pick);
        \\pick(0);pick(0);
        \\%OptimizeFunctionOnNextCall(pick);
        \\events.push(pick(0),active(pick));
        \\events.push(pick(1)===token,active(pick));
        \\%OptimizeFunctionOnNextCall(pick);
        \\events.push(pick(1)===token,active(pick));
        \\events.join()
    , "catch.js");
    try std.testing.expectEqualStrings("0,0,0,14,8,1,true,0,1,true,8", r.bytes());
    try std.testing.expectEqual(1, e.stats.handler_exits);
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "cold handlers propagate thrown undefined and preserve normal joins, nested throws and finally" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 6 });
    defer e.deinit();
    const r = try e.eval(
        \\const log=[];
        \\function run(obj){
        \\  try{try{return obj.x}catch(e){throw e}}
        \\  catch(e){return e}
        \\  finally{log.push("f")}
        \\}
        \\function skip(obj){let v; try{v=obj.x}catch{v="caught"}return v}
        \\const o={x:1};
        \\for(let i=0;i<80;i++){skip(o);run(o)}
        \\log.length=0;
        \\Object.defineProperty(o,"x",{get(){log.push("read");throw undefined}});
        \\log.push(run(o)===undefined,skip(o));
        \\log.push(run({x:42}),skip({x:43}));
        \\log.join()
    , "nested-exit.js");
    try std.testing.expectEqualStrings("read,f,read,true,caught,f,42,43", r.bytes());
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "direct array allocation widens at the embedded capacity and keeps numeric length errors" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 5, .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const result = try e.eval(
        \\function make(n) { return new Array(n) }
        \\function active(){return %GetOptimizationStatus(make)&8}
        \\let log=[];
        \\%PrepareFunctionForOptimization(make);
        \\make(2);make(3);
        \\%OptimizeFunctionOnNextCall(make);
        \\let a=make(4);
        \\log.push(active(),a.length,0 in a,3 in a,Object.keys(a).length);
        \\for(const n of [-1,1.25,Infinity,NaN,4294967296])try{make(n)}catch(err){log.push(err.name)}
        \\log.push(active(),make(-0).length,make(5).length,active());
        \\%OptimizeFunctionOnNextCall(make);
        \\log.push(make(4294967295).length,active(),make(1n)[0],make("04")[0]);
        \\log.join()
    , "array-widen.js");
    try std.testing.expectEqualStrings("8,4,false,false,0,RangeError,RangeError,RangeError,RangeError,RangeError,8,0,5,0,4294967295,8,1,04", result.bytes());
    try std.testing.expectEqual(1, e.stats.array_size_exits);
    try std.testing.expect(e.stats.array_allocations >= 5);
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "direct array allocation respects constructors, elements and inherited setters" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 5 });
    defer e.deinit();
    const result = try e.eval(
        \\function make(C,n) { return new C(n) }
        \\function pair(C,a,b){ return C(a,b) }
        \\function current(){return new Array()}
        \\const A=Array;
        \\for(let i=0;i<140;i++){make(A,3);pair(A,i,-i);current()}
        \\let a=make(A,3), value=0, seen;
        \\Object.defineProperty(A.prototype,"2",{get(){return 88},set(v){seen=this;value=v},configurable:true});
        \\a[2]=44; let read=a[2];
        \\let b=pair(A,a,a);
        \\delete A.prototype[2];
        \\function Other(n){this.len=n}
        \\let c=make(Other,9);
        \\Array=Other;
        \\let first=current();
        \\Array=A;
        \\[value,read,seen===a,2 in a,b[0]===a,b[1]===a,c.len,c instanceof Other,first instanceof Other,current().length].join()
    , "array-target.js");
    try std.testing.expectEqualStrings("44,88,true,false,true,true,9,true,true,0", result.bytes());
    try std.testing.expect(e.stats.array_allocations >= 360);
    try e.collect();
    const after = try e.eval("a[1]=12; [a.length,a[1],b[1]===a,make(A,0).length].join()", "array-live.js");
    try std.testing.expectEqualStrings("3,12,true,0", after.bytes());
}

fn evalPooled(engine: *Engine, source: []const u8, name: []const u8) !Value {
    const pad: [1024]u8 = @splat(' ');
    const input = try std.mem.concat(std.testing.allocator, u8, &.{ &pad, source });
    defer std.testing.allocator.free(input);
    return engine.eval(input, name);
}

test "interned comparisons guard the whole pool and widen on the first foreign literal" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 5, .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const warm = try evalPooled(&e,
        \\function equal(a,b){return a==b}
        \\function test(a,b){if(a!=b)return 9;return 7}
        \\function other(){return "\u0061lpha"}
        \\const saved="alpha";
        \\for(let i=0;i<200;i++){
        \\  if(!equal(saved,other()) || equal("alpha","beta"))throw Error("same");
        \\  if(test(saved,other())!==7 || test("alpha","beta")!==9)throw Error("branch");
        \\}
        \\%GetOptimizationStatus(equal)&8
    , "pool-one.js");
    try std.testing.expect(warm.is(Value.int(8)));
    try std.testing.expect(e.stats.interned_comparisons > 600);
    try e.collect();
    const after = try evalPooled(&e,
        \\let log=[equal(saved,"alpha"), %GetOptimizationStatus(equal)&8,
        \\    test("alpha",saved), %GetOptimizationStatus(test)&8];
        \\let part="al";
        \\for(let i=0;i<80;i++)if(!equal(saved,part+"pha"))throw Error("dynamic");
        \\log.push(equal(saved,"al"+"pha"),test(saved,"bad"),equal(saved,{valueOf(){log.push("convert");return saved}}));
        \\log.join()
    , "pool-two.js");
    try std.testing.expectEqualStrings("true,0,7,0,convert,true,9,true", after.bytes());
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "interned comparisons preserve content after folding and during reentrant coercion" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 5 });
    defer e.deinit();
    const v = try evalPooled(&e,
        \\function eq(a,b){return a==b}
        \\function diff(a,b){return a!=b}
        \\for(let i=0;i<100;i++){eq("x","y");diff("x","x")}
        \\let log=[eq("a"+"b","ab"),diff("a"+"b","ab")];
        \\const x={[Symbol.toPrimitive](h){log.push(h);return "ab"}};
        \\log.push(diff("ab",x),eq(x,"ab"));
        \\log.join()
    , "pool-fold.js");
    try std.testing.expectEqualStrings("true,false,default,default,false,true", v.bytes());
    try std.testing.expect(e.stats.interned_comparisons > 100);
}

test "deferred literal tables can share a program but not string identity" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 5 });
    defer e.deinit();
    const v = try evalPooled(&e,
        \\function equal(a,b){return a==b}
        \\function diff(a,b){return a!=b}
        \\function first(){/* A deferred function has a fresh literal table. */return "s\u0061me"}
        \\function second(){/* This table also belongs to the same program. */return "same"}
        \\const top="same";
        \\let errors=0;
        \\for(let i=0;i<200;i++) {
        \\    if(!equal(top,first()) || diff(first(),second()) || equal(top,"diff")) errors++;
        \\}
        \\errors
    , "deferred-pools.js");
    try std.testing.expect(e.stats.functions_materialized >= 2);
    try std.testing.expect(v.is(Value.int(0)));
}

test "captured null permits every left operand and guards rebindings of the cell" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 5, .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const warm = try e.eval(
        \\function unit(token) {
        \\  return {
        \\    same(x){return x==token},
        \\    branch(x){if(x!=token)return 7;return 9},
        \\    set(t){token=t}
        \\  };
        \\}
        \\const a=unit(null), b=unit(3), log=[];
        \\const obj={valueOf(){log.push("bad");throw 42}};
        \\for(let i=0;i<120;i++){
        \\  const value=i&1?null:obj;
        \\  if(a.same(value)!==!!(i&1)||a.branch(value)!==(i&1?9:7))throw Error("compare");
        \\}
        \\for(const v of [undefined,null,obj,0,3n,false,Symbol(),"x"])log.push(a.same(v),a.branch(v));
        \\log.push(%GetOptimizationStatus(a.same)&8);
        \\log.join()
    , "null.js");
    try std.testing.expectEqualStrings("true,9,true,9,false,7,false,7,false,7,false,7,false,7,false,7,8", warm.bytes());
    try std.testing.expect(e.stats.captured_nulls > 180);
    try e.collect();
    const after = try e.eval(
        \\log.length=0;
        \\log.push(b.same(3),b.same(2),a.same(null));
        \\a.set({valueOf(){log.push("convert");return 3}});
        \\log.push(a.branch(3),a.branch(4));
        \\a.set(null);log.push(a.same(undefined),a.branch(0));
        \\log.join()
    , "null-after.js");
    try std.testing.expectEqualStrings("true,false,true,convert,convert,9,7,true,7", after.bytes());
}

test "the numeric sort shortcut requires a proven difference and immutable comparisons" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{});
    defer e.deinit();
    const result = try e.eval(
        \\function num(a,b){return a-b}
        \\function key(a,b){return b.k-a.k}
        \\const xs=[3,-0,2,0,-1,Infinity];
        \\const first=xs.toSorted(num);
        \\const second=new Float64Array(xs).sort(num);
        \\const rows=[{k:3,i:0},{i:1,k:4},{k:4,i:2},{i:3,k:1}];
        \\rows.sort(key);
        \\[rows.map(x=>x.i).join(),first.join(),second.join(),xs.join(),1/first[1],1/second[2]].join("|")
    , "numeric-sort.js");
    try std.testing.expectEqualStrings("1,2,0,3|-1,0,0,2,3,Infinity|-1,0,0,2,3,Infinity|3,0,2,0,-1,Infinity|-Infinity|Infinity", result.bytes());
    try std.testing.expectEqual(3, e.stats.numeric_sorts);
    try e.collect();
    const ordinary = try e.eval(
        \\let calls=0,errors=[];
        \\const item={valueOf(){calls++;return 2}};
        \\[3,1,item,4].sort(num);
        \\[3,NaN,-4,2,1].sort(num);
        \\[1,2,3,4].sort(new Proxy(num,{apply(f,t,a){calls++;return f(...a)}}));
        \\const bad=[{k:1},{k:2},{k:3},{k:4}];
        \\Object.defineProperty(bad[1],"other",{get(){throw "getter"}});
        \\try{bad.sort((x,y)=>(x.other,x.k-y.k))}catch(e){errors.push(e)}
        \\try{bad.sort((x,y)=>{let z=q;let q;return x.k-y.k})}catch(e){errors.push(e.name)}
        \\try{[1n,4n,2n,3n].sort(num)}catch(e){errors.push(e.name)}
        \\[{k:3},{i:0,k:1},{i:1,j:2,k:2},{k:4}].sort(key);
        \\errors.push(calls>0);
        \\errors.join()
    , "observable-sort.js");
    try std.testing.expectEqualStrings("getter,ReferenceError,TypeError,true", ordinary.bytes());
    try std.testing.expectEqual(3, e.stats.numeric_sorts);
}

test "numeric sorting preserves explicit tier, profiling and budget settings" {
    for ([_]Options{ .{ .jit = .off }, .{ .threshold = 3 }, .{ .baseline_first = true }, .{ .profile = true }, .{ .fuel = 100000 }, .{ .gc_interval = 5 } }) |options| {
        var e = try Engine.init(std.testing.allocator, options);
        defer e.deinit();
        try std.testing.expectEqualStrings("1,2,3,4", (try e.eval("[4,2,1,3].sort((x,y)=>x-y).join()", "configured-sort.js")).bytes());
        try std.testing.expectEqual(0, e.stats.numeric_sorts);
    }
}

test "packed sort copies before comparison and rechecks stores after callbacks" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 5 });
    defer e.deinit();
    const v = try e.eval(
        \\function sorted(a,c){return a.sort(c)}
        \\function cmp(x,y){"use strict";if(this!==undefined||arguments.length!==2)throw "call";return x-y}
        \\for(let i=0;i<120;i++){let a=[4,3,2,1];if(sorted(a,cmp)!==a||a[0]!==1)throw "sort"}
        \\let a=[3,2,1], changes=0, events=[];
        \\sorted(a,function(x,y){
        \\  if(!changes++)Object.defineProperty(a,"1",{get(){return 9},set(v){events.push("store",v)}});
        \\  return x-y
        \\});
        \\events.push(a.join());
        \\a=[3,2,1];
        \\sorted(a,function(x,y){a.length=0;return x-y});
        \\events.push(a.join());
        \\a=[3,2,1];
        \\try{sorted(a,()=>{a[1]=7;throw 42})}catch(e){events.push(e,a.join())}
        \\a=[4,1,3,2];
        \\try{sorted(a,(x,y)=>{Object.freeze(a);return x-y})}catch(e){events.push(e.name,a.join())}
        \\events.join("|")
    , "packed-sort.js");
    try std.testing.expectEqualStrings("store|2|1,9,3|1,2,3|42|3,7,1|TypeError|4,1,3,2", v.bytes());
    try std.testing.expect(e.stats.packed_sorts > 80);
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "packed sort widens before holes and undefined without replaying user code" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 5 });
    defer e.deinit();
    _ = try e.eval(
        \\function order(a,c){return a.sort(c)}
        \\function cmp(a,b){if(a===undefined||b===undefined)throw 42;return a-b}
        \\for(let i=0;i<120;i++)order([4,3,2,1],cmp);
    , "warm-sort.js");
    const before = e.stats.packed_sorts;
    try std.testing.expect(before > 80);
    const v = try e.eval(
        \\let log=[];
        \\for(let i=0;i<120;i++){
        \\  const a=order([4,undefined,1,2],cmp);
        \\  if(i===119)log.push(a.join(),3 in a);
        \\}
        \\let h=order([4,,1,2],cmp);log.push(h.join(),3 in h);
        \\log.push(order({sort(c){return c(4,1)}},cmp));
        \\log.join("|")
    , "widen-sort.js");
    try std.testing.expectEqualStrings("1,2,4,|true|1,2,4,|false|3", v.bytes());
    try std.testing.expectEqual(before, e.stats.packed_sorts);
}

test "direct construction tracks global targets while preserving prototype and return semantics" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 5, .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const before = try e.eval(
        \\function C(x){this.x=x;this.ctor=new.target;if(x===-2)throw 11;if(x<0)return {x:42};return 1}
        \\function build(x){return new C(x)}
        \\for(let i=0;i<120;i++)if(build(i).ctor!==C)throw 8;
        \\const result=[build(-1).x];
        \\try{build(-2)}catch(e){result.push(e)}
        \\C.prototype={label:7};
        \\result.push(build(2).label, %GetOptimizationStatus(build)&8);
        \\result.join()
    , "construct.js");
    try std.testing.expectEqualStrings("42,11,7,8", before.bytes());
    try std.testing.expect(e.stats.direct_constructions > 80);
    try e.collect();
    const after = try e.eval(
        \\let saved=C;
        \\C=C;
        \\const log=[%GetOptimizationStatus(build)&8];
        \\globalThis.other=saved;
        \\log.push(%GetOptimizationStatus(build)&8);
        \\C=function D(x){this.x=x*4};
        \\log.push(%GetOptimizationStatus(build)&8,build(3).x);
        \\C=saved;log.push(build(1).label);
        \\log.join()
    , "replace.js");
    try std.testing.expectEqualStrings("8,8,0,12,7", after.bytes());
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "direct construction checks lexical writes and concurrent users of one binding" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4, .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const v = try e.eval(
        \\function one(k){return function C(x){this.x=x+k;this.ctor=new.target}}
        \\const c=one(1), d=one(2);
        \\let T=c;
        \\function change(t){T=t}
        \\function left(x){return new T(x)}
        \\function right(x){return new T(x)}
        \\for(let i=0;i<150;i++)change(i&1?c:d);
        \\for(let i=0;i<150;i++){left(i);right(i)}
        \\let out=[%GetOptimizationStatus(left)&8,%GetOptimizationStatus(right)&8];
        \\change(d);
        \\out.push(%GetOptimizationStatus(left)&8,%GetOptimizationStatus(right)&8);
        \\out.push(left(3).x,right(5).ctor===d);
        \\out.join()
    , "two-builders.js");
    try std.testing.expectEqualStrings("8,8,0,0,5,true", v.bytes());
}

test "packed iteration continues at the next element after callback side effects" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4, .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const v = try e.eval(
        \\let change=false, events=[];
        \\function visit(a){
        \\  let sum=0;
        \\  a.forEach((v,i,list)=>{
        \\    if(a!==list)throw "receiver";
        \\    sum+=v;
        \\    if(change){
        \\      events.push(v);
        \\      if(i===1){
        \\        a.push(5,6,7,8,9);
        \\        delete a[2];
        \\        Object.setPrototypeOf(a,{__proto__:Array.prototype,get 2(){events.push("get");return 30}});
        \\        a[3]=40;
        \\      }
        \\    }
        \\  });
        \\  return sum;
        \\}
        \\for(let i=0;i<100;i++)if(visit([1,2,3,4])!==10)throw "sum";
        \\change=true;
        \\const a=[1,2,3,4];
        \\events.push(visit(a),a.length,%GetOptimizationStatus(visit)&8);
        \\events.join()
    , "visit.js");
    try std.testing.expectEqualStrings("1,2,get,30,40,73,9,0", v.bytes());
    try std.testing.expect(e.stats.packed_iterations > 60);
    try std.testing.expectEqual(1, e.stats.iteration_resumes);
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "nested native callback frames survive exception capture and unlink before lazy formatting" {
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4, .dialect = .{ .d8 = true } });
    defer e.deinit();
    const result = try e.eval(
        \\Error.prepareStackTrace=(_,frames)=>frames.map(f=>f.getFunctionName()).slice(0,6).join("/");
        \\let log=[];
        \\function inner(x){if (x) throw Error("boom")}
        \\function outer(x){[x].map(inner)}
        \\function run(x){[x].forEach(outer)}
        \\for(let i=0;i<100;i++)run(0);
        \\try {run(1)} catch(e) {log.push(e.stack)}
        \\function after(){return Error("again").stack.includes("forEach")}
        \\log.push(after());
        \\log.join()
    , "nested-callback-stack.js");
    try std.testing.expectEqualStrings("inner/map/outer/forEach/run/,false", result.bytes());
    try std.testing.expectEqual(0, e.gc_block);
}

test "packed iteration unwinds through a throwing resumed callback and retains the native stack" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4, .dialect = .{ .d8 = true } });
    defer e.deinit();
    const v = try e.eval(
        \\function run(a,cb){return a.forEach(cb)}
        \\for(let i=0;i<100;i++)run([1,2,3,4],()=>{});
        \\let log=[];
        \\try{
        \\  run([1,2,3,4],function cb(x,i,a){
        \\    log.push(x);
        \\    if(i===0)a.tag=1;
        \\    if(i===2)throw Error("stop");
        \\  })
        \\}catch(e){log.push(e.message,e.stack.includes("forEach"))}
        \\log.join()
    , "visit-throw.js");
    try std.testing.expectEqualStrings("1,2,3,stop,true", v.bytes());
    try std.testing.expectEqual(1, e.stats.iteration_resumes);
    try std.testing.expectEqual(0, e.gc_block);
}

test "Wasm integer import lowering proves exact binary64 intermediates before truncation" {
    if (!jit_supported) return error.SkipZigTest;
    var engine = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer engine.deinit();
    const source = try engine.registerWasmModule(@embedFile("wasm/testdata/imports.wasm"), "imports.wasm");
    try engine.builtin(engine.globalObject(), "m", source);
    const v = try engine.eval(
        \\let op=(x,y)=>((x>>>0)*2097151+y)|0;
        \\const run=new WebAssembly.Instance(m,{env:{op}}).exports;
        \\let cases=[0,-1,1,-2147483648,2147483647,-65537,65537],ok=0;
        \\for(let a of cases)for(let b of cases){
        \\  if(run.pair(a,b)!==op(a,b))throw Error("pair");
        \\  ok++;
        \\}
        \\if(run.constant()!==op(-2147483648,2147483647))throw Error("constant");
        \\let x=-1;for(let i=12;i>0;--i)x=op(x,i);
        \\if(run.fold(-1,12)!==x)throw Error("fold");
        \\ok
    , "wasm-integer-import.js");
    try std.testing.expectEqual(49, v.asNum());
    try std.testing.expectEqual(3, engine.stats.wasm_integer_imports);
    try std.testing.expectEqual(0, engine.stats.wasm_interpreter_steps);
}

test "Wasm integer import lowering leaves inexact and fractional arithmetic in binary64" {
    if (!jit_supported) return error.SkipZigTest;
    var engine = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer engine.deinit();
    const source = try engine.registerWasmModule(@embedFile("wasm/testdata/imports.wasm"), "imports.wasm");
    try engine.builtin(engine.globalObject(), "m", source);
    const v = try engine.eval(
        \\let op=(x,y)=>((x>>>0)*2097152+y+0.125)|0;
        \\const run=new WebAssembly.Instance(m,{env:{op}}).exports;
        \\let out=run.pair(-1,2147483647);
        \\[out,op(-1,2147483647)].join()
    , "wasm-rounded.js");
    try std.testing.expectEqualStrings("2145386496,2145386496", v.bytes());
    try std.testing.expectEqual(0, engine.stats.wasm_integer_imports);
    try std.testing.expectEqual(1, engine.stats.wasm_import_entries);
}

test "Wasm bounded import loops guard the transition from exact to rounded arithmetic" {
    if (!jit_supported) return error.SkipZigTest;
    var engine = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer engine.deinit();
    const source = try engine.registerWasmModule(@embedFile("wasm/testdata/imports.wasm"), "imports.wasm");
    try engine.builtin(engine.globalObject(), "m", source);
    const v = try engine.eval(
        \\const op=(x,y)=>(9007197090488318+x+y*y)|0;
        \\const f=new WebAssembly.Instance(m,{env:{op}}).exports.fold;
        \\let out=[];
        \\for(let n of [1,4095,4096,8192,4097,4095,1]){
        \\  let x=2147483647;
        \\  for(let j=n;j>0;--j)x=op(x,j);
        \\  const result=f(2147483647,n);
        \\  if(result!==x)throw Error("rounded");
        \\  out.push(result);
        \\}
        \\out.join()
    , "bounded-import.js");
    // The first operation at 4096 rounds an odd integer above 2^53.
    // Computing the long loop with i32 instructions would give -673892353.
    try std.testing.expectEqualStrings("-16769026,1473583105,-673892354,816476164,1473607678,1473583105,-16769026", v.bytes());
    try std.testing.expectEqual(1, engine.stats.wasm_bounded_loops);
    try std.testing.expectEqual(1, engine.stats.wasm_integer_imports);
    try std.testing.expectEqual(7, engine.stats.wasm_import_entries);
    try std.testing.expectEqual(0, engine.stats.wasm_interpreter_steps);
}

test "literal returns preserve evaluation order, identity and holes" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const v = try e.eval(
        \\let effects=0;
        \\function tick(x){effects++;return x}
        \\function select(x,y){return {a:tick(x),b:tick(y),c:tick(x)}.b}
        \\function array(x,y){return [x,y][1]}
        \\function arrayLength(x){return [,,x].length}
        \\function pick(){return [1,,3][2]}
        \\function hole(x){return [x,,x][1]}
        \\let t={};
        \\for(let i=0;i<120;i++){
        \\  if(select(i,t)!==t||array(i,t)!==t||arrayLength(t)!==3||pick()!==3||hole(i)!==undefined)throw Error("result")
        \\}
        \\Array.prototype[1]=41;
        \\let h=hole(t);
        \\delete Array.prototype[1];
        \\[effects,h,Object.is(select(t,-0),-0),effects,Number.isNaN(array(t,NaN))].join()
    , "project.js");
    try std.testing.expectEqualStrings("360,41,true,363,true", v.bytes());
    try std.testing.expect(e.stats.literal_returns >= 400);
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "RegExp test watches the exec protocol and discards it after a prototype edit" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4, .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const v = try e.eval(
        \\const r = /a/g;
        \\function check(s){return r.test(s)}
        \\for(let i=0;i<120;i++)if(check("ab")!==!(i&1))throw Error("lastIndex");
        \\[%GetOptimizationStatus(check)&8,r.lastIndex].join()
    , "regexp-watch.js");
    try std.testing.expectEqualStrings("8,0", v.bytes());
    try std.testing.expect(e.stats.regexp_prototype_hits > 70);
    try e.collect();
    const w = try e.eval(
        \\const nativeExec=RegExp.prototype.exec;
        \\let count=0;
        \\RegExp.prototype.exec=function(s){count++;return null};
        \\const log=[%GetOptimizationStatus(check)&8,check("a"),count];
        \\RegExp.prototype.exec=nativeExec;
        \\log.push(check("a"),r.lastIndex,count);
        \\log.join()
    , "regexp-edit.js");
    try std.testing.expectEqualStrings("0,false,1,true,1,1", w.bytes());
}

test "RegExp test keeps conversions and lastIndex writes observable after warmup" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const v = try e.eval(
        \\function run(r,s){return r.test(s)}
        \\const r=/./gu, log=[];
        \\for(let i=0;i<120;i++)run(r,"ab");
        \\r.lastIndex=0;
        \\log.push(run(r,"😀"),r.lastIndex,run(r,"😀"),r.lastIndex);
        \\r.lastIndex={valueOf(){r.foo=1;log.push("number");return 1}};
        \\log.push(run(r,"ab"),r.lastIndex);
        \\Object.defineProperty(r,"exec",{get(){log.push("get");return ()=>null}});
        \\log.push(run(r,"ab"),r.lastIndex);
        \\try{run(Object.freeze(/a/g),"a")}catch(e){log.push(e.name)}
        \\log.join()
    , "regexp-write.js");
    try std.testing.expectEqualStrings("true,2,false,0,number,true,2,get,false,2,TypeError", v.bytes());
    try std.testing.expect(e.stats.regexp_prototype_hits > 60);
}

test "optimized Promise resolve and immediate await preserve context, order and rejection tracking" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 3, .track_rejections = true });
    defer e.deinit();
    _ = try e.eval(
        \\const output=[];
        \\async function unwrap(x){return await Promise.resolve(x)}
        \\async function record(x){output.push(await x)}
        \\function listen(p, f){return p.then(f)}
        \\const noop=()=>{};
        \\for(let i=0;i<150;i++)listen(unwrap({i}),noop);
        \\record(1);
        \\listen(Promise.resolve(2),x=>output.push(x));
        \\record(Promise.resolve(3));
        \\unwrap(Promise.reject(4)).catch(x=>output.push(x));
        \\unwrap({then(r){r(5);r(6)}}).then(x=>output.push(x));
    , "jobs.js");
    try e.collect();
    try std.testing.expect(e.takeUnhandledRejection() == null);
    try std.testing.expectEqualStrings("1,2,3,4,5", (try e.eval("output.join()", "order.js")).bytes());
    try std.testing.expect(e.stats.promise_resolves > 100);
    try std.testing.expect(e.stats.promise_thens > 100);
    try std.testing.expect(e.stats.immediate_awaits > 100);
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "optimized Promise sites invalidate on species or then and check own descriptors" {
    if (!jit_supported) return error.SkipZigTest;
    for ([_]bool{ false, true }) |change_species| {
        var e = try Engine.init(std.testing.allocator, .{ .threshold = 3, .track_rejections = true, .dialect = .{ .native_syntax = true } });
        defer e.deinit();
        const status = try e.eval(
            \\const log=[];
            \\async function run(x){return await Promise.resolve(x)}
            \\for(let i=0;i<80;i++)run(i);
            \\%GetOptimizationStatus(run)&8
        , "warm.js");
        try std.testing.expectEqual(8, status.asNum());
        try std.testing.expect(e.stats.immediate_awaits > 40);
        const changed = try e.eval(if (change_species)
            \\Object.defineProperty(Promise, Symbol.species, {value:Promise});
            \\%GetOptimizationStatus(run)&8
        else
            \\Object.defineProperty(Object.prototype, "then", {get(){return undefined}});
            \\%GetOptimizationStatus(run)&8
        , "replace.js");
        try std.testing.expectEqual(0, changed.asNum());
        _ = try e.eval(
            \\const v=Promise.resolve(1);
            \\Object.defineProperty(v,"constructor",{get(){log.push("ctor");return Promise}});
            \\run(v).then(x=>log.push(x));
            \\run({get then(){log.push("then");throw "bad"}}).catch(x=>log.push(x));
        , "descriptors.js");
        try std.testing.expectEqualStrings("ctor,ctor,then,1,bad", (try e.eval("log.join()", "result.js")).bytes());
        try std.testing.expect(e.takeUnhandledRejection() == null);
    }
}

test "typed array getters use live fixed view metadata and exit on the first detached read" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 3, .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const got = try e.eval(
        \\function size(v){return v.length}
        \\function describe(v,b){return [v.byteLength,v.byteOffset,v.buffer===b].join()}
        \\const buf=new ArrayBuffer(128), values=new Uint16Array(buf,8,15);
        \\const alias=new BigInt64Array(buf,16,5);
        \\for(let i=0;i<90;i++){size(values);describe(values,buf)}
        \\[size(alias),describe(alias,buf),size(values),describe(values,buf)].join("/")
    , "views.js");
    try std.testing.expectEqualStrings("5/40,16,true/15/30,8,true", got.bytes());
    try std.testing.expect(e.stats.view_accessors > 200);
    try e.collect();
    const after = try e.eval(
        \\const trace=[%GetOptimizationStatus(size)&8];
        \\buf.transfer();
        \\trace.push(%GetOptimizationStatus(size)&8,size(values),%GetOptimizationStatus(size)&8,describe(alias,buf));
        \\trace.join("/")
    , "detach.js");
    try std.testing.expectEqualStrings("8/8/0/0/0,0,true", after.bytes());
}

test "typed array getters check shadows and observable getter replacement before a read" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 3 });
    defer e.deinit();
    const v = try e.eval(
        \\function length(x){return x.length}
        \\function bytes(x){return x.byteLength}
        \\function offset(x){try{return x.byteOffset}catch(e){return e}}
        \\const x=new Uint8Array(30),base=Object.getPrototypeOf(Uint8Array.prototype);
        \\for(let i=0;i<100;i++){length(x);bytes(x);offset(x)}
        \\let calls=0;
        \\Object.defineProperty(x,"length",{get(){calls++;return "L"},configurable:true});
        \\let l=length(x);delete x.length;
        \\Object.defineProperty(Uint8Array.prototype,"byteLength",{get(){calls++;return "B"},configurable:true});
        \\let b=bytes(x);delete Uint8Array.prototype.byteLength;
        \\Object.defineProperty(base,"byteOffset",{get(){calls++;throw "O"}});
        \\[l,b,offset(x),calls,length(x),bytes(x)].join()
    , "shadow.js");
    try std.testing.expectEqualStrings("L,B,O,3,30,30", v.bytes());
    try std.testing.expect(e.stats.view_accessors > 150);
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "lexical number guards cover suspended generators and multiple optimized readers" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 3, .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    _ = try e.eval(
        \\let amount=10;
        \\const other=7;
        \\function* seq(){yield amount+1;yield amount+2}
        \\function sum(x){return x+amount+amount}
        \\function separate(x){return x+other}
        \\sum(1);separate(1);
        \\%OptimizeFunctionOnNextCall(sum);sum(1);
        \\%OptimizeFunctionOnNextCall(separate);separate(1);
        \\for(let i=0;i<120;i++){[...seq()];sum(1);separate(i)}
        \\const live=seq(), log=[live.next().value];
        \\function hot(f){return %GetOptimizationStatus(f)&8}
        \\log.push(hot(seq),hot(sum),hot(separate))
    , "generators.js");
    try std.testing.expect(e.stats.lexical_numbers > 200);
    try e.collect();
    const v = try e.eval(
        \\amount=10;log.push(hot(seq),hot(sum));
        \\amount="hi";log.push(hot(seq),hot(sum),hot(separate));
        \\log.push(live.next().value,sum(2),separate(8));
        \\log.join()
    , "change.js");
    try std.testing.expectEqualStrings("11,8,8,8,8,8,0,0,8,hi2,2hihi,15", v.bytes());
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "lexical number guards flush existing writers and protect reads across active calls" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 3, .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const v = try e.eval(
        \\let value=0;
        \\const output=[];
        \\function set(x){value=x}
        \\function observe(fn,x){const before=value;fn(x);return [Object.is(before,-0),Object.is(value,-0),value].join("/")}
        \\function read(){return value+1}
        \\for(let i=0;i<60;i++)set(0);
        \\function noop(x){}
        \\read();%OptimizeFunctionOnNextCall(read);read();
        \\for(let i=0;i<60;i++){read();observe(noop,i)}
        \\output.push(%GetOptimizationStatus(read)&8,observe(set,-0),%GetOptimizationStatus(read)&8);
        \\for(let i=0;i<60;i++)read();
        \\set("late");output.push(read());
        \\output.join()
    , "change.js");
    try std.testing.expectEqualStrings("8,false/true/0,0,late1", v.bytes());
    try std.testing.expect(e.stats.lexical_numbers > 60);
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "dictionary writes keep inherited methods live across map constructor callbacks" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4, .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const v = try e.eval(
        \\function make(C){
        \\  const old=C.prototype.set, k={};
        \\  let count=0;
        \\  const pair={get 0(){C.prototype.set=()=>count++;return k},1:7};
        \\  const a=new C([pair]);
        \\  const b=new C([pair]);
        \\  C.prototype.set=old;
        \\  return [a.has(k),b.has(k),count,a.get(k)].join();
        \\}
        \\for(let i=0;i<80;i++)make(Map);
        \\let log=[make(Map),%GetOptimizationStatus(make)&8];
        \\for(let i=0;i<80;i++)make(WeakMap);
        \\log.push(make(WeakMap),%GetOptimizationStatus(make)&8);
        \\log.join("/")
    , "dictionary-map.js");
    try std.testing.expectEqualStrings("true,false,1,7/8/true,false,1,7/8", v.bytes());
    try std.testing.expect(e.stats.dictionary_writes > 200);
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "dictionary writes refresh the key hint and preserve barriers, attributes and setters" {
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 3 });
    defer e.deinit();
    _ = try e.eval(
        \\"use strict";
        \\function put(o,k,value){o[k]=value}
        \\const p=Object.defineProperty({},"a",{writable:true,configurable:true,value:1});
        \\p.b=2;
        \\for(let i=0;i<150;i++)put(p,i%2?"a":"b",i);
    , "dict.js");
    try e.collect();
    _ = try e.eval(
        \\const log=[p.a,p.b,Object.keys(p).join()];
        \\delete p.a; p.c=42;
        \\put(p,"b",{value:7});
        \\Object.defineProperty(p,"c",{set(x){log.push(x)}});
        \\put(p,"c",13);
        \\Object.freeze(p);
        \\try{put(p,"b",9)}catch(e){log.push(e.name)}
    , "later.js");
    try e.collect();
    try std.testing.expectEqualStrings("149,148,b,13,TypeError,7", (try e.eval("log.push(p.b.value);log.join()", "alive.js")).bytes());
    try std.testing.expect(e.stats.dictionary_writes > 100);
}

test "indexed insertions preserve holes, length and references across collections" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    _ = try e.eval(
        \\function put(a,i,v){a[i]=v}
        \\const a=[], trace=[];
        \\for(let i=0;i<300;i++)put(a,i*3,{id:i});
        \\trace.push(a.length,Object.keys(a).length,1 in a,2 in a,3 in a);
        \\a.length=980;
        \\Object.defineProperty(a,"length",{writable:false});
    , "insert.js");
    try e.collect();
    _ = try e.eval(
        \\put(a,979,{id:321});put(a,"980",4);
        \\trace.push(a.length,978 in a,980 in a);
    , "old.js");
    try e.collect();
    const value = try e.eval("trace.push(a[897].id,a[979].id); trace.join()", "trace.js");
    try std.testing.expectEqualStrings("898,300,false,false,true,980,false,false,299,321", value.bytes());
    try std.testing.expect(e.stats.indexed_insertions > 200);
}

test "dense stores fill holes and append only when there is writable spare storage" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const result = try e.eval(
        \\"use strict";
        \\function store(a,i,v) { a[i] = v; }
        \\function fill(a,n) { for (let i=0;i<n;++i) store(a,i,i+1); }
        \\let fixed;
        \\for (let i=0;i<10;i++) { fixed = new Array(211); fill(fixed,211); }
        \\const growing = [];
        \\fill(growing,211);
        \\delete fixed[37];
        \\fill(fixed,150);
        \\[growing.length,growing[210],fixed.length,fixed[37],fixed[210]].join()
    , "dense-fill.js");
    try std.testing.expectEqualStrings("211,211,211,38,211", result.bytes());
    try std.testing.expect(e.stats.indexed_insertions > 1800);
    try std.testing.expect(e.stats.element_hits > 1800);
    try e.collect();
    _ = try e.eval(
        \\delete fixed[3];
        \\store(fixed,3,{x:44});
        \\store(growing,211,{x:55});
    , "old-fill.js");
    try e.requestCollection(true);
    const checked = try e.eval(
        \\let received=0;
        \\Object.defineProperty(Array.prototype,212,{
        \\  set(v) { if (this === growing) received+=v; }, configurable:true
        \\});
        \\try { store(growing,212,7); } finally { delete Array.prototype[212]; }
        \\[received,growing.length,212 in growing,fixed[3].x,growing[211].x].join()
    , "prototype-change.js");
    try std.testing.expectEqualStrings("7,212,false,44,55", checked.bytes());
}

test "strided numeric stores preserve existing elements and publish only the successful prefix" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const result = try e.eval(
        \\function write(a,offset,b) { for(let i=0;i<8;i++)a[i*3+offset]=b[i]+1; }
        \\const b=[1,2,3,4,5,6,7,8];
        \\for(let i=0;i<100;i++)write([],i%2,b);
        \\const a=["a","b","c"];
        \\write(a,1,b);
        \\[a.length,a[0],a[1],a[2],a[22],3 in a,Object.keys(a).length].join()
    , "strided.js");
    try std.testing.expectEqualStrings("23,a,2,c,9,false,10", result.bytes());
    try std.testing.expect(e.stats.array_builds > 0);
    const before = e.stats.array_appends;
    const stopped = try e.eval(
        \\const out=[], log=[];
        \\b[4]={valueOf(){log.push(out.length,out[10],11 in out);throw 7}};
        \\try{write(out,1,b)}catch(e){log.push(e)}
        \\log.push(out.length,Object.keys(out).join("/"));
        \\log.join()
    , "strided-stop.js");
    try std.testing.expectEqualStrings("11,5,false,7,11,1/4/7/10", stopped.bytes());
    try std.testing.expectEqual(before + 4, e.stats.array_appends);
}

test "fused indexed insertions resume after conversion at a throwing setter or frozen array" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4, .inline_counters = false });
    defer e.deinit();
    const value = try e.eval(
        \\function store(a,k,x){"use strict";a[k]=x;return x}
        \\const a=[],log=[];
        \\for(let n=0;n<240;n++)store(a,3*n+1,n);
        \\const p=Object.create(Array.prototype);
        \\Object.defineProperty(p,0,{set(v){log.push("setter",this===a,v);throw 31}});
        \\const k={[Symbol.toPrimitive](hint){
        \\    log.push(hint);
        \\    Object.setPrototypeOf(a,p);
        \\    return -0;
        \\}};
        \\try{store(a,k,8)}catch(e){log.push(e)}
        \\log.push(Object.hasOwn(a,0),a.length);
        \\Object.setPrototypeOf(a,Array.prototype);
        \\store(a,-0,17);
        \\store(a,"-0",19);
        \\store(a,2.5,21);
        \\log.push(a[0],a["-0"],a[2.5]);
        \\const lock={toString(){log.push("lock");Object.freeze(a);return "2"}};
        \\try{store(a,lock,9)}catch(e){log.push(e.name)}
        \\try{store(a,3,5)}catch(e){log.push(e.name)}
        \\log.push(2 in a,3 in a);
        \\log.join()
    , "insert-convert.js");
    try std.testing.expectEqualStrings("string,setter,true,8,31,false,719,17,19,21,lock,TypeError,TypeError,false,false", value.bytes());
    try std.testing.expect(e.stats.dense_sites != 0);
    try std.testing.expect(e.stats.indexed_insertions > 150);
}

test "indexed insertions bail out once on a newly inherited setter and respect prior setters" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 100, .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const v = try e.eval(
        \\function store(x,i,v){x[i]=v}
        \\const proto=[], a=[,,2], log=[];
        \\Object.setPrototypeOf(a,proto);
        \\store(a,1,4);store(a,1,5);
        \\%OptimizeFunctionOnNextCall(store);
        \\store(a,1,6);
        \\log.push(a[1],%GetOptimizationStatus(store)&8);
        \\delete a[1];
        \\Object.setPrototypeOf(proto,{set 1(v){log.push(this===a,v)}});
        \\store(a,1,7);
        \\log.push(%GetOptimizationStatus(store)&8,Object.hasOwn(a,1));
        \\store(a,1,8);
        \\%OptimizeFunctionOnNextCall(store);
        \\store(a,1,9);
        \\log.push(%GetOptimizationStatus(store)&8);
        \\log.join()
    , "setter.js");
    try std.testing.expectEqualStrings("6,8,true,7,0,false,true,8,true,9,8", v.bytes());
    try std.testing.expectEqual(1, e.stats.indexed_store_exits);
}

test "lexical number guards leave a function's own counter in a writable slot" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 3, .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const result = try e.eval(
        \\let counter=0;
        \\function tick(change) { const n=counter,next=n+1; if(change)counter=next; return n }
        \\tick(false);tick(false);tick(false);
        \\%OptimizeFunctionOnNextCall(tick);
        \\tick(false);
        \\const events=[%GetOptimizationStatus(tick)&8,tick(true),%GetOptimizationStatus(tick)&8,tick(true),counter];
        \\events.join()
    , "self-write.js");
    try std.testing.expectEqualStrings("8,0,8,1,2", result.bytes());
    try std.testing.expectEqual(0, e.stats.lexical_numbers);
}

test "field returns forward the tagged value and reload after a getter or shape miss" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 3 });
    defer e.deinit();
    const v = try e.eval(
        \\function get(o){return o.x}
        \\let calls=0, a={x:7}, b={a:3,x:"next"};
        \\for(let i=0;i<120;i++)get(a);
        \\const out=[get(a),get(b),get(a)];
        \\Object.defineProperty(a,"x",{get(){calls++;return 11}});
        \\out.push(get(a),calls,get({}),get({x:{n:25}}).n);
        \\out.join()
    , "field-return.js");
    try std.testing.expectEqualStrings("7,next,7,11,1,,25", v.bytes());
    try std.testing.expect(e.stats.forwarded_reads != 0);
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "field families invalidate only the constructor that widens and migrate older objects" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 80, .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const v = try e.eval(
        \\class X {constructor(x){this.x=x}}
        \\class Y {constructor(x){this.x=x}}
        \\function rx(o){return o.x}
        \\function ry(o){return o.x}
        \\function sx(o,x){o.x=x}
        \\function hot(f){return %GetOptimizationStatus(f)&8}
        \\const left=new X(0),peer=new X(4),right=new Y(6),out=[];
        \\rx(left);ry(right);sx(peer,8);
        \\%OptimizeFunctionOnNextCall(rx);rx(peer);
        \\%OptimizeFunctionOnNextCall(ry);ry(right);
        \\%OptimizeFunctionOnNextCall(sx);sx(peer,2);
        \\out.push(hot(rx),hot(ry),hot(sx));
        \\const half=new X(0.5);
        \\out.push(hot(rx),hot(ry),hot(sx));
        \\%OptimizeFunctionOnNextCall(rx);
        \\out.push(rx(left),hot(rx));
        \\%OptimizeFunctionOnNextCall(rx);
        \\out.push(rx(left),rx(peer),rx(half),hot(rx),ry(right));
        \\new X("word");out.push(hot(rx),hot(ry));
        \\out.join()
    , "widen.js");
    try std.testing.expectEqualStrings("8,8,8,0,8,0,0,0,0,2,0.5,8,6,0,8", v.bytes());
    try std.testing.expectEqual(2, e.stats.field_widenings);
    try std.testing.expect(e.stats.field_migrations >= 2);
    try std.testing.expect(e.stats.field_invalidations >= 3);
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "field families retain the write barrier for values that escape numeric feedback" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4, .gc_interval = 13 });
    defer e.deinit();
    _ = try e.eval(
        \\function Box(v){this.value=v}
        \\function read(box){return box.value}
        \\function put(box,value){box.value=value}
        \\function build(x){return new Box(x)}
        \\const first=build(0), other=build(1);
        \\for(let i=0;i<120;i++){put(first,i);read(first);read(build(i))}
    , "before.js");
    try e.collect();
    _ = try e.eval(
        \\put(first,{n:42});
        \\for(let i=0;i<100;i++){put(other,i);read(other);let t=build(i)}
        \\other.more=21;first.extra=9;
        \\const third=build(null);
        \\Object.defineProperty(third,"value",{get(){return 13}});
    , "barrier.js");
    try e.collect();
    const v = try e.eval(
        \\[read(first).n,read(other),other.more,first.extra,read(third),Object.keys(first).join()].join()
    , "after.js");
    try std.testing.expectEqualStrings("42,99,21,9,13,value,extra", v.bytes());
    try std.testing.expect(e.stats.field_widenings > 0);
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "field families keep the receiver across numeric write guards on a promoted object" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{
        .threshold = 1000,
        .gc_interval = 7,
        .dialect = .{ .native_syntax = true },
    });
    defer e.deinit();
    _ = try e.eval(
        \\function Counter(n){this.count=n}
        \\function store(c,n){c.count=n;return c.count}
        \\const left=new Counter(1),right=new Counter(2);
        \\store(left,3);store(right,4);
        \\%OptimizeFunctionOnNextCall(store);
        \\store(left,5);
    , "store.js");
    try e.collect();
    _ = try e.eval(
        \\const log=[store(left,-17),store(right,0.125),store(left,10000007)];
        \\store(left,{key:71});
        \\for(let i=0;i<160;i++)store(right,i);
    , "store-again.js");
    try e.collect();
    const got = try e.eval("log.push(left.count.key,right.count);log.join()", "read.js");
    try std.testing.expectEqualStrings("-17,0.125,10000007,71,159", got.bytes());
    try std.testing.expect(e.stats.property_hits >= 300);
}

test "integer joins produce signed decimal text and deopt before an observable conversion" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4, .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const result = try e.eval(
        \\function text(a,b){return a+b}
        \\function key(i){return "p"+i}
        \\function suffix(i){return i+"💡"}
        \\function hot(f){return %GetOptimizationStatus(f)&8}
        \\for(let i=0;i<180;i++) {
        \\  if(key(-i-1)!=="p"+String(-i-1)||suffix(i)!==String(i)+"💡")throw Error("digits");
        \\  if((i&1?text(i,"x"):text("x",i))!==(i&1?String(i)+"x":"x"+String(i)))throw Error("order");
        \\}
        \\const events=[hot(key),hot(suffix),hot(text),key(-1073741824),suffix(1073741823),hot(key),hot(suffix)];
        \\events.push(key(2147483633),hot(key),suffix(-0),hot(suffix));
        \\const change={[Symbol.toPrimitive](hint){events.push(hint);return "ok"}};
        \\events.push(text("key:",change),hot(text));
        \\events.join()
    , "integer-join.js");
    try std.testing.expectEqualStrings("8,8,8,p-1073741824,1073741823💡,8,8,p2147483633,0,0💡,0,default,key:ok,0", try @import("text.zig").utf8(e.temp(), result.bytes()));
    try std.testing.expect(e.stats.integer_joins > 450);
    try e.collect();
    const again = try e.eval("key(1.25)+'/'+suffix(1e25)+'/'+text(3,4)", "wide-string.js");
    try std.testing.expectEqualStrings("p1.25/1e+25💡/7", try @import("text.zig").utf8(e.temp(), again.bytes()));
}

test "integer joins retain text through cache collisions and growth" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 3 });
    defer e.deinit();
    _ = try e.eval(
        \\function append(prefix,n){return prefix+n}
        \\function prepend(prefix,n){return n+prefix}
        \\let x="𝄞", y="中", saved=[];
        \\for(let i=0;i<256;i++){
        \\  const n=(i&1)?i:-1-i;
        \\  x=append(x,n);
        \\  y=prepend(y,n);
        \\  if(i%32===0)saved.push(x,y);
        \\}
    , "grow-joins.js");
    try e.collect();
    const value = try e.eval(
        \\let forward="𝄞",reverse="中",j=0;
        \\for(let i=0;i<256;i++){
        \\  const n=String((i&1)?i:-1-i);
        \\  forward=forward.concat(n);reverse=n.concat(reverse);
        \\  if(i%32===0&&(saved[j++]!==forward||saved[j++]!==reverse))throw Error("snapshot")
        \\}
        \\x===forward&&y===reverse
    , "read-joins.js");
    try std.testing.expect(value.is(Value.yes));
    try std.testing.expect(e.stats.integer_joins > 495);
}

test "word offsets combine cancelling constants only for exact integer inputs" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 5 });
    defer e.deinit();
    const warm = try e.eval(
        \\function a(x){return (x+4294967295)-4294967294}
        \\function b(x){return (x-4294967297)+4294967293}
        \\function c(x){return Math.floor((x+8589934592)-8589934592)}
        \\function d(x){return (x+4294967295)-4294967294}
        \\function edge(x){return (x+9007199254740991)-9007199254740991}
        \\for(let i=0;i<160;i++){
        \\  a.call(null,i);b.call(null,i);c.call(null,i);d.call(null,i);edge.call(null,i);
        \\}
        \\[a(10),b(-10),c(2147483647),d(-2147483648),edge(2),edge(1)].join()
    , "word-offsets.js");
    try std.testing.expectEqualStrings("11,-14,2147483647,-2147483647,1,1", warm.bytes());
    try std.testing.expect(e.stats.word_chains > 530);
    const before = e.stats.word_exits;
    const wide = try e.eval(
        \\const seen=[];
        \\const arg={valueOf(){seen.push("convert");return 17}};
        \\seen.push(a(2147483647),b(-2147483648),c(0.5),d(arg));
        \\seen.push(a(2**54),b(false),c(-0),d("1"));
        \\seen.join()
    , "widen-offset.js");
    try std.testing.expectEqualStrings("convert,2147483648,-2147483652,0,18,18014398509481984,-4,0,10000000001", wide.bytes());
    try std.testing.expect(e.stats.word_exits >= before + 4);
}

test "one computed key can alternate between two live slot offsets" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const result = try e.eval(
        \\function put(o, k, v) { o[k] = v; }
        \\function read(o, k) { return o[k]; }
        \\const a = {field:1, other:4}, b = {other:5, field:2};
        \\const key = ["fi","eld"].join("");
        \\for (let i=0; i<400; i++) {
        \\    const obj = i % 2 ? a : b;
        \\    put.call(null, obj, key, i);
        \\    if (read.call(null, obj, key) !== i) throw Error("offset");
        \\}
        \\[a.field,b.field,a.other,b.other].join()
    , "alternate-keys.js");
    try std.testing.expectEqualStrings("399,398,4,5", result.bytes());
    try std.testing.expect(e.stats.runtime_key_hits >= 720);
    try e.collect();
    const after = try e.eval(
        \\Object.defineProperty(b, key, {get(){return 7}});
        \\put(a, key, {x:9});
        \\[read(b,key), read(a,key).x].join()
    , "alternate-keys-after.js");
    try std.testing.expectEqualStrings("7,9", after.bytes());
}

test "runtime keys share only an offset and survive layout changes and GC" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const result = try e.eval(
        \\function put(o,k,v){"use strict";o[k]=v}
        \\function fetch(o,k){return o[k]}
        \\const keys=Array.from({length:64},(_,i)=>"k"+i);
        \\const a={},b={},c={},d=Object.create(null);
        \\for(let k of keys){a[k]=1;b[k]=2;d[k]=3}
        \\for(let i=keys.length-1;i>=0;i--)c[keys[i]]=4;
        \\for(let i=0;i<720;i++){
        \\  const k=keys[i&63];
        \\  put.call(null,a,k,i);
        \\  if(fetch.call(null,b,k)!==2||fetch.call(null,a,k)!==i)throw Error(k);
        \\}
        \\[a.k0,b.k0,fetch(c,keys[0]),fetch(d,keys[0])].join()
    , "offsets.js");
    try std.testing.expectEqualStrings("704,2,4,3", result.bytes());
    try std.testing.expect(e.stats.runtime_key_hits > 1300);
    try e.collect();
    for (e.heap.key_slots) |entry| try std.testing.expect(entry.shape == std.math.maxInt(u32));
    _ = try e.eval(
        \\for(let k of keys)fetch(a,k);
        \\put(a,keys[4],{x:"young"});
        \\const trace=[];
        \\Object.defineProperty(b,"k4",{
        \\  get(){trace.push("get");return 34},
        \\  set(v){trace.push("set",v)}
        \\});
        \\put(b,keys[4],13);
        \\trace.push(fetch(b,keys[4]));
        \\const convert={toString(){trace.push("key");return keys[4]}};
        \\trace.push(fetch(a,convert).x);
        \\Object.freeze(d);
        \\try{put(d,keys[4],14)}catch(e){trace.push(e.name)}
        \\trace.push(fetch(d,keys[4]));
    , "key-miss.js");
    try e.collect();
    const after = try e.eval("trace.concat(fetch(a,keys[4]).x).join()", "key-live.js");
    try std.testing.expectEqualStrings("set,13,get,34,key,young,TypeError,3,young", after.bytes());
}

test "runtime keys resume the conversion or the access exactly once" {
    if (!jit_supported) return error.SkipZigTest;
    for ([_]bool{ false, true }) |d8| {
        var e = try Engine.init(std.testing.allocator, .{ .threshold = 3, .dialect = .{ .d8 = d8 } });
        defer e.deinit();
        const result = try e.eval(
            \\function add(o,k,v){return o[k]+=v}
            \\function read(o,k){return o[k]}
            \\const names=Array.from({length:5},(_,i)=>"entry"+i);
            \\const obj={entry0:0,entry1:0,entry2:0,entry3:0,entry4:0};
            \\for(let i=0;i<100;i++){
            \\  const name=names[i%5];
            \\  if(add.call(null,obj,name,1)!==read.call(null,obj,name))throw Error("slot")
            \\}
            \\const trace=[];
            \\const p=new Proxy(obj,{
            \\  get(o,k){trace.push("get",k);return o[k]},
            \\  set(o,k,v){trace.push("set",k);o[k]=v;return true}
            \\});
            \\const key={[Symbol.toPrimitive](hint){trace.push(hint);return names[0]}};
            \\trace.push(add(p,key,5),read(obj,names[0]));
            \\const locked=Object.create(null);
            \\Object.defineProperty(locked,0,{value:"zero"});
            \\trace.push(read(locked,0),read(locked,-0));
            \\trace.join()
        , "key-resume.js");
        try std.testing.expectEqualStrings(if (d8) "string,get,entry0,string,set,entry0,25,25,zero,zero" else "string,get,entry0,set,entry0,25,25,zero,zero", result.bytes());
        try std.testing.expect(e.stats.runtime_key_hits > 110);
    }
}

test "numeric literal loads share constants until a store, hole or descriptor change" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4, .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    _ = try e.eval(
        \\function make(){return [12,-3,-0]}
        \\function big(){return [1,2,3,4,5,6,7,8]}
        \\function head(a){return BigInt(a[0])}
        \\function other(a){return a[1]+7}
        \\function last(a){return a[7]+1}
        \\const a=make(),b=make(),c=big();
        \\for(let i=0;i<140;i++){
        \\  if(head.call(null,a)!==12n||other.call(null,b)!==4||last.call(null,c)!==9)
        \\      throw Error("load");
        \\}
        \\function hot(f){return %GetOptimizationStatus(f)&8}
        \\const trace=[hot(head),hot(other),hot(last)];
    , "shared-number-array.js");
    try std.testing.expect(e.stats.literal_element_hits > 350);
    try e.collect();
    const before = e.stats.literal_element_exits;
    const result = try e.eval(
        \\a[1]=2**31;
        \\trace.push(head(a),hot(head),b[1],Object.is(a[2],-0));
        \\Object.defineProperty(b,"1",{get(){trace.push("get");return 93}});
        \\trace.push(other(b),hot(other));
        \\delete c[7];Object.setPrototypeOf(c,{get 7(){trace.push("hole");return 44}});
        \\trace.push(last(c),hot(last),make()[1],big()[7]);
        \\trace.join()
    , "detach-numbers.js");
    try std.testing.expectEqualStrings("8,8,8,12,0,-3,true,get,100,0,hole,45,0,-3,8", result.bytes());
    try std.testing.expect(e.stats.literal_element_exits >= before + 3);
}

test "numeric literal loads preserve short arrays across programs, GC and growth" {
    if (!jit_supported) return error.SkipZigTest;
    for ([_]JitMode{ .off, .baseline, .auto, .optimized }) |mode| {
        var e = try Engine.init(std.testing.allocator, .{ .jit = mode, .threshold = 3 });
        defer e.deinit();
        _ = try e.eval(
            \\let a=eval("[-0,2,3]"),b=eval("[4,-5]"),c=eval("[-2,-3,-4,-5]");
            \\let d=eval("[1,2,3]"),e=eval("[0,1,2,3]"),f=eval("[0,1,2,3]");
            \\function grow(a,n){for(let i=0;i<n;i++)a.push(i)}
            \\function get(a){return a[2]+1}
            \\for(let i=0;i<100;i++)get(a);
        , "array-owner.js");
        try e.collect();
        _ = try e.eval(
            \\const out=[1/a[0],get(a),String(get(b))];
            \\a[0]={s:"ok"};b.push(6);c[6]=10;
            \\d.length=1;d.length=3;
            \\e.reverse();grow(e,7);Object.freeze(f);
            \\try{f[0]=true}catch(e){}
        , "array-detach.js");
        try e.collect();
        const result = try e.eval("out.concat(a[0].s,b.join(),c.join(),d.join(),e.join(),f.join()).join('/')", "array-result.js");
        try std.testing.expectEqualStrings("-Infinity/4/NaN/ok/4,-5,6/-2,-3,-4,-5,,,10/1,,/3,2,1,0,0,1,2,3,4,5,6/0,1,2,3", result.bytes());
    }
}

test "BigInt conversion guards the original target and uses full calls for coercions" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4, .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const result = try e.eval(
        \\const saved=BigInt, events=[];
        \\function convert(x){return BigInt(x)}
        \\function fixed(){return BigInt(19)}
        \\function indirect(f,x){return f(x)}
        \\function hot(f){return %GetOptimizationStatus(f)&8}
        \\for(let i=0;i<200;i++){
        \\  if(convert(i)!==saved(i)||indirect(saved,i)!==saved(i)||fixed()!==19n)throw Error("conversion");
        \\}
        \\events.push(convert(-0),convert(false),convert(true),convert(128n),convert(2**65));
        \\const box={[Symbol.toPrimitive](h){events.push(h);return "13"}};
        \\events.push(convert(box));
        \\for(const x of [1.25,Infinity,undefined,Symbol(),"0x"]){
        \\  try {convert(x)}catch(e){events.push(e.name)}
        \\}
        \\events.push(hot(convert),hot(fixed));
        \\BigInt=x=>x+3;
        \\events.push(hot(convert),hot(fixed),convert(7),fixed(),indirect(BigInt,8),indirect(saved,8));
        \\BigInt=saved;
        \\events.join()
    , "convert-bigint.js");
    try std.testing.expectEqualStrings("0,0,1,128,36893488147419103232,number,13,RangeError,RangeError,TypeError,TypeError,SyntaxError,8,8,0,0,10,22,11,8", result.bytes());
    try std.testing.expect(e.stats.bigint_conversions > 550);
}

test "BigInt conversion checks mutations during argument evaluation and collection" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 3 });
    defer e.deinit();
    _ = try e.eval(
        \\const convert=BigInt;
        \\function adder(fn){return BigInt(fn())}
        \\function take(){return 81}
        \\for(let i=0;i<60;i++)adder(take);
        \\const seen=[];
        \\function replace(){BigInt=x=>x+2;seen.push("change");return 21}
        \\seen.push(typeof adder(replace),adder(take));
        \\Object.defineProperty(globalThis,"BigInt",{get(){seen.push("read");return convert},configurable:true})
    , "convert-in-flight.js");
    try e.collect();
    const result = try e.eval("seen.push(adder(take));seen.join()", "convert-later.js");
    try std.testing.expectEqualStrings("change,bigint,83,read,81", result.bytes());
    try std.testing.expect(e.stats.bigint_conversions > 40);
}

test "bound prototype reads guard the target, argument and synchronous consumer" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4, .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    _ = try e.eval(
        \\const proto={n:47}, obj=Object.create(proto), method=Object.getPrototypeOf;
        \\let use=function(f){return f()};
        \\function delegated(){return use(method.bind(null,obj))}
        \\function immediate(){return Reflect.getPrototypeOf.bind(null,obj)()}
        \\function status(f){return %GetOptimizationStatus(f)&8}
        \\for(let i=0;i<120;i++) {
        \\  if(delegated()!==proto||immediate()!==proto)throw Error("result");
        \\}
        \\const events=[status(delegated),status(immediate)];
    , "bound-prototype.js");
    try std.testing.expect(e.stats.bound_calls > 190);
    try e.collect();
    const result = try e.eval(
        \\obj.other=41;
        \\events.push(status(delegated),status(immediate),delegated()===proto,immediate()===proto);
        \\for(let i=0;i<80;i++){delegated();immediate()}
        \\use=f=>f;
        \\const kept=delegated();
        \\events.push(kept.name,kept.length,kept()===proto);
        \\Reflect.setPrototypeOf(obj,null);
        \\events.push(kept()===null,immediate()===null);
        \\events.join()
    , "bound-mutation.js");
    try std.testing.expectEqualStrings("8,8,0,0,true,true,bound getPrototypeOf,0,true,true,true", result.bytes());
    try std.testing.expect(e.stats.bound_exits > 0);
}

test "bound prototype reads leave before descriptor getters or proxy traps" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const result = try e.eval(
        \\const get=Object.getPrototypeOf;
        \\const base={id:7}, obj=Object.create(base), log=[];
        \\function invoke(f){return f()}
        \\function inspect(x){return invoke(get.bind(null,x))}
        \\function direct(x){return get.bind(undefined,x)()}
        \\for(let i=0;i<80;i++){inspect(obj);direct(obj)}
        \\const p=new Proxy(obj,{getPrototypeOf(t){log.push("proto");return base}});
        \\log.push(inspect(p).id);
        \\Object.defineProperty(get,"length",{configurable:true,get(){log.push("length");return 1}});
        \\Object.defineProperty(get,"name",{configurable:true,get(){log.push("name");return "target"}});
        \\log.push(direct(obj).id);
        \\Object.defineProperty(get,"name",{get(){log.push("throw");throw 14}});
        \\try{direct(p)}catch(e){log.push(e)}
        \\log.join()
    , "bound-accessors.js");
    try std.testing.expectEqualStrings("proto,7,length,name,7,length,throw,14", result.bytes());
    try std.testing.expect(e.stats.bound_calls > 110);
}

test "typed field stores widen before publishing a high unsigned word" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    _ = try e.eval(
        \\const words = new Uint32Array([1,0x7fffffff,0x80000000,0xffffffff]);
        \\const record = {value: 42};
        \\function transfer(i){record.value=words[i]}
        \\for(let i=0;i<80;++i) transfer(i&1);
    , "typed-field-warm.js");
    try std.testing.expect(e.stats.typed_fields > 50);
    const hits = e.stats.typed_fields;
    const deopts = e.stats.deoptimizations;
    try e.collect();
    const value = try e.eval(
        \\const seen=[record.value];
        \\transfer(2);seen.push(record.value);
        \\transfer(3);seen.push(record.value);
        \\for(let i=0;i<60;++i)transfer(i&3);
        \\seen.push(record.value);
        \\seen.join()
    , "typed-field-widen.js");
    try std.testing.expectEqualStrings("2147483647,2147483648,4294967295,4294967295", value.bytes());
    try std.testing.expect(e.stats.deoptimizations > deopts);
    // The miss must widen just once. Further wide loads use the full
    // unsigned conversion, without re-entering the signed path.
    const after = e.stats.deoptimizations;
    _ = try e.eval("for(let i=0;i<60;++i) transfer(2+i%2)", "typed-field-steady.js");
    try std.testing.expectEqual(after, e.stats.deoptimizations);
    try std.testing.expect(e.stats.typed_fields > hits + 90);
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "typed field stores keep the actual value across setters, detached views and key effects" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const result = try e.eval(
        \\const view=new Float64Array([0,-0,NaN,3.75]), box={x:17}, log=[];
        \\function move(target,a,k){return target.x=a[k]}
        \\for(let i=0;i<100;++i) Reflect.apply(move,null,[box,view,i%4]);
        \\log.push(1/move(box,view,1),1/box.x,move(box,view,2),box.x);
        \\const sink={set x(v){log.push("set",v)}};
        \\log.push(move(sink,view,3));
        \\const key={toString(){log.push("key");view.buffer.transfer();return "1"}};
        \\log.push(move(sink,view,key)===undefined);
        \\const cell={get x(){log.push("read");return 42}};
        \\log.push(move(box,cell,"x"),box.x);
        \\log.join()
    , "typed-field-setters.js");
    try std.testing.expectEqualStrings("-Infinity,-Infinity,NaN,NaN,set,3.75,3.75,key,set,,true,read,42,42", result.bytes());
    try std.testing.expect(e.stats.typed_fields > 60);
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "alternating literal keys switch from a single offset to guarded runtime lookup" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const value = try e.eval(
        \\const keys=["x","y","z","v"];
        \\const record={x:2,y:3,z:5,v:7};
        \\function pick(o,k){return o[k]}
        \\function replace(o,k,v){o[k]=v}
        \\for(let i=0;i<60;++i)pick.call(null,record,keys[0]);
        \\let sum=0;
        \\for(let i=0;i<400;++i){
        \\    const k=keys[i&3];
        \\    sum+=pick.call(null,record,k);
        \\    replace.call(null,record,k,i);
        \\}
        \\[sum,record.x,record.y,record.z,record.v].join()
    , "alternating-literals.js");
    try std.testing.expectEqualStrings("78227,396,397,398,399", value.bytes());
    try std.testing.expect(e.stats.runtime_key_hits > 490);
    try e.collect();
    const changed = try e.eval(
        \\const log=[];
        \\Object.defineProperty(record,"x",{get(){log.push("get");return 9},set(x){log.push("store",x)}});
        \\replace(record,"x",42);
        \\const swapped={y:7,x:13};
        \\log.push(pick(record,keys[0]),pick(swapped,keys[0]),pick(swapped,keys[1]));
        \\log.join()
    , "alternating-descriptors.js");
    try std.testing.expectEqualStrings("store,42,get,9,13,7", changed.bytes());
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "equal computed literal names do not retire the optimized function" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    _ = try e.eval(
        \\const r={alpha:17,beta:21};
        \\function select(key){return r[key]}
        \\%PrepareFunctionForOptimization(select);
        \\select("alpha");
        \\%OptimizeFunctionOnNextCall(select);
    , "prepare-name.js");
    try e.collect();
    const names = try e.eval(
        \\const out=[select("alpha"),%GetOptimizationStatus(select)&8];
        \\out.push(select("beta"),%GetOptimizationStatus(select)&8);
        \\out.join()
    , "read-name.js");
    try std.testing.expectEqualStrings("17,8,21,0", names.bytes());
}

test "inlined keyed calls reload captured cells across closures and collection" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 6 });
    defer e.deinit();
    const result = try e.eval(
        \\const row={id:11,cost:7};
        \\function make(k){
        \\    const f=x=>x==null ? -1 : x[k];
        \\    f.change=v=>k=v;
        \\    return f;
        \\}
        \\const id=make("id"),cost=make("cost");
        \\function pick(f,o){return f(o)}
        \\let sum=0;
        \\for(let i=0;i<300;i++)sum+=pick.call(null,i&1?id:cost,row);
        \\sum
    , "keyed-closures.js");
    try std.testing.expectEqual(@as(f64, 2700), result.asNum());
    try std.testing.expect(e.stats.keyed_calls > 240);
    try e.collect();
    const changed = try e.eval(
        \\const trace=[pick(cost,row),pick(id,row),pick(id,null)];
        \\id.change("cost");
        \\trace.push(pick(id,row));
        \\cost.change({toString(){trace.push("key");return "id"}});
        \\Object.defineProperty(row,"id",{get(){trace.push("get");return 17}});
        \\trace.push(pick(cost,row));
        \\const p=new Proxy(row,{get(t,k){trace.push("proxy");return t[k]}});
        \\trace.push(pick(cost,p));
        \\trace.join()
    , "keyed-replaced.js");
    try std.testing.expectEqualStrings("7,11,-1,7,key,get,17,key,proxy,get,17", changed.bytes());
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "polymorphic calls can use a checked heap entry before training a captured key" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{});
    defer e.deinit();
    const value = try e.eval(
        \\function read(k) {
        \\  const f = o => o == null ? -1 : o[k];
        \\  f.change = replacement => k = replacement;
        \\  return f;
        \\}
        \\function other(o) { return o.id }
        \\function call(f, o) { return f(o) }
        \\function prime(o, k) { return o[k] }
        \\const first = read("id"), second = read("price"), row = {id:11, price:7};
        \\let sum = 0;
        \\for (let i=0; i<128; ++i) {
        \\  prime(row, i&1 ? "id" : "price");
        \\  sum += call(i&1 ? first : other, row);
        \\}
        \\for (let i=0; i<256; ++i) sum += call(i&1 ? first : second, row);
        \\sum
    , "keyed-polymorphic.js");
    try std.testing.expectEqual(3712, value.asNum());
    try std.testing.expect(e.stats.keyed_calls > 200);
    try e.collect();
    const changed = try e.eval(
        \\const log = [call(first,null)];
        \\first.change("price");
        \\log.push(call(first,row));
        \\first.change({toString(){log.push("convert");return "id"}});
        \\Object.defineProperty(row,"id",{get(){log.push("get");return 17}});
        \\log.push(call(first,row));
        \\log.join()
    , "keyed-polymorphic-exit.js");
    try std.testing.expectEqualStrings("-1,7,convert,get,17", changed.bytes());
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "inlined keyed calls require the actual parameter, code and object guards" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 6 });
    defer e.deinit();
    const result = try e.eval(
        \\function optional(o,k){return o?.[k]}
        \\function raw(o,k){return o[k]}
        \\function invoke(f,o,k){return f(o,k)}
        \\const a={x:1,y:2}, b={y:7,x:3}, names=["x","y"];
        \\let sum=0;
        \\for(let i=0;i<350;i++){
        \\    let k=names[i&1];
        \\    sum+=invoke.call(null,i&2?raw:optional,a,k);
        \\}
        \\const trace=[sum,invoke(raw,b,"x"),invoke(optional,b,"y"),invoke(optional,null,"x")];
        \\try{invoke(raw,null,"x")}catch(e){trace.push(e.name)}
        \\trace.push(invoke((o,k)=>o[k]+100,a,"x"));
        \\trace.push(invoke(raw,"abc",1),invoke(optional,[3,4],1));
        \\trace.join()
    , "keyed-parameters.js");
    try std.testing.expectEqualStrings("525,3,7,,TypeError,101,b,4", result.bytes());
    try std.testing.expect(e.stats.keyed_calls > 240);
}

test "inlined missing arguments fold numeric primitives without changing tagged values" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const result = try e.eval(
        \\function fold(n,k){
        \\    if(n<0) return k;
        \\    if(n===0) return n+k;
        \\    return n+(k|9)+(true<<1)+(null*7);
        \\}
        \\function run(n){return fold(n)}
        \\for(let i=0;i<100;i++)if(run(i+1)!==i+12)throw 9;
        \\[run(-1)===undefined,run(0),run(3),run("0"),run("abc"),
        \\ run({valueOf(){return 4}})].join("/")
    , "inline-unsupplied.js");
    try std.testing.expectEqualStrings("true/NaN/14/0920/abc920/15", result.bytes());
    try std.testing.expect(e.stats.decision_hits > 55);
}

test "inlined deoptimization restarts a call before its deferred stores" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const result = try e.eval(
        \\function step(o,x,k){
        \\    o.count=o.count+1;
        \\    if(x<0) %DeoptimizeNow();
        \\    return x+(k|3);
        \\}
        \\const state={count:0};
        \\function adapter(o,y){return step(o,y)*2}
        \\%PrepareFunctionForOptimization(step);
        \\%PrepareFunctionForOptimization(adapter);
        \\const log=[adapter(state,1)];
        \\%OptimizeFunctionOnNextCall(adapter);
        \\log.push(adapter(state,3),state.count,%GetOptimizationStatus(adapter)&8);
        \\log.push(adapter(state,-2),state.count,%GetOptimizationStatus(adapter)&8);
        \\log.join()
    , "inline-exit.js");
    try std.testing.expectEqualStrings("8,12,2,8,2,3,0", result.bytes());
    try std.testing.expect(e.stats.decision_hits > 0);
    try std.testing.expect(e.stats.deoptimizations > 0);
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "Boolean call guards propagate through nested calls and retrain on a caught error" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 5, .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const result = try e.eval(
        \\const log=[];
        \\class Fail { constructor(){log.push("throw");throw 19} }
        \\function access(active){
        \\  if(active) return 7;
        \\  try{return new Fail()}catch(e){log.push("catch");return e}
        \\}
        \\function forward(active){return access(active)}
        \\function outer(active){return forward(active)}
        \\access(false);
        \\log.length=0;
        \\%PrepareFunctionForOptimization(outer);
        \\for(let i=0;i<70;++i)outer.call(null,true);
        \\log.push(outer(true),%GetOptimizationStatus(outer)&8);
        \\log.push(outer(false),%GetOptimizationStatus(outer)&8);
        \\%OptimizeFunctionOnNextCall(outer);
        \\log.push(outer(false),%GetOptimizationStatus(outer)&8,outer("yes"));
        \\log.join()
    , "boolean-wrapper.js");
    try std.testing.expectEqualStrings("7,8,throw,catch,19,0,throw,catch,19,8,7", result.bytes());
    try std.testing.expect(e.stats.boolean_guards > 40);
    try std.testing.expect(e.stats.deoptimizations > 0);
}

test "Boolean call guards preserve pending writes and do not coerce other arguments" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const result = try e.eval(
        \\let visits=0;
        \\const record={a:0};
        \\function choose(o,skip){
        \\   o.a=o.a+1;
        \\   if(!skip)return o.a;
        \\   visits++;return 99;
        \\}
        \\function pick(o,skip){return choose(o,skip)}
        \\for(let i=0;i<100;++i)pick.call(null,record,false);
        \\let out=[record.a,visits];
        \\out.push(pick(record,{valueOf(){throw 0}}),record.a,visits);
        \\out.push(pick(record,0),record.a,pick(record,""),record.a);
        \\out.join()
    , "boolean-writes.js");
    try std.testing.expectEqualStrings("100,0,99,101,1,102,102,103,103", result.bytes());
    try std.testing.expect(e.stats.boolean_guards > 65);
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "Math callbacks on packed arrays preserve arguments, direction and early return" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    _ = try e.eval(
        \\function methods(a) {
        \\  a.forEach(Math.abs);
        \\  return [a.map(Math.abs).join(),a.map(Math.imul).join(),a.filter(Math.abs).join(),
        \\    a.reduce(Math.imul),a.reduceRight(Math.pow),a.some(Math.abs),a.every(Math.abs),
        \\    a.find(Math.abs),a.findIndex(Math.abs),a.findLast(Math.abs),a.findLastIndex(Math.abs)
        \\  ].join("/");
        \\}
        \\for(let i=0;i<100;++i)methods([0,2,3]);
    , "math-array-warm.js");
    try std.testing.expect(e.stats.math_callbacks > 880);
    try std.testing.expect(e.stats.math_items > 1900);
    try e.collect();
    const result = try e.eval(
        \\[methods([0,-2,3]),methods([2,3,2])].join("|")
    , "math-array-reads.js");
    try std.testing.expectEqualStrings("0,2,3/0,-2,6/-2,3/0/1/true/false/-2/1/3/2|2,3,2/0,3,4/2,3,2/12/64/true/true/2/0/2/2", result.bytes());
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "Math callbacks leave before species, holes, coercion and replacement" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const result = try e.eval(
        \\function map(a) {return a.map(Math.abs)}
        \\function filter(a) {return a.filter(Math.abs)}
        \\function some(a) {return a.some(Math.abs)}
        \\function find(a) {return a.find(Math.abs)}
        \\function each(a) {a.forEach(Math.abs)}
        \\function reduce(a) {return a.reduce(Math.imul)}
        \\for(let i=0;i<80;i++){
        \\  const a=[-1,0,3];
        \\  map(a);filter(a);some(a);find(a);each(a);reduce(a);
        \\}
        \\const log=[], a=[-4,-9];
        \\const replacement={get [Symbol.species](){log.push("species");a[1]=-7;return Array}};
        \\Object.defineProperty(a,"constructor",{get(){log.push("constructor");return replacement}});
        \\log.push(map(a).join(":"));
        \\const b=[,0,3], parent=Object.create(Array.prototype);
        \\Object.defineProperty(parent,"0",{get(){log.push("hole");return 8}});
        \\Object.setPrototypeOf(b,parent);
        \\log.push(filter(b).join(":"));
        \\const x={valueOf(){log.push("converted");return -5}};
        \\log.push(some([1,x]),find([0,x])===x);
        \\each([4,x]);
        \\try{reduce([])}catch(e){log.push(e.name)}
        \\Math.abs=function(v,i){log.push("new"+i);return -v};
        \\log.push(map([1]).join());
        \\log.join()
    , "math-array-miss.js");
    try std.testing.expectEqualStrings("constructor,species,4:7,hole,8:3,converted,true,true,converted,TypeError,new0,-1", result.bytes());
    try std.testing.expect(e.stats.math_callbacks > 360);
    try std.testing.expect(e.stats.deoptimizations >= 4);
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "Math invocations use the live call receiver and bound arguments" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    _ = try e.eval(
        \\const product=Math.imul.bind(null,-3), fixed=Math.min.bind({},-0,+0);
        \\function direct(x){return Math.abs.call(null,x)}
        \\function pair(x,y){return Math.imul.call(null,x,y)}
        \\function noArgs(){return fixed()}
        \\function bound(x){return product(x)}
        \\function varying(x,y){return Math.imul.bind(undefined,x)(y)}
        \\for(let i=0;i<100;++i){direct(-i);pair(i,-3);bound(i);varying(-i,2);noArgs()}
    , "math-call-warm.js");
    try std.testing.expect(e.stats.math_invocations > 420);
    try e.collect();
    const result = try e.eval(
        \\const log=[];
        \\const arg=(name,x)=>({valueOf(){log.push(name);return x}});
        \\log.push(direct(-6),pair(3,7),bound(2),varying(-3,4),Object.is(noArgs(),-0));
        \\log.push(varying(arg("a",7),arg("b",3)));
        \\log.push(bound(arg("c",4)));
        \\Math.abs.call=function(t,x){log.push(t===null,this===Math.abs);return x*7};
        \\log.push(direct(-4));
        \\Math.imul=Math.max;
        \\log.push(pair(4,3));
        \\log.join()
    , "math-call-miss.js");
    try std.testing.expectEqualStrings("6,21,-6,-12,true,a,b,21,c,-12,true,true,-28,4", result.bytes());
    try std.testing.expect(e.stats.deoptimizations >= 3);
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "Math invocations preserve bind hooks and stop before throwing conversions" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const result = try e.eval(
        \\const log=[], abs=Math.abs;
        \\function call(f,x){return f(x)}
        \\function bind(x){return abs.bind(null)(x)}
        \\const frozen=Math.imul.bind(null,4);
        \\for(let i=0;i<80;i++){call(frozen,i);bind(i)}
        \\Object.defineProperty(abs,"length",{get(){log.push("length");return 1}});
        \\Object.defineProperty(abs,"name",{get(){log.push("name");return "abs"}});
        \\log.push(bind(-7),call(Math.imul.bind({},3),-3));
        \\const fail={valueOf(){log.push("fail");throw 9}};
        \\const second={valueOf(){log.push("second");return 2}};
        \\try{call(Math.imul.bind(null,fail),second)}catch(e){log.push(e)}
        \\log.push(call(Math.floor.bind(null),1.9));
        \\log.join()
    , "math-bind-miss.js");
    try std.testing.expectEqualStrings("length,name,7,-9,fail,9,1", result.bytes());
    try std.testing.expect(e.stats.math_invocations > 120);
}

test "Math forwarding elides apply and spread but keeps closure and argument order" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    _ = try e.eval(
        \\"use strict";
        \\const multiply=Math.imul;
        \\function inner(){return Math.min.apply(null,arguments)}
        \\function byReflect(){return Reflect.apply(multiply,undefined,arguments)}
        \\function bySpread(){return multiply(...arguments)}
        \\function all(x,y){return inner(x,y)+byReflect(x,y)+bySpread(x,y)}
        \\for(let i=0;i<100;++i)all(-i,i+1);
    , "math-forward-warm.js");
    try std.testing.expect(e.stats.math_forwards > 255);
    try e.collect();
    const result = try e.eval(
        \\const log=[], arg=(x)=>({valueOf(){log.push(x);return x}});
        \\log.push(all(5,-1),all(arg(-3),arg(4)));
        \\log.join()
    , "math-forward.js");
    try std.testing.expectEqualStrings("-3,4,-3,4,-3,4,-11,-27", result.bytes());
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "Math forwarding rechecks captured functions and the live arguments iterator" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const result = try e.eval(
        \\(function(){
        \\  "use strict";
        \\  let fn=Math.min;
        \\  function forward(){return fn.apply(null,arguments)}
        \\  function invoke(x,y){return forward(x,y)}
        \\  function spread(){return Math.imul(...arguments)}
        \\  function multiply(x,y){return spread(x,y)}
        \\  for(let i=0;i<100;i++){invoke(i,i+1);multiply(i,i+1)}
        \\  fn=Math.max;
        \\  const a=invoke(5,7);
        \\  fn=Math.min;
        \\  const b=invoke(5,7);
        \\  const iterator=Object.getPrototypeOf([][Symbol.iterator]());
        \\  const next=iterator.next;
        \\  let calls=0;
        \\  iterator.next=function(){++calls;const r=next.call(this);if(!r.done)++r.value;return r};
        \\  let c;
        \\  try{c=multiply(4,5)}finally{iterator.next=next}
        \\  return [a,b,c,calls,multiply(4,5)].join()
        \\})()
    , "math-forward-changes.js");
    try std.testing.expectEqualStrings("7,5,30,3,20", result.bytes());
    try std.testing.expect(e.stats.math_forwards > 170);
    try std.testing.expect(e.stats.deoptimizations >= 2);
}

test "Math forwarding leaves before accessor and receiver effects" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const result = try e.eval(
        \\globalThis.destination=null;
        \\const obj={op:Math.abs}, log=[];
        \\function method(){return obj.op.apply(null,arguments)}
        \\function indirect(){return Reflect.apply(Math.floor,destination,arguments)}
        \\function callMethod(x){return method(x)}
        \\function callReflect(x){return indirect(x)}
        \\for(let i=0;i<100;++i){callMethod(i);callReflect(i)}
        \\Object.defineProperty(obj,"op",{get(){log.push("get");return Math.sign}});
        \\log.push(callMethod(-4));
        \\Object.defineProperty(globalThis,"destination",{get(){log.push("this");throw 8}});
        \\try{callReflect(-3.1)}catch(e){log.push(e)}
        \\log.join()
    , "math-forward-effects.js");
    try std.testing.expectEqualStrings("get,-1,this,8", result.bytes());
    try std.testing.expect(e.stats.math_forwards > 170);
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "array wrappers inline receiver and argument calls with actual return values" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    _ = try e.eval(
        \\class Bag {
        \\  constructor(){ this.items=[] }
        \\  add(v){ this.items.push(v) }
        \\  pop(){ return this.items.pop() }
        \\}
        \\const bag=new Bag(), extra=new Bag();
        \\const write=(x,b)=>b.items.push(x);
        \\function read(b){return b.items.pop()}
        \\function into(a,x){return a.push(x)}
        \\function discard(a){a.pop()}
        \\function run(b,x) {
        \\  return [b.add(x),write(x+1,b),into(b.items,x+2),read(b),discard(b.items),b.pop(),b.pop()].join("/")
        \\}
        \\for(let i=0;i<100;i++)run(i&1?bag:extra,i);
    , "array-wrapper-warm.js");
    // A resize that SSA can prove replaces the shared adapter.
    try std.testing.expect(e.stats.array_wrappers + e.stats.ssa_array_calls > 600);
    try e.collect();
    const result = try e.eval(
        \\bag.items=[];
        \\run(bag,4)+":"+bag.items.length+":"+run(extra,-2)
    , "array-wrapper.js");
    try std.testing.expectEqualStrings("/2/3/6//4/:0:/2/3/0//-2/", result.bytes());
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "array wrappers leave before getter, pop holes, frozen writes and replaced methods" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const result = try e.eval(
        \\const log=[];
        \\function add(b,v){return b.items.push(v)}
        \\function pop(b){return b.items.pop()}
        \\function append(a,v){return a.push(v)}
        \\function push(a,v){return a.push(v)}
        \\function take(a){return a.pop()}
        \\function addTo(b,x){return add(b,x)}
        \\function takeFrom(b){return pop(b)}
        \\function appendTo(a,x){return append(a,x)}
        \\function pushTo(a,x){return push(a,x)}
        \\function remove(a){return take(a)}
        \\const b={items:[]};
        \\for(let i=0;i<100;i++){
        \\  addTo(b,i);takeFrom(b);appendTo(b.items,i);remove(b.items);pushTo(b.items,i);takeFrom(b)
        \\}
        \\const changed={get items(){log.push("get");return {push(x){log.push(x);return 4}}}};
        \\log.push(addTo(changed,7));
        \\const p=Object.create(Array.prototype), hole=new Array(1);
        \\Object.defineProperty(p,0,{get(){log.push("read");return 12}});
        \\Object.setPrototypeOf(hole,p);
        \\log.push(takeFrom({items:hole}),hole.length);
        \\try{appendTo(Object.freeze([]),1)}catch(e){log.push(e.name)}
        \\const a=[];
        \\a.push=function(x){log.push("changed");return x+1};
        \\log.push(pushTo(a,6));
        \\const frozen=Object.freeze([1]);
        \\try{remove(frozen)}catch(e){log.push(e.name)}
        \\log.join()
    , "array-wrapper-effects.js");
    try std.testing.expectEqualStrings("get,7,4,read,12,0,TypeError,changed,7,TypeError", result.bytes());
    try std.testing.expect(e.stats.array_wrappers > 480);
    try std.testing.expect(e.stats.deoptimizations >= 5);
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "array wrappers retain young values and recheck a prototype setter at the same call site" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    _ = try e.eval(
        \\function add(a,x){return a.push(x)}
        \\function insert(a,x){return add(a,x)}
        \\const old=[];
        \\for(let i=0;i<100;i++)insert(old,i);
    , "array-wrapper-old.js");
    try e.collect();
    _ = try e.eval("insert(old,{id:71});", "array-wrapper-young.js");
    try e.collect();
    const r = try e.eval(
        \\let seen="";
        \\Object.defineProperty(Array.prototype,101,{configurable:true,set(x){seen+=x.id}});
        \\let len;
        \\try{len=insert(old,{id:80})}finally{delete Array.prototype[101]}
        \\[old[100].id,len,seen,Object.hasOwn(old,101)].join()
    , "array-wrapper-proto.js");
    try std.testing.expectEqualStrings("71,102,80,false", r.bytes());
    try std.testing.expect(e.stats.array_wrappers > 80);
}

test "word reductions keep signed and unsigned carriers in native registers" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const result = try e.eval(
        \\function fold(a,x){let i=0;for(;i<a.length;i++)x=(Math.imul(x,31)+a[i])|0;return [i,x].join(":")}
        \\function order(a,x){for(let i=1;i<a.length;i++)x=Math.imul(x^a[i],-3);return x}
        \\function product(a,x){for(let i=0;i<a.length;i++)x=Math.imul(a[i],x);return x}
        \\function digit(a,x){for(let i=0;i<a.length;i++)x=(x*10 + a[i])>>>0;return x}
        \\function sum(a,x){for(let i=0;i<a.length;i++)x=(x-a[i])>>>0;return x}
        \\function string(s,x){for(let i=0;i<s.length;++i)x=(Math.imul(x,-7)+s.charCodeAt(i))|0;return x}
        \\function unicode(s,x){for(let i=0;i<s.length;++i)x=(Math.imul(53,x)^s.codePointAt(i));return x}
        \\const a=new Int16Array([31,-1,234,-32768,32767,-120,7]),b=new Uint32Array([2**32-1,2**31,5,9,7,19]);
        \\const out=[];
        \\for(let j=0;j<100;j++){
        \\  const ascii="Alpha Beta",wide="a\u0000€\uD800𝓐\uDC00";
        \\  const v=[fold(a,9),order(a,17),product(a,3),digit(b,4294967295),sum(b,17),
        \\    string(ascii,7),unicode(ascii,-3),string(wide,7),unicode(wide,-3)];
        \\  if(!j||j===99)out.push(v.join("/"));
        \\}
        \\out.join("|")
    , "word-reductions.js");
    try std.testing.expectEqualStrings("7:-508997185/-1823052/2001207296/4293873285/2147483626/-104632375/283235387/9135313/-194370996|7:-508997185/-1823052/2001207296/4293873285/2147483626/-104632375/283235387/9135313/-194370996", result.bytes());
    try std.testing.expect(e.stats.word_reductions > 6200);
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "word reductions handle exact byte blocks and scalar tails" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const result = try e.eval(
        \\function fold(a,i,n,h){for(;i<n;i++)h=(Math.imul(h,127)+a[i])|0;return h}
        \\function digit(s,i,n,h){for(;i<n;i++)h=(Math.imul(h,65537)+s.charCodeAt(i))>>>0;return h}
        \\const bytes=new Uint8Array(145).subarray(1,141);
        \\bytes.fill(255);
        \\const text="012AbCd".repeat(20);
        \\for(let i=0;i<80;i++){fold(bytes,1,130,-1);digit(text,3,132,9)}
        \\[fold(bytes,2,130,-1),fold(bytes,1,130,-1),digit(text,4,132,9),digit(text,3,132,9)].join()
    , "byte-blocks.js");
    try std.testing.expectEqualStrings("1612718079,-1343233920,2232885816,2778735225", result.bytes());
    try std.testing.expect(e.stats.word_reductions > 19000);
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "word reductions preserve empty ranges and recheck the source and method" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    _ = try e.eval(
        \\function guarded(a,seed,start,stop){
        \\  let x=seed,i=start;
        \\  for(;i<stop;i++)x=(Math.imul(x,31)+a[i])|0;
        \\  return [x,i];
        \\}
        \\const a=new Uint32Array([1,4294967295,3,5,8,31]);
        \\for(let i=0;i<80;i++)guarded(a,1,0,6);
    , "word-warm.js");
    const before = e.stats.word_reductions;
    try std.testing.expect(before > 420);
    try e.collect();
    const result = try e.eval(
        \\const log=[];
        \\const pair=guarded(a,-0,-0,0);
        \\log.push(Object.is(pair[0],-0),Object.is(pair[1],-0));
        \\log.push(guarded(a,1.5,1,4).join(":"),guarded(a,NaN,0,2).join(":"),guarded(a,2**53,0,6).join(":"));
        \\log.push(guarded(a,3,1.5,4).join(":"),guarded(a,4,2,9).join(":"));
        \\const b=[1,2,3];Object.defineProperty(b,1,{get(){log.push("get");return 4}});
        \\log.push(guarded(b,3,0,3).join(":"));
        \\const mul=Math.imul;Math.imul=function(x,y){log.push("call");return mul(x,y)};
        \\log.push(guarded(a,3,0,3).join(":"));
        \\Math.imul=mul;
        \\a.buffer.transfer();
        \\log.push(guarded(a,4,0,2).join(":"));
        \\log.join()
    , "word-guards.js");
    try std.testing.expectEqualStrings("true,true,28928:4,30:2,27800087:6,0:4.5,0:9,get,90461:3,call,call,call,90306:3,0:2", result.bytes());
    try std.testing.expectEqual(before, e.stats.word_reductions);
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "word reductions guard dense inputs and retry the original range on a late miss" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const result = try e.eval(
        \\function add(a,s){let i=1;for(;i<a.length;++i)s=(s+a[i])|0;return [i,s].join()}
        \\function mix(a,s){for(let i=0;i<a.length;++i)s=(s+(a[i]>>22))^173;return s}
        \\function mul(a,s){for(let i=0;i<a.length;++i)s=Math.imul(a[i]|1,s)>>>5;return s}
        \\const a=[];
        \\for(let i=0;i<100;++i)a.push(Math.imul(i,37790221));
        \\let r;
        \\for(let i=0;i<80;++i)r=[add(a,5),mix(a,7),mul(a,12345)].join("/");
        \\r
    , "word-arrays.js");
    try std.testing.expectEqualStrings("100,-1916967069/1509/48868807", result.bytes());
    const before = e.stats.word_reductions;
    try std.testing.expect(before > 21000);

    const retry = try e.eval(
        \\let calls=0;
        \\a[94]={valueOf(){++calls;return "11"}};
        \\const text=add(a,5);
        \\a[94]=3.5;
        \\const part=add(a,5);
        \\delete a[94];
        \\const p=Object.create(Array.prototype);
        \\Object.defineProperty(p,94,{get(){++calls;return -5}});
        \\Object.setPrototypeOf(a,p);
        \\[text,part,add(a,5),calls].join("/")
    , "word-arrays-retry.js");
    try std.testing.expectEqualStrings("100,809767196/100,-1174280544/100,-1174280552/2", retry.bytes());
    // OSR can enter again after the scalar path handles element 94.
    // Only the final five elements of each call can have committed.
    try std.testing.expect(e.stats.word_reductions - before <= 3 * 5);
}

test "iterator reductions validate undefined and keep constant word arithmetic exact" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const result = try e.eval(
        \\function reduce(a,x){for(const v of a)if(v!==undefined)x=((x^v)+3)|0;return x}
        \\function bias(a,x){for(const v of a)x=(x*17+6+v)|0;return x}
        \\function minus(a,x){for(const v of a)x=((-257+(x^v))-4294967295)>>>0;return x}
        \\const dense=[];
        \\for(let i=0;i<128;++i)dense.push(Math.imul(313*i,73));
        \\let log;
        \\for(let i=0;i<85;++i)log=[reduce(dense,0),bias(dense,1),minus(dense,7)].join();
        \\dense[120]=undefined;
        \\[log,reduce(dense,0),bias(dense,1),minus(dense,7)].join("/")
    , "iterator-reductions.js");
    try std.testing.expectEqualStrings("611072,-558646591,4294381575/2131189/1505012078/4292796031", result.bytes());
    try std.testing.expect(e.stats.word_reductions > 26000);
}

test "word reductions retain a wide final sum and repeat observable reads" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const result = try e.eval(
        \\function bits(a,s){for(let i=0;i<a.length;++i)s=(s^a[i])+(a[i]>>>0);return s}
        \\function minus(a,s){for(let i=0;i<a.length;++i)s=(s&a[i])-(a[i]>>>0);return s}
        \\function unsigned(a,s){for(let i=0;i<a.length;++i)s=((s^a[i])>>>0)+(a[i]>>>0);return s}
        \\const a=[];
        \\for(let i=0;i<64;i++)a.push(Math.imul(37623,i));
        \\let r;
        \\for(let i=0;i<80;++i)r=[bits(a,1),minus(a,-1),unsigned(a,9)].join();
        \\[r,bits([-1],0),minus([-1],-2147483648),unsigned([-1],0)].join("/")
    , "word-chains.js");
    try std.testing.expectEqualStrings("82060097,-2097345,101657289/4294967294/-6442450943/8589934590", result.bytes());
    try std.testing.expect(e.stats.word_reductions > 13000);
    const retry = try e.eval(
        \\let calls=0;
        \\Object.defineProperty(a,57,{get(){return ++calls}});
        \\[bits(a,1),minus(a,-1),unsigned(a,9),calls].join()
    , "word-chains-getter.js");
    try std.testing.expectEqualStrings("77549412,-2097345,98228244,6", retry.bytes());
}

test "word reductions reject unproven products and nonword accumulators" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const result = try e.eval(
        \\function unsafe(a,x){for(let i=0;i<a.length;++i)x=(x*2097153+a[i])>>>0;return x}
        \\function fractional(a,x){for(let i=0;i<a.length;++i)x=(x*0.5+a[i])|0;return x}
        \\function ordinary(a,x){for(let i=0;i<a.length;++i)x=x+a[i];return x}
        \\const a=new Uint32Array([2,5,0xffffffff,0x80000000,0xff]);
        \\let s;
        \\for(let i=0;i<90;++i)s=[unsafe(a,0xffffffff),fractional(a,-3),ordinary(a,0.5)].join();
        \\s
    , "word-products.js");
    try std.testing.expectEqualStrings("2189426949,-1073741569,6442451205.5", result.bytes());
    try std.testing.expectEqual(0, e.stats.word_reductions);
}

test "protectors observe a changed abstract typed array species before any concrete mutation" {
    // TypedArraySpeciesCreate calls SpeciesConstructor. The inherited
    // getter must run even when no concrete constructor has changed.
    for ([_]JitMode{ .off, .auto, .baseline, .optimized }) |tier| {
        if (!jit_supported and tier != .off and tier != .auto) continue;
        var e = try Engine.init(std.testing.allocator, .{ .jit = tier, .threshold = 3, .dialect = .{ .native_syntax = true } });
        defer e.deinit();
        const answer = try e.eval(
            \\function clone(a){return a.slice(1)}
            \\const a=new Int16Array([42,-3,260]);
            \\for(let i=0;i<30;i++)if(clone(a)[0]!==-3)throw Error("initial");
            \\const abstract=Object.getPrototypeOf(Int16Array);
            \\const key=Symbol.species, saved=Object.getOwnPropertyDescriptor(abstract,key);
            \\let calls=0;
            \\Object.defineProperty(abstract,key,{configurable:true,get(){
            \\    if(this!==Int16Array)throw Error("receiver");
            \\    calls++;return Uint8Array;
            \\}});
            \\const changed=clone(a);
            \\Object.defineProperty(abstract,key,saved);
            \\const restored=clone(a);
            \\[calls,changed.constructor.name,changed,restored.constructor.name,restored,%TypedArraySpeciesProtector()].join("|")
        , "abstract-species.js");
        try std.testing.expectEqualStrings("1|Uint8Array|253,4|Int16Array|-3,260|true", answer.bytes());
    }
}

test "protectors survive collection and span realms but never leak across engines" {
    const options = Options{ .dialect = .{ .native_syntax = true } };
    var e = try Engine.init(std.testing.allocator, options);
    defer e.deinit();
    const other = try e.createRealm();
    const flags = "[%ArraySpeciesProtector(),%ArrayIteratorProtector(),%NoElementsProtector(),%SetIteratorProtector(),%MapIteratorProtector(),%StringIteratorProtector()].join()";
    try std.testing.expectEqualStrings("true,true,true,true,true,true", (try e.eval(flags, "before.js")).bytes());
    const root = e.enterRealm(other);
    _ = try e.eval(
        \\const list=[];
        \\list.constructor=Array;
        \\delete list.constructor;
        \\const values=Array.prototype[Symbol.iterator];
        \\Array.prototype[Symbol.iterator]=function*(){yield 42};
        \\Array.prototype[Symbol.iterator]=values;
        \\Array.prototype.push(77);
        \\Array.prototype.pop();
        \\new Set().values().next=null;
    , "changes.js");
    _ = e.enterRealm(root);
    try e.collect();
    _ = try e.createRealm();
    try std.testing.expectEqualStrings("false,false,false,false,true,true", (try e.eval(flags, "after.js")).bytes());
    _ = try e.eval("new Map().keys().next=null", "local.js");
    _ = e.enterRealm(other);
    try std.testing.expectEqualStrings("false,false,false,false,false,true", (try e.eval(flags, "other.js")).bytes());
    var fresh = try Engine.init(std.testing.allocator, options);
    defer fresh.deinit();
    try std.testing.expectEqualStrings("true,true,true,true,true,true", (try fresh.eval(flags, "fresh.js")).bytes());
}

test "protectors distinguish private symbols and prevent cached writes from escaping invalidation" {
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 3, .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const answer = try e.eval(
        \\const s=Symbol("Symbol.iterator"), own=Symbol("Symbol.species");
        \\Array.prototype[s]=77;
        \\Object.defineProperty(Array,own,{value:0});
        \\Object.prototype["4294967295"]=1;
        \\Object.prototype["01"]=2;
        \\function set(o,key,v){ o[key]=v; }
        \\function overwrite(o,v){o.next=v;}
        \\const x={next:1};
        \\if(%OptimizeObjectForAddingMultipleProperties(x,16)!==x)throw Error("receiver");
        \\for(let i=0;i<75;i++){set(x,"label",i); overwrite(x,i);}
        \\const before=[%ArraySpeciesProtector(),%ArrayIteratorProtector(),%NoElementsProtector()];
        \\const a=[2,3];
        \\const proto=Object.getPrototypeOf(a.values());
        \\const k=proto.next;
        \\overwrite(proto,function(){return {done:true}});
        \\const changed=[...a];
        \\overwrite(proto,k);
        \\set(Array.prototype,"constructor",Array);
        \\set(Array.prototype,7,88);
        \\[before,changed.length,[...a],%ArraySpeciesProtector(),%ArrayIteratorProtector(),%NoElementsProtector(),new Array(8)[7]].join("|")
    , "protected-stores.js");
    try std.testing.expectEqualStrings("true,true,true|0|2,3|false|false|false|88", answer.bytes());
}

test "bulk array copies preserve holes, materialize iterator values and own their backing" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4, .gc_interval = 64 });
    defer e.deinit();
    _ = try e.eval(
        \\function range(a,s,t){return a.slice(s,t)}
        \\function append(a,b,c){return a.concat(b,c)}
        \\function collect(a){return Array.from(a)}
        \\const literal=Object.freeze([1,,3,4,5,6,7,8,9,10]);
        \\let out;
        \\for(let i=0;i<150;i++){
        \\    const ref={n:i};
        \\    const a=range(literal,-10,4), b=append(a,[ref],undefined), c=collect(b);
        \\    if(1 in a || 1 in b || !(1 in c) || c[4]!==ref || !(5 in b))throw Error("missing");
        \\    a[0]=-1;c[0]=77;
        \\    out=b;
        \\}
    , "copy-warm.js");
    try e.collect();
    const v = try e.eval(
        \\const moved=range(literal,2,9);
        \\moved[0]=100;
        \\[out[0],out[4].n,1 in out,5 in out,moved[0],literal[2]].join()
    , "copy-after.js");
    try std.testing.expectEqualStrings("1,149,false,true,100,3", v.bytes());
    try std.testing.expect(e.stats.array_copies > 300);
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "bulk array copies use the pre-conversion length and avoid backing a sparse tail" {
    for ([_]JitMode{ .off, .optimized }) |mode| {
        if (!jit_supported and mode == .optimized) continue;
        var e = try Engine.init(std.testing.allocator, .{ .jit = mode });
        defer e.deinit();
        const v = try e.eval(
            \\function range(a,s,t){return a.slice(s,t)}
            \\const a=[10,11,12,13,14];
            \\for(let i=0;i<16;i++) range(a,0,2);
            \\const b=range(a,{valueOf(){a.length=2;return 1;}});
            \\const large=[41,42];
            \\large.length=4294967295;
            \\const suffix=range(large,1);
            \\[b.length,b[0],1 in b,suffix.length,suffix[0],1 in suffix,4294967293 in suffix].join()
        , "copy-length.js");
        try std.testing.expectEqualStrings("4,11,false,4294967294,42,false,false", v.bytes());
    }
}

test "bulk array copies exit before species getters, element hooks and changed iterators" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const answer = try e.eval(
        \\function copy(a){return a.slice()}
        \\function append(a,b){return a.concat(b)}
        \\function collect(a){return Array.from(a)}
        \\const a=[1,2,3], b=[4,5], log=[];
        \\for(let i=0;i<100;i++){copy(a); append(a,b); collect(a);}
        \\const p=Object.create(Array.prototype,{0:{get(){log.push("hole");return 9}}});
        \\log.push(copy(Object.setPrototypeOf([,8],p)).join(""));
        \\Object.defineProperty(b,Symbol.isConcatSpreadable,{get(){log.push("spread");return false}});
        \\log.push(append(a,b).length);
        \\Object.defineProperty(a, "constructor", {get(){log.push("ctor");return {
        \\  get [Symbol.species](){log.push("get");return function(n){log.push(n);return {}}}
        \\}}});
        \\log.push(copy(a)[1]);
        \\a[Symbol.iterator]=function*(){log.push("iter");yield 11;};
        \\log.push(collect(a)[0]);
        \\log.join()
    , "copy-mutations.js");
    try std.testing.expectEqualStrings("hole,98,spread,4,ctor,get,3,2,iter,11", answer.bytes());
    try std.testing.expect(e.stats.array_copies > 200);
}

test "bulk array copies respect fuel during a long slice" {
    var e = try Engine.init(std.testing.allocator, .{ .jit = if (jit_supported) .optimized else .off, .fuel = 100 });
    defer e.deinit();
    try std.testing.expectError(error.ExecutionLimit, e.eval("function clone(a){return a.slice()} clone(new Array(10000))", "copy-fuel.js"));
    try std.testing.expectEqual(0, e.stats.array_copies);
}

test "bulk array moves preserve overlapping ranges and detach borrowed literals" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4, .gc_interval = 128 });
    defer e.deinit();
    const out = try e.eval(
        \\function create(){return [1,2,3,4,5,6,7,8,9,10]}
        \\function update(a,i) {
        \\    a.copyWithin(1,0,6);
        \\    a.copyWithin(0,2,5);
        \\    const removed=a.splice(2,3,71,72,73,74);
        \\    a.unshift(i);
        \\    const id=a.shift();
        \\    a.fill(9,0,2);
        \\    const b=a.toReversed().toSpliced(1,2,"z").with(0,-1);
        \\    a.reverse();
        \\    return [removed.join(""),a.join("."),id,b.join(".")].join("|")
        \\}
        \\for(let i=0;i<150;++i) update(create(),i);
        \\update(create(),9)+"|"+create().join("")
    , "range-moves.js");
    try std.testing.expectEqualStrings("434|10.9.8.6.5.74.73.72.71.9.9|9|-1.z.6.5.74.73.72.71.9.9|12345678910", out.bytes());
    try std.testing.expect(e.stats.array_moves > 1100);
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "bulk array moves retain young fields and distinguish absent from undefined" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    _ = try e.eval(
        \\function add(a,v){return a.unshift(v)}
        \\function edit(a,v){return a.splice(2,1,v)}
        \\function set(a,v){return a.fill(v,-1)}
        \\const old=[1,,3,4,5,6,7,8,9];
        \\for(let i=0;i<80;i++){const a=[1,,3];add(a,i);edit(a,i);set(a,i)}
    , "before-moves.js");
    try e.collect();
    _ = try e.eval(
        \\add(old,{a:41});
        \\const removed=edit(old,{b:42});
        \\set(old,{c:43});
    , "mutate-old.js");
    try e.collect();
    const result = try e.eval(
        \\const holes=[,1,,2];
        \\holes.reverse();
        \\let values=[old[0].a,old[2].b,old[9].c,0 in removed,1 in holes,3 in holes];
        \\values.push(0 in holes.toReversed(),1 in holes.toSpliced(2,1),3 in holes.with(0,0));
        \\values.join()
    , "after-moves.js");
    try std.testing.expectEqualStrings("41,42,43,false,false,false,true,true,true", result.bytes());
    try std.testing.expect(e.stats.array_moves > 170);
}

test "bulk array moves respect observable conversion, inherited setters, rejection and fuel" {
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const result = try e.eval(
        \\function move(a,t){return a.copyWithin(t,0,2)}
        \\function shift(a){return a.shift()}
        \\function insert(a,x){return a.unshift(x)}
        \\for(let i=0;i<70;i++){move([1,2,3],1);shift([4,5]);insert([1],i);}
        \\const log=[],a=[1,2,3,4];
        \\move(a,{valueOf(){log.push("convert");a[0]=11;return 2}});
        \\log.push(a.join("."));
        \\const p=Object.create(Array.prototype,{0:{set(x){log.push("s"+x)},get(){log.push("g");return 41}}});
        \\log.push(shift(Object.setPrototypeOf([,7,8],p)));
        \\try{insert(Object.seal([1,2]),42)}catch(e){log.push(e.name)}
        \\log.join()
    , "move-effects.js");
    try std.testing.expectEqualStrings("convert,11.2.11.2,g,s7,41,TypeError", result.bytes());
    var limited = try Engine.init(std.testing.allocator, .{ .fuel = 10 });
    defer limited.deinit();
    try std.testing.expectError(error.ExecutionLimit, limited.eval("new Array(256).unshift(2)", "move-fuel.js"));
}

test "bulk array moves handle a large implicit suffix without materializing holes" {
    var e = try Engine.init(std.testing.allocator, .{ .jit = if (jit_supported) .optimized else .off });
    defer e.deinit();
    const result = try e.eval(
        \\const a=[8,10];a.length=4294967294;
        \\const len=a.unshift(6);
        \\const first=a.shift();
        \\const b=new Array(4294967295);
        \\const missing=b.shift();
        \\[len,first,a.length,a[0],a[1],2 in a,missing,b.length].join()
    , "sparse-head.js");
    try std.testing.expectEqualStrings("4294967295,6,4294967294,8,10,false,,4294967294", result.bytes());
}

test "Boolean call guards keep an optimized caller alive when a no-op becomes an effect" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4, .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const v = try e.eval(
        \\const log=[];
        \\function maybe(flag) { if (flag) log.push("effect") }
        \\function around(flag) {
        \\    const before=log.length;
        \\    maybe(flag);
        \\    return log.length-before;
        \\}
        \\for(let i=0;i<80;i++)around(false);
        \\const a=%GetOptimizationStatus(around)&8;
        \\const b=around(true);
        \\const c=%GetOptimizationStatus(around)&8;
        \\[a,b,c,around(false),around(1),log.join("/")].join()
    , "guarded-effect.js");
    try std.testing.expectEqualStrings("8,1,8,0,1,effect/effect", v.bytes());
    try std.testing.expect(e.stats.boolean_guards > 55);
}

test "dictionary slots check revisions, clear weak addresses and remember old-to-young writes" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const first = try e.eval(
        \\"use strict";
        \\function put(o,k,v){o[k]=v}
        \\function read(o,k){return o[k]}
        \\const keys=Array.from({length:64},(_,i)=>"field_"+i);
        \\const d=Object.defineProperty(Object.create(null),"tag",{value:true});
        \\for(const k of keys)d[k]=0;
        \\for(let i=0;i<1024;i++){
        \\  const k=keys[i&63];
        \\  put.call(null,d,k,i);
        \\  if(read.call(null,d,k)!==i)throw Error(k);
        \\}
        \\[d.field_0,d.field_63].join()
    , "dict-hits.js");
    try std.testing.expectEqualStrings("960,1023", first.bytes());
    try std.testing.expect(e.stats.dictionary_hits > 1650);
    try e.collect();
    try std.testing.expect(e.heap.canCollectYoung());
    for (e.heap.dictionary_slots) |entry| try std.testing.expect(entry.read == 0 and entry.write == 0 and entry.address == 0);
    const hits = e.stats.dictionary_hits;
    _ = try e.eval(
        \\const k=keys[17];
        \\read(d,k);
        \\put(d,k,{id:44});
        \\put(d,k,{id:77});
        \\read(d,k);
    , "dict-write.js");
    try std.testing.expect(e.stats.dictionary_hits > hits);
    const minor = e.heap.minor_collections;
    e.heap.threshold = e.heap.live;
    try e.safepoint();
    try std.testing.expectEqual(minor + 1, e.heap.minor_collections);
    for (e.heap.dictionary_slots) |entry| try std.testing.expect(entry.read == 0 and entry.write == 0 and entry.address == 0);
    const later = try e.eval(
        \\const trace=[read(d,k).id];
        \\delete d[k];
        \\for(let i=0;i<500;i++)d["other_"+i]=i;
        \\Object.defineProperty(d,k,{get(){trace.push("get");return 42},set(v){trace.push("set",v)},configurable:true});
        \\put(d,k,3);trace.push(read(d,k));
        \\Object.defineProperty(d,k,{value:99,writable:false});
        \\trace.push(read(d,k));
        \\try{put(d,k,4)}catch(e){trace.push(e.name)}
        \\trace.push(read(d,k));trace.join()
    , "dict-change.js");
    try std.testing.expectEqualStrings("77,set,3,get,42,99,TypeError,99", later.bytes());
    e.heap.last_revision = std.math.maxInt(u32);
    const before = e.stats.dictionary_hits;
    try std.testing.expectEqualStrings("12", (try e.eval(
        \\delete d[k];d[k]=1;
        \\for(let i=0;i<13;i++){put(d,k,i);if(read(d,k)!==i)throw Error("stale")}
        \\String(read(d,k))
    , "dict-exhausted.js")).bytes());
    try std.testing.expectEqual(before, e.stats.dictionary_hits);
}

test "numeric predicates keep mask tests and short circuit returns in native code" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const initial = try e.eval(
        \\var mask=4,target=2;
        \\function test(){return (this.state & mask) !== 0 || this.state == target}
        \\function bounded(x){return x>=1 && x<4}
        \\const object={state:0,test};
        \\function step(o,i){o.state=i;return o.test() ? 2 : bounded(i) ? 1 : 0}
        \\let n=0;for(let i=0;i<1024;i++)n+=step.call(null,object,i&7);
        \\n
    , "mask.js");
    try std.testing.expectEqual(@as(f64, 1536), initial.asNum());
    try std.testing.expect(e.stats.predicate_hits >= 1250);
    try std.testing.expect(e.stats.predicate_branches >= 1250);
    try e.collect();
    const changed = try e.eval(
        \\mask=2; target=8;
        \\let trace=[step(object,4),step(object,8),step(object,2),step(object,2**32+2)];
        \\mask=8192;
        \\trace.push(step(object,2**64+8192),step(object,NaN),step(object,Infinity));
        \\mask=4;
        \\trace.push(step(object,{valueOf(){trace.push("convert");return 4;}}));
        \\try{step(object,1n)}catch(e){trace.push(e.name)}
        \\trace.join()
    , "mask-exit.js");
    try std.testing.expectEqualStrings("0,2,2,2,2,0,0,convert,2,TypeError", changed.bytes());
}

test "numeric predicates preserve getters, argument coercion and the actual closure" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 3 });
    defer e.deinit();
    const result = try e.eval(
        \\function factory(mask){return o => (o.x & mask) === 0 && o.y > 1}
        \\function check(fn,o){return fn(o)}
        \\const a=factory(4), b=factory(2), o={x:4,y:2}, events=[];
        \\for(let i=0;i<250;i++)if(check(i&1?a:b,o)!==!(i&1))throw Error("closure");
        \\Object.defineProperty(o,"y",{get(){events.push("read");return 5}});
        \\events.push(check(a,o),check(b,o));
        \\o.x={valueOf(){events.push("coerce"); return 2}};
        \\events.push(check(b,o));
        \\o.x=2;
        \\Object.defineProperty(o,"x",{get(){events.push("x");return 2}});
        \\events.push(check(a,o));events.join()
    , "predicate-guards.js");
    try std.testing.expectEqualStrings("read,false,true,coerce,false,x,read,true", result.bytes());
    try std.testing.expect(e.stats.predicate_hits > 190);
}

test "numeric predicates branch over both arms with counters off and preserve a live result" {
    if (!jit_supported) return error.SkipZigTest;
    for ([_]bool{ false, true }) |counters| {
        var e = try Engine.init(std.testing.allocator, .{ .threshold = 4, .inline_counters = counters });
        defer e.deinit();
        const result = try e.eval(
            \\function inRange(i){return i>=1&&i<29}
            \\function skip(i){return (i&8)!==0 || i===2}
            \\function run(){let out=[];for(let i=1;inRange(i);i++){
            \\    if(skip(i))continue;
            \\    if(!skip(i+8))throw Error(i);
            \\    out.push(i);
            \\}return out.join()}
            \\let a;for(let i=0;i<35;i++)a=run();
            \\[a,skip(8)||"x",skip(1)&&"y"].join(" / ")
        , "predicate-branch.js");
        try std.testing.expectEqualStrings("1,3,4,5,6,7,16,17,18,19,20,21,22,23 / true / false", result.bytes());
        if (counters) try std.testing.expect(e.stats.predicate_branches > 1500);
    }
}

test "finalizers follow promises and earlier timers, then run their own checkpoint" {
    const io = std.testing.io;
    var e = try Engine.init(std.testing.allocator, .{ .io = io, .track_rejections = true });
    defer e.deinit();
    var shell = Shell{ .started = std.Io.Clock.awake.now(io), .expose_gc = true };
    defer shell.deinit(&e);
    try shell.install(&e);
    _ = try e.eval(
        \\const log=[], r=new FinalizationRegistry(x=>{
        \\  log.push(x.name); gc(); Promise.resolve().then(()=>log.push("reaction"));
        \\});
        \\(function(){r.register({}, {name:"cleanup"})})();
        \\setTimeout(()=>log.push("earlier"),0);
        \\gc(); gc();
        \\Promise.resolve().then(()=>log.push("promise"));
        \\setTimeout(()=>log.push("later"),0);
    , "register.js");
    try std.testing.expectEqual(1, e.finalizers.items.len);
    try std.testing.expectEqualStrings("promise", (try e.eval("log.join()", "checkpoint.js")).bytes());
    try shell.runEvents(&e);
    try std.testing.expectEqualStrings("promise,earlier,cleanup,reaction,later", (try e.eval("log.join()", "events.js")).bytes());
    try std.testing.expectEqual(0, e.finalizers.items.len);
    try std.testing.expect(e.finalizer_deadline == null);
    try std.testing.expect(e.takeUnhandledRejection() == null);
}

test "finalization task is weak and an exception keeps remaining cells eligible" {
    var e = try Engine.init(std.testing.allocator, .{});
    defer e.deinit();
    _ = try e.eval(
        \\const log=[]; let r=new FinalizationRegistry(v=>{
        \\  log.push(v); if(log.length===1) throw new Error("first");
        \\});
        \\function add(){ r.register({},1); r.register({},2); }
        \\add();
    , "initial.js");
    try e.collect();
    try std.testing.expectError(error.Exception, e.drainJobs());
    _ = @import("promises.zig").takeException(&e);
    try std.testing.expectEqual(1, e.finalizers.items.len);
    try e.collect();
    try e.drainJobs();
    try std.testing.expectEqualStrings("1,2", (try e.eval("log.sort().join()", "recovered.js")).bytes());
    try std.testing.expectEqual(0, e.finalizers.items.len);
    _ = try e.eval("add()", "orphan.js");
    try e.collect();
    try std.testing.expectEqual(1, e.finalizers.items.len);
    e.defer_finalizers = true;
    _ = try e.eval("r=null", "drop.js");
    try e.collect();
    try std.testing.expectEqual(0, e.finalizers.items.len);
    try std.testing.expect(e.finalizer_deadline == null);
    try std.testing.expectEqualStrings("1,2", (try e.eval("log.join()", "ignored.js")).bytes());
}

test "finalizers can reenter collection, unregister other records and add a fresh target" {
    const io = std.testing.io;
    var e = try Engine.init(std.testing.allocator, .{ .io = io });
    defer e.deinit();
    var shell = Shell{ .started = std.Io.Clock.awake.now(io), .expose_gc = true };
    defer shell.deinit(&e);
    try shell.install(&e);
    _ = try e.eval(
        \\const token={}, log=[], r=new FinalizationRegistry(held=>{
        \\  log.push(held.n);
        \\  if(log.length===1) {
        \\    if(!r.unregister(token)) throw Error("missing registration");
        \\    (function(){r.register({}, {n:3}, token)})();
        \\    gc();
        \\    if(!held.n) throw Error("dead holdings");
        \\  }
        \\});
        \\(function(){r.register({},{n:1},token);r.register({},{n:2},token)})();
    , "nested.js");
    try e.collect();
    try shell.runEvents(&e);
    try std.testing.expectEqual(0, e.finalizers.items.len);
    const ok = try e.eval("log.length===2 && log[0]<=2 && log[1]===3 && !r.unregister(token)", "check.js");
    try std.testing.expect(ok.is(Value.yes));
}

test "minor GC ages nursery objects and preserves edges from old and newly promoted owners" {
    const Object = @import("heap.zig").Object;
    var e = try Engine.init(std.testing.allocator, .{});
    defer e.deinit();
    const owner = try e.eval("const old={};old", "old.js");
    try e.collect();
    try std.testing.expect(Object.from(owner).header.old);
    _ = try e.eval("old.child={}; void 0", "child.js");
    try e.requestCollection(true);
    const child = try e.get(owner, "child");
    try std.testing.expect(!Object.from(child).header.old);
    _ = try e.eval("old.child.grand={x:81}; old.fresh={x:5}; void 0", "new.js");
    try e.requestCollection(true);
    try std.testing.expect(Object.from(child).header.old);
    const grand = try e.get(child, "grand");
    const fresh = try e.get(owner, "fresh");
    try std.testing.expect(!Object.from(grand).header.old);
    try std.testing.expect(!Object.from(fresh).header.old);
    try e.requestCollection(true);
    try std.testing.expect(Object.from(grand).header.old);
    try std.testing.expect(Object.from(fresh).header.old);
    try std.testing.expectEqual(86, (try e.eval("old.child.grand.x+old.fresh.x", "result.js")).asNum());
    try std.testing.expectEqual(3, e.heap.minor_collections);
    e.gc_block += 1;
    try e.requestCollection(true);
    try e.collect();
    try e.requestCollection(true);
    e.gc_block -= 1;
    try e.completeCollection();
    try std.testing.expectEqual(3, e.heap.minor_collections);
    try std.testing.expectEqual(e.heap.live, e.heap.old_count);
    try std.testing.expect(!e.gc_requested and !e.minor_requested);
}

test "async GC is observable inside initial and resumed frames without dropping the owner" {
    const io = std.testing.io;
    for ([_]JitMode{ .off, .baseline, .auto, .optimized }) |mode| {
        if (!jit_supported and mode != .off) continue;
        var e = try Engine.init(std.testing.allocator, .{ .io = io, .jit = mode, .track_rejections = true, .dialect = .{ .d8 = true, .native_syntax = true } });
        defer e.deinit();
        var shell = Shell{ .started = std.Io.Clock.awake.now(io), .expose_gc = true };
        defer shell.deinit(&e);
        try shell.install(&e);
        _ = try e.eval(
            \\const log=[];
            \\async function f(arg) {
            \\  for(let i=0;i<2;i++){
            \\    let a={x:arg.x+i};
            \\    if(!%InYoungGeneration(a))throw Error("new");
            \\    gc({type:"minor"});
            \\    if(!%InYoungGeneration(a))throw Error("one");
            \\    gc({type:"minor"});
            \\    if(%InYoungGeneration(a))throw Error("two");
            \\    gc(); await 0; log.push(a.x);
            \\  }
            \\  return {get then(){ gc(); return undefined }, y:arg.x+2};
            \\}
            \\function* gen(x=(gc(),{n:9})) {
            \\  gc(); let a=yield x;
            \\  gc(); if(%InYoungGeneration(a))throw Error("generator"); return a.n;
            \\}
            \\const it=gen(); log.push(it.next().value.n,it.next({n:8}).value);
            \\f({x:4}).then(v=>log.push(v.y));
        , "frames.js");
        try shell.runEvents(&e);
        try std.testing.expect(e.takeUnhandledRejection() == null);
        try std.testing.expectEqual(4, e.heap.minor_collections);
        try std.testing.expectEqualStrings("9,8,4,5,6", (try e.eval("log.join()", "state.js")).bytes());
    }
}

test "developer allocation timeout schedules one collection and restores the requested interval" {
    var e = try Engine.init(std.testing.allocator, .{ .dialect = .{ .native_syntax = true }, .gc_interval = 257 });
    defer e.deinit();
    _ = try e.eval("%SetAllocationTimeout(17,1)", "next.js");
    const before = e.heap.collections;
    try std.testing.expectEqual(e.heap.live + 1, e.heap.threshold);
    _ = try e.object(.object, .ordinary);
    try std.testing.expect(e.needsSafepoint());
    try e.safepoint();
    try std.testing.expectEqual(before + 1, e.heap.collections);
    try std.testing.expectEqual(e.heap.live + 17, e.heap.threshold);
    _ = try e.eval("%SetAllocationTimeout(-1,0)", "reset.js");
    try std.testing.expectEqual(257, e.heap.target_interval);
    try std.testing.expectEqual(e.heap.live + 257, e.heap.threshold);
    const ok = try e.eval("try{%SetAllocationTimeout(2,1.5)}catch(e){e instanceof TypeError}", "invalid.js");
    try std.testing.expect(ok.is(Value.yes));
}

test "regexp diagnostic observes the executable prefix filter and leaves lastIndex alone" {
    for ([_]JitMode{ .off, .auto, .optimized }) |mode| {
        if (!jit_supported and mode != .off) continue;
        var e = try Engine.init(std.testing.allocator, .{ .jit = mode, .dialect = .{ .native_syntax = true } });
        defer e.deinit();
        const filter = try e.eval(
            \\const re=/(?<!x)[a-c]/y;
            \\re.lastIndex=1;
            \\[%RegexpTypeTag(re),%RegexpQuickCheckRejects(re,"z"),re.lastIndex,
            \\ %RegexpQuickCheckRejects(re,"a"), %RegexpQuickCheckRejects(re,"é"),
            \\ %RegexpQuickCheckRejects(/a/,"z"), %RegexpQuickCheckRejects(/^x?/,"z"),
            \\ %RegexpQuickCheckRejects(/^\u212a/iu,"K")].join();
        , "filter.js");
        try std.testing.expectEqualStrings("BYTECODE,true,1,false,false,false,false,false", filter.bytes());
        try std.testing.expectEqual(0, e.stats.regexp_rejections);
        const result = try e.eval(
            \\let out=[re.test("mz"),re.lastIndex]; re.lastIndex=1;
            \\out.push(re.test("ma"),re.lastIndex); out.join();
        , "execute.js");
        try std.testing.expectEqualStrings("false,0,true,2", result.bytes());
        if (mode != .off) try std.testing.expectEqual(1, e.stats.regexp_rejections);
        const error_checks = try e.eval(
            \\let count=0;
            \\try{%RegexpTypeTag({})}catch(e){count+=e instanceof TypeError}
            \\try{%RegexpQuickCheckRejects(re,1)}catch(e){count+=e instanceof TypeError}
            \\count
        , "errors.js");
        try std.testing.expectEqual(2, error_checks.asNum());
    }
}

test "precise sums consume numeric iterators once and retain exact integer and float totals" {
    for ([_]JitMode{ .off, .baseline, .auto, .optimized }) |mode| {
        if (!jit_supported and mode != .off) continue;
        var e = try Engine.init(std.testing.allocator, .{ .jit = mode });
        defer e.deinit();
        const value = try e.eval(
            \\const sum=Math.sumPrecise, results=[];
            \\const a=[-5,2**80,-(2**80),2.25], it=a.values();
            \\it.next(); results.push(sum(it),it.next().done,Object.is(sum(it),-0));
            \\results.push(sum(new Float64Array([1e308,1e308,-1e308]))===1e308,
            \\  Object.is(sum(new Float64Array([-0,-0])),-0),Object.is(sum(new Uint8Array(0)),-0),
            \\  sum(new Uint32Array([4294967295,4294967295,0])),
            \\  sum(new Int32Array([-2147483648,-2147483648,1])));
            \\const data=new Set([5,6,7]); data.delete(6);
            \\const entries=new Map([[0,7],[2,4]]); results.push(sum(data),sum(entries.keys()),sum(entries.values()));
            \\results.join();
        , "numeric.js");
        try std.testing.expectEqualStrings("2.25,true,true,true,true,true,8589934590,-4294967295,12,2,11", value.bytes());
        try std.testing.expectEqual(1, e.stats.array_sums);
        try std.testing.expectEqual(5, e.stats.view_sums);
        try std.testing.expectEqual(3, e.stats.collection_sums);
        const other = try e.eval(
            \\const calls=[], bad=[1,2,"bad",9].values();
            \\bad.return=function(){calls.push("close",this.next().value);throw 1};
            \\try{sum(bad)}catch(e){calls.push(e.name)}
            \\let changing=[1,2,3];
            \\Object.defineProperty(changing,1,{get(){calls.push("get");changing[2]=4;return 10}});
            \\calls.push(sum(changing));
            \\const input=new Uint16Array([5,6]);
            \\input[Symbol.iterator]=function*(){calls.push("custom");yield 15;yield 7};
            \\calls.push(sum(input));calls.join();
        , "observable.js");
        try std.testing.expectEqualStrings("close,9,TypeError,get,15,custom,22", other.bytes());
        try std.testing.expectEqual(1, e.stats.array_sums);
        try std.testing.expectEqual(5, e.stats.view_sums);
    }
}

test "precise sums honor the execution budget inside a typed view" {
    var e = try Engine.init(std.testing.allocator, .{ .fuel = 100 });
    defer e.deinit();
    try std.testing.expectError(error.ExecutionLimit, e.eval("Math.sumPrecise(new Uint32Array(8192))", "bounded.js"));
    try std.testing.expectEqual(0, e.stats.view_sums);
}

test "record copies preserve barriers, inherited setters and independent backing storage" {
    for ([_]JitMode{ .off, .baseline, .auto, .optimized }) |mode| {
        if (!jit_supported and mode != .off) continue;
        var e = try Engine.init(std.testing.allocator, .{ .jit = mode });
        defer e.deinit();
        _ = try e.eval("const old={}, small={x:2}; const clone=o=>({...o});", "prepare.js");
        try e.collect();
        const before = e.stats.record_copies;
        _ = try e.eval(
            \\const copy=clone(small);copy.x=8;
            \\Object.assign(old,{x:{n:4},b:2,c:3,d:4,e:5});
            \\const fresh=clone(old);fresh.x={n:42};fresh.e=7;void 0;
        , "clone.js");
        try std.testing.expectEqual(before + 3, e.stats.record_copies);
        try e.requestCollection(true);
        try e.requestCollection(true);
        const fields = try e.eval("[small.x,copy.x,old.x.n,old.e,fresh.x.n,fresh.e].join()", "verify.js");
        try std.testing.expectEqualStrings("2,8,4,5,42,7", fields.bytes());
        const start = e.stats.record_copies;
        const result = try e.eval(
            \\let calls=0;
            \\Object.defineProperty(Object.prototype,"observed",{configurable:true,set(v){
            \\    calls++;this.seen=v+this.earlier;
            \\}});
            \\const s={earlier:10,observed:2};
            \\const a=clone(s), b=Object.assign({},s);
            \\delete Object.prototype.observed;
            \\const m={["__proto__"]:{v:17}}, c=Object.assign({},m), d=clone(m);
            \\[calls,a.observed,b.seen,c.v,Object.hasOwn(c,"__proto__"),Object.hasOwn(d,"__proto__")].join()
        , "set.js");
        try std.testing.expectEqualStrings("1,2,12,17,false,true", result.bytes());
        try std.testing.expectEqual(start + 2, e.stats.record_copies);
    }
}

test "shared descriptor keys retain flags and trace values through freeze, deletion and extension" {
    const Object = @import("heap.zig").Object;
    for ([_]JitMode{ .off, .baseline, .auto, .optimized }) |mode| {
        if (!jit_supported and mode != .off) continue;
        var e = try Engine.init(std.testing.allocator, .{ .jit = mode, .threshold = 3, .dialect = .{ .native_syntax = true } });
        defer e.deinit();
        const record = try e.eval(
            \\const o={x:1,y:2,z:3,a:4,b:5,c:6};
            \\function write(o,k,v){"use strict";o[k]=v}
            \\function read(o,k){return o[k]}
            \\for(let i=0;i<200;i++){write(o,"x",i);if(read(o,"x")!==i)throw Error("store")}
            \\o;
        , "attrs.js");
        const obj = Object.from(record);
        const layout = obj.props.layout.?;
        try e.collect();
        _ = try e.eval(
            \\Object.defineProperty(o,"x",{writable:false});
            \\Object.defineProperty(o,"c",{value:{n:20}});
            \\Object.seal(o);
            \\let denied=0;
            \\try {write(o,"x",500)} catch(e){if(e instanceof TypeError)denied++}
            \\for(let i=0;i<300;i++)write(o,"y",i);
            \\Object.freeze(o);
            \\try {write(o,"y",501)} catch(e){if(e instanceof TypeError)denied++}
            \\const spread={...o};spread.x=11;spread.c={n:23}; void 0;
        , "seal.js");
        try std.testing.expect(obj.props.layout == null);
        try std.testing.expect(obj.props.sharedKeys() == layout);
        try std.testing.expect(obj.props.descriptions() != null);
        try e.requestCollection(true);
        try e.requestCollection(true);
        try e.collect();
        try std.testing.expect(e.heap.verifyObject(record));
        const result = try e.eval(
            \\[denied,o.x,o.y,o.c.n,spread.x,spread.c.n,Object.isFrozen(o),Object.isFrozen(spread),
            \\%HasFastProperties(o),%HaveSameMap(o,spread),%HaveSameMap(spread,{...spread})].join()
        , "verify.js");
        try std.testing.expectEqualStrings("2,199,299,20,11,23,true,false,true,false,true", result.bytes());
        const altered = try e.eval(
            \\const another={a:1,b:2,c:3,d:4,e:5};Object.defineProperty(another,"a",{writable:false});
            \\Object.defineProperty(another,"b",{enumerable:false});const filtered={...another};
            \\delete another.d;another.newKey=9;Object.defineProperty(another,"c",{get(){return this.newKey}});
            \\[Object.keys(filtered).join(""),Object.keys(another).join(""),another.c,another.a,
            \\ %HasFastProperties(another),%HeapObjectVerify(another)].join()
        , "dictionary.js");
        try std.testing.expectEqualStrings("acde,acenewKey,9,1,false,true", altered.bytes());
    }
}

test "heap object verification checks the live index, slot layout and immediate references" {
    const Object = @import("heap.zig").Object;
    var e = try Engine.init(std.testing.allocator, .{});
    defer e.deinit();
    const value = try e.eval("({some:[1,2,3],other:Symbol('x'),nested:{y:2}})", "inspect.js");
    try e.collect();
    const o = Object.from(value);
    try std.testing.expect(e.heap.verifyObject(value));
    const old = o.shape;
    o.shape = 0;
    const missed = e.heap.verifyObject(value);
    o.shape = old;
    try std.testing.expect(!missed);
    o.header.old = false;
    const young = e.heap.verifyObject(value);
    o.header.old = true;
    try std.testing.expect(!young);
    try std.testing.expect(e.heap.verifyObject(value));
}

test "developer private symbols do not leak through reflection or the prototype chain" {
    var e = try Engine.init(std.testing.allocator, .{ .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const result = try e.eval(
        \\const k=%CreatePrivateSymbol("x"), distinct=%CreatePrivateSymbol("x"), o={[k]:23,a:5};
        \\const d=Object.getOwnPropertyDescriptor(o,k); const inherited=Object.create(o);
        \\const out=[String(k),o[k],k in o,distinct in o,d.enumerable,d.writable,d.configurable,
        \\ Reflect.ownKeys(o),Object.getOwnPropertySymbols(o).length,Object.hasOwn({...o},k),
        \\ inherited[k]===undefined,k in inherited,%HeapObjectVerify(o)];
        \\o[k]=8;out.push(o[k],delete o[k],k in o); Object.freeze(o); o[k]=9;out.push(o[k]);
        \\out.join()
    , "symbols.js");
    try std.testing.expectEqualStrings("Symbol(x),23,true,false,false,true,true,a,0,false,true,false,true,8,true,false,9", result.bytes());
    try e.collect();
    try std.testing.expect((try e.eval("o[k]===9 && %HeapObjectVerify(o)", "retained.js")).is(Value.yes));
}

test "developer element diagnostics identify numeric contents, holes, accessors and mapped arguments" {
    var e = try Engine.init(std.testing.allocator, .{ .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const result = try e.eval(
        \\const a=[1,,3], log=[%HasHoleyElements(a),%HasSmiElements(a)];
        \\a[1]=0.5;log.push(%HasDoubleElements(a),%HasHoleyElements(a));
        \\a[0]={};log.push(%HasObjectElements(a),%HasDoubleElements(a));
        \\Object.defineProperty(a, "2",{get(){throw Error("observation invoked getter")}});
        \\log.push(%HasDictionaryElements(a));
        \\log.push(%HasSloppyArgumentsElements((function(x){return arguments})(9)));
        \\log.join();
    , "content.js");
    try std.testing.expectEqualStrings("true,true,true,true,true,false,true,true", result.bytes());
}

test "async stack trace option removes only asynchronous frames" {
    for ([_]bool{ false, true }) |enabled| {
        var e = try Engine.init(std.testing.allocator, .{ .dialect = .{ .d8 = true }, .async_stack_traces = enabled });
        defer e.deinit();
        _ = try e.eval(
            \\let text="";
            \\async function fail(){await 0;throw Error("stack")}
            \\async function parent(){await fail()}
            \\parent().catch(e=>{text=e.stack});
        , "async-stack.js");
        const stack = (try e.eval("text", "check.js")).bytes();
        try std.testing.expect(std.mem.find(u8, stack, "at fail ") != null);
        try std.testing.expectEqual(enabled, std.mem.find(u8, stack, "at async parent ") != null);
    }
}

test "inlined property guards share an exact receiver layout and recover on a shape change" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 6 });
    defer e.deinit();
    const result = try e.eval(
        \\function mix(p,q){return p.z+q.x+p.x+q.y+p.y}
        \\function call(p,q){return mix(p,q)}
        \\let small={x:1,y:2,z:4},wide={z:8,r:3,s:6,y:16,x:32,t:24};
        \\let sum=0;
        \\for(let i=0;i<200;i++)sum+=call(small,wide);
        \\let a=call({y:1,z:8,x:3},wide);
        \\let b=call(small,{x:2,y:4});
        \\let visits=0;
        \\Object.defineProperty(small,"x",{get(){visits++;return 9}});
        \\[sum,a,b,call(small,wide),visits].join()
    , "field-guard-reuse.js");
    try std.testing.expectEqualStrings("11000,60,13,63,1", result.bytes());
    try std.testing.expect(e.stats.shared_field_guards > 400);
}

test "inlined property guards preserve parent identity and checks on promoted stores" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 6 });
    defer e.deinit();
    _ = try e.eval(
        \\function update(p,q){p.x=q;p.y=p.z;return p.y}
        \\function put(p,q){return update(p,q)}
        \\let old={x:null,y:0,z:91};
        \\for(let i=0;i<150;i++)put(old,{k:i});
    , "guard-write.js");
    try e.collect();
    _ = try e.eval("put(old,{k:215})", "guard-old.js");
    try e.collect();
    const result = try e.eval(
        \\function nested(p){if(p.flag)return p.a.x+p.b.y+p.a.y+p.b.x;return 0}
        \\function dispatch(p){return nested(p)}
        \\let u={flag:true,a:{x:1,y:2},b:{x:4,y:8}},v=0;
        \\for(let i=0;i<200;i++)v+=dispatch(u);
        \\u.a={y:16,x:32};
        \\[old.x.k,old.y,v,dispatch(u)].join()
    , "guard-nested.js");
    try std.testing.expectEqualStrings("215,91,3000,60", result.bytes());
}

test "shared field checks recognize late layouts and preserve inline calls on mixed objects" {
    if (!jit_supported) return error.SkipZigTest;
    var engine = try Engine.init(std.testing.allocator, .{ .threshold = 6 });
    defer engine.deinit();
    _ = try engine.eval(
        \\function total(p){return p.x*p.y+p.z}
        \\function run(p){return total(p)}
        \\const a={x:1,y:2,z:4}, b={z:3,h:7,y:2,q:9,x:5}, c={y:7,x:8,z:9};
        \\for(let i=0;i<120;i++)run(a);
        \\run(b);run(c);
    , "first-layout.js");
    const inlines = engine.stats.inline_hits;
    const checks = engine.stats.shared_field_guards;
    const result = try engine.eval(
        \\let value=0;
        \\for(let i=0;i<110;i++) value+=run(a)+run(b)+run(c);
        \\value
    , "later-layouts.js");
    try std.testing.expectEqual(9240, result.asNum());
    try std.testing.expect(engine.stats.inline_hits >= inlines + 300);
    try std.testing.expect(engine.stats.shared_field_guards >= checks + 600);
}

test "cumulative integer loops narrow twice per step and reject observable or out of bounds loads" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer e.deinit();
    const result = try e.eval(
        \\function sum(a,i,n,x,y){do{x=(x+a[i++])|0;y=(y+x)|0}while(--n);return [x,y,i,n].join()}
        \\const z=new Uint8Array(1024).fill(255);
        \\sum(z,1,1023,21,27)
    , "prefix.js");
    try std.testing.expectEqualStrings("260886,133584390,1024,0", result.bytes());
    try std.testing.expectEqual(1, e.stats.cumulative_loops);
    try std.testing.expectEqual(1023, e.stats.cumulative_elements);
    const changed = try e.eval(
        \\let hits=0;
        \\const obj={get 0(){hits++;return 5},1:7};
        \\[sum(z,1022,3,1,3),sum(obj,0,2,0,0),sum(z,0,1,0.5,2),hits].join("/")
    , "prefix-fallback.js");
    try std.testing.expectEqualStrings("0,770,1025,0/12,17,2,0/255,257,1,0/1", changed.bytes());
    try std.testing.expectEqual(1, e.stats.cumulative_loops);
    var limited = try Engine.init(std.testing.allocator, .{ .jit = .optimized, .fuel = 200 });
    defer limited.deinit();
    try std.testing.expectError(error.ExecutionLimit, limited.eval(
        \\let x=0,y=0,n=1024,p=0,v=new Uint8Array(n);
        \\do{x=(x+v[p++])|0;y=(x+y)>>>0}while(--n);
    , "limited-prefix.js"));
    try std.testing.expectEqual(0, limited.stats.cumulative_loops);
}

test "cumulative integer loops guard constant local and inherited bounds" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer e.deinit();
    const result = try e.eval(
        \\function end(v,p,last){let x=0,y=0;for(;p<=last;p++){ x=(x+v[p])|0; y=(y+x)>>>0; } return [x,y,p,last].join()}
        \\function fixed(v,p){let x=0,y=0;while(p<5){ x=(v[p++]+x)|0; y=(x+y)|0; } return [x,y,p].join()}
        \\function lengthOf(v,p){let x=0,y=0;while(p<v.length){ x=(x+v[p++])|0; y=(y+x)|0; } return [x,y,p].join()}
        \\const data=new Uint8Array([1,2,3,4,5]);
        \\[end(data,1,4),fixed(data,0),lengthOf(data,1)].join("/")
    , "prefix-bounds.js");
    try std.testing.expectEqualStrings("14,30,5,4/15,35,5/14,30,5", result.bytes());
    try std.testing.expectEqual(3, e.stats.cumulative_loops);
    try std.testing.expectEqual(13, e.stats.cumulative_elements);
    const changed = try e.eval(
        \\let calls=0;
        \\Object.defineProperty(data,"length",{get(){calls++;return 3}});
        \\[lengthOf(data,0),calls,end(data,3,2),fixed(data,4)].join("/")
    , "prefix-separate-limit.js");
    try std.testing.expectEqualStrings("6,10,3/4/0,0,3,2/5,5,5", changed.bytes());
    try std.testing.expectEqual(4, e.stats.cumulative_loops);
}

test "integer projections avoid transient strings while preserving UTF-16 and checked method calls" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 3 });
    defer e.deinit();
    const answers = try e.eval(
        \\function width(i,s){return (i+s).length}
        \\function end(i,s){const t=s+i;return t.charCodeAt(t.length-1)}
        \\function cp(i,s){const t=i+s;return t.codePointAt(t.length-2)}
        \\function out(i){return (i+"x").charCodeAt(24)}
        \\function range(i){return (i+"x").codePointAt(24)}
        \\for(let i=0;i<40;i++){width(i,"x");end(i,"x");cp(i,"yz");out(i);range(i)}
        \\[width(-1073741824,"🌐"),end(347,"π"),cp(23,"🌐"),out(0),String(range(0))].join()
    , "projection.js");
    try std.testing.expectEqualStrings("13,55,127760,NaN,undefined", answers.bytes());
    try std.testing.expect(e.stats.integer_projections > 125);
    const hits = e.stats.integer_projections;
    const result = try e.eval(
        \\let calls = 0, keys = [];
        \\const save=String.prototype.charCodeAt;
        \\Object.defineProperty(String.prototype, "charCodeAt", {configurable:true,get(){
        \\  keys.push(String(this));return function(i){calls++;return String(this)+"/"+i}
        \\}});
        \\const r=end(123,"A");
        \\Object.defineProperty(String.prototype, "charCodeAt", {configurable:true,writable:true,value:save});
        \\[r,keys,calls].join()
    , "replace-character.js");
    try std.testing.expectEqualStrings("A123/3,A123,1", result.bytes());
    try std.testing.expectEqual(hits, e.stats.integer_projections);
}

test "integer projections prove all exits and reject escaping aliases" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 3 });
    defer e.deinit();
    const result = try e.eval(
        \\function loop(n){let sum=0;for(let i=0;i<n;i++){
        \\  const t="v"+i;sum+=t.charCodeAt(t.length-1)*(i+1)
        \\}return sum}
        \\loop(1024)===Array.from({length:1024},(_,i)=>(48+i%10)*(i+1)).reduce((a,b)=>a+b,0)
    , "non-escaping.js");
    try std.testing.expect(result.is(Value.yes));
    try std.testing.expect(e.stats.integer_projections > 900);
    const hits = e.stats.integer_projections;
    const escape = try e.eval(
        \\function branch(i,live){const t="A"+i;const n=t.charCodeAt(0);if(live)return t;return n}
        \\function closure(i){const t=i+"B";const n=t.length;return ()=>[t,n].join(":")}
        \\function viaEval(i){const t=i+"C";const n=t.length;return eval("t")}
        \\for(let i=0;i<50;i++){branch(i,false);closure(i)();viaEval(i)}
        \\[branch(100,true),closure(27)(),viaEval(-21)].join()
    , "escape.js");
    try std.testing.expectEqualStrings("A100,27B:3,-21C", escape.bytes());
    try std.testing.expectEqual(hits, e.stats.integer_projections);
}

test "function records retain captures and independent descriptors through collection and edits" {
    for ([_]JitMode{ .off, .auto, .optimized }) |mode| {
        var e = try Engine.init(std.testing.allocator, .{ .jit = mode, .threshold = 2, .gc_interval = 47 });
        defer e.deinit();
        const setup = try e.eval(
            \\function factory(i) {
            \\  let a={i}, b=2, c=3, d=4, j=5, k=6;
            \\  return [() => ++a.i + b + c + d, x => a.i + b + c + d + j + k + x]
            \\}
            \\const table=Array.from({length:150},(_,i)=>factory(i));
            \\function ordinary(a,b) { return a+b }
            \\function strict() { "use strict" }
            \\const own = f => Object.getOwnPropertyNames(f).join(",");
            \\const fn = table[0][0], other = table[1][0];
            \\[own(ordinary),own(strict),own(fn),ordinary.prototype.constructor===ordinary,fn(),table[0][1](5)].join("/")
        , "fn-shape.js");
        try std.testing.expectEqualStrings("length,name,arguments,caller,prototype/length,name,prototype/length,name/true/10/26", setup.bytes());
        try e.collect();
        const edited = try e.eval(
            \\for(let i=0;i<300;i++) { String(fn.name); String(fn.length); }
            \\Object.defineProperty(fn,"name",{get(){return this.label}});
            \\fn.label="first";delete fn.length;fn.length=9;
            \\Object.defineProperty(ordinary,"prototype",{value:{marker:11}});
            \\[fn.name,fn.length,own(fn),other.name,other.length,fn(),other(),new ordinary().marker].join("/")
        , "fn-shape-change.js");
        try std.testing.expectEqualStrings("first/0/name,label//0/11/11/11", edited.bytes());
        try e.collect();
        const after = try e.eval(
            \\let valid = true;
            \\for (let i=2;i<table.length;i++) {
            \\  const [small,large]=table[i];
            \\  valid &&= small()===i+10 && large(2)===i+23;
            \\}
            \\[valid,fn.name,table[1][1](3),Object.isFrozen(Object.freeze(strict))].join("/")
        , "fn-shape-gc.js");
        try std.testing.expectEqualStrings("true/first/25/true", after.bytes());
    }
}

test "d8 legacy function accessors use the receiver and ordinary prototype lookup" {
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 2, .dialect = .{ .d8 = true } });
    defer e.deinit();
    const value = try e.eval(
        \\function host(){return probe(5)}
        \\function probe(a){
        \\  a++;
        \\  return [probe.caller===host,probe.arguments[0]].join(":")
        \\}
        \\function get(f){return f.caller}
        \\const proto = Function.prototype;
        \\const desc = Object.getOwnPropertyDescriptor(proto,"caller");
        \\for(let i=0;i<50;i++){host();get(probe)}
        \\const answer = [host(),Object.hasOwn(probe,"caller"),Reflect.set(probe,"caller",4),String(get(probe))];
        \\Object.defineProperty(proto,"caller",{value:10,configurable:true});
        \\answer.push(get(probe));
        \\delete proto.caller;
        \\answer.push(String(get(probe)));
        \\Object.defineProperty(proto,"caller",desc);
        \\Object.defineProperty(probe,"caller",{value:32});
        \\answer.push(get(probe),String(desc.get.call(probe)));
        \\try{desc.set.call(()=>0,1)}catch(e){answer.push(e.name)}
        \\answer.join("/")
    , "d8-legacy.js");
    try std.testing.expectEqualStrings("true:6/false/true/null/10/undefined/32/null/TypeError", value.bytes());
}

test "d8 null access describes the key without running its conversion" {
    var e = try Engine.init(std.testing.allocator, .{ .jit = .optimized, .dialect = .{ .d8 = true } });
    defer e.deinit();
    const value = try e.eval(
        \\let hits=0, result=[];
        \\const key = {[Symbol.toPrimitive]() {hits++;return "y"}};
        \\try{null[key]}catch(e){result.push(e.message)}
        \\try{undefined[Symbol("C")]=1}catch(e){result.push(e.message)}
        \\try{delete null[key]}catch(e){result.push(e.message)}
        \\result.push(hits);
        \\result.join("/")
    , "d8-null.js");
    try std.testing.expectEqualStrings("Cannot read properties of null (reading '#<Object>')/Cannot set properties of undefined (setting 'Symbol(C)')/Cannot convert undefined or null to object/0", value.bytes());
}

test "native function records protect independent fields and migrate to ordered dictionaries" {
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 3, .gc_interval = 300 });
    defer e.deinit();
    const initial = try e.eval(
        \\const a=Math.abs, b=Math.floor;
        \\function info(f) {return [f.name,f.length,f(-2.7)].join(":")}
        \\for(let i=0;i<150;i++){info(a);info(b)}
        \\Object.defineProperty(a,"name",{value:{mark:7}});
        \\Object.defineProperty(b,"length",{get(){return this===b?9:77}});
        \\[a.name.mark,info(b),Object.getOwnPropertyNames(a)].join("/")
    , "native-shape.js");
    try std.testing.expectEqualStrings("7/floor:9:-3/length,name", initial.bytes());
    try e.collect();
    const replaced = try e.eval(
        \\a.self=a;a.tag={id:224};delete a.length;
        \\Object.defineProperty(a,"length",{value:17});
        \\[a.name.mark,a.self===a,Object.getOwnPropertyNames(a),a(-12),a.length].join("/")
    , "native-shape-change.js");
    try std.testing.expectEqualStrings("7/true/name,self,tag,length/12/17", replaced.bytes());
    try e.collect();
    const end = try e.eval(
        \\[a.tag.id,Object.isFrozen(Object.freeze(b)),info(b),a.name.mark].join("/")
    , "native-shape-after.js");
    try std.testing.expectEqualStrings("224/true/floor:9:-3/7", end.bytes());
}

test "developer allocation timeout evaluates the optional argument after both counts" {
    for ([_]JitMode{ .off, .auto, .optimized }) |mode| {
        if (!jit_supported and mode != .off) continue;
        var e = try Engine.init(std.testing.allocator, .{ .jit = mode, .dialect = .{ .native_syntax = true }, .gc_interval = 257 });
        defer e.deinit();
        const order = try e.eval(
            \\let calls = "";
            \\function record(s,v){calls += s; return v}
            \\%SetAllocationTimeout(record("a",43),record("b",0),record("c",true));
            \\try { %SetAllocationTimeout(7,0,(()=>{throw 17})()); }catch(x){calls+=x}
            \\calls
        , "third.js");
        try std.testing.expectEqualStrings("abc17", order.bytes());
        try std.testing.expectEqual(43, e.heap.target_interval);
    }
}

test "sparse storage uses the same gap policy after indexed store optimization" {
    for ([_]JitMode{ .off, .auto, .baseline, .optimized }) |mode| {
        if (!jit_supported and mode != .off) continue;
        var e = try Engine.init(std.testing.allocator, .{ .jit = mode, .dialect = .{ .native_syntax = true } });
        defer e.deinit();
        const result = try e.eval(
            \\function put(a,i){a[i]=i+7}
            \\const log=[];
            \\for(let i=0;i<200;i++)put([],i);
            \\for(const i of [1023,1024,16384,4294967294]){
            \\    const a=[]; put(a,i);
            \\    if(a.length!==i+1 || a[i]!==i+7 || (i-1 in a))throw Error("gap");
            \\    log.push(%HasDictionaryElements(a));
            \\    a.length=4;
            \\    if(i in a || a.length!==4) throw Error("shrink")
            \\}
            \\const b=new Array(4097); put(b,4096);
            \\log.push(%HasDictionaryElements(b), %HasDictionaryElements(new Array(0x4000000)));
            \\log.join()
        , "dense-gap.js");
        try std.testing.expectEqualStrings("false,true,true,true,false,true", result.bytes());
    }
}

test "layout inspection separates argument holes and accessor identities without invoking getters" {
    for ([_]JitMode{ .off, .auto, .optimized }) |mode| {
        if (!jit_supported and mode != .off) continue;
        var e = try Engine.init(std.testing.allocator, .{ .jit = mode, .dialect = .{ .native_syntax = true } });
        defer e.deinit();
        const result = try e.eval(
            \\function capture(x){return arguments}
            \\const aa=capture(1),ab=capture(2,3);
            \\const trace=[%HaveSameMap(aa,ab)];
            \\ab.length={}; trace.push(%HaveSameMap(aa,ab));
            \\delete ab[1]; trace.push(%HaveSameMap(aa,ab));
            \\delete aa[0]; trace.push(%HaveSameMap(aa,ab));
            \\const f=()=>{throw Error("getter")}, g=()=>{throw Error("getter")};
            \\const a={},b={},c={};
            \\for(const o of [a,b,c])Object.defineProperty(o,"v",{get:o===c?g:f,configurable:true});
            \\trace.push(%HaveSameMap(a,b),%HaveSameMap(b,c));
            \\Object.defineProperty(b,"v",{enumerable:true}); trace.push(%HaveSameMap(a,b));
            \\const one={k:1,77:"x"},two={k:2,120:"y"};
            \\trace.push(%HaveSameMap(one,two),%HaveSameMap(Object.preventExtensions(one),two));
            \\trace.push(%HaveSameMap(one,Object.preventExtensions(two)));
            \\const x=%OptimizeObjectForAddingMultipleProperties({},4);
            \\const y=%OptimizeObjectForAddingMultipleProperties({},4);
            \\x.a=2;y.b=4;trace.push(%HaveSameMap(x,y),%HaveSameMap(x,{a:2}));
            \\trace.join()
        , "layout.js");
        try std.testing.expectEqualStrings("true,true,false,true,true,false,false,true,false,true,true,false", result.bytes());
    }
}

test "bulk deletion carries the widest element kind across separated storage" {
    for ([_]JitMode{ .off, .auto, .optimized }) |mode| {
        if (!jit_supported and mode != .off) continue;
        var e = try Engine.init(std.testing.allocator, .{ .jit = mode, .dialect = .{ .native_syntax = true } });
        defer e.deinit();
        const result = try e.eval(
            \\function cut(a,n,x){return a.splice(0,n,x)}
            \\for(let i=0;i<75;i++)cut([1,2,3],1,i)
            \\const a=[1.25,2,3],b=cut(a,1,4),c=cut(a,0,8),d=cut(a,1,{n:1});
            \\const out=[%HasObjectElements(a),%HasDoubleElements(b),%HasDoubleElements(c),
            \\ %HasObjectElements(d),d[0],b[0],c.length,a[0].n];
            \\const large=[{},2,3,4,5,6],part=large.slice(1);
            \\out.push(%HasObjectElements(part),part.join("."),%HeapObjectVerify(large));
            \\out.join()
        , "splice-profile.js");
        try std.testing.expectEqualStrings("true,true,true,true,8,1.25,0,1,true,2.3.4.5.6,true", result.bytes());
    }
}

test "computed additions stop growing shared shape chains and preserve inherited setters" {
    for ([_]JitMode{ .off, .auto, .optimized }) |mode| {
        if (!jit_supported and mode != .off) continue;
        var e = try Engine.init(std.testing.allocator, .{ .jit = mode, .dialect = .{ .native_syntax = true } });
        defer e.deinit();
        const result = try e.eval(
            \\let hit=0;
            \\const obj=Object.create({set name19(x){hit=x}});
            \\function add(o,n){o["name"+n]=n}
            \\for(let i=0;i<20;i++)add(obj,i);
            \\const out=[hit,Object.hasOwn(obj,"name19"),%HasFastProperties(obj)];
            \\for(let i=20;i<80;i++)add(obj,i);
            \\out.push(%HasFastProperties(obj),obj.name18,obj.name20,obj.name79,Object.keys(obj).length);
            \\obj.name17={value:40};out.push(obj.name17.value,%HeapObjectVerify(obj));out.join()
        , "computed-layout.js");
        try std.testing.expectEqualStrings("19,false,true,false,18,20,79,79,40,true", result.bytes());
    }
}

test "inline constructor layouts protect all slots across widening and a minor collection" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4, .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    _ = try e.eval(
        \\function Item(a,b){this.a=a;this.b=b;this.c=5}
        \\Item.prototype=Object.prototype;
        \\function create(a,b){return new Item(a,b)}
        \\function store(o,v){o.b=v}
        \\const first=create(1,2);
        \\for(let i=0;i<100;i++)store(create(i,3),i);
        \\const same=%HaveSameMap(first,create(2,1)),plain=%HaveSameMap(first,{a:1,b:2,c:5});
    , "items.js");
    try e.requestCollection(true);
    try e.requestCollection(true);
    _ = try e.eval("store(first,{kept:71});const next=create(0.75,4);", "store.js");
    try e.requestCollection(true);
    const result = try e.eval("[same,plain,first.a,first.b.kept,first.c,next.a,%HeapObjectVerify(first)].join()", "young.js");
    try std.testing.expectEqualStrings("true,false,1,71,5,0.75,true", result.bytes());
    try std.testing.expect(e.stats.field_widenings > 0);
}

test "JSON tracks two recent layouts and keeps parsed records independent" {
    var e = try Engine.init(std.testing.allocator, .{});
    defer e.deinit();
    const result = try e.eval(
        \\const a = JSON.parse('{"id":10,"ok":true}');
        \\const b = JSON.parse('{"ok":true,"id":11}');
        \\a.id = 12;
        \\const c = JSON.parse('{"id":999999999,"ok":false}');
        \\[a.id,b.id,c.id,c.ok,Object.keys(c).join()].join()
    , "layouts.js");
    try std.testing.expectEqualStrings("12,11,999999999,false,id,ok", result.bytes());
    const hints = e.heap.shapes_table.?.json_recent[1];
    try std.testing.expect(hints.recent != null and hints.previous != null);
    try std.testing.expectEqualStrings("id", hints.recent.?.names[0]);
    try std.testing.expectEqualStrings("ok", hints.previous.?.names[0]);
    try e.collect();
    const record = try e.eval("JSON.parse('{\"ok\":false,\"id\":1000000000}')", "reuse.js");
    const obj = @import("heap.zig").Object.from(record);
    try std.testing.expect(obj.header.storage == .record);
    try std.testing.expectEqual(1000000000, obj.props.storage.slots[1].asNum());
}

test "JSON shorter cached prefixes use the final width for their layout" {
    var e = try Engine.init(std.testing.allocator, .{ .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const result = try e.eval(
        \\const [a,b,c,d]=JSON.parse('[{"a":1,"b":2,"c":3},{"a":1,"b":2},{"a":3,"b":4},{"a":5,"c":6}]');
        \\const pair=JSON.parse('{"a":1,"b":2}');
        \\[%HaveSameMap(b,{a:1,b:2}),%HaveSameMap(b,pair),%HaveSameMap(b,c),
        \\ %HaveSameMap(a,b),%HaveSameMap(c,d),c.b,d.c].join()
    , "prefix.js");
    try std.testing.expectEqualStrings("true,true,true,false,false,4,6", result.bytes());
}

test "JSON duplicate keys retain order and reviver source without changing adjacent layouts" {
    var e = try Engine.init(std.testing.allocator, .{ .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const result = try e.eval(
        \\let seen=[];
        \\const input='[{"a":1,"b":2},{"a":4,"b":3,"\\u0061":8},{"a":2,"b":4}]';
        \\const [a,b,c]=JSON.parse(input);
        \\JSON.parse(input,(k,v,ctx)=>{if(k==="a")seen.push(ctx.source);return v});
        \\[%HaveSameMap(a,b),%HaveSameMap(a,c),b.a,b.b,Object.keys(b).join(""),seen.join(".")].join()
    , "duplicate.js");
    try std.testing.expectEqualStrings("false,true,8,3,ab,1.8.2", result.bytes());
}

test "constructor descriptors survive independently of closures and expand on structural edits" {
    for ([_]JitMode{ .off, .auto, .optimized }) |mode| {
        if (!jit_supported and mode != .off) continue;
        var e = try Engine.init(std.testing.allocator, .{ .jit = mode, .threshold = 3, .gc_interval = 61, .dialect = .{ .native_syntax = true } });
        defer e.deinit();
        const proto = try e.eval(
            \\const keep=Array.from({length:150},(_,i)=>function F(){return i});
            \\const escaped=keep.map(f=>f.prototype);
            \\function read(o){return o.constructor}
            \\for(const p of escaped)if(read(p).prototype!==p)throw Error("prototype");
            \\escaped[0]
        , "prototype.js");
        const o = @import("heap.zig").Object.from(proto);
        try std.testing.expect(o.props.storage.dict.?.* == .single);
        try e.requestCollection(true);
        try e.requestCollection(true);
        const changed = try e.eval(
            \\const d=Object.getOwnPropertyDescriptor(escaped[0],"constructor");
            \\const desc=[d.configurable,d.writable,d.enumerable,d.value===keep[0]];
            \\for(let i=0;i<escaped.length;i++){
            \\    const p=escaped[i];
            \\    keep[i].prototype={changed:true};
            \\    switch(i%5){
            \\      case 0: p.constructor={i};break;
            \\      case 1: p.tag=11;break;
            \\      case 2: delete p.constructor;break;
            \\      case 3: Object.defineProperty(p,"constructor",{get(){return this.mark}});p.mark=9;break;
            \\      case 4: Object.freeze(p);break;
            \\    }
            \\}
            \\keep.length=0;
            \\desc.join()
        , "edit-prototype.js");
        try std.testing.expectEqualStrings("true,true,false,true", changed.bytes());
        try e.requestCollection(true);
        try e.collect();
        const after = try e.eval(
            \\for(let i=0;i<escaped.length;i++){
            \\    const p=escaped[i],c=read(p);
            \\    if(!%HeapObjectVerify(p))throw Error("invalid");
            \\    if(i%5===0 && c.i!==i)throw Error("young");
            \\    if(i%5===1 && (c()!==i || !c.prototype.changed))throw Error("closure");
            \\    if(i%5===2 && c!==Object)throw Error("delete");
            \\    if(i%5===3 && c!==9)throw Error("getter");
            \\    if(i%5===4 && (c()!==i || !Object.isFrozen(p)))throw Error("freeze");
            \\}
            \\Object.getOwnPropertyNames(escaped[1]).join()
        , "after.js");
        try std.testing.expectEqualStrings("constructor,tag", after.bytes());
    }
}

test "numeric layout versions share outgoing transitions after cache eviction" {
    const shapes = @import("shapes.zig");
    const a = std.testing.allocator;
    const table = try shapes.Table.init(a);
    defer table.deinit(a);
    const days = table.root.next("days").?;
    const wide = days.observe(0, Value.num(1.5));
    try std.testing.expect(wide.id != days.id);
    const hours = wide.next("hours").?;
    const minutes = wide.next("minutes").?;
    try std.testing.expect(hours != minutes);
    try std.testing.expect(wide.next("hours").? == hours);
    try std.testing.expect(days.next("hours").? == hours);
    try std.testing.expect(days.next("minutes").? == minutes);
    try std.testing.expectEqual(3, table.transitions.count());
}

test "numeric layout versions migrate old JSON and literal records without moving storage" {
    const mem = @import("heap.zig");
    const shapes = @import("shapes.zig");
    for ([_]JitMode{ .off, .auto, .optimized }) |mode| {
        if (!jit_supported and mode != .off) continue;
        var e = try Engine.init(std.testing.allocator, .{ .jit = mode, .dialect = .{ .native_syntax = true } });
        defer e.deinit();
        const rows = try e.eval(
            \\const rows=JSON.parse('[{"x1":1,"yy":1.5,"z1":2},{"x1":2,"yy":3,"z1":1},{"x1":3.5,"yy":3,"z1":1}]');
            \\const old=rows[1],wide=rows[2];rows
        , "rows.js");
        const data = mem.Object.from(rows).itemSlice();
        const first = mem.Object.from(data[0]);
        const old = mem.Object.from(data[1]);
        const wide = mem.Object.from(data[2]);
        try std.testing.expectEqual(first.shape, old.shape);
        try std.testing.expect(old.shape != wide.shape and shapes.inlineSlots(wide.shape));
        try std.testing.expect(old.props.layout.?.current() == wide.props.layout.?);
        const slots = old.props.storage.slots;
        const table = e.heap.shapes_table.?;
        try std.testing.expect(table.numericStore(wide.shape, 0));
        try std.testing.expect(table.numericStore(wide.shape, @sizeOf(Value)));
        try std.testing.expect(!table.numericStore(wide.shape, 2 * @sizeOf(Value)));
        const trace = try e.eval(
            \\const trace=[%HaveSameMap(old,wide),old.yy,%HaveSameMap(old,wide)];
            \\const more={x1:9,yy:3,z1:2};trace.push(%HaveSameMap(more,wide));
            \\old.x1=11;trace.push(wide.x1,old.x1,rows[0].yy,more.x1);trace.join()
        , "migrate.js");
        try std.testing.expectEqualStrings("false,3,true,true,3.5,11,1.5,9", trace.bytes());
        try std.testing.expectEqual(wide.shape, old.shape);
        try std.testing.expect(old.props.storage.slots == slots);
    }
}

test "numeric layout versions preserve the GC barrier in out of line fields" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 3, .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const v = try e.eval(
        \\function write(o,v){o.cost=v}
        \\function read(o){return o.cost}
        \\const data={aa:1,bb:2,cc:3,dd:4,ee:5,ff:6,gg:7,hh:8,cost:0.125};
        \\for(let i=0;i<260;i++){write(data,i+0.5); if(read(data)!==i+0.5)throw Error("numeric")}
        \\data
    , "wide-numeric.js");
    const obj = @import("heap.zig").Object.from(v);
    const off = 8 * @sizeOf(Value);
    try std.testing.expect(!@import("shapes.zig").inlineSlots(obj.shape));
    try std.testing.expect(e.heap.shapes_table.?.numericStore(obj.shape, off));
    try e.requestCollection(true);
    try e.requestCollection(true);
    try std.testing.expect(obj.header.old);
    _ = try e.eval("write(data,{id:415});", "reference.js");
    try e.requestCollection(true);
    try e.collect();
    const check = try e.eval("[data.aa,read(data).id,%HeapObjectVerify(data),Object.keys(data).join('.')].join()", "live.js");
    try std.testing.expectEqualStrings("1,415,true,aa.bb.cc.dd.ee.ff.gg.hh.cost", check.bytes());
    try std.testing.expect(!e.heap.shapes_table.?.numericStore(obj.shape, off));
    try std.testing.expect(e.stats.property_hits > 200);
}

test "numeric layout versions keep sealed constructor feedback separate" {
    var e = try Engine.init(std.testing.allocator, .{ .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const value = try e.eval(
        \\function A(){this.xx=10;this.yy=20;Object.seal(this)}
        \\function B(){this.xx=10;this.yy=20;Object.seal(this)}
        \\const a=new A,b=new A; a.yy=0.25; const c=new A;
        \\const t=[%HaveSameMap(a,b),%HaveSameMap(a,c),Object.isSealed(c)];
        \\const x=new B,y=new B; x.yy=1.5; t.push(%HaveSameMap(x,y));
        \\y.yy=0.5;b.yy=3;t.push(%HaveSameMap(x,y),%HaveSameMap(a,b));
        \\t.push(Reflect.deleteProperty(a,"xx"),a.xx,b.yy,c.yy,x.yy,y.yy);
        \\t.join()
    , "seal.js");
    try std.testing.expectEqualStrings("false,true,true,false,true,true,false,10,3,20,1.5,0.5", value.bytes());
}

test "sparse search handles the last possible array element without scanning the holes" {
    for ([_]JitMode{ .off, .baseline, .auto, .optimized }) |mode| {
        if (!jit_supported and mode != .off) continue;
        var e = try Engine.init(std.testing.allocator, .{ .jit = mode, .threshold = 3 });
        defer e.deinit();
        const result = try e.eval(
            \\const a=[1,2,3],ref={};
            \\const end=4294967294;
            \\a[end]=ref;
            \\a[end-9]=ref;
            \\a[3100000000]=NaN;
            \\a[2800000000]=-0;
            \\a[3200000000]=undefined;
            \\function first(x){return a.indexOf(x)}
            \\function last(x){return a.lastIndexOf(x)}
            \\function has(x){return a.includes(x)}
            \\for(let i=0;i<155;i++){
            \\   if(first(ref)!==end-9 || last(ref)!==end || !has(NaN))throw Error("wrong match")
            \\}
            \\const out=[first(-1),last(-1),first(0),first(NaN),last(undefined),has(undefined),a.includes(undefined,-1)];
            \\const b=Array(4294967295);
            \\out.push(b.lastIndexOf(undefined),b.includes(undefined),b.indexOf(0),b.includes(1));
            \\out.join()
        , "high-index.js");
        try std.testing.expectEqualStrings("-1,-1,2800000000,-1,3200000000,true,false,-1,true,-1,false", result.bytes());
        if (mode == .auto or mode == .optimized) try std.testing.expect(e.stats.inline_hits > 300);
    }
}

test "sparse search discards candidates at every getter and stops on holes only for includes" {
    for ([_]JitMode{ .off, .auto, .optimized }) |mode| {
        if (!jit_supported and mode != .off) continue;
        var e = try Engine.init(std.testing.allocator, .{ .jit = mode, .threshold = 3 });
        defer e.deinit();
        const answer = try e.eval(
            \\const log=[],out=[];
            \\function find(a,x){return a.indexOf(x)}
            \\function reverse(a,x){return a.lastIndexOf(x)}
            \\function includes(a,x){return a.includes(x)}
            \\for(let i=0;i<100;i++){find([1],1);reverse([1],1);includes([1],1)}
            \\const a=[10];a[3700000000]=7;
            \\Object.defineProperty(a,1200000000,{get(){log.push("a");a[1300000000]=7;return 0}});
            \\Object.defineProperty(a,3500000000,{get(){log.push("b");a[3200000000]=8;return 0}});
            \\out.push(find(a,7),reverse(a,8),includes(a,undefined));
            \\const b=[1,2,3];
            \\Object.defineProperty(b,0,{value:12,writable:false});
            \\Object.defineProperty(b,1,{get(){log.push("c");return 4}});
            \\out.push(includes(b,undefined));
            \\b.length=5;
            \\out.push(includes(b,undefined));
            \\delete b[0];
            \\out.push(includes(b,undefined),log.join(""));
            \\const c=[1,2,3];
            \\Object.defineProperty(c,0,{get(){c.length=1;return 0}});
            \\out.push(find(c,2),c.length);
            \\out.join()
        , "getters.js");
        try std.testing.expectEqualStrings("1300000000,3200000000,true,false,true,true,abcc,-1,1", answer.bytes());
    }
}

test "sparse search respects the embedder execution budget" {
    var e = try Engine.init(std.testing.allocator, .{ .fuel = 350 });
    defer e.deinit();
    try std.testing.expectError(error.ExecutionLimit, e.eval("const a=[];a[1000000]=2;a.indexOf(7)", "limited.js"));
}

test "strict array loops skip only complete unequal iterations and preserve exit counters" {
    if (!jit_supported) return error.SkipZigTest;
    for ([_]u64{ 0, 10000 }) |fuel| {
        var e = try Engine.init(std.testing.allocator, .{ .jit = .optimized, .fuel = fuel });
        defer e.deinit();
        const result = try e.eval(
            \\function post(a,v,n){while(n--){if(a[n]===v)break}return n}
            \\function pre(a,v,n){while(--n>=0){if(a[n]===v)break}return n}
            \\function down(a,v){for(let n=a.length-1;n>=0;--n){if(a[n]===v)return n}return -1}
            \\function up(a,v){for(let n=0;n<a.length;n++){if(a[n]===v)return n}return -1}
            \\function cap(a,v,len){let i=0;for(;i<len;++i){if(v===a[i])break}return i}
            \\const token={},a=[0,"s",,9n,NaN,token,9n,0];
            \\[post(a,undefined,8),pre(a,"s",8),down(a,token),up(a,9n),
            \\ cap(a,token,4),post(a,NaN,8),pre(a,77,8),down(a,NaN),up(a,NaN),
            \\ cap(a,undefined,7),down(a,-0),up(a,-0)].join()
        , "compare-loops.js");
        try std.testing.expectEqualStrings("2,1,5,3,4,-1,-1,-1,-1,2,7,0", result.bytes());
        try std.testing.expectEqual(@as(u64, if (fuel == 0) 10 else 0), e.stats.search_loops);
        try std.testing.expectEqual(@as(u64, if (fuel == 0) 54 else 0), e.stats.search_skipped);
        try std.testing.expectEqual(0, e.stats.fallbacks);
    }
}

test "strict array loops resume before a match changes the remaining array" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer e.deinit();
    const result = try e.eval(
        \\function scan(a,v,n){
        \\  while(n--) {
        \\    if(a[n]===v) {
        \\      log.push(n);
        \\      if(n===3) Object.defineProperty(a,1,{get(){log.push("get");this[0]=3;return 3}});
        \\    }
        \\  }
        \\  return n
        \\}
        \\const log=[],a=[0,1,2,3,4,5];
        \\log.push(scan(a,3,6));
        \\Object.defineProperty(Array.prototype,"2",{value:3,writable:true,configurable:true});
        \\try{log.push(scan([0,1,,4],3,4))}finally{delete Array.prototype[2]}
        \\log.join()
    , "match-resume.js");
    try std.testing.expectEqualStrings("3,get,1,0,-1,2,-1", result.bytes());
    try std.testing.expectEqual(1, e.stats.search_loops);
    try std.testing.expectEqual(2, e.stats.search_skipped);
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "strict array loops retain observable reads, temporal dead zones and captured cursors" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer e.deinit();
    const result = try e.eval(
        \\function left(a,v,n){while(n--){if(a[n]===v)return n}return -1}
        \\function loose(a,v,n){while(n--){if(a[n]==v)return n}return -1}
        \\function tdz(a,n){while(n--){if(a[n]===v)return n}let v=3}
        \\function captured(a,v,n){const read=()=>n;while(n--){if(a[n]===v)return read()}return read()}
        \\const log=[],a=[1,2,3,4,5,6];
        \\const p=new Proxy(a,{get(t,k){log.push(k);return t[k]}});
        \\log.push(left(p,3,6),captured(a,3,6));
        \\try{tdz(a,6)}catch(e){log.push(e.name)}
        \\log.push(loose(a,{valueOf(){log.push("coerce");return 5}},6));
        \\log.join()
    , "observable-loop.js");
    try std.testing.expectEqualStrings("5,4,3,2,2,2,ReferenceError,coerce,coerce,4", result.bytes());
    try std.testing.expectEqual(0, e.stats.search_loops);
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "BigInt formatting keeps octal and base 32 digits together across limb boundaries" {
    for ([_]JitMode{ .off, .optimized }) |mode| {
        if (!jit_supported and mode != .off) continue;
        var e = try Engine.init(std.testing.allocator, .{ .jit = mode });
        defer e.deinit();
        const result = try e.eval(
            \\let checked=0;
            \\for(const bits of [3,5]){
            \\  const base=2**bits,alphabet="0123456789abcdefghijklmnopqrstuv";
            \\  for(let k=0;k<326;k++){
            \\    const bit=1n<<BigInt(k);
            \\    const high=1<<(k%bits),tail=(k/bits)|0;
            \\    const one=alphabet[high]+"0".repeat(tail);
            \\    const mask=(high===1&&k!==0?"":alphabet[high-1])+alphabet[base-1].repeat(tail);
            \\    if(bit.toString(base)!==one || (-bit).toString(base)!=="-"+one ||
            \\       (bit-1n).toString(base)!==mask)throw Error("digit at "+k);
            \\    checked++;
            \\  }
            \\}
            \\checked
        , "digits.js");
        try std.testing.expectEqual(@as(f64, 652), result.asNum());
    }
}

test "shell value intrinsics preserve caller order, receiver and typed conversions" {
    for ([_]JitMode{ .off, .auto, .optimized }) |mode| {
        if (!jit_supported and mode != .off) continue;
        var e = try Engine.init(std.testing.allocator, .{ .jit = mode, .threshold = 2, .dialect = .{ .native_syntax = true } });
        defer e.deinit();
        const v = try e.eval(
            \\const effects=[], base={x:50}, tag=Symbol("tag");
            \\function echo(n,v){effects.push(n);return v}
            \\function add(a,b){return this.x+a+b}
            \\function pass(x){return %Call(add,base,x,2)}
            \\for(let i=0;i<100;i++)if(pass(i)!==52+i)throw Error("call");
            \\const a=%Call(echo(1,add),echo(2,base),echo(3,1),echo(4,2));
            \\const b=%Apply(add,base,{get 1(){effects.push(5);return 3},get 2(){effects.push(6);return 4}},1,2);
            \\const u=%GetUndetectable();
            \\globalThis.forward=function(a){return this===f?a:0};
            \\const f=%GetCallable("forward");
            \\const log=[a,b,effects.join(""),%ToName(tag)===tag,%ToLength(1.9),%ToLength(-2),
            \\  %ToString(23n),%ToNumber("9"),%GetProperty({[tag]:7},tag),%ConstructDouble(1072693248,0),
            \\  Number.isNaN(%ConstructDouble(0xffff0011,123)),Object.is(-0,%ConstructDouble(0x80000000,0)),
            \\  %IsJSReceiver(u),%IsArray(new Proxy([],{})),%IsArray([]),u==null,typeof u,u(),
            \\  %SymbolIsPrivate(tag),%SymbolIsPrivate(%CreatePrivateSymbol("tag")),f(8)];
            \\globalThis.forward=(a)=>a*3;log.push(f(3));log.join()
        , "shell-values.js");
        try std.testing.expectEqualStrings("53,57,123456,true,1,0,23,9,7,1,true,true,true,false,true,true,undefined,,false,true,8,9", v.bytes());
        try std.testing.expectError(error.SyntaxError, e.eval("%Call(1)", "few.js"));
        try std.testing.expectError(error.SyntaxError, e.eval("%Apply(1,2,3,4)", "few.js"));
        try std.testing.expectError(error.SyntaxError, e.eval("%Call(1,2,...[])", "spread.js"));
    }
}

test "compact descriptors keep symbols and accessor functions alive through resizing and conversion" {
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 2, .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const mem = @import("heap.zig");
    const value = try e.eval(
        \\const s=Symbol("s"), obj={a:1}, from=Symbol("from");
        \\function read(o){return o[s].x}
        \\obj[s]={x:23};
        \\for(let i=0;i<100;i++)if(read(obj)!==23)throw Error("value");
        \\for(let i=0;i<14;i++)obj[Symbol("r"+i)]={i};
        \\Object.defineProperty(obj,from,{get(){return this.a+9},enumerable:true});
        \\obj
    , "descriptor.js");
    const obj = mem.Object.from(value);
    try std.testing.expect(obj.props.compactRecord() != null);
    try std.testing.expectEqual(17, obj.props.count());
    try e.collect();
    const out = try e.eval(
        \\const keys=Object.getOwnPropertySymbols(obj);
        \\const log=[%HeapObjectVerify(obj),read(obj),obj[from],keys.length,obj[keys[9]].i];
        \\const copy={...obj};Object.freeze(copy);
        \\log.push(%HasFastProperties(copy),copy[from],Object.isFrozen(copy));
        \\for(let i=0;i<25;i++)obj["long"+i]=i;
        \\log.push(%HasFastProperties(obj));obj[s]={x:50};log.push(read(obj));
        \\delete obj[keys[3]];
        \\log.push(keys[3] in obj, Object.getOwnPropertySymbols(obj).length,%HeapObjectVerify(obj));log.join();
    , "converted.js");
    try std.testing.expectEqualStrings("true,23,10,16,8,true,10,true,false,50,false,15,true", out.bytes());
    try std.testing.expect(!obj.props.fast());
    try e.collect();
    try std.testing.expectEqual(@as(f64, 50), (try e.eval("read(obj)", "after.js")).asNum());
}

test "holey array diagnostics persist across truncation and distinguish packed pop" {
    for ([_]JitMode{ .off, .auto, .optimized }) |mode| {
        if (!jit_supported and mode != .off) continue;
        var e = try Engine.init(std.testing.allocator, .{ .jit = mode, .threshold = 3, .dialect = .{ .native_syntax = true } });
        defer e.deinit();
        const result = try e.eval(
            \\function one(n) {
            \\ const a=new Array(n);
            \\ for(let i=0;i<n;i++)a[i]=i;
            \\ const b=[{n}];b.pop();b.push({n});
            \\ const c=[];c[1]=1;delete c[1];c.length=0;
            \\ return [%HasHoleyElements(a),%HasHoleyElements(b),%HasPackedElements(b),
            \\   %HasHoleyElements(c),%HasHoleyElements(a.slice())].join()
            \\}
            \\for(let i=0;i<90;i++)if(one(i%7)!=="true,false,true,true,true")throw Error("shape");
            \\one(4)
        , "history.js");
        try std.testing.expectEqualStrings("true,false,true,true,true", result.bytes());
    }
}

test "shell async iterator adapters capture next and forward optional arguments without losing job order" {
    for ([_]JitMode{ .off, .baseline, .auto, .optimized }) |mode| {
        if (!jit_supported and mode != .off) continue;
        var e = try Engine.init(std.testing.allocator, .{ .jit = mode, .threshold = 2, .dialect = .{ .native_syntax = true } });
        defer e.deinit();
        const result = try e.eval(
            \\const log=[], sync={
            \\  get next() {log.push("get");return function(x){
            \\    log.push("args:"+arguments.length, this===sync); return {done:false,value:x};
            \\  }}
            \\};
            \\const it=%CreateAsyncFromSyncIterator(sync), proto=Object.getPrototypeOf(it);
            \\log.push(it[Symbol.asyncIterator]()===it, Object.prototype.toString.call(it));
            \\Object.defineProperty(sync,"next",{value:0});
            \\it.next().then(x=>log.push("a:"+x.value));
            \\it.next(Promise.resolve(42),100).then(x=>log.push("b:"+x.value));
            \\const p=Promise.resolve(9);
            \\it.return(p).then(x=>log.push("c:"+(x.value===p),x.done));
            \\%EnqueueMicrotask(()=>log.push("task"));
            \\%PerformMicrotaskCheckpoint();
            \\sync.return=function(){log.push("close:"+arguments.length);return {}};
            \\it.throw(7).catch(e=>log.push("throw:"+(e instanceof TypeError)));
            \\it.next(Promise.reject(8)).catch(e=>log.push("reject:"+e));
            \\%PerformMicrotaskCheckpoint();
            \\function* sequence(a){yield a}
            \\const g=sequence(1);
            \\log.push(%GeneratorGetFunction(g)===sequence,g.next().value,g.next().done,%GeneratorGetFunction(g)===sequence);
            \\log.join();
        , "adapter.js");
        try std.testing.expectEqualStrings("get,true,[object Async-from-Sync Iterator],args:0,true,args:1,true,c:true,true,task,a:undefined,b:42,close:0,args:1,true,throw:true,close:0,reject:8,true,1,true,true", result.bytes());
        try e.collect();
        const again = try e.eval(
            \\const errors=[];
            \\for(const method of ["next","throw","return"]) {
            \\  proto[method].call({}).catch(e=>errors.push(e instanceof TypeError));
            \\}
            \\%PerformMicrotaskCheckpoint();
            \\[errors.join(),%GeneratorGetFunction(g)===sequence,
            \\  Object.getPrototypeOf(%CreateAsyncFromSyncIterator({}))===proto].join();
        , "recheck.js");
        try std.testing.expectEqualStrings("true,true,true,true,true", again.bytes());
    }
}

test "a second typed condition can take continue without reentering the loop" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const result = try e.eval(
        \\function find(a,b,n,log) {
        \\    let i=0;
        \\    do {
        \\        if(a[i]!==0 || b[i]!==1) continue;
        \\        log.push(i);
        \\    } while(++i<n);
        \\    return i;
        \\}
        \\const a=new Uint8Array(64), b=new Int16Array(69).subarray(5), log=[];
        \\for(let i=0;i<90;i++)find(a,b,64,log);
        \\log.length
    , "two-conditions.js");
    try std.testing.expectEqual(0, result.asNum());
    try std.testing.expect(e.stats.state_shortcuts >= 64 * 40);
    try e.collect();
    const more = try e.eval(
        \\b[0]=b[12]=b[17]=b[21]=1; a[0]=1;
        \\find(a,b.subarray(0,20),64,log);
        \\let reads=0;
        \\find(a,{get 0(){throw Error("unreachable")},get 1(){++reads; return 1}},5,log);
        \\[reads,log].join("/")
    , "guard-exit.js");
    try std.testing.expectEqualStrings("1/12,17,1", more.bytes());
}

test "local integer loop entries reject fractional inputs, tags and negative zero" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const result = try e.eval(
        \\function sub(view,x,n) {
        \\    do { x -= view[--n] } while(n!==0);
        \\    return x;
        \\}
        \\const view=new Int32Array(48).subarray(8);
        \\for(let i=0;i<80;i++)sub(view,10,32);
        \\[sub(view,-2147483648,32),sub(view,2147483647,32)].join()
    , "signed-state.js");
    try std.testing.expectEqualStrings("-2147483648,2147483647", result.bytes());
    try std.testing.expect(e.stats.state_iterations >= 1024);
    const after = try e.eval(
        \\let calls=0;
        \\const x={valueOf(){++calls;return 3.5}};
        \\[1/sub(view,-0,32),sub(view,1.125,32),sub(view,2147483648,32),
        \\ sub(view,-2147483649,32),sub(view,NaN,32),sub(view,Infinity,32),
        \\ sub(view,x,32),calls,sub(view.subarray(0,3),5,4)].join()
    , "nonintegers.js");
    try std.testing.expectEqualStrings("-Infinity,1.125,2147483648,-2147483649,NaN,Infinity,3.5,1,NaN", after.bytes());
}

test "typed continue paths commit the correct prefix on a hit or short-circuit exit" {
    if (!jit_supported) return error.SkipZigTest;
    for ([_]JitMode{ .auto, .optimized }) |mode| {
        var e = try Engine.init(std.testing.allocator, .{ .jit = mode, .threshold = 3 });
        defer e.deinit();
        const v = try e.eval(
            \\function follow(bytes, links, cursor, n, log) {
            \\    let at, hits=0;
            \\    do {
            \\        at=cursor;
            \\        if(bytes[at+7]!==41 || bytes[at]!==47)continue;
            \\        log.push(at);
            \\        hits+=log.length;
            \\    } while((cursor=links[cursor & 255])>1 && --n!==0);
            \\    return [cursor,at,n,hits].join();
            \\}
            \\const bytes=new Uint8Array(256), links=new Uint16Array(256), log=[];
            \\for(let i=1;i<256;i++) links[i]=i-1;
            \\let out;
            \\for(let i=0;i<65;i++)out=follow(bytes,links,227,252,log);
            \\out
        , "walk.js");
        try std.testing.expectEqualStrings("1,2,27,0", v.bytes());
        try std.testing.expect(e.stats.state_shortcuts > 512);
        const prior = e.stats.state_shortcuts;
        const exits = e.stats.state_exits;
        try e.collect();
        const again = try e.eval(
            \\bytes[150]=47;bytes[157]=41;bytes[88]=41;
            \\[follow(bytes,links,227,252,log),follow(bytes,links,227,76,log),log.join()].join("/")
        , "hit.js");
        try std.testing.expectEqualStrings("1,2,27,1/151,152,0,0/150", again.bytes());
        try std.testing.expect(e.stats.state_shortcuts > prior);
        try std.testing.expect(e.stats.state_exits > exits);
        const short = try e.eval(
            \\[follow(bytes,links.subarray(0,210),227,252,log),
            \\ follow(bytes,links,150,1,log),log.join()].join("/")
        , "short.js");
        try std.testing.expectEqualStrings(",227,252,0/149,150,0,2/150,150", short.bytes());
        try std.testing.expectEqual(0, e.stats.fallbacks);
    }
}

test "array buffer detach keys guard transfer lists and survive collection independently of views" {
    for ([_]JitMode{ .off, .auto, .optimized }) |mode| {
        if (!jit_supported and mode != .off) continue;
        const io = std.testing.io;
        var machine = try Engine.init(std.testing.allocator, .{ .io = io, .jit = mode, .threshold = 2, .dialect = .{ .native_syntax = true } });
        defer machine.deinit();
        var shell = Shell{ .started = std.Io.Clock.awake.now(io) };
        defer shell.deinit(&machine);
        try shell.install(&machine);
        _ = try machine.eval(
            \\const b=new ArrayBuffer(32), u=new Uint8Array(b), log=[];
            \\function lock(){const key={id:42};%ArrayBufferSetDetachKey(b,key);return new WeakRef(key)}
            \\const keyref=lock();
            \\function get(i){return u[i]}
            \\u[0]=81;for(let i=0;i<120;++i)if(get(0)!==81)throw Error("read");
        , "key.js");
        machine.clearKeptObjects();
        try machine.collect();
        const result = try machine.eval(
            \\function failed(f){try{f();log.push(false)}catch(e){log.push(e instanceof TypeError)}}
            \\failed(()=>{%ArrayBufferDetach(b,{id:42})});
            \\failed(()=>b.transfer());
            \\failed(()=>{%ArrayBufferDetach(b)});
            \\log.push(get(0),keyref.deref().id);
            \\%ArrayBufferDetach(b,keyref.deref());
            \\failed(()=>{%ArrayBufferDetach(b,"wrong")});
            \\log.push(b.detached, u.byteLength, get(0)===undefined);
            \\const a=new ArrayBuffer(8), c=new ArrayBuffer(12);
            \\failed(()=>structuredClone({get x(){%ArrayBufferSetDetachKey(c,"x")}}, {transfer:[a,c]}));
            \\log.push(a.byteLength,c.byteLength);
            \\%ArrayBufferSetDetachKey(c,undefined);
            \\const copied=structuredClone([a,c],{transfer:[a,c]});
            \\log.push(a.detached,c.detached,copied[1].byteLength);
            \\const d=new ArrayBuffer(3);
            \\%ArrayBufferSetDetachKey(d,NaN);
            \\failed(()=>{%ArrayBufferDetach(d,NaN)});
            \\%ArrayBufferSetDetachKey(d,-0);%ArrayBufferDetach(d,0);
            \\log.push(d.detached);
            \\log.join()
        , "detach.js");
        try std.testing.expectEqualStrings("true,true,true,81,42,true,true,0,true,true,8,12,true,true,12,true,true", result.bytes());
    }
}

test "typed array range errors retain the constructor and avoid a second argument conversion" {
    var e = try Engine.init(std.testing.allocator, .{ .dialect = .{ .d8 = true, .native_syntax = true } });
    defer e.deinit();
    const v = try e.eval(
        \\const limit=%ArrayBufferMaxByteLength(), out=[];
        \\function attempt(f) {try{f()}catch(e){out.push(e.message,e.stack.split("\n")[1].trim())}}
        \\attempt(()=>new Float64Array(Math.floor(limit/8)+1));
        \\attempt(()=>new Uint32Array(new ArrayBuffer(17)));
        \\attempt(()=>new Int16Array(new ArrayBuffer(8),1));
        \\let n=0;
        \\try {new Uint8Array(new ArrayBuffer(4),0,{valueOf(){++n;return 5},toString(){throw Error("twice")}})}
        \\catch(e){out.push(n,e instanceof RangeError)}
        \\out.join("/")
    , "limits.js");
    const expected = try std.fmt.allocPrint(std.testing.allocator, "Invalid typed array length: {d}/at new Float64Array (<anonymous>)/byte length of Uint32Array should be a multiple of 4/at new Uint32Array (<anonymous>)/start offset of Int16Array should be a multiple of 2/at new Int16Array (<anonymous>)/1/true", .{@import("byte_storage.zig").limit / 8 + 1});
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, v.bytes());
}

test "integer state exits publish the last completed shift and masked store" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 4 });
    defer e.deinit();
    const warm = try e.eval(
        \\function fold(v,n,x) {
        \\    let i=0;
        \\    do {
        \\        x = (x + 128) ^ v[i];
        \\        x = (x << 33) | (x >>> 31);
        \\        x = ((x >> 1) ^ 65537) | 0;
        \\        v[i] = x & 511;
        \\    } while (++i < n);
        \\    return [x, i, v[0], v[63]].join();
        \\}
        \\const view=new Uint16Array(64);
        \\let last;
        \\for (let i=0; i<64; i++) last=fold(view,64,i-1701);
        \\last
    , "shifts.js");
    try std.testing.expectEqualStrings("-130533,64,448,27", warm.bytes());
    const before = e.stats.state_iterations;
    const exits = e.stats.state_exits;
    const resumed = try e.eval("fold(view,70,-100)", "bounds.js");
    try std.testing.expectEqualStrings("10822,70,477,326", resumed.bytes());
    try std.testing.expectEqual(64, e.stats.state_iterations - before);
    try std.testing.expect(e.stats.state_exits > exits);
}

test "integer state loops keep spilled and register results live through parallel updates" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4, .jit = .auto });
    defer e.deinit();
    const result = try e.eval(
        \\function fold(source, limit, dest, step) {
        \\    let a=0,b=1,c=2,d=3,e=4,f=5,g=6,h=7,j=8,k=9,l=10,m=11,i=0;
        \\    do {
        \\        a ^= source[i];
        \\        b = b+a | 0; c = c-b | 0;
        \\        d &= c; e |= d; f ^= e;
        \\        g = g << step; h = h >> step;
        \\        j = j >>> step; k = k + j | 0;
        \\        l ^= k; m = m + l | 0;
        \\        dest[i] = m + f;
        \\    } while (++i < limit);
        \\    return [a,b,c,d,e,f,g,h,j,k,l,m,i,dest[limit-1]].join();
        \\}
        \\const src=new Int32Array(270), dst=new Uint16Array(270);
        \\for(let i=0; i<src.length; i++)src[i]=i*i-889;
        \\let warm;for(let n=0;n<64;n++)warm=fold(src,256,dst,3);
        \\warm
    , "parallel.js");
    try std.testing.expectEqualStrings("14336,3315073,-214838590,0,6,5,0,0,0,10,10,1291,256,1296", result.bytes());
    try std.testing.expect(e.stats.state_iterations > 15000);
    try e.collect();
    const prior = e.stats.state_iterations;
    const after = try e.eval("fold(src,270,dst,1)", "longer.js");
    try std.testing.expectEqualStrings("15331,3941489,-266012672,0,6,5,0,0,0,16,8,4314,270,4319", after.bytes());
    try std.testing.expectEqual(270, e.stats.state_iterations - prior);
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "a deferred literal traces its program and creates one array in the record's realm" {
    const Object = @import("heap.zig").Object;
    var e = try Engine.init(std.testing.allocator, .{});
    defer e.deinit();
    const other = try e.createRealm();
    const main = e.enterRealm(other);
    // eval releases the compiled unit. Only the retained record needs
    // the array constants after the next major collection.
    const value = try e.eval(
        \\(function() {
        \\  function make(i) { return {ref:{id:i}, data:[1,2,3,,5,'six']} }
        \\  make(0);
        \\  return make(7);
        \\})()
    , "arrays.js");
    try e.retain(value);
    defer e.release(value);
    _ = e.enterRealm(main);
    _ = try e.eval("0", "main.js");
    try e.collect();
    const record = Object.from(value);
    try std.testing.expect(record.header.old and record.deferredArray());
    try std.testing.expect(e.heap.verifyObject(value));
    try std.testing.expect(record.props.get("data").?.value.is(Value.empty));
    try std.testing.expect(record.props.get("ref").?.value.isObject());
    const array = try e.get(value, "data");
    try std.testing.expect(e.realm == main and !record.deferredArray());
    const obj = Object.from(array);
    try std.testing.expect(obj.realm == other and obj.proto.is(other.proto(.array)));
    try std.testing.expect(obj.elementStorage() == .constants);
    try e.requestCollection(true);
    try std.testing.expect(!obj.header.old);
    try std.testing.expect((try e.get(value, "data")).is(array));
    try e.requestCollection(true);
    try std.testing.expect(obj.header.old);
    try std.testing.expect((try e.get(value, "data")).is(array));
    try std.testing.expect((try e.get(try e.get(value, "ref"), "id")).is(Value.int(7)));
    try std.testing.expect(obj.itemSlice()[3].is(Value.empty));
    try std.testing.expectEqualStrings("six", obj.itemSlice()[5].bytes());
    try e.collect();
    try std.testing.expectEqualStrings("six", (try e.get(array, "5")).bytes());
}

test "limited heaps allocate nested constant arrays at their original instruction" {
    const Object = @import("heap.zig").Object;
    var e = try Engine.init(std.testing.allocator, .{ .max_heap_bytes = 16 * 1024 * 1024 });
    defer e.deinit();
    const value = try e.eval("function make(){return {xs:[1,2,3,4,5]}} make(); make()", "limit.js");
    const obj = Object.from(value);
    try std.testing.expect(!obj.deferredArray() and obj.props.get("xs").?.value.isObject());
}

test "an old function creates its prototype once in its own realm" {
    const Object = @import("heap.zig").Object;
    var e = try Engine.init(std.testing.allocator, .{});
    defer e.deinit();
    const other = try e.createRealm();
    const main = e.enterRealm(other);
    const f = try e.eval("function F(x) { this.x = x } F", "other.js");
    _ = e.enterRealm(main);
    try e.collect();
    try std.testing.expect(Object.from(f).header.old);
    try std.testing.expect(Object.from(f).props.get("prototype").?.value.is(Value.empty));
    const proto = try e.get(f, "prototype");
    try std.testing.expect(e.realm == main);
    try std.testing.expect(Object.from(proto).realm == other);
    try std.testing.expect(Object.from(proto).proto.is(other.proto(.object)));
    try e.requestCollection(true);
    try std.testing.expect(!Object.from(proto).header.old);
    try std.testing.expect((try e.get(f, "prototype")).is(proto));
    try e.requestCollection(true);
    try std.testing.expect(Object.from(proto).header.old);
    try std.testing.expect((try e.get(f, "prototype")).is(proto));
    try e.collect();
    try std.testing.expect((try e.get(proto, "constructor")).is(f));
    try std.testing.expect(Object.from(try e.construct(f, &.{Value.int(7)}, f)).proto.is(proto));
}

test "limited heaps account for a function prototype on creation" {
    const Object = @import("heap.zig").Object;
    var e = try Engine.init(std.testing.allocator, .{ .max_heap_bytes = 16 * 1024 * 1024 });
    defer e.deinit();
    const f = try e.eval("function F() {} F", "limited.js");
    try std.testing.expect(Object.from(f).props.get("prototype").?.value.isObject());
}

test "remembered set recovers after allocation failure across realms and explicit minors" {
    const Object = @import("heap.zig").Object;
    var e = try Engine.init(std.testing.allocator, .{});
    defer e.deinit();
    const other = try e.createRealm();
    const first = try e.eval("var box = {child:null}; box", "main.js");
    const main = e.enterRealm(other);
    const second = try e.eval("var box = {child:null}; box", "second.js");
    _ = e.enterRealm(main);
    try e.collect();
    const set = main.remembered;
    try std.testing.expectEqual(other.remembered, set);
    try std.testing.expect(Object.from(first).flags.clean and Object.from(second).flags.clean);

    // Exercise a failed first append without failing the collector's own
    // work queue. Existing entries must be rebuilt by the fallback scan.
    var fail = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    set.deinit();
    set.* = .{ .allocator = fail.allocator() };
    const child = try e.object(.object, .ordinary);
    try e.put(child, "payload", Value.int(43));
    try e.set(first, "child", child);
    try e.set(second, "child", child);
    try std.testing.expect(set.overflow);
    try e.requestCollection(true);
    try std.testing.expect(set.overflow);
    try std.testing.expect(!Object.from(child).header.old);
    set.allocator = std.testing.allocator;
    try e.requestCollection(true);
    try std.testing.expect(!set.overflow);
    try std.testing.expect(Object.from(child).header.old);
    try std.testing.expect((try e.get(first, "child")).is(child));
    try std.testing.expect((try e.get(second, "child")).is(child));
    try std.testing.expectEqual(@as(f64, 43), (try e.get(child, "payload")).asNum());

    e.heap.threshold = e.heap.live;
    try e.safepoint();
    try std.testing.expect((try e.get(first, "child")).is(child));
    try e.collect();
    try std.testing.expect(Object.from(first).flags.clean and Object.from(second).flags.clean);
    const count = set.owners.items.len;
    for (0..100) |i| try e.set(first, "child", Value.int(i));
    try std.testing.expectEqual(count + 1, set.owners.items.len);
    try e.collect();
    try std.testing.expect((try e.get(second, "child")).is(child));
}

test "conditional repeated reads reuse plain data and replay getters only on a miss" {
    if (!jit_supported) return;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 5 });
    defer e.deinit();
    const start = try e.eval(
        \\function read(o) { if (o.key != null) return o.key; return 0 }
        \\let subject = {key:5};
        \\let [indirect,replace]=(function(o) {
        \\    return [function(){if (o.key != null) return o.key; return 0},v=>{o=v}];
        \\})(subject);
        \\let sum = 0;
        \\for (let i=0;i<180;++i) sum += read.call(null,subject)+indirect.call(null);
        \\sum;
    , "reuse.js");
    try std.testing.expectEqual(@as(f64, 1800), start.asNum());
    try std.testing.expect(e.stats.reused_reads >= 2);
    const result = try e.eval(
        \\let count=0, getter = {get key(){return ++count}};
        \\let v = read.call(null, getter);
        \\const proxy=new Proxy({key:0},{get(){++count; return undefined}});
        \\let other = read.call(null,proxy);
        \\replace({get key(){ ++count; replace({key:55});return 1 }});
        \\[v,other,indirect.call(null),count].join(",");
    , "miss.js");
    try std.testing.expectEqualStrings("2,0,55,4", result.bytes());
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "conditional field reuse keeps the accumulator when reloading the receiver" {
    if (!jit_supported) return;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 5 });
    defer e.deinit();
    const result = try e.eval(
        \\function accumulate(rows,n){
        \\    let total=0;
        \\    for (let i=0;i<n;++i) {
        \\        const o=rows[i&3];
        \\        if(o.value!=null) total+=o.value.amount;
        \\        if(o.count) total+=o.count;
        \\    }
        \\    return total;
        \\}
        \\let a = [{value:{amount:4},count:3},{value:null,count:0},{value:{amount:1},count:0},{value:null,count:2}];
        \\for (let i=0;i<30;++i) accumulate(a,40);
        \\const before=accumulate(a,400);
        \\let seen=0;
        \\a[1]={get value(){return {amount: ++seen}},get count(){return ++seen}};
        \\[before,accumulate(a,4),seen].join("/");
    , "repeated-field.js");
    try std.testing.expectEqualStrings("1000/16/4", result.bytes());
    try std.testing.expect(e.stats.reused_reads >= 2);
    try std.testing.expectEqual(0, e.stats.fallbacks);
}

test "atomics waiter inspection distinguishes byte offsets and unresolved wakeups" {
    for ([_]JitMode{ .off, .baseline, .auto, .optimized }) |mode| {
        if (!jit_supported and mode != .off) continue;
        var e = try Engine.init(std.testing.allocator, .{
            .io = std.testing.io,
            .jit = mode,
            .threshold = 2,
            .can_block = false,
            .dialect = .{ .d8 = true, .native_syntax = true },
        });
        defer e.deinit();
        const before = try e.eval(
            \\let sab=new SharedArrayBuffer(32), a=new Int32Array(sab), b=new Int32Array(sab,8);
            \\let log=[];
            \\function count(v,i){return %AtomicsNumWaitersForTesting(v,i)+":"+%AtomicsNumUnresolvedAsyncPromisesForTesting(v,i)}
            \\%SetAllowAtomicsWait(true);
            \\try {Atomics.wait(a,0,0,0)} catch(e){log.push(e.name)}
            \\for(let i=0;i<4;i++) Atomics.waitAsync(a,2,0).value.then(x=>log.push(i+x));
            \\Atomics.waitAsync(b,1,0).value.then(x=>log.push("b"+x));
            \\log.push(count(b,0),count(b,1),Atomics.notify(b,0,3),count(a,2),
            \\  Atomics.notify(a,3),count(b,1),count(a,0));
            \\log.join(",");
        , "inspect.js");
        try std.testing.expectEqualStrings("TypeError,4:0,1:0,3,1:3,1,0:1,0:0", before.bytes());
        try e.collect();
        const after = try e.eval(
            \\[log.slice(-4).join(),count(b,0),count(b,1),Atomics.notify(a,2),count(b,0)].join("/");
        , "resolved.js");
        try std.testing.expectEqualStrings("0ok,1ok,2ok,bok/1:0/0:0/1/0:1", after.bytes());
        try std.testing.expectEqual(0, e.waiters.items.len);
    }
}

test "pending atomics notifications unlink on engine shutdown" {
    var e = try Engine.init(std.testing.allocator, .{ .io = std.testing.io });
    defer e.deinit();
    _ = e.eval(
        \\const a=new Int32Array(new SharedArrayBuffer(8));
        \\for(let i=0;i<10;i++)Atomics.waitAsync(a,0,0);
        \\Atomics.notify(a,0,8);
        \\throw 1;
    , "abort.js") catch |err| {
        try std.testing.expectEqual(error.Exception, err);
        try std.testing.expectEqual(10, e.waiters.items.len);
        return;
    };
    return error.ExpectedThrow;
}

test "atomics checkpoints drain promise chains before ordered notifications across blocks" {
    for ([_]JitMode{ .off, .baseline, .auto, .optimized }) |mode| {
        if (!jit_supported and mode != .off) continue;
        var e = try Engine.init(std.testing.allocator, .{
            .io = std.testing.io,
            .jit = mode,
            .dialect = .{ .d8 = true, .native_syntax = true },
        });
        defer e.deinit();
        const before = try e.eval(
            \\const a=new Int32Array(new SharedArrayBuffer(8)), b=new Int32Array(new SharedArrayBuffer(8)), log=[];
            \\function queue(view,i,label) {
            \\  Atomics.waitAsync(view,i,0).value.then(v=>{
            \\    log.push(label+v);
            \\    Promise.resolve().then(()=>log.push("after-"+label));
            \\  });
            \\}
            \\queue(a,0,"a");queue(b,1,"b");queue(a,1,"c");queue(b,1,"d");
            \\Atomics.notify(a,1);Atomics.notify(b,1);Atomics.notify(a,0);
            \\Promise.resolve().then(()=>log.push("first")).then(()=>log.push("second"));
            \\%PerformMicrotaskCheckpoint();
            \\log.push(%AtomicsNumUnresolvedAsyncPromisesForTesting(b,1));
            \\Promise.resolve().then(()=>log.push("third")).then(()=>log.push("fourth"));
            \\log.join();
        , "checkpoint.js");
        try std.testing.expectEqualStrings("first,second,2", before.bytes());
        const result = try e.eval("log.join()", "after-checkpoint.js");
        try std.testing.expectEqualStrings("first,second,2,third,fourth,cok,bok,dok,aok,after-c,after-b,after-d,after-a", result.bytes());
        try std.testing.expectEqual(0, e.waiters.items.len);
    }
}

test "atomics timeout tasks run in deadline order and allow reactions to notify the next waiter" {
    var e = try Engine.init(std.testing.allocator, .{ .io = std.testing.io });
    defer e.deinit();
    _ = try e.eval(
        \\const a=new Int32Array(new SharedArrayBuffer(16)), log=[];
        \\for (let i=0;i<4;i++) {
        \\  Atomics.waitAsync(a,i,0).value.then(v=>{
        \\    log.push(i+v);
        \\    if (i===1) Promise.resolve().then(()=>log.push("wake"+Atomics.notify(a,2)));
        \\  });
        \\}
    , "timers.js");
    // Simulate expiration in the middle of a long script without relying
    // on a particular machine's wall clock, JIT speed or timer resolution.
    try std.testing.expectEqual(4, e.waiters.items.len);
    for ([_]i96{ -1, -3, -2, -4 }, 0..) |deadline, i| e.waiters.items[i].deadline = deadline;
    _ = try e.eval("log.push(Atomics.notify(a,3))", "notify.js");
    const result = try e.eval("log.join()", "after-timeouts.js");
    try std.testing.expectEqualStrings("1,3ok,1timed-out,wake1,2ok,0timed-out", result.bytes());
    try std.testing.expectEqual(0, e.waiters.items.len);
}

test "d8 timers are posted in order around batched atomics notifications" {
    var e = try Engine.init(std.testing.allocator, .{
        .io = std.testing.io,
        .dialect = .{ .d8 = true, .native_syntax = true },
    });
    defer e.deinit();
    var shell = Shell{ .started = std.Io.Clock.awake.now(std.testing.io) };
    defer shell.deinit(&e);
    try shell.install(&e);
    const handles = try e.eval(
        \\const log=[], view=new Int32Array(new SharedArrayBuffer(16));
        \\for(let i=0;i<3;i++) Atomics.waitAsync(view,i,0).value.then(v=>log.push(i+v));
        \\const fail={valueOf(){throw "coerced"}};
        \\const t=setTimeout(function(){"use strict";log.push("first"+arguments.length+(this===undefined))},fail,1);
        \\clearTimeout(fail);clearTimeout(String(t));
        \\Atomics.notify(view,2);
        \\setTimeout(()=>log.push("between"),200);
        \\Atomics.notify(view,0);
        \\setTimeout(()=>log.push("last"),0);
        \\const canceled=requestAnimationFrame(()=>log.push("cancelled"));
        \\cancelAnimationFrame(canceled);
        \\const r=setInterval(function(){log.push("repeat"+arguments.length); clearTimeout(r)},fail,1);
        \\requestAnimationFrame(t=>log.push("frame"+typeof t));
        \\Promise.resolve().then(()=>{log.push("promise");Atomics.notify(view,1)});
        \\[t,setTimeout.length,setInterval.length,clearTimeout.length,clearInterval.length,
        \\ setTimeout(),setInterval(false),requestAnimationFrame(null)].join();
    , "d8-schedule.js");
    try std.testing.expectEqualStrings("1,0,0,0,0,0,0,0", handles.bytes());
    try e.collect();
    try std.testing.expectEqualStrings("promise", (try e.eval("log.join()", "microtasks.js")).bytes());
    try shell.runEvents(&e);
    try std.testing.expectEqualStrings("promise,first0true,2ok,0ok,1ok,between,last,repeat0,framenumber", (try e.eval("log.join()", "events.js")).bytes());
    try std.testing.expectEqual(0, e.waiters.items.len);
}

test "grouped reads preserve argument packing and resume each observable lookup on a layout miss" {
    if (!jit_supported) return error.SkipZigTest;
    for ([_]bool{ false, true }) |counters| {
        var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 4, .inline_counters = counters });
        defer e.deinit();
        const hot = try e.eval(
            \\function encode(x,y,z,w,last){return [x,y,z,w,last].join("/")}
            \\function unpack(p){return encode(p.x,p.y,p.z,p.w,p.last)}
            \\function pair(p){return p.x+p.y}
            \\function receive(){return encode(this.x,this.y,this.z,this.w,this.last)}
            \\const point={x:3,y:5,z:7,w:11,last:13}, short={x:1,y:2};
            \\for(let i=0;i<80;i++){
            \\  if (unpack(point)!=="3/5/7/11/13" || Reflect.apply(pair,null,[short])!==3 || receive.call(point)!=="3/5/7/11/13") throw i;
            \\}
            \\unpack(point);
        , "grouped-hot.js");
        try std.testing.expectEqualStrings("3/5/7/11/13", hot.bytes());
        try std.testing.expect(e.stats.grouped_reads >= 9);
        try e.collect();
        const cold = try e.eval(
            \\const log=[];
            \\const traced=new Proxy(point,{get(o,k){log.push(k);if(k==="z")throw 17; return o[k]}});
            \\try {unpack(traced)}catch(e){log.push(e)}
            \\const changed={get x(){log.push("once");this.y=8;return 1},y:2,z:3,w:4,last:5};
            \\log.push(unpack(changed));
            \\Object.defineProperty(point,"y",{get(){this.w=19;return 23}});
            \\log.push(receive.call(point));
            \\log.join();
        , "grouped-miss.js");
        try std.testing.expectEqualStrings("x,y,z,17,once,1/8/3/4/5,3/23/7/19/13", cold.bytes());
        try std.testing.expectEqual(0, e.stats.fallbacks);
    }
}

test "d8 skips the ordinary error target and empty intermediate super frames" {
    for ([_]JitMode{ .off, .auto, .optimized }) |mode| {
        if (!jit_supported and mode != .off) continue;
        var e = try Engine.init(std.testing.allocator, .{ .jit = mode, .dialect = .{ .d8 = true } });
        defer e.deinit();
        const frames = try e.eval(
            \\const log=[];
            \\Error.prepareStackTrace=(_,sites)=>sites.map(s=>s.getFunctionName()||"-").join("/");
            \\class Root extends Error {}
            \\class Named extends Root { constructor(){super()} }
            \\function Other(){}
            \\function test(){
            \\  log.push(new Root().stack, new Named().stack, Reflect.construct(Error,[],Other).stack);
            \\  log.push(new (new Proxy(Named,{}))().stack);
            \\}
            \\test();
            \\class Parent {constructor(){log.push(new Error().stack)}}
            \\class Middle extends Parent {}
            \\class Last extends Middle {}
            \\class Field extends Middle {field=0}
            \\class Child extends Field {}
            \\new Last();new Child();
            \\log.join();
        , "constructors.js");
        try std.testing.expectEqualStrings("test/-,test/-,,Named/test/-,Parent/Last/-,Parent/Field/Child/-", frames.bytes());
    }
}

test "d8 immutable buffers require the flag and regular scripts keep the feature" {
    for ([_]bool{ false, true, true }, [_]bool{ false, false, true }) |d8, enabled| {
        var e = try Engine.init(std.testing.allocator, .{ .dialect = .{ .d8 = d8, .immutable_arraybuffer = enabled } });
        defer e.deinit();
        const result = try e.eval(
            \\const names=["transferToImmutable","sliceToImmutable","immutable"];
            \\names.map(k=>Object.hasOwn(ArrayBuffer.prototype,k)).join();
        , "immutable.js");
        try std.testing.expectEqualStrings(if (d8 and !enabled) "false,false,false" else "true,true,true", result.bytes());
    }
}

test "d8 source reflection uses parsed offsets and UTF-16 positions through eval and dynamic functions" {
    var e = try Engine.init(std.testing.allocator, .{ .dialect = .{ .d8 = true, .native_syntax = true } });
    defer e.deinit();
    _ = try e.eval(
        \\// 🙂 occupies two code units.
        \\function inspect(fn) {
        \\  let script=%FunctionGetScriptSource(fn);
        \\  let body=%FunctionGetSourceCode(fn);
        \\  let pos=%FunctionGetScriptSourcePosition(fn);
        \\  if(!script.startsWith(body,pos)) throw Error("position");
        \\  return body;
        \\}
        \\function f /* (comment) */ (n) {return n}
        \\const obj = {["("] (x) { return x; }};
        \\const g = async n => n*n;
        \\const dynamic = Function("x","return x");
        \\const inner = eval("'🦓';(function*(a){yield a})");
    , "source.js");
    try e.collect();
    const result = try e.eval(
        \\[inspect(f),inspect(obj["("]),inspect(g),inspect(inner),inspect(dynamic),
        \\ %FunctionGetScriptSource(dynamic)==="("+dynamic.toString()+")",
        \\ typeof %FunctionGetScriptSource(Math.min),typeof %FunctionGetSourceCode(Math.min),
        \\ %FunctionGetScriptSourcePosition(Math.min)].join("|");
    , "inspect.js");
    try std.testing.expectEqualStrings("(n) {return n}|(x) { return x; }|async n => n*n|(a){yield a}|(x\n) {\nreturn x\n}|true|undefined|undefined|0", result.bytes());
}

test "d8 initializer reflection keeps a live closure for each class and initializes a receiver" {
    var e = try Engine.init(std.testing.allocator, .{ .dialect = .{ .d8 = true, .native_syntax = true } });
    defer e.deinit();
    _ = try e.eval(
        \\function make(seed) {
        \\  return class Box { a=seed; static b=0; method(){} c=this.a+1; constructor(){} }
        \\}
        \\const A=make(3), B=make(8);
        \\const f=%GetInitializerFunction(A);
    , "fields.js");
    try e.collect();
    const result = try e.eval(
        \\const object={};f.call(object);
        \\class Empty {static x=1}
        \\const body=%FunctionGetSourceCode(f);
        \\[f.name,f.length,body,body===String(f),%FunctionGetSourceCode(A),
        \\ %FunctionGetScriptSource(f).startsWith(body,%FunctionGetScriptSourcePosition(f)),
        \\ f===%GetInitializerFunction(A),f!==%GetInitializerFunction(B),
        \\ object.c,new B().c,%FunctionGetSourceCode(Empty),typeof %GetInitializerFunction(Empty)].join("|")
    , "field-use.js");
    try std.testing.expectEqualStrings("Box|0|a=seed; static b=0; method(){} c=this.a+1|true|(){}|true|true|true|4|9||undefined", result.bytes());
}

test "optimized field comparisons keep nullish semantics and do not replay failed shape guards" {
    if (!jit_supported) return error.SkipZigTest;
    for ([_]bool{ false, true }) |counters| {
        var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 4, .inline_counters = counters, .dialect = .{ .native_syntax = true } });
        defer e.deinit();
        const special = try e.htmlDDA(struct {
            fn call(_: *Engine, _: Value, _: []const Value) Error!Value {
                return .undef;
            }
        }.call);
        try e.builtin(e.globalObject(), "special", special);
        const hot = try e.eval(
            \\function nil(o){ if(o.value==null)return 1;return 0 }
            \\function strict(o){return o.value===null}
            \\function yes(o){if(o.value!==true)return 2;return 3}
            \\function no(o){return o.value===false}
            \\const p={value:null};
            \\for(let i=0;i<72;i++) {
            \\  if(Reflect.apply(nil,null,[p])!==1 || !Reflect.apply(strict,null,[p]) ||
            \\     Reflect.apply(yes,null,[p])!==2 || Reflect.apply(no,null,[p])) throw "warm";
            \\}
            \\[special,undefined,true,false,0,{},null].map(v=>{
            \\  p.value=v;
            \\  return [nil(p),strict(p),yes(p),no(p)].join(" ");
            \\}).join("|")
        , "field-flags.js");
        try std.testing.expectEqualStrings("1 false 2 false|1 false 2 false|0 false 3 false|0 false 2 true|0 false 2 false|0 false 2 false|1 true 2 false", hot.bytes());
        try e.collect();
        const cold = try e.eval(
            \\let trace=[];
            \\const proxy=new Proxy(p,{get(o,k){trace.push(k);return trace.length===1?undefined:true}});
            \\const side={get value(){trace.push("getter");%DeoptimizeFunction(yes);return true}};
            \\const out=[nil(proxy),strict(proxy),yes(side),no({get value(){trace.push("false");return false}})];
            \\try { strict({get value(){trace.push("stop");throw 19}}) } catch (err){out.push(err)}
            \\out.concat(trace).join("/")
        , "field-resume.js");
        try std.testing.expectEqualStrings("1/false/3/true/19/value/value/getter/false/stop", cold.bytes());
        try std.testing.expectEqual(0, e.stats.fallbacks);
    }
}

test "sorts skip unobservable holes, rescan after getters and remove new keys after comparison" {
    var e = try Engine.init(std.testing.allocator, .{});
    defer e.deinit();
    const v = try e.eval(
        \\const parent = { [2**40 - 1]: 7 };
        \\const a = Object.create(parent);
        \\a.length = 2**42;
        \\a[12] = 43; a[2**40] = 4; a[3] = undefined;
        \\a[2**42] = 18; a["01"] = 96;
        \\let called = 0;
        \\Object.defineProperty(a, 2**34, { configurable:true, get() {
        \\  ++called; a[2**35] = 3; delete a[2**40]; return 77;
        \\}});
        \\Array.prototype.sort.call(a, (x,y) => {
        \\  if (x === undefined || y === undefined) throw "argument";
        \\  a[2**41] = 35; return x-y;
        \\});
        \\let b = [];
        \\b[2**32-2] = 9; b[1] = 6;
        \\b.sort();
        \\[called,a[0],a[1],a[2],a[3],4 in a,a[4],5 in a,2**34 in a,2**41 in a,
        \\ a[2**42],a[2**40-1],a["01"],b.length,b[0],b[1],2**32-2 in b].join("|")
    , "long-sort.js");
    try std.testing.expectEqualStrings("1|3|7|43|77|true||false|false|false|18|7|96|4294967295|6|9|false", v.bytes());
}

test "sorts honor the execution budget and the d8 array length limit" {
    var budget = try Engine.init(std.testing.allocator, .{ .fuel = 300 });
    defer budget.deinit();
    try std.testing.expectError(error.ExecutionLimit, budget.eval("const a=[];a[1e6]=2;a.sort()", "fuel-sort.js"));
    var d8 = try Engine.init(std.testing.allocator, .{ .dialect = .{ .d8 = true } });
    defer d8.deinit();
    const result = try d8.eval(
        \\let hits = 0;
        \\const obj = new Proxy({length:2**32}, {
        \\   has(){hits++;return false},
        \\   get(o,k){if(k!=="length")hits++;return o[k]}
        \\});
        \\["sort","toSorted"].map(name=>{
        \\   try{ Array.prototype[name].call(obj) }catch(e){return e.name+":"+e.message}
        \\}).concat(hits).join("|")
    , "long-sort-d8.js");
    try std.testing.expectEqualStrings("RangeError:Invalid array length|RangeError:Invalid array length|0", result.bytes());
}

test "sort callback order includes binary insertion, typed merge and abrupt coercion" {
    var e = try Engine.init(std.testing.allocator, .{ .jit = .auto, .threshold = 3 });
    defer e.deinit();
    const result = try e.eval(
        \\let trace=[];
        \\const compare = (a,b)=>{ trace.push(a+":"+b); return a-b };
        \\const a=[5,,3,undefined,7,4,1];
        \\const copy=a.toSorted(compare);
        \\const p=trace.join();
        \\trace.length=0;
        \\new Int16Array([5,3,7,4,1]).sort(compare);
        \\const t=trace.join();
        \\trace.length=0;
        \\let b=[8,3,16,15].map(x=>({ x,toString(){
        \\  trace.push(x); if (trace.length===5) throw "stop"; return x+"";
        \\}}));
        \\try{b.sort()}catch(e){trace.push(e)}
        \\[p,copy.join(),6 in copy,1 in a,t,trace.join(),b.map(o=>o.x).join()].join("|")
    , "sort-trace.js");
    try std.testing.expectEqualStrings("3:5,7:5,4:5,4:3,1:5,1:4,1:3|1,3,4,5,7,,|true|false|5:3,4:1,7:1,7:4,3:1,3:4,5:4,5:7|3,8,16,8,16,stop|8,3,16,15", result.bytes());
}

test "d8 console keeps the original parsers alive and uses a stack for nested formats" {
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var engine = try Engine.init(std.testing.allocator, .{ .output = &output.writer, .dialect = .{ .d8 = true } });
    defer engine.deinit();
    _ = try engine.eval(
        \\let count = 0, token = {toString() { count++; return "%i"; }};
        \\const ctx = console.context("nested");
        \\String = Number.parseInt = Number.parseFloat = parseInt = parseFloat = null;
    , "capture-intrinsics.js");
    try engine.collect();
    _ = try engine.eval(
        \\console.assert(true, "%s", token);
        \\ctx.group("%% %s",token, "17px");
        \\ctx.log("%s %f %s",token,"0x1f","1e3",Symbol("tag"));
        \\print(count);
        \\let fmt="%s";
        \\ctx.log(fmt,"%s","%d","3e5");
        \\try { console.log("%d", {toString() { throw new Error("input"); }}) }
        \\catch (e) { print(e.stack.split("\n").slice(2,4).map(s=>s.trim()).join("|")) }
    , "format.js");
    try std.testing.expectEqualStrings("%s %f %s %i 0 1000 Symbol(tag)\n2\n%s %s %d 3\nat parseInt (<anonymous>)|at console.log (<anonymous>)\n", output.written());
}

test "host stack frame aliases do not invoke getters and hide caller objects" {
    for ([_]bool{ false, true }) |visible| {
        var e = try Engine.init(std.testing.allocator, .{ .dialect = .{ .d8 = true }, .experimental_stack_trace_frames = visible });
        defer e.deinit();
        const result = try e.eval(
            \\let reads = 0;
            \\const r = {get alias() {reads++; throw 4}, output:print};
            \\const value = { toString(){ throw Error("stop") } };
            \\Error.prepareStackTrace = (_, stack) => stack;
            \\function go(){
            \\  try { r.output(value) } catch (e) {
            \\    const a = e.stack[1], b = e.stack.find(s=>s.getFunctionName()==="go");
            \\    return [a.getFunctionName(),a.getTypeName(),a.getMethodName(),b.getFunction()===go,reads].join("|");
            \\  }
            \\}
            \\go()
        , "frames.js");
        try std.testing.expectEqualStrings(if (visible) "print|Object|output|false|0" else "go||go|true|0", result.bytes());
    }
}

test "tiering hints delay new images and preserve an explicit optimization request" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 8, .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const result = try e.eval(
        \\function sum(x){return x+3}
        \\function other(x){return x+4}
        \\const optimized = f => !!(%GetOptimizationStatus(f)&8);
        \\%SetPriorityBestEffort();
        \\for(let i=0;i<10;++i) if (Reflect.apply(sum,null,[i]) !== i+3) throw i;
        \\let out = [optimized(sum),%IsEfficiencyModeEnabled()];
        \\%SetPriorityUserBlocking();
        \\sum(4);
        \\out.push(optimized(sum),%IsEfficiencyModeEnabled());
        \\%OptimizeFunctionOnNextCall(other);
        \\%SetPriorityUserVisible();
        \\%SetBatterySaverMode(true);
        \\out.push(other(2),optimized(other),sum(2),optimized(sum));
        \\out.join("|")
    , "tier-priority.js");
    try std.testing.expectEqualStrings("false|true|true|false|6|true|5|true", result.bytes());
    try std.testing.expectEqual(32, e.tier_threshold);
    try std.testing.expect(e.stats.optimized_entries > 0);
    try std.testing.expectEqual(0, e.stats.fallbacks);
    _ = try e.eval("%SetBatterySaverMode(false);%SetPriorityUserBlocking()", "reset.js");
    try std.testing.expectEqual(8, e.tier_threshold);
}

test "tiering overrides, non-Smi global numbers and major compiler collections" {
    for ([_]bool{ false, true }) |forced| {
        var e = try Engine.init(std.testing.allocator, .{
            .threshold = 6,
            .efficiency_mode = forced,
            .battery_saver_mode = forced,
            .dialect = .{ .native_syntax = true },
        });
        defer e.deinit();
        const before = e.heap.collections;
        const result = try e.eval(
            \\let n=%AllocateHeapNumber();
            \\const q=%VerifyType(n);
            \\const object={q};
            \\%CompleteInobjectSlackTracking(object);
            \\%SetPriorityBestEffort();
            \\const low=%IsEfficiencyModeEnabled();
            \\%SetPriorityUserBlocking();
            \\const high=%IsEfficiencyModeEnabled();
            \\const change=%SetBatterySaverMode(true);
            \\const was=%IsSmi(n);
            \\n=1;
            \\%MajorGCForCompilerTesting();
            \\[low,high,change,was,%IsSmi(n),%IsSmi(q),Object.is(-0,q),object.q===0,%VerifyType(object)===object].join()
        , "tier-overrides.js");
        try std.testing.expectEqualStrings(if (forced) "true,true,false,false,true,false,false,true,true" else "false,false,false,false,true,false,false,true,true", result.bytes());
        try std.testing.expectEqual(if (forced) @as(u32, 24) else 6, e.tier_threshold);
        try std.testing.expect(e.heap.collections > before);
    }
}

test "resolution cycles distinguish reaction and capability realms" {
    for ([_]bool{ false, true }) |d8| {
        var e = try Engine.init(std.testing.allocator, .{
            .dialect = .{ .d8 = d8 },
            .io = std.testing.io,
            .gc_interval = 1,
        });
        defer e.deinit();
        var shell = Shell{ .started = std.Io.Clock.awake.now(std.testing.io) };
        defer shell.deinit(&e);
        try shell.install(&e);
        _ = try e.eval(
            \\const other = Realm.createAllowCrossRealmAccess();
            \\const f = Realm.eval(other, "({P: Promise, T: TypeError, make: read => () => read()})");
            \\const trace = [], ready = Promise.resolve();
            \\const here = ready.then(f.make(() => here).bind(null));
            \\const there = f.P.resolve().then(() => there);
            \\const borrowed = f.P.prototype.then.call(ready, f.make(() => borrowed));
            \\for (const p of [here, there, borrowed]) {
            \\  p.catch(e => trace.push(e instanceof TypeError ? "here" : e instanceof f.T ? "there" : "?"));
            \\}
        , "cycle.js");
        const trace = try e.eval("trace.join()", "result.js");
        try std.testing.expectEqualStrings(if (d8) "there,here,here" else "here,there,here", trace.bytes());
    }
}

test "d8 reports abrupt promise species jobs without losing subsequent microtasks" {
    var e = try Engine.init(std.testing.allocator, .{
        .dialect = .{ .d8 = true, .native_syntax = true },
        .io = std.testing.io,
        .gc_interval = 32,
    });
    defer e.deinit();
    var shell = Shell{ .started = std.Io.Clock.awake.now(std.testing.io) };
    defer shell.deinit(&e);
    try shell.install(&e);
    const result = try e.eval(
        \\let seq=0, trace=[];
        \\class Input extends Promise {
        \\  static get [Symbol.species]() {
        \\    return function(create) {
        \\      const i=++seq;
        \\      create(v=>{trace.push("ok"+i+v);throw "inner"},
        \\        e=>{trace.push("bad"+i+e);if(i!==1)throw "outer"});
        \\    }
        \\  }
        \\}
        \\onerror=(msg,file,line,col,e)=>{
        \\  trace.push([msg,file,line,col,e].join("/"));
        \\  queueMicrotask(()=>trace.push("queued"));
        \\  return true;
        \\}
        \\Input.resolve(3).then();
        \\Input.resolve(4).then(x=>x+1);
        \\Input.reject(6).then();
        \\Input.reject(7).then(null,()=>{throw "stop"});
        \\queueMicrotask(()=>trace.push("end"));
        \\%PerformMicrotaskCheckpoint();
        \\trace.join("|")
    , "species.js");
    try std.testing.expectEqualStrings("ok13|bad1inner|ok25|bad2inner|bad2outer|Uncaught outer//0/0/outer|bad36|Uncaught outer//0/0/outer|bad4stop|Uncaught outer//0/0/outer|end|queued|queued|queued", result.bytes());
    try std.testing.expectEqual(0, e.jobs.len);
    try std.testing.expect(e.exception.is(Value.undef));
}

test "d8 microtask exception locations come from the captured error without calling prepareStackTrace" {
    var e = try Engine.init(std.testing.allocator, .{
        .dialect = .{ .d8 = true, .native_syntax = true },
        .io = std.testing.io,
    });
    defer e.deinit();
    var shell = Shell{ .started = std.Io.Clock.awake.now(std.testing.io) };
    defer shell.deinit(&e);
    try shell.install(&e);
    const result = try e.eval(
        \\let log=[];
        \\Error.prepareStackTrace = ()=>{throw Error("formatter ran")};
        \\onerror=(m,f,l,c,x)=>{log.push([m,f,l,c].join("/"));return true};
        \\queueMicrotask(()=>{throw Symbol("foo")});
        \\queueMicrotask(()=>{throw new Error("original")});
        \\%PerformMicrotaskCheckpoint();
        \\log.join("|")
    , "job-loc.js");
    try std.testing.expectEqualStrings("Uncaught Symbol(foo)//0/0|Uncaught Error: original/job-loc.js/5/27", result.bytes());
}

test "d8 diagnostics do not call user code and limit BigInt previews by UTF-16 code units" {
    var e = try Engine.init(std.testing.allocator, .{ .dialect = .{ .d8 = true } });
    defer e.deinit();
    const result = try e.eval(
        \\let calls=0, messages=[];
        \\const target={get toString(){ ++calls;throw 1 },valueOf(){++calls;throw 2}};
        \\function check(cb){try{cb()}catch(e){messages.push(e.message)}}
        \\check(()=>Set.prototype.has.call(target, 0));
        \\check(()=>new Promise(target));
        \\check(()=>Object.defineProperty({}, "x", {get: target}));
        \\check(()=>new Map([false]));
        \\check(()=>Function("return /a(?:b/i"));
        \\const str="0".repeat(999)+"🐢";
        \\try{BigInt(str)}catch(e){messages.push(e.message.length,JSON.stringify(e.message.slice(-14)))}
        \\messages.concat(calls).join("|")
    , "diagnose.js");
    try std.testing.expectEqualStrings("Method Set.prototype.has called on incompatible receiver [object Object]|Promise resolver [object Object] is not a function|Getter must be a function: [object Object]|Iterator value false is not an entry object|Invalid regular expression: /a(?:b/i: Unterminated group|1028|\"\\ud83d… to a BigInt\"|0", result.bytes());
}

test "d8 diagnostics for detached views preserve index conversion order and iterator cleanup" {
    var e = try Engine.init(std.testing.allocator, .{ .dialect = .{ .d8 = true } });
    defer e.deinit();
    const result = try e.eval(
        \\const data=new Uint16Array(2);const events=[];
        \\function* list(){try{yield 9}finally{events.push("close")}}
        \\try{new WeakMap(list())}catch(e){events.push(e.message)}
        \\const at={valueOf(){events.push("offset");data.buffer.transfer();return 0}};
        \\try{data.set([7],at)}catch(e){events.push(e.message)}
        \\try{new Float32Array(data)}catch(e){events.push(e.message)}
        \\events.join("|")
    , "view-diag.js");
    try std.testing.expectEqualStrings("close|Iterator value 9 is not an entry object|offset|Cannot perform %TypedArray%.prototype.set on a detached or out-of-bounds ArrayBuffer|Cannot perform Construct on a detached or out-of-bounds ArrayBuffer", result.bytes());
}

test "d8 Wasm test streaming keeps imports and options live until the source settles" {
    var e = try Engine.init(std.testing.allocator, .{
        .dialect = .{ .d8 = true },
        .wasm_test_streaming = true,
        .gc_interval = 32,
        .track_rejections = true,
    });
    defer e.deinit();
    const before = try e.eval(
        \\const W=WebAssembly,p=Promise.withResolvers(),trace=[];
        \\W.instantiateStreaming(p.promise,{
        \\  get m(){trace.push("namespace");return {f(){trace.push("start")}}}
        \\},{
        \\  get builtins(){trace.push("builtins");return ["js-string"]},
        \\  get importedStringConstants(){trace.push("constants");return "🫧"}
        \\}).then(({instance,module})=>trace.push(instance instanceof W.Instance,module instanceof W.Module));
        \\trace.push("pending");
        \\trace.join()
    , "stream-init.js");
    try std.testing.expectEqualStrings("builtins,constants,pending", before.bytes());
    try e.collect();
    _ = try e.eval(
        \\const bytes=new Uint8Array([0,97,115,109,1,0,0,0,1,4,1,96,0,0,2,7,1,1,109,1,102,0,0,8,1,0]);
        \\p.resolve(bytes);
    , "stream-ready.js");
    try std.testing.expectEqualStrings("builtins,constants,pending,namespace,start,true,true", (try e.eval("trace.join()", "result.js")).bytes());
    try std.testing.expect(e.takeUnhandledRejection() == null);
}

test "d8 Wasm test streaming reads bytes in a reaction and preserves rejection identities" {
    var e = try Engine.init(std.testing.allocator, .{
        .wasm_test_streaming = true,
        .track_rejections = true,
    });
    defer e.deinit();
    _ = try e.eval(
        \\const W=WebAssembly,trace=[],err={};
        \\(async()=>{
        \\ const a=new Uint8Array([0,97,115,109,1,0,0,0]);
        \\ const pending=W.compileStreaming(a);
        \\ a[0]=192;
        \\ try {await pending}catch(e){trace.push(e.message)}
        \\ a[0]=0;
        \\ const x={get then(){trace.push("then");return r=>{trace.push("resolve");r(a.buffer)}}};
        \\ const compiled=W.compileStreaming(x,{get builtins(){trace.push("options")}});
        \\ trace.push("scheduled",(await compiled) instanceof W.Module);
        \\ try {await W.compileStreaming(Promise.reject(err))}catch(e){trace.push(e===err)}
        \\ try {await W.instantiateStreaming(x,null)}catch(e){trace.push(e.name)}
        \\ try {await W.instantiateStreaming(x,{},{get builtins(){throw err}})}catch(e){trace.push(e===err)}
        \\ try {await W.compileStreaming(new DataView(a.buffer))}catch(e){trace.push(e.message)}
        \\ try {await W.compileStreaming(a.slice(0,6))}catch(e){trace.push(e.message)}
        \\})();
    , "stream.js");
    try std.testing.expectEqualStrings("WebAssembly.compileStreaming(): expected magic word 00 61 73 6d, found c0 61 73 6d @+0|options|then|resolve|scheduled|true|true|TypeError|true|WebAssembly.compile(): Argument 0 must be a buffer source|WebAssembly.compileStreaming(): expected 4 bytes, fell off end @+4", (try e.eval("trace.join('|')", "check.js")).bytes());
    try std.testing.expect(e.takeUnhandledRejection() == null);
}

test "Wasm test streaming methods are opt in" {
    var e = try Engine.init(std.testing.allocator, .{ .dialect = .{ .d8 = true } });
    defer e.deinit();
    const result = try e.eval("['compileStreaming','instantiateStreaming','namespaceInstance'].some(k=>k in WebAssembly)", "methods.js");
    try std.testing.expect(result.is(Value.no));
}

test "async hooks keep pending resources live and restore the parent before after callbacks" {
    for ([_]JitMode{ .off, .baseline, .auto, .optimized }) |tier| {
        if (!jit_supported and tier != .off) continue;
        var e = try Engine.init(std.testing.allocator, .{
            .dialect = .{ .d8 = true },
            .expose_async_hooks = true,
            .gc_interval = 32,
            .jit = tier,
            .threshold = 1,
        });
        defer e.deinit();
        _ = try e.eval(
            \\const h=async_hooks, log=[];
            \\function where(){return h.executionAsyncId()+"/"+h.triggerAsyncId()}
            \\const first=h.createHook({
            \\ init(id,t,p,s){"use strict";log.push([t,id,p,s instanceof Promise,this===undefined,where()].join("-"))},
            \\ before(id){log.push("before"+id+"@"+where());first.disable()},
            \\ promiseResolve(id){log.push("resolve"+id+"@"+where())}
            \\});
            \\h.createHook({
            \\ before(id){log.push("observe"+id+"@"+where())},
            \\ after(id){log.push("after"+id+"@"+where());first.enable()}
            \\}).enable();
            \\first.enable();first.enable();
            \\const pending=Promise.withResolvers();
            \\async function turn(){let a=await pending.promise;log.push(a+where());await 0;log.push("next"+where())}
            \\turn().then(()=>log.push("done"+where()));
        , "observers.js");
        try e.collect();
        _ = try e.eval(
            \\pending.resolve("ok");
            \\queueMicrotask(()=>log.push("plain"+where()));
        , "complete.js");
        const trace = try e.eval("log.join('|')+' '+where()", "trace.js");
        try std.testing.expectEqualStrings("PROMISE-2-0-true-true-1/0|PROMISE-3-0-true-true-1/0|PROMISE-4-2-true-true-1/0|PROMISE-5-3-true-true-1/0|resolve2@1/0|before4@4/2|observe4@4/2|ok4/2|after4@1/0|plain1/0|before7@7/6|observe7@7/6|next7/6|after7@1/0|before5@5/3|observe5@5/3|done5/3|after5@1/0 1/0", trace.bytes());
        try std.testing.expectEqual(0, e.stats.immediate_awaits);
    }
}

test "async hooks observe thenable assimilation and the second resolve on abrupt completion" {
    var e = try Engine.init(std.testing.allocator, .{ .expose_async_hooks = true, .track_rejections = true });
    defer e.deinit();
    _ = try e.eval(
        \\let h=async_hooks, events=[];
        \\let where=()=>[h.executionAsyncId(),h.triggerAsyncId()].join("/");
        \\let adapter={init(i,t,p){events.push("+"+i+"/"+p)}, before(i){events.push("b"+where())},
        \\ after(i){events.push("a"+i)},promiseResolve(i){events.push("r"+i)}};
        \\let k=h.createHook(adapter);
        \\delete adapter.init;
        \\k.enable();
        \\let marker={}, q=Promise.resolve({get then(){events.push("get");throw marker}});
        \\q.catch(e=>events.push("e"+(e===marker)));
        \\let p=Promise.withResolvers();p.resolve(p.promise);p.promise.catch(e=>events.push(e.name));
        \\Promise.resolve({then(f){events.push(where());f(3)}}).then(v=>events.push("v"+v));
    , "assimilation.js");
    const trace = try e.eval("k.disable();k.disable();events.join(' ')", "trace.js");
    try std.testing.expectEqualStrings("+2/0 r2 get r2 +3/2 +4/0 r4 r4 +5/4 +6/0 r6 +7/6 b3/2 etrue r3 a3 b5/4 TypeError r5 a5 b6/0 6/0 r6 a6 b7/6 v3 r7 a7", trace.bytes());
    try std.testing.expectEqual(0, e.async_hooks.enabled.items.len);
    try std.testing.expect(e.takeUnhandledRejection() == null);
}

test "async hooks are opt in and capture callbacks in property order" {
    var plain = try Engine.init(std.testing.allocator, .{});
    defer plain.deinit();
    try std.testing.expect((try plain.eval("typeof async_hooks==='undefined'", "plain.js")).is(Value.yes));
    var e = try Engine.init(std.testing.allocator, .{ .expose_async_hooks = true });
    defer e.deinit();
    const result = try e.eval(
        \\const api=async_hooks, reads=[];
        \\const a=api.createHook(new Proxy({},{get(o,p){reads.push(p)}}));
        \\const b=api.createHook({});
        \\const bad=f=>{try{f()}catch(e){return e.message}};
        \\[Object.keys(api),Object.keys(a),a.constructor.name,a.enable===b.enable,reads,
        \\ bad(()=>api.createHook(null)),bad(()=>api.createHook({},0)),bad(()=>b.disable.call({}))].join('|')
    , "hook.js");
    try std.testing.expectEqualStrings("createHook,executionAsyncId,triggerAsyncId|enable,disable|AsyncHook|true|init,before,after,promiseResolve|Invalid arguments passed to createHook|Invalid arguments passed to createHook|Invalid 'this' passed instead of AsyncHooks instance", result.bytes());
}

test "generator scope snapshots, shadow slots and edits of captured and future locals" {
    for ([_]JitMode{ .off, .baseline, .auto, .optimized }) |tier| {
        if (!jit_supported and tier != .off) continue;
        var e = try Engine.init(std.testing.allocator, .{
            .dialect = .{ .d8 = true, .native_syntax = true },
            .jit = tier,
            .threshold = 1,
            .gc_interval = 24,
        });
        defer e.deinit();
        const result = try e.eval(
            \\/*✓🦉*/ function* run(n) {
            \\ const cap=2;
            \\ const view=()=>cap;
            \\ {let x=3; yield view; yield n+x+cap; let next=8; yield next;}
            \\ {let y=7; yield y;}
            \\}
            \\const it=run(1),log=[];
            \\function show(index){
            \\ const [kind,scope,name,s,e,fn]=%GetGeneratorScopeDetails(it,index);
            \\ log.push([kind,Object.keys(scope),name,s,e,fn===run].join(":"));return scope
            \\}
            \\log.push(%GetGeneratorScopeCount(it));
            \\const before=show(0);
            \\try{before.cap}catch(e){log.push(e.name)}
            \\log.push(%SetGeneratorScopeVariableValue(it,0,"n",5));
            \\const get=it.next().value;
            \\const snap=show(0);
            \\log.push(%SetGeneratorScopeVariableValue(it,0,"x",6),
            \\ %SetGeneratorScopeVariableValue(it,1,"cap",4),get(),snap.x,
            \\ %SetGeneratorScopeVariableValue(it,0,"next",1),%GetGeneratorScopeDetails(it,0)[1].next)
            \\log.push(it.next().value,it.next().value,it.next().value);show(0);
            \\log.push(%SetGeneratorScopeVariableValue(it,0,"x",9),it.next().done,%GetGeneratorScopeCount(it),%GetGeneratorScopeCount({}));
            \\log.join("|")
        , "generator.js");
        try std.testing.expectEqualStrings("3|1:n,cap,view:run:21:147:true|ReferenceError|true|5:x,next::::false|true|true|4|3|true|1|15|8|7|5:y::::false|false|true|0|0", result.bytes());
        try e.collect();
    }
}

test "generator scope mirrors separate rest parameters, captured outer cells and script bindings" {
    for ([_]JitMode{ .off, .baseline, .auto, .optimized }) |tier| {
        if (!jit_supported and tier != .off) continue;
        var e = try Engine.init(std.testing.allocator, .{
            .dialect = .{ .d8 = true, .native_syntax = true },
            .jit = tier,
            .threshold = 1,
            .gc_interval = 24,
        });
        defer e.deinit();
        const result = try e.eval(
            \\let root=4;
            \\function wrap(x){let y=5;const z=9;return function* inner(...args){let next=args[0];yield next;yield root+x+y} }
            \\const it=wrap(1)(3),log=[];
            \\function show(){
            \\ for(let i=0;i<%GetGeneratorScopeCount(it);i++){
            \\  const [k,s,name]=%GetGeneratorScopeDetails(it,i)
            \\  log.push([k,k?Object.keys(s):s===globalThis,name].join("/"))
            \\ }
            \\}
            \\show();it.next();show()
            \\log.push(%SetGeneratorScopeVariableValue(it,2,"y",22),
            \\ %SetGeneratorScopeVariableValue(it,3,"root",10),it.next().value,root)
            \\log.join("|")
        , "generator.js");
        try std.testing.expectEqualStrings("1/args/|3/x,y,z/wrap|6/root,it,log/|0/true/|5/next/|1/args/|3/x,y,z/wrap|6/root,it,log/|0/true/|true|true|33|10", result.bytes());
        try e.collect();
    }
}

test "element profiles retain widening across optimized stores and sparse gaps" {
    for ([_]JitMode{ .off, .baseline, .auto, .optimized }) |tier| {
        if (!jit_supported and tier != .off) continue;
        var e = try Engine.init(std.testing.allocator, .{
            .jit = tier,
            .dialect = .{ .d8 = true, .native_syntax = true },
            .threshold = 2,
            .gc_interval = 48,
        });
        defer e.deinit();
        const result = try e.eval(
            \\function store(a,x){a[0]=x;}
            \\const log=[%IsUndefinedDoubleEnabled()];
            \\for (const value of [-1073741824,1073741823,-0,NaN,3.5,1073741824,undefined,{}]) {
            \\ const a=[1,2,3];
            \\ for(let i=0;i<15;i++)store(a,i);
            \\ store(a,value);
            \\ if(!Object.is(a[0],value)) throw Error("store");
            \\ store(a,4);
            \\ log.push(%HasSmiElements(a)?"i":%HasDoubleElements(a)?%HasHoleyElements(a)?"u":"d":"o");
            \\}
            \\const a=new Array(100000);
            \\a[63]=undefined;a[64]=42;delete a[64];a[99998]=1.5;
            \\log.push(Object.keys(a),a.indexOf(undefined),%HasDoubleElements(a),%HasHoleyElements(a),%HasDictionaryElements(a));
            \\a.length=128;a[321]=2;
            \\log.push(63 in a,64 in a,99998 in a,Object.keys(a),%HeapObjectVerify(a));
            \\log.join("|")
        , "element-transitions.js");
        try std.testing.expectEqualStrings("true|i|i|d|d|d|d|u|o|63,99998|63|true|true|false|true|false|false|63,321|true", result.bytes());
    }
}

test "element profiles survive filter, slice, reverse copies, concat and custom species" {
    var e = try Engine.init(std.testing.allocator, .{ .dialect = .{ .native_syntax = true } });
    defer e.deinit();
    const result = try e.eval(
        \\const a=[1,undefined,3],d=[1.5,2,3],log=[];
        \\for (const v of [a.slice(2,2),a.concat([]),d.filter(()=>false),d.filter(Number.isInteger),a.splice(1,1,8),a]){
        \\ log.push(%HasDoubleElements(v),%HasHoleyElements(v));
        \\}
        \\log.push(%HasObjectElements(a.toReversed()),%HasSmiElements(a.toSpliced(1,1)));
        \\class Custom extends Array{static get [Symbol.species](){return function(){const b=[];b[0]=true;b.pop();return b}}}
        \\const v=new Custom(1,2,3);
        \\log.push(%HasObjectElements(v.filter(Boolean)),%HasObjectElements(v.filter(()=>false)));
        \\log.join()
    , "element-copies.js");
    try std.testing.expectEqualStrings("true,true,true,true,true,false,true,false,true,true,true,true,true,true,true,true", result.bytes());
}

test "normalized elements move into real dictionary storage and can become dense again" {
    var e = try Engine.init(std.testing.allocator, .{ .dialect = .{ .native_syntax = true }, .gc_interval = 24 });
    defer e.deinit();
    const v = try e.eval(
        \\const list=[{k:2},3,4];
        \\list.label="kept";list.marker=7;
        \\%NormalizeElements(list);
        \\list
    , "dictionary.js");
    const array = @import("heap.zig").Object.from(v);
    try std.testing.expectEqual(0, array.itemSlice().len);
    try std.testing.expect(array.props.contains("0"));
    try std.testing.expectEqual(3, array.indexedLength());
    try e.collect();
    const result = try e.eval(
        \\let trace=[list[0].k,%HasDictionaryElements(list),%HeapObjectVerify(list)];
        \\list[1]="value";delete list[2];
        \\trace.push(%HasDictionaryElements(list),JSON.stringify(list),Object.keys(list));
        \\list[2]=6;
        \\trace.push(%HasDictionaryElements(list),%HasObjectElements(list),%HasHoleyElements(list),Object.keys(list),list[2]);
        \\let count=0;
        \\const locked=[1,,2];
        \\Object.defineProperty(locked,"1",{get(){count++;return 7}});
        \\%NormalizeElements(locked);locked.push(3);
        \\trace.push(count,%HasDictionaryElements(locked),locked[1],count,locked[2],%HeapObjectVerify(locked));
        \\trace.join("|")
    , "restored.js");
    try std.testing.expectEqualStrings("2|true|true|true|[{\"k\":2},\"value\",null]|0,1,label,marker|false|true|true|0,1,2,label,marker|6|0|true|7|1|2|true", result.bytes());
    try std.testing.expectEqual(3, array.itemSlice().len);
    try std.testing.expect(!array.props.contains("0"));
}

test "const field observations distinguish fixed records and computed additions" {
    for ([_]JitMode{ .off, .baseline, .auto, .optimized }) |tier| {
        if (!jit_supported and tier != .off) continue;
        var e = try Engine.init(std.testing.allocator, .{ .dialect = .{ .d8 = true, .native_syntax = true }, .jit = tier });
        defer e.deinit();
        const result = try e.eval(
            \\function make(q){return {amount:q}}
            \\function dynamic(name,q){return {[name]:q}}
            \\const a=make(1),b=make(2),d=dynamic("amount",3),e=JSON.parse('{"amount":6}'),log=[];
            \\log.push(%HaveSameMap(a,b),%HaveSameMap(a,d),%HaveSameMap(a,e));
            \\a.amount=1.5;
            \\log.push(%HaveSameMap(a,b),%HasOwnConstDataProperty(a,"amount"),
            \\ %HasOwnConstDataProperty(b,"amount"),%HasOwnConstDataProperty(d,"amount"));
            \\log.push(b.amount,%HaveSameMap(a,b),%HasOwnConstDataProperty(b,"amount"),
            \\ %HaveSameMap(a,e),e.amount,%HaveSameMap(a,e));
            \\const o={secret:7},other={secret:8};
            \\o.secret=7;
            \\log.push(%HasOwnConstDataProperty(other,"secret"),%HasOwnConstDataProperty({},"foo"),
            \\ %HasOwnConstDataProperty({get getIt(){throw 1}},"getIt")===undefined,%HasOwnConstDataProperty([2],"0"));
            \\log.join()
        , "field-tracking.js");
        try std.testing.expectEqualStrings("true,false,true,false,false,true,true,2,true,false,false,6,true,false,false,true,false", result.bytes());
    }
}

test "const field observations preserve monomorphic reads until another layout is seen" {
    for ([_]JitMode{ .off, .baseline, .auto, .optimized }) |tier| {
        if (!jit_supported and tier != .off) continue;
        var e = try Engine.init(std.testing.allocator, .{ .dialect = .{ .d8 = true, .native_syntax = true }, .jit = tier });
        defer e.deinit();
        const result = try e.eval(
            \\function read(o){return o.amount}
            \\function put(o,v){o.amount=v}
            \\const a={amount:1},b={amount:2},trace=[];
            \\for (let i=0;i<48;i++)read(b);
            \\put(a,1.5);
            \\trace.push(read(b),%HaveSameMap(a,b),%HasOwnConstDataProperty(b,"amount"));
            \\trace.push(read(a),read(b),%HaveSameMap(a,b),%HasOwnConstDataProperty(b,"amount"));
            \\trace.join()
        , "warm-fields.js");
        try std.testing.expectEqualStrings("2,false,true,1.5,2,true,false", result.bytes());
    }
}

test "Fast API integer calls honor the observed signature and invalidate on a changed argument" {
    if (!jit_supported) return error.SkipZigTest;
    for ([_]bool{ true, false }) |specialize| {
        const io = std.testing.io;
        var e = try Engine.init(std.testing.allocator, .{
            .io = io,
            .jit = .auto,
            .threshold = 1000,
            .dialect = .{ .d8 = true, .native_syntax = true },
            .expose_fast_api = true,
            .turbo_fast_api_calls = specialize,
            .gc_interval = 64,
        });
        defer e.deinit();
        var shell = Shell{ .started = std.Io.Clock.awake.now(io) };
        defer shell.deinit(&e);
        try shell.install(&e);
        const result = try e.eval(
            \\const a=new d8.test.FastCAPI();
            \\function sum(x,y){ return a.add_32bit_int(x,y) }
            \\function missing(x){ return a.add_32bit_int(x,undefined) }
            \\const log=[];
            \\for (const f of [sum,missing]){
            \\  %PrepareFunctionForOptimization(f);f(1,1);%OptimizeFunctionOnNextCall(f);
            \\  a.reset_counts();
            \\  log.push(f(2147483647,2),f(4,-7),f(7),f(3,5),a.fast_call_count(),a.slow_call_count());
            \\}
            \\a.add_32bit_int=x=>x+1000;
            \\log.push(missing(5),sum(2,6));
            \\log.join()
        , "fast-api.js");
        try std.testing.expectEqualStrings(if (specialize)
            "-2147483647,-3,7,8,2,2,2147483647,4,7,3,4,0,1005,1002"
        else
            "2147483649,4294967293,7,8,0,4,2147483647,4,7,3,0,4,1005,1002", result.bytes());
        try std.testing.expect(e.stats.optimized_entries >= 2);
    }
}

test "Fast API typed views, shared state, receiver brands and opaque external handles" {
    for ([_]JitMode{ .off, .baseline, .auto, .optimized }) |tier| {
        if (!jit_supported and tier != .off) continue;
        const io = std.testing.io;
        var e = try Engine.init(std.testing.allocator, .{
            .io = io,
            .jit = tier,
            .threshold = 3,
            .dialect = .{ .d8 = true, .native_syntax = true },
            .expose_fast_api = true,
            .turbo_fast_api_calls = true,
            .gc_interval = 32,
        });
        defer e.deinit();
        var shell = Shell{ .started = std.Io.Clock.awake.now(io) };
        defer shell.deinit(&e);
        try shell.install(&e);
        const result = try e.eval(
            \\const a=new d8.test.FastCAPI(),p=a.get_pointer();
            \\const b=Realm.eval(Realm.createAllowCrossRealmAccess(),"new d8.test.FastCAPI()");
            \\b.fast_attribute=17.5;
            \\const log=[a.fast_attribute,a.is_fast_c_api_object(b),a.is_fast_c_api_object(Object.create(a)),
            \\a.pass_pointer(p)===p,Object.getPrototypeOf(p),b.compare_pointers(p,a.get_pointer())];
            \\const view=Float64Array.of(1,3.125,-0.5,2).subarray(1,3);
            \\function use(v,x,y){return [a.add_all_float64_typed_array(v),a.sum_uint64_as_bigint(x,y),a.fast_attribute].join("/")}
            \\for(let i=0;i<10;i++)use(view,-1n,2n);
            \\log.push(use(view,-1n,4n));
            \\Object.defineProperty(a,"fast_attribute",{value:5});
            \\log.push(use(view,2n**66n,7n),a.add_all_sequence([1,,3]));
            \\try{a.add_all.call(new d8.test.LeafInterfaceType())}catch(e){log.push(e.name)}
            \\let count=0;function convert(v){a.call_to_number(v)}
            \\for(let i=0;i<10;i++)convert(0)
            \\try{convert({valueOf(){count++;throw new RangeError()}})}catch(e){log.push(e.name,count)}
            \\log.join("|")
        , "fast-values.js");
        try std.testing.expectEqualStrings("17|true|false|true||true|2.625/3/17|2.625/7/5|NaN|TypeError|RangeError|1", result.bytes());
    }
}

test "Fast API direct string copy and numeric sequence guards never replay an observable getter" {
    if (!jit_supported) return error.SkipZigTest;
    const io = std.testing.io;
    var e = try Engine.init(std.testing.allocator, .{
        .io = io,
        .jit = .auto,
        .threshold = 1000,
        .dialect = .{ .d8 = true, .native_syntax = true },
        .expose_fast_api = true,
        .turbo_fast_api_calls = true,
    });
    defer e.deinit();
    var shell = Shell{ .started = std.Io.Clock.awake.now(io) };
    defer shell.deinit(&e);
    try shell.install(&e);
    const result = try e.eval(
        \\const a=new d8.test.FastCAPI(),buf=new Uint8Array(5),part=buf.subarray(1,4);
        \\function copy(s){return a.copy_string(s,part)}
        \\function sum(xs){return a.add_all_sequence(xs)}
        \\%PrepareFunctionForOptimization(copy);%PrepareFunctionForOptimization(sum);
        \\copy("AAA");sum([1,2]);
        \\const log=[String(buf)];
        \\%OptimizeFunctionOnNextCall(copy);%OptimizeFunctionOnNextCall(sum);
        \\a.reset_counts();copy("zig");
        \\let count=0;const values=[1,5];
        \\Object.defineProperty(values,"0",{get(){count++;return 4}});
        \\log.push(String(buf),sum([1,2,3]),sum(values),count,
        \\a.fast_call_count(),a.slow_call_count());log.join("|")
    , "fast-copy.js");
    try std.testing.expectEqualStrings("0,0,0,0,0|0,122,105,103,0|6|9|1|2|1", result.bytes());
}

test "d8 test access policies and named interceptors survive collection and realm changes" {
    const io = std.testing.io;
    var e = try Engine.init(std.testing.allocator, .{ .io = io, .dialect = .{ .d8 = true }, .gc_interval = 24 });
    defer e.deinit();
    var shell = Shell{ .started = std.Io.Clock.awake.now(io) };
    defer shell.deinit(&e);
    try shell.install(&e);
    _ = try e.eval(
        \\const t=d8.test, x=t.createAccessCheckedObject(true), log=[typeof t.FastCAPI];
        \\x.field=42; t.setAccessPolicy(x,"same-context");
        \\const r=Realm.createAllowCrossRealmAccess();Realm.shared=x;
        \\const obj=t.createInterceptorObject(function(key){return (this===obj?"own":"other")+":"+String(key)});
    , "interceptor.js");
    try e.collect();
    const result = try e.eval(
        \\log.push(x.field,Realm.eval(r,"try{Realm.shared.field}catch(e){e.message}"));
        \\t.setAccessPolicy(x,"security-token"); log.push(Realm.eval(r,"Realm.shared.field"));
        \\t.setAccessPolicy(x,false);try{x.field=17}catch(e){log.push(e.message)}
        \\t.setAccessPolicy(x,true);
        \\log.push(x.field,obj.hello,obj[0],obj[Symbol.iterator]);
        \\function location(flag){return flag ? 11 : 12}
        \\location(true);log.push(String(t.verifySourcePositions(location)));log.join("|")
    , "access.js");
    try std.testing.expectEqualStrings("undefined|42|no access|42|no access|42|own:hello||own:Symbol(Symbol.iterator)|undefined", result.bytes());
}

test "diagnostic coverage records UTF-16 ranges, loop iterations and unentered arms in every tier" {
    for ([_]JitMode{ .off, .baseline, .auto, .optimized }) |tier| {
        if (!jit_supported and tier != .off) continue;
        var e = try Engine.init(std.testing.allocator, .{
            .jit = tier,
            .threshold = 2,
            .dialect = .{ .d8 = true, .native_syntax = true },
            .gc_interval = 32,
        });
        defer e.deinit();
        const result = try e.eval(
            \\(function(){
            \\  function ranges(src){
            \\    const a=%DebugCollectCoverage().find(x=>x.script===src);
            \\    return a ? a.map(r=>[src.slice(r.start,r.end),r.count].join("/")).join("|") : "empty";
            \\  }
            \\  %DebugToggleBlockCoverage(true);
            \\  const src="/*🍌*/ function run(n){while(n--){if(n<0)throw 3;}return n} run(4)";
            \\  eval(src);
            \\  const first=ranges(src),again=ranges(src);
            \\  %DebugToggleBlockCoverage(false);
            \\  return [first,again].join(";");
            \\})()
        , "coverage-offsets.js");
        try std.testing.expectEqualStrings("/*🍌*/ function run(n){while(n--){if(n<0)throw 3;}return n} run(4)/1|function run(n){while(n--){if(n<0)throw 3;}return n}/1|{if(n<0)throw 3;}/4|throw 3;/0;empty", try e.valueText(e.temp(), result));
    }
}

test "diagnostic coverage retains unreferenced scripts until the next collection and resets generator counts" {
    var e = try Engine.init(std.testing.allocator, .{ .dialect = .{ .d8 = true, .native_syntax = true }, .gc_interval = 48 });
    defer e.deinit();
    _ = try e.eval(
        \\%DebugTogglePreciseCoverage(true);
        \\const source="(function* values(){yield 1; yield 2;})";
        \\const values=eval(source), it=values();
        \\it.next();
        \\(0,eval)("(()=>42)()");
    , "generator-coverage.js");
    try e.collect();
    const result = try e.eval(
        \\function summary(name){
        \\ const next=%DebugCollectCoverage().filter(x=>x.script===source||x.script==="(()=>42)()");
        \\ return next.map(a=>a.map(r=>r.count).join(",")).sort().join("/");
        \\}
        \\let log=[summary()];
        \\it.next();it.next();log.push(summary(),summary());
        \\values().next();values().next();log.push(summary());
        \\%DebugTogglePreciseCoverage(false);
        \\log.join("|")
    , "generator-collect.js");
    try std.testing.expectEqualStrings("1,1/1,1|1||2", result.bytes());
}

test "d8 function previews preserve the UTF-16 head and tail at the length limit" {
    var e = try Engine.init(std.testing.allocator, .{ .dialect = .{ .d8 = true } });
    defer e.deinit();
    const result = try e.eval(
        \\function preview(f){
        \\ try{ Date.prototype.setDate.call(f) }
        \\ catch(e){return e.message.split("receiver ")[1]}
        \\}
        \\let tests=[];
        \\for(const fill of ["a".repeat(120),"a".repeat(121),"a".repeat(103)+"🙂".repeat(28)]){
        \\ let s='() => "'+fill+'"', f=eval(s);
        \\ tests.push(preview(f)===(s.length>128?s.slice(0,111)+"...<omitted>..."+s.slice(-2):s));
        \\}
        \\tests.push(preview("x".repeat(512)).length);tests.join()
    , "preview.js");
    try std.testing.expectEqualStrings("true,true,true,512", result.bytes());
}

test "d8 key ordering retains pristine intrinsic guards and observes the first exec edit" {
    if (!jit_supported) return error.SkipZigTest;
    const io = std.testing.io;
    var e = try Engine.init(std.testing.allocator, .{ .io = io, .threshold = 4, .dialect = .{ .d8 = true, .native_syntax = true } });
    defer e.deinit();
    var shell = Shell{ .started = std.Io.Clock.awake.now(io) };
    defer shell.deinit(&e);
    try shell.install(&e);
    const result = try e.eval(
        \\const r=/a/g, v=new Uint16Array(15);
        \\function check(s){return r.test(s)}
        \\function size(x){return x.length}
        \\for(let i=0;i<120;i++)if(check("ab")!==!(i&1)||size(v)!==15)throw Error("fast path");
        \\const out=[%GetOptimizationStatus(check)&8];let calls=0;
        \\RegExp.prototype.exec=function(){calls++;return null};
        \\out.push(%GetOptimizationStatus(check)&8,check("a"),calls);out.join()
    , "ordered-builtins.js");
    try std.testing.expectEqualStrings("8,0,false,1", result.bytes());
    try std.testing.expect(e.stats.regexp_prototype_hits > 70);
    try std.testing.expect(e.stats.view_accessors > 70);
}

test "d8 key ordering cannot reinstate a replaced intrinsic" {
    const io = std.testing.io;
    var e = try Engine.init(std.testing.allocator, .{ .io = io, .threshold = 4, .dialect = .{ .d8 = true } });
    defer e.deinit();
    _ = try e.eval("let calls=0; RegExp.prototype.exec=function(){calls++;return null}", "edit.js");
    var shell = Shell{ .started = std.Io.Clock.awake.now(io) };
    defer shell.deinit(&e);
    try shell.install(&e);
    const result = try e.eval(
        \\function check(r){return r.test("a")}
        \\for(let i=0;i<50;i++)if(check(/a/))throw Error("skipped override");
        \\calls
    , "edited-intrinsic.js");
    try std.testing.expectEqual(50, result.asNum());
    try std.testing.expectEqual(0, e.stats.regexp_prototype_hits);
}

test "d8 shell directory state and write permissions are local to the shell" {
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    var e = try Engine.init(std.testing.allocator, .{ .io = io, .dialect = .{ .d8 = true } });
    defer e.deinit();
    var shell = Shell{ .started = std.Io.Clock.awake.now(io), .file_dir = temp.dir };
    defer shell.deinit(&e);
    try shell.install(&e);
    const denied = try e.eval(
        \\let denied=0;
        \\for(const op of [()=>os.mkdirp("d"),()=>os.rmdir("d"),()=>writeFile("file","data")]){
        \\ try{op()}catch(e){if(e.message.includes("--allow-write"))denied++}
        \\}
        \\[denied,d8.file.exists("file")].join()
    , "readonly.js");
    try std.testing.expectEqualStrings("3,false", denied.bytes());
    shell.allow_write = true;
    const result = try e.eval(
        \\os.setenv("TZ","America/New_York");
        \\let log=[new Date("2020-01-01T12:00:00Z").getTimezoneOffset(),os.umask(63)];
        \\os.unsetenv("TZ");os.mkdirp("dir/sub");os.chdir("dir");os.rmdir("sub");
        \\writeFile("file","data");log.push(read("file"),d8.file.exists("sub"));log.join()
    , "writable.js");
    try std.testing.expectEqualStrings("300,18,data,false", result.bytes());
    try std.testing.expect(e.options.time_zone == null);
    try temp.dir.access(io, "dir/file", .{});
}

test "d8 shell shared cell survives deletion in one realm and a collection" {
    const io = std.testing.io;
    var e = try Engine.init(std.testing.allocator, .{ .io = io, .dialect = .{ .d8 = true } });
    defer e.deinit();
    var shell = Shell{ .started = std.Io.Clock.awake.now(io) };
    defer shell.deinit(&e);
    try shell.install(&e);
    _ = try e.eval(
        \\const r=Realm.createAllowCrossRealmAccess(), obj={n:41};Realm.shared=obj;
        \\const desc=Object.getOwnPropertyDescriptor(Realm,"shared");
        \\let out=[desc.value===obj,desc.writable,desc.configurable,desc.enumerable];
        \\Realm.eval(r,"Realm.shared.n++");out.push(Realm.shared.n);
        \\Realm.eval(r,"Realm.shared={x:7}");out.push(Realm.shared.x,delete Realm.shared);
    , "realm-store.js");
    try e.collect();
    const result = try e.eval(
        \\out.push(Realm.shared===undefined,Realm.eval(r,"Realm.shared.x"));out.join()
    , "realm-load.js");
    try std.testing.expectEqualStrings("true,true,true,true,42,7,true,true,7", result.bytes());
}

test "d8 shell debugger restores the selected tier and Wasm transfers validate portable bytes" {
    const io = std.testing.io;
    for ([_]JitMode{ .off, .auto }) |mode| {
        var e = try Engine.init(std.testing.allocator, .{ .io = io, .dialect = .{ .d8 = true }, .jit = mode });
        defer e.deinit();
        var shell = Shell{ .started = std.Io.Clock.awake.now(io) };
        defer shell.deinit(&e);
        try shell.install(&e);
        _ = try e.eval(
            \\d8.debugger.enable();d8.debugger.enable();
            \\const wire=new Uint8Array([0,97,115,109,1,0,0,0]);
            \\const bytes=d8.wasm.serializeModule(new WebAssembly.Module(wire));
        , "serialize.js");
        try std.testing.expectEqual(if (mode == .off) JitMode.off else JitMode.baseline, e.options.jit);
        try e.collect();
        _ = try e.eval(
            \\d8.debugger.disable();d8.debugger.disable();
            \\const div=new d8.dom.Div;
            \\const log=[div.nodeType,div instanceof d8.dom.EventTarget,
            \\ d8.wasm.deserializeModule(bytes,wire) instanceof WebAssembly.Module];
            \\new Uint8Array(bytes)[3]^=1;
            \\try{d8.wasm.deserializeModule(bytes,wire)}catch(e){log.push(e.name)}
            \\try{d8.wasm.deserializeModule(bytes)}catch(e){log.push(e.name)}
            \\Realm.createAllowCrossRealmAccess();
            \\performance.measureMemory({detailed:true}).then(s=>{
            \\ let t=s.total;log.push(s.current.jsMemoryEstimate>0,s.other.length,
            \\ t.jsMemoryRange[0]<=t.jsMemoryEstimate && t.jsMemoryEstimate<=t.jsMemoryRange[1],
            \\ typeof s.WebAssembly.code);
            \\});
        , "deserialize.js");
        try std.testing.expectEqual(mode, e.options.jit);
        try e.drainJobs();
        const result = try e.eval("log.join()", "measurement.js");
        try std.testing.expectEqualStrings("1,true,true,Error,CompileError,true,1,true,number", result.bytes());
    }
}

test "compact syntax nodes keep spread commas distinct from invalid rest and preserve nested catches" {
    if (@sizeOf(usize) == 8) {
        try std.testing.expect(@sizeOf(@import("ast.zig").Node) <= 56);
        try std.testing.expect(@sizeOf(@import("ast.zig").Property) <= 40);
    }
    var e = try Engine.init(std.testing.allocator, .{});
    defer e.deinit();
    const result = try e.eval(
        \\const xs=[1,2], ys=[0,...xs,], o={...{p:3},}, log=[];
        \\function join(...a){return a.join("+")}
        \\const first=(...args)=>args[0];
        \\let [n,...r]=ys, {p,...t}={...o,q:4};
        \\log.push(n,join(...r,),first(...xs,),p,t.q);
        \\for(const bad of ["function f(...x,){}","(...a,)=>a","let [...r,]=[]","let {...r,}={}","({...r,}={})","([...r,]=[])"]){
        \\  try{try{eval(bad);log.push("invalid")}catch(e){if(!(e instanceof SyntaxError))throw e;log.push("caught")}}
        \\  finally{log.push("end")}
        \\}
        \\log.join()
    , "syntax-records.js");
    try std.testing.expectEqualStrings("0,1+2,1,3,4,caught,end,caught,end,caught,end,caught,end,caught,end,caught,end", result.bytes());
}

test "fresh array results publish only initialized elements and keep separate mutable storage" {
    var e = try Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer e.deinit();
    const O = @import("heap.zig").Object;
    for ([_]usize{ 0, 1, 3, 10, 64 }) |capacity| {
        const initial = [_]Value{ Value.int(7), Value.empty, Value.undef };
        const a = O.from(try e.arrayWithCapacity(&initial, capacity));
        try std.testing.expectEqual(initial.len, a.indexedLength());
        try std.testing.expectEqual(initial.len, a.itemSlice().len);
        try std.testing.expect(a.itemList().capacity >= @max(initial.len, capacity));
        for (initial, a.itemSlice()) |left, right| try std.testing.expect(left.is(right));
    }
    _ = try e.eval(
        \\function make(xs,ys) {
        \\  const left=xs.slice(),both=left.concat(ys);
        \\  const first=left.splice(0,1);
        \\  return [both,first,left,ys.filter(Math.abs),ys.map(Math.abs)];
        \\}
        \\const item={x:7},xs=[item,,3],ys=[0,-2,3,0,4,-8,9,10];
        \\let parts;
        \\for(let i=0;i<100;i++)parts=make(xs,ys);
        \\xs[0]=null;ys[2]=7;
    , "fresh-result.js");
    try e.collect();
    const result = try e.eval(
        \\const [both,first,left,filtered,mapped]=parts;
        \\first[0].x++;both[3]=99;filtered[0]=1;mapped.push(4);
        \\[both[0]===item,item.x,1 in both,0 in left,left.length,first.length,ys[0],filtered,mapped].join()
    , "fresh-alias.js");
    try std.testing.expectEqualStrings("true,8,false,false,2,1,0,1,3,4,-8,9,10,0,2,3,0,4,8,9,10,4", result.bytes());
}

test "baseline call frequencies saturate at each site and clear independently of strict mode" {
    if (!jit_supported) return error.SkipZigTest;
    const bc = @import("bytecode.zig");
    if (@sizeOf(usize) == 8) try std.testing.expectEqual(40, @sizeOf(bc.Inst));
    var engine = try Engine.init(std.testing.allocator, .{
        .jit = .baseline,
        .dialect = .{ .d8 = true, .native_syntax = true },
    });
    defer engine.deinit();
    const caller = try engine.eval(
        \\function Box(x){this.x=x}
        \\function add(x){return x+1}
        \\function work(a){"use strict";if(a)return new Box(a);return add(a)}
        \\work(7);for(let i=0;i<200;i++)work(0);work
    , "site-counts.js");
    const code = @import("heap.zig").Object.from(caller).functionCode().?;
    var seen: usize = 0;
    for (code.insts) |ins| {
        if (ins.op != .call and ins.op != .construct) continue;
        try std.testing.expect(ins.flags.strict);
        try std.testing.expectEqual(@as(u7, if (ins.op == .construct) 1 else 127), ins.flags.samples);
        seen += 1;
    }
    try std.testing.expectEqual(2, seen);
    _ = try engine.eval("%ClearFunctionFeedback(work)", "clear-site-counts.js");
    for (code.insts) |ins| {
        if (ins.op != .call and ins.op != .construct) continue;
        try std.testing.expect(ins.flags.strict);
        try std.testing.expectEqual(0, ins.flags.samples);
    }
}

test "object patterns use static names and build an exclusion list only with rest" {
    var engine = try Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const Object = @import("heap.zig").Object;
    const simple = try engine.eval(
        \\function bind({x,y:z=0}){return x+z}
        \\bind({x:4});bind
    , "named-bindings.js");
    var reads: usize = 0;
    for (Object.from(simple).functionCode().?.insts) |ins| {
        try std.testing.expect(ins.op != .array and ins.op != .push);
        if (ins.op != .get) continue;
        try std.testing.expect(ins.e != 0);
        reads += 1;
    }
    try std.testing.expectEqual(2, reads);
    const rest = try engine.eval(
        \\const o={x:2,y:3,z:4};
        \\const {x,[String("y")]:y,...tail}=o;
        \\[x,y,Object.keys(tail),tail.z].join()
    , "rest-bindings.js");
    try std.testing.expectEqualStrings("2,3,z,4", rest.bytes());
}

test "vectorized writes reuse the validated key range and preserve odd tails and method changes" {
    if (!jit_supported) return error.SkipZigTest;
    var e = try Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer e.deinit();
    const result = try e.eval(
        \\function load(m,n,d) { for(let i=0;i<n;i++) m.set(i+d,i); }
        \\const table=new Map();
        \\load(table,101,-30);
        \\const result=[table.size,table.get(-30),table.get(70)];
        \\const alternate=new Map();
        \\let calls=0;
        \\alternate.set=function(k,v) { calls++; Map.prototype.set.call(this,k,v+1); };
        \\load(alternate,9,2);
        \\const frac=new Map();
        \\load(frac,5,0.5);
        \\result.concat(calls,alternate.get(10),frac.get(4.5)).join()
    , "vector-map-range.js");
    try std.testing.expectEqualStrings("101,0,100,9,9,4", result.bytes());
    try std.testing.expect(e.stats.vector_iterations == 100);
    try std.testing.expect(e.stats.collection_writes == 101);
}

test "editing the sole property keeps its descriptor in place and invalidates revisions" {
    const Object = @import("heap.zig").Object;
    var e = try Engine.init(std.testing.allocator, .{});
    defer e.deinit();
    const re = Object.from(try e.eval("const re = /x/g; re", "single.js"));
    const proto = Object.from(try e.eval("function C() {} const proto = C.prototype; proto", "single.js"));
    const index = re.props.storage.dict.?;
    const ctor = proto.props.storage.dict.?;
    try std.testing.expect(index.* == .single and ctor.* == .single);
    try e.requestCollection(true);
    const first = e.heap.revision(re).?;
    const second = e.heap.revision(proto).?;
    _ = try e.eval(
        \\Object.defineProperty(re, 'lastIndex', { value: 3, writable: false });
        \\Object.defineProperty(proto, 'constructor', { get() { return [re.lastIndex]; } });
    , "single.js");
    try std.testing.expect(index == re.props.storage.dict.? and ctor == proto.props.storage.dict.?);
    try std.testing.expect(first != e.heap.revision(re).? and second != e.heap.revision(proto).?);
    try e.requestCollection(true);
    const result = try e.eval(
        \\re.extra = 4; proto.extra = 5;
        \\[proto.constructor[0], Reflect.set(re, 'lastIndex', 0), re.extra + proto.extra].join()
    , "single.js");
    try std.testing.expectEqualStrings("3,false,9", result.bytes());
}

test "cold static property feedback is initialized before a reentrant getter" {
    var engine = try Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const prefix =
        \\let nested=false,calls=0;
        \\function read(o,b){
        \\  if (!b) return 0;
        \\  return o.a+o.b+o.c+o.d+o.e+o.f+o.g+o.h+
        \\         o.i+o.j+o.k+o.l+o.m+o.n+o.o+o.p+
        \\         o.q+o.r+o.s+o.t+o.u+o.v+o.w+o.x;
        \\}
        \\const v={a:1,b:1,c:1,d:1,e:1,f:1,g:1,h:1,i:1,j:1,k:1,l:1,m:1,n:1,o:1,p:1,q:1,r:1,s:1,t:1,u:1,v:1,w:1,x:1};
        \\read(v,false)
    ;
    // Large source units can defer feedback storage for fixed keys.
    const source = try std.testing.allocator.alloc(u8, 64 * 1024);
    defer std.testing.allocator.free(source);
    @memcpy(source[0..prefix.len], prefix);
    @memset(source[prefix.len..], ' ');
    const code = try engine.compile(source, "static-paths.js");
    defer engine.releaseCode(code);
    try std.testing.expectEqual(0, (try engine.run(code)).asNum());
    const child = code.children[0];
    try std.testing.expect(child.activated);
    const used = code.owner.?.references.items.len;
    var cold: usize = 0;
    for (child.insts) |ins| cold += @intFromBool(ins.slot == .pending_property);
    try std.testing.expectEqual(24, cold);

    const total = try engine.eval(
        \\Object.defineProperty(v, "a", {get(){
        \\  ++calls;
        \\  if(nested)return 1;
        \\  nested=true;
        \\  return read(v,true);
        \\}});
        \\read(v,true)
    , "reenter.js");
    try std.testing.expectEqual(47, total.asNum());
    try engine.collect();
    try std.testing.expectEqual(2, (try engine.eval("calls", "calls.js")).asNum());
    try std.testing.expectEqual(used, code.owner.?.references.items.len);
    var filled: usize = 0;
    for (child.insts) |ins| filled += @intFromBool(ins.cache() != null);
    try std.testing.expectEqual(24, filled);
}
