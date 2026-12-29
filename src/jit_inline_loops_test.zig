//! Loop invariants, method dispatch, bounds and backedge recovery.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");

test "SSA loop backedges carry swaps and resume an accessor in a later iteration" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const check = try vm.eval(
        \\function walk(o,p){
        \\  var x=1,y=2,t,sum=0;
        \\  const k=o.factor+3;
        \\  while(p!=null){
        \\    o.n+=1;
        \\    t=x;x=y;y=t;
        \\    sum+=p.x*k+x;
        \\    p=p.next;
        \\  }
        \\  return sum+o.n;
        \\}
        \\function outer(o,p){return walk(o,p)}
        \\const state={n:0,factor:4}, c={x:3,next:null}, b={x:2,next:c}, a={x:1,next:b};
        \\let last, seen=[];
        \\for(let i=0;i<350;i++){state.n=0;last=outer(state,a)}
        \\[last,state.n,outer(state,null)].join()
    , "loop.js");
    try std.testing.expectEqualStrings("50,3,3", check.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 100);
    const exits = vm.stats.inline_bailouts;
    const reentries = vm.stats.ssa_osr;
    const changed = try vm.eval(
        \\Object.defineProperty(b,"x",{get(){seen.push(state.n);state.factor=10;return 4}});
        \\state.n=0;
        \\[outer(state,a),state.n,seen].join()
    , "changed.js");
    try std.testing.expectEqualStrings("64,3,2", changed.bytes());
    try std.testing.expect(vm.stats.ssa_osr > reentries);
    try std.testing.expectEqual(exits + 1, vm.stats.inline_bailouts);
}

test "SSA loop invariant checks recover at the preheader before any trip or conditional conversion" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\var bias=2;
        \\function step(o){o.calls++;return o.seed[0]+bias}
        \\function run(o,n){
        \\  o.starts++;
        \\  let s=0;
        \\  while(n>0){n--;s+=step(o)}
        \\  return s;
        \\}
        \\function shell(o,n){return run(o,n)}
        \\const o={seed:[1],calls:0,starts:0};
        \\let r;
        \\for(let i=0;i<400;i++)r=shell(o,3);
        \\[r,o.starts,o.calls].join()
    , "preheader.js");
    try std.testing.expectEqualStrings("9,400,1200", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 100);
    try std.testing.expect(vm.stats.ssa.hoisted >= 2);
    const exits = vm.stats.inline_bailouts;
    const late = try vm.eval(
        \\let log=[],count=0;
        \\bias={valueOf(){log.push(o.calls);if(++count===5)throw 77;return count}};
        \\const x=shell(o,0);
        \\const y=shell(o,3);
        \\try{shell(o,4)}catch(e){log.push(e)}
        \\[x,y,o.starts,o.calls,log.join()].join()
    , "preheader-exit.js");
    try std.testing.expectEqualStrings("0,9,403,1205,1201,1202,1203,1204,1205,77", late.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > exits);
}

test "SSA loop keeps hoisted values live across nested branches, calls and materialization" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\var lhs=3,rhs=7;
        \\function Box(x){this.x=x}
        \\function part(o,n){
        \\  let v=0;
        \\  while(n>0){
        \\    if(n&1)v+=lhs;
        \\    else v+=rhs;
        \\    o.last=new Box(v);
        \\    n--;
        \\  }
        \\  return v;
        \\}
        \\function work(o,n){
        \\  let v=0;
        \\  while(n>0){v+=part(o,n);n--}
        \\  return v;
        \\}
        \\function shell(o,n){return work(o,n)}
        \\const o={last:null};
        \\let r;
        \\for(let j=0;j<300;j++)r=shell(o,4);
        \\const saved=o.last;
        \\lhs=9;rhs=2;
        \\[r,saved.x,shell(o,4),o.last.x].join()
    , "nested-hoist.js");
    try std.testing.expectEqualStrings("46,3,62,9", result.bytes());
    try std.testing.expect(vm.stats.ssa.hoisted >= 2);
    try std.testing.expect(vm.stats.ssa_constructors > 500);
}

test "SSA loop carries the last stored field from each arm and restores the previous trip at an accessor" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function execute(o,n){
        \\  o.progress=0;
        \\  o.sum=0;
        \\  while(o.progress<n){
        \\    const k=o.progress;
        \\    o.sum+=o.data[k];
        \\    if(k&1)o.progress=k+3;
        \\    else o.progress=k+1;
        \\  }
        \\  return o.sum;
        \\}
        \\function run(o,n){return execute(o,n)}
        \\const o={progress:0,sum:0,data:[1,2,3,4,5,6]};
        \\for(let i=0;i<400;i++)run(o,6);
        \\[o.sum,o.progress,run(o,0),o.progress].join()
    , "field-phi.js");
    try std.testing.expectEqualStrings("14,8,0,0", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 200);
    try std.testing.expect(vm.stats.ssa.carried > 0);
    const before = vm.stats.inline_bailouts;
    const late = try vm.eval(
        \\const events=[];
        \\Object.defineProperty(o.data,4,{get(){events.push(o.progress,o.sum);o.progress=50;return 11}});
        \\[run(o,6),o.progress,events.join()].join()
    , "field-phi-exit.js");
    try std.testing.expectEqualStrings("20,8,4,3", late.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > before);
}

test "SSA loop rejects field forwarding after a possible alias and preserves parallel carried swaps" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function execute(o,p,n){
        \\  o.x=1;
        \\  let b=2;
        \\  do{
        \\    const t=o.x;
        \\    o.x=b; b=t;
        \\    if(n&1)p.x=7;
        \\    n--;
        \\  }while(n);
        \\  return o.x*10+b;
        \\}
        \\function run(o,p,n){return execute(o,p,n)}
        \\const o={x:0},p={x:0};
        \\for(let i=0;i<400;i++)run(o,p,5);
        \\[run(o,p,5),run(o,o,5),run(o,p,6),run(o,o,6)].join()
    , "field-alias.js");
    try std.testing.expectEqualStrings("21,71,12,72", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 200);
}

test "SSA field and local loop phis exchange slots without clobbering each other" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function exchange(o,n){
        \\  o.x=3;
        \\  let b=5;
        \\  do{const t=o.x;o.x=b;b=t;n--}while(n);
        \\  return o.x*10+b;
        \\}
        \\function run(o,n){return exchange(o,n)}
        \\const o={x:0};
        \\for(let i=0;i<400;i++)run(o,1+i%7);
        \\[run(o,3),run(o,4),run(o,1),run(o,16)].join()
    , "parallel.js");
    try std.testing.expectEqualStrings("53,35,53,35", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 200);
    try std.testing.expect(vm.stats.ssa.carried > 0);
}

test "SSA loop hoists inherited calls but checks the live chain at every receiver change" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function Node(x,next){this.x=x;this.next=next}
        \\Node.prototype.read=function(){return this.x};
        \\Node.prototype.more=function(){return this.next};
        \\function traverse(o,start){
        \\  o.node=start;
        \\  let sum=0;
        \\  while(o.node!=null){
        \\    o.visits++;
        \\    sum+=o.node.read();
        \\    o.node=o.node.more();
        \\  }
        \\  return sum;
        \\}
        \\function run(o,x){return traverse(o,x)}
        \\const o={node:null,visits:0},b=new Node(5,null),a=new Node(3,b);
        \\let r;
        \\for(let i=0;i<400;i++)r=run(o,a);
        \\[r,o.visits].join()
    , "prototype-loop.js");
    try std.testing.expectEqualStrings("8,800", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 200);
    try std.testing.expect(vm.stats.ssa.hoisted >= 4);
    const before = vm.stats.inline_bailouts;
    const late = try vm.eval(
        \\let events=[];
        \\const other=Object.create(Node.prototype);
        \\Object.defineProperty(other,"read",{get(){
        \\  events.push(this===b,o.visits);return function(){return 4*this.x}
        \\}});
        \\Object.setPrototypeOf(b,other);
        \\[run(o,a),o.visits,events.join()].join()
    , "second-prototype.js");
    try std.testing.expectEqualStrings("23,802,true,802", late.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > before);
    try vm.collect();
    const replace = try vm.eval(
        \\Object.setPrototypeOf(b,Node.prototype);
        \\Node.prototype.read=function(){events.push(this.x);return this.x+1};
        \\[run(o,null),run(o,a),o.visits,events.join()].join()
    , "method-replacement.js");
    try std.testing.expectEqualStrings("0,10,804,true,802,3,5", replace.bytes());
}

test "SSA loop reloads an inherited method after a store through a possible alias" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function a(){return 1}
        \\function b(){return 7}
        \\function work(o,holder,f){
        \\  let n=3,total=0;
        \\  while(n>0){
        \\    total+=o.fn();
        \\    holder.fn=f;
        \\    n--;
        \\  }
        \\  return total;
        \\}
        \\function run(o,h,f){return work(o,h,f)}
        \\const proto={fn:a},o={__proto__:proto,k:1},h={fn:a};
        \\let r;
        \\for(let i=0;i<400;i++)r=run(o,h,b);
        \\[r,run(o,proto,b),run(o,h,a)].join()
    , "holder-alias.js");
    try std.testing.expectEqualStrings("3,15,21", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 200);
}

test "SSA transitions after a loop invalidate aliased reads and stop before a new setter" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\Object.prototype.added=2;
        \\function update(s,a,b,k){
        \\  s.n++;const old=a.added;
        \\  let target=a;for(var i=0;i<k;i++)target=b;
        \\  target.added=9;
        \\  return old+Math.max(0,a.added)+a.x;
        \\}
        \\function batch(s,n){
        \\  let r=0;for(let i=0;i<n;i++)r+=update(s,{x:1},{x:2},i&1);
        \\  return r;
        \\}
        \\const s={n:0};
        \\[batch(s,400),s.n].join()
    , "transition-phi.js");
    try std.testing.expectEqualStrings("3400,400", warm.bytes());
    try std.testing.expect(vm.stats.ssa_transitions > 300);
    try vm.collect();
    const result = try vm.eval(
        \\const log=[];
        \\Object.defineProperty(Object.prototype,"added",{get(){log.push("get",s.n,this.x);return 2},
        \\  set(v){log.push("set",s.n,this.x,v);throw "stop"},configurable:true});
        \\try{batch(s,1)}catch(e){log.push(e,s.n)}
        \\delete Object.prototype.added;
        \\log.join()
    , "transition-phi-miss.js");
    try std.testing.expectEqualStrings("get,401,1,set,401,1,9,stop,401", result.bytes());
}

test "SSA lexical loops restore the iteration and prior stores at a cold global read" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function sum(s,a,stop){
        \\  let t=0;
        \\  for(let i=0;i<a.length;i++){
        \\    t+=a[i].x;
        \\    s.n++;
        \\    if(i===stop)return lateHook(s,i,t);
        \\  }
        \\  return t
        \\}
        \\function batch(s,a,stop,n){let t=0;for(let i=0;i<n;i++)t+=sum(s,a,stop);return t}
        \\const s={n:0},a=[{x:1},{x:2},{x:3},{x:4}];
        \\[batch(s,a,-1,300),s.n].join()
    , "lexical.js");
    try std.testing.expectEqualStrings("3000,1200", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 200);
    const result = try vm.eval(
        \\const log=[];
        \\try{batch(s,a,2,1)}catch(e){log.push(e.name,s.n)}
        \\globalThis.lateHook=function(state,i,t){log.push(state===s,i,t,state.n);return 100+t};
        \\log.push(batch(s,a,2,1));
        \\Object.defineProperty(a,2,{get(){log.push("get",s.n);return {x:9}}});
        \\log.push(batch(s,a,-1,1),s.n);
        \\log.join()
    , "lexical-cold.js");
    try std.testing.expectEqualStrings("ReferenceError,1203,true,2,6,1206,106,get,1208,16,1210", result.bytes());
    try std.testing.expect(vm.stats.reconstructed_frames > 0);
}

test "SSA coalesced loop bindings across branch callees retain the pre-getter values on exit" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\var bitset=7,bias=3;
        \\function odd(s,n){let x=bias,m=bitset;s.odd++;return s.a.x+(n&m)+x}
        \\function even(s,n){let x=bias,m=bitset;s.even++;return s.b.x+n+m+x}
        \\function fold(s,n){let r=0;while(n>0){if(n&1)r+=odd(s,n);else r+=even(s,n);n--}return r}
        \\function top(s,n){return fold(s,n)}
        \\const s={a:{x:4},b:{x:11},odd:0,even:0},log=[];
        \\let r;for(let i=0;i<350;i++)r=top(s,6);
        \\log.push(r,s.odd,s.even);
        \\bias=-4;log.push(top(s,5));
        \\Object.defineProperty(s.b,"x",{get(){log.push(s.odd,s.even);bias+=20;bitset=2;return 17}});
        \\log.push(top(s,4),s.odd,s.even,top(s,0),top(s,3),s.odd,s.even);
        \\log.join()
    , "coalesced-loop-bindings.js");
    try std.testing.expectEqualStrings("105,1050,1050,43,1053,1053,1054,1054,1056,1055,123,1055,1054,0,159,1057,1055", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 200);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
    try std.testing.expect(vm.stats.reconstructed_frames >= 2);
    try std.testing.expect(vm.call_depth == 0);
}

test "SSA equality preheaders handle changed constants, zero trips and observable coercion" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\var pivot=3, other=-0;
        \\const log=[],s={starts:0,calls:0};
        \\function work(o,n){
        \\  o.starts++;
        \\  let total=0;
        \\  while(n>0){o.calls++;if(n==pivot)total+=10;if(n-1===other)total++;n--}
        \\  return total;
        \\}
        \\function run(n){return work(s,n)}
        \\let answer;
        \\for(let i=0;i<300;i++)answer=run(4);
        \\log.push(answer);
        \\pivot=2;other=1;log.push(run(4));
        \\pivot={valueOf(){log.push(s.starts,s.calls);return 1}};
        \\log.push(run(0),run(2));
        \\other=NaN;log.push(run(1),s.starts,s.calls);
        \\log.join()
    , "equality-preheaders-handle.js");
    try std.testing.expectEqualStrings("11,11,303,1205,303,1206,0,11,304,1207,10,304,1207", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 200);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA keeps compiled whole-loop specializations through a cross-script forwarding closure" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    _ = try vm.eval(
        \\function total(n,seed){let v=seed;for(let i=0;i<n;i++)v+=i;return v}
        \\function bind(fn,n){return seed=>fn(n,seed)}
        \\const sum=bind(total,1024);
        \\for(let i=0;i<90;i++)sum(0);
    , "reduction.js");
    const before = vm.stats.series_loops;
    try std.testing.expect(before > 0);
    const value = try vm.eval(
        \\function call(f,i){return f(i)}
        \\let result=0;
        \\for(let j=0;j<180;j++)result+=call(sum,j&1);
        \\result
    , "consumer.js");
    try std.testing.expectEqual(180 * 523776 + 90, value.asNum());
    try std.testing.expectEqual(before + 180, vm.stats.series_loops);
}

test "SSA loop feedback is per invocation, saturates and clears with the call target" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit = .baseline, .dialect = .{ .d8 = true, .native_syntax = true } });
    defer vm.deinit();
    const closure = try vm.eval(
        \\function work(n){let sum=0;while(n>0)sum+=n--;return sum}
        \\for(let i=0;i<40;i++)work(3);
        \\work
    , "small.js");
    const code = @import("heap.zig").Object.from(closure).functionCode().?;
    try std.testing.expectEqual(3, code.peak_backedges);
    _ = try vm.eval("work(300);work(1)", "large.js");
    try std.testing.expectEqual(255, code.peak_backedges);
    _ = try vm.eval("%ClearFunctionFeedback(work)", "clear.js");
    try std.testing.expectEqual(0, code.peak_backedges);
    _ = try vm.eval("work(4)", "small-again.js");
    try std.testing.expectEqual(4, code.peak_backedges);
}

test "SSA loop method cache reloads prototypes on entry and reconstructs getters and primitive calls" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function one(x){return this.n+x}
        \\function two(x){return this.n-x}
        \\function three(x){return this.n*2+x}
        \\function make(fn,n){let o=Object.create({read:fn});o.n=n;return o}
        \\function sum(s,items){
        \\  let t=0;
        \\  for(let i=0;i<items.length;i++){
        \\    s.visits++;
        \\    t+=items[i].read(i)
        \\  }
        \\  return t
        \\}
        \\function batch(s,items,n){let t;for(let j=0;j<n;j++)t=sum(s,items);return t}
        \\let a=make(one,3),b=make(two,8),c=make(three,5);
        \\let items=[a,a,b,b,c,c,a,a,b,b,c,c],s={visits:0},log=[];
        \\log.push(batch(s,items,400),s.visits);
        \\Object.getPrototypeOf(b).read=one;
        \\log.push(batch(s,items,1),s.visits);
        \\Object.setPrototypeOf(a,{get read(){log.push(s.visits);return two}});
        \\log.push(batch(s,items,1),s.visits);
        \\items[4]=0;
        \\try{batch(s,items,1)}catch(e){log.push(e.name,s.visits)}
        \\log.join()
    , "loop-method-cache.js");
    try std.testing.expectEqualStrings("106,4800,150,4812,4813,4814,4819,4820,122,4824,4825,4826,TypeError,4829", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa_method_hits > 1800);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
}

test "SSA loop method cache excludes prototype writes through a different receiver" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function plus(x){return x+1}
        \\function minus(x){return x-1}
        \\function twice(x){return x*2}
        \\function change(items,owner,f,g){
        \\  let total=0;
        \\  for(let i=0;i<items.length;++i){
        \\    owner.read=(i&1)?f:g;
        \\    total+=items[i].read(i);
        \\  }
        \\  return total
        \\}
        \\function batch(items,owner,f,g,n){let t;for(let j=0;j<n;j++)t=change(items,owner,f,g);return t}
        \\let holder={read:plus},a=Object.create(holder),b=Object.create({read:minus}),c=Object.create({read:twice});
        \\let items=[a,a,b,b,c,c,a,a,a],log=[];
        \\log.push(batch(items,holder,plus,minus,400),holder.read(0));
        \\log.push(batch(items,holder,minus,twice,1),holder.read(3));
        \\log.join()
    , "loop-method-cache.js");
    try std.testing.expectEqualStrings("42,-1,55,6", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa_method_hits == 0);
}

test "SSA loop method dispatch separates nested alternatives and resumes at a replaced call" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function p(x){return this.k+x}
        \\function q(x){return this.k-x}
        \\function inner(x){return this.f(x)}
        \\function alpha(x){return this.k+x*2}
        \\function beta(x){return this.k+x*3}
        \\function gamma(x){return this.k+x*4}
        \\function entry(m,k,f){let v=Object.create({m:m});v.k=k;v.f=f;return v}
        \\let a=entry(inner,1,p),b=entry(alpha,2,p),c=entry(beta,3,q),d=entry(gamma,4,q);
        \\let e=Object.create(Object.getPrototypeOf(a));e.k=10;e.f=q;
        \\function walk(s,v){
        \\  let total=0;
        \\  for(let j=0;j<v.length;j++){
        \\    s.n++;
        \\    total+=v[j].m(j)
        \\  }
        \\  return total
        \\}
        \\function loop(s,v,n){let total;for(let i=0;i<n;i++)total=walk(s,v);return total}
        \\let list=[a,a,e,e,b,b,c,c,d,d],s={n:0},log=[];
        \\log.push(loop(s,list,400),s.n);
        \\Object.getPrototypeOf(b).m=gamma;
        \\log.push(loop(s,list,1),s.n);
        \\Object.getPrototypeOf(c).m=function(j){log.push(this===c,s.n,j);return j};
        \\log.push(loop(s,list,1),s.n);
        \\Object.getPrototypeOf(d).m=null;
        \\try{loop(s,list,1)}catch(ex){log.push(ex.name,s.n)}
        \\log.join()
    , "loop-method-dispatch.js");
    try std.testing.expectEqualStrings("161,4000,179,4010,true,4017,6,true,4018,7,147,4020,true,4027,6,true,4028,7,TypeError,4029", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa_method_hits > 1400);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
}

test "SSA loop method dispatch preserves each evaluated closure with shared code" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function make(z){let o=Object.create({f:function(x){return this.k+x+z}});o.k=z;return o}
        \\function body(v){
        \\  let total=0;
        \\  for(let j=0;j<v.length;j++)total+=v[j].f(j);
        \\  return total
        \\}
        \\function loop(v,n){let total;for(let i=0;i<n;i++)total=body(v);return total}
        \\let a=make(2),b=make(3),c=make(4),log=[];
        \\let list=[a,a,b,b,c,c];
        \\log.push(loop(list,400));
        \\Object.getPrototypeOf(b).f=c.f;
        \\log.push(loop(list,2));
        \\Object.getPrototypeOf(a).f=function(x){log.push(this===a,x);return 20+x};
        \\log.push(loop(list,1));
        \\log.join()
    , "loop-method-dispatch.js");
    try std.testing.expectEqualStrings("51,53,true,0,true,1,85", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa_method_hits > 900);
    try std.testing.expect(vm.stats.inline_bailouts == 1);
}

test "SSA loop method dispatch shares a checked path across distinct receivers and rejects shadowing" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function a(i){return this.x+i}
        \\function b(i){return this.x-i}
        \\function c(i){return this.x*2}
        \\function loop(items,s){
        \\  let n=0;
        \\  for(let j=0;j<items.length;j++){s.t++;n+=items[j].m(j)}
        \\  return n
        \\}
        \\function batch(items,s,n){let t;for(let i=0;i<n;i++)t=loop(items,s);return t}
        \\let p=[{m:a},{m:b},{m:c}],s={t:0},items=[],log=[];
        \\for(let i=0;i<24;i++){let o=Object.create(p[i%3]);o.x=i+10;items.push(o)}
        \\log.push(batch(items,s,400),s.t);
        \\p[0].m=b;
        \\log.push(batch(items,s,1),s.t);
        \\items[6].m=c;
        \\log.push(batch(items,s,1),s.t);
        \\Object.setPrototypeOf(items[3],{get m(){log.push(this.x,s.t);return a}});
        \\log.push(batch(items,s,1),s.t);
        \\items[0]=Object.create({});
        \\try{batch(items,s,1)}catch(e){log.push(e.name,s.t)}
        \\log.join()
    , "loop-method-dispatch.js");
    try std.testing.expectEqualStrings("688,9600,520,9624,542,9648,13,9652,548,9672,TypeError,9673", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa_method_hits > 6700);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA loop hoists invariant field chains across sibling calls and resumes before every effect" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function getA(o){return o.data.list.length+o.data.cost}
        \\function getB(o){return o.data.cost-o.data.list.length}
        \\function work(s,o,n){
        \\  s.calls++;
        \\  let total=0;
        \\  for(let i=0;i<n;++i){
        \\    s.steps++;
        \\    total+=(i&1)?getA(o):getB(o)
        \\  }
        \\  return total
        \\}
        \\function batch(s,o,n,k){let r;for(let j=0;j<k;++j)r=work(s,o,n);return r}
        \\let s={calls:0,steps:0},o={data:{list:[9,3],cost:4}},log=[];
        \\log.push(batch(s,o,4,400),s.calls,s.steps);
        \\o.data.cost=7;
        \\o.data.list.push(5);
        \\log.push(batch(s,o,3,1),s.calls,s.steps);
        \\o.data=null;
        \\log.push(batch(s,o,0,1),s.calls,s.steps);
        \\o.data={list:[0],get cost(){log.push(s.steps);return s.steps%10}};
        \\log.push(batch(s,o,3,1),s.calls,s.steps);
        \\o.data={list:[],get cost(){throw s.steps}};
        \\try{batch(s,o,4,1)}catch(e){log.push(e,s.calls,s.steps)}
        \\log.join()
    , "loop-hoists-invariant.js");
    try std.testing.expectEqualStrings("16,400,1600,18,401,1603,0,402,1603,1604,1605,1606,14,403,1606,1607,404,1607", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.hoisted >= 8);
    try std.testing.expect(vm.stats.ssa.loads_removed >= 5);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
}

test "SSA loop retains every aliased field and array length read after a conditional resize" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function leaf(root){return root.data.list.length+root.data.n}
        \\function work(root,a,b,n){
        \\  let t=0;
        \\  for(let i=0;i<n;i++){
        \\    t+=leaf(root);
        \\    if((i&1)===1){a.n+=3;b.pop()}
        \\  }
        \\  return t
        \\}
        \\function batch(root,a,b,k){let t;for(let j=0;j<k;j++)t=work(root,a,b,5);return t}
        \\let d={list:[1,2,3,4,5],n:1},root={data:d},other={list:[],n:3},log=[];
        \\log.push(batch(root,other,[0,1,2],400),other.n);
        \\log.push(batch(root,d,d.list,1),d.n,d.list.length);
        \\log.push(batch(root,d,d.list,1),d.n,d.list.length);
        \\log.join()
    , "loop-retains-every.js");
    try std.testing.expectEqualStrings("30,2403,38,7,3,58,13,1", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.hoisted >= 3);
}

test "SSA loop shares a lifted receiver path but checks each live method before the first trip" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function left(i){return this.k+i}
        \\function right(i){return this.k-i}
        \\function twice(i){return this.k+i+i}
        \\function scan(task,state,n){
        \\  state.runs++;
        \\  let t=0;
        \\  for(let i=0;i<n;i++){
        \\    state.calls++;
        \\    t+=task.cursor.left(i)+task.cursor.right(i)
        \\  }
        \\  return t
        \\}
        \\function batch(task,state,n,k){let t;for(let j=0;j<k;++j)t=scan(task,state,n);return t}
        \\let p={left,right},cursor=Object.create(p),state={runs:0,calls:0},log=[];
        \\cursor.k=7;
        \\let task={cursor};
        \\log.push(batch(task,state,4,400),state.runs,state.calls);
        \\p.right=twice;
        \\log.push(batch(task,state,3,1),state.runs,state.calls);
        \\Object.setPrototypeOf(cursor,{left,get right(){log.push(state.calls);return right}});
        \\log.push(batch(task,state,0,1),state.runs,state.calls);
        \\log.push(batch(task,state,2,1),state.runs,state.calls);
        \\Object.defineProperty(cursor,"right",{get(){throw state.calls}});
        \\try{batch(task,state,4,1)}catch(e){log.push(e,state.runs,state.calls)}
        \\log.join()
    , "loop-shares-a.js");
    try std.testing.expectEqualStrings("56,400,1600,51,401,1603,0,402,1603,1604,1605,28,403,1605,1606,404,1606", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.hoisted >= 6);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
}

test "SSA closed nested loops preserve unaffected fields across calls including zero trips" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function walk(o,n){
        \\  let v=0;
        \\  for(let j=0;j<n;++j){o.count++;v+=j}
        \\  return v
        \\}
        \\function body(s,o,n){
        \\  o.r++;
        \\  let before=s.k;
        \\  let v=walk(o,n);
        \\  return before+s.k+v
        \\}
        \\function batch(s,o,n,k){let t;for(let i=0;i<k;i++)t=body(s,o,n);return t}
        \\let o={r:0,count:0,k:5},log=[];batch(o,o,0,1);
        \\log.push(batch(o,o,4,400),o.count);
        \\log.push(batch(o,o,0,1),o.count);
        \\Object.defineProperty(o,"k",{get(){log.push(o.count);return o.count}});
        \\log.push(batch(o,o,3,1),o.count);
        \\log.join()
    , "closed-nested-loops.js");
    try std.testing.expectEqualStrings("16,1600,10,1600,1600,1603,3206,1603", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.depth >= 2);
    try std.testing.expect(vm.stats.ssa.loads_removed > 0);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA closed nested loops kill aliased values and bounds on conditional stores and resizes" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function walk(s,a,n){
        \\  for(let j=0;j<n;++j){
        \\    if((j&1)===0){s.k+=4;a.pop()}
        \\  }
        \\}
        \\function body(o,s,a,b,n){
        \\  o.r++;
        \\  let before=o.k+a.length;
        \\  walk(s,b,n);
        \\  return before+o.k+a.length
        \\}
        \\function batch(o,s,a,b,n){let t;for(let i=0;i<n;i++)t=body(o,s,a,b,4);return t}
        \\let o={r:0,k:5},s={k:1},a=[1,2,3,4],log=[];
        \\log.push(batch(o,s,a,[1],400),s.k);
        \\log.push(batch(o,o,a,a,1),o.k,a.length);
        \\log.push(batch(o,o,a,a,1),o.k,a.length);
        \\log.join()
    , "closed-nested-loops.js");
    try std.testing.expectEqualStrings("18,3201,24,13,2,36,21,0", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.depth >= 3);
    try std.testing.expect(vm.stats.ssa_array_calls > 600);
}

test "SSA loop shares a dense preheader guard across branch arms while retaining holes and zero trips" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function checksum(a,b,n){
        \\  let sum=0;
        \\  for(let i=0;i<n;i++){
        \\    b.count++;
        \\    if(i&1)sum+=a[i&3]+a[2];else sum+=a[2]+a[i&3];
        \\  }
        \\  return sum;
        \\}
        \\function run(a,b,n){b.runs++;return checksum(a,b,n)}
        \\let b={count:0,runs:0}, log=[],a=[2,3,4,5],total=0;
        \\for(let j=0;j<400;j++)total+=run(a,b,5);
        \\log.push(total,b.count,b.runs);
        \\delete a[1];
        \\let parent=Object.create(Array.prototype);
        \\Object.defineProperty(parent,"1",{get(){log.push("hole",b.count);return 20}});
        \\Object.setPrototypeOf(a,parent);
        \\log.push(run(a,b,4),b.count,b.runs);
        \\let short=[2,3,4];
        \\short.length=2000;
        \\log.push(run(short,b,3),b.count,b.runs);
        \\log.push(run(null,b,0),b.count,b.runs);
        \\let key={0:1,1:2,get 2(){log.push("read",b.count);throw 9}};
        \\try{run(key,b,2)}catch(e){log.push(e,b.count,b.runs)}
        \\log.join()
    , "loop-shares-a.js");
    try std.testing.expectEqualStrings("14400,2000,400,hole,2002,47,2004,401,21,2007,402,0,2007,403,read,2008,9,2008,404", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.bounds_removed >= 4);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
}

test "SSA loop keeps bounds checks after pop through an alias" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function edit(a,b,n){
        \\  let t=0;
        \\  for(let i=0;i<n;i++){
        \\    if(i&1)b.pop();
        \\    a[i&3]=i+10;
        \\    t+=a[i&3];
        \\  }
        \\  return t;
        \\}
        \\function worker(a,b,n){return edit(a,b,n)}
        \\let a=[1,2,3,4],b=[1,2,3],sum=0,log=[];
        \\for(let i=0;i<400;i++){b.push(i);sum+=worker(a,b,2)}
        \\log.push(sum,a.join(),b.length);
        \\log.push(worker(a,a,4),a.join(),a.length);
        \\let c=[2,3,4,5];
        \\let parent=Object.create(Array.prototype);
        \\Object.defineProperty(parent,"1",{set(x){log.push("set",x)},get(){return 91}});
        \\Object.setPrototypeOf(c,parent);
        \\delete c[1];
        \\log.push(worker(c,b,2),c[0],c[1],b.length);
        \\log.join()
    , "loop-keeps-bounds.js");
    try std.testing.expectEqualStrings("8400,10,11,3,4,3,46,10,11,,13,4,set,11,101,10,91,2", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa_array_calls > 300);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
}

test "SSA loop bounds guard for writes preserves a late throwing setter" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function touch(a,b,n){
        \\  for(let i=0;i<n;++i){
        \\    b.count++;
        \\    if(i&1)a[i&3]=i+10;
        \\    else a[(i<<30)>>>30]=i+20;
        \\  }
        \\  return b.count;
        \\}
        \\function run(a,b,n){return touch(a,b,n)}
        \\let a=[0,0,0,0],b={count:0},log=[];
        \\for(let j=0;j<400;j++) run(a,b,4);
        \\log.push(a.join(),b.count);
        \\let parent=Object.create(Array.prototype);
        \\Object.defineProperty(parent,"1",{set(x){log.push("setter",x,b.count);throw 42}});
        \\Object.setPrototypeOf(a,parent);
        \\delete a[1];
        \\try{run(a,b,3)}catch(e){log.push(e,b.count,a[0])}
        \\let short=[0];
        \\log.push(run(short,b,2),short.join());
        \\log.join()
    , "loop-bounds-guard.js");
    try std.testing.expectEqualStrings("20,11,22,13,1600,setter,11,1602,42,1602,20,1604,20,11", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.bounds_removed >= 1);
    try std.testing.expect(vm.stats.inline_bailouts >= 1);
}

test "SSA loop hoists an inherited descriptor past compact stores of the same name" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function add(n){return this.x+n}
        \\function sub(n){return this.x-n}
        \\function scan(node,task,n){
        \\  let sum=0;
        \\  for(let i=0;i<n;i++){
        \\    node.run=i;
        \\    sum+=task.run(i);
        \\  }
        \\  return sum;
        \\}
        \\function work(node,task,n,k){let s;for(let j=0;j<k;j++)s=scan(node,task,n);return s}
        \\const p={},task=Object.create(p),node={run:0},log=[];
        \\Object.defineProperty(p,"run",{configurable:true,writable:true,value:add});
        \\task.x=8;
        \\log.push(work(node,task,4,400),node.run);
        \\p.run=sub;
        \\log.push(work(node,task,3,1),node.run);
        \\Object.defineProperty(p,"run",{get(){log.push(node.run);return add}});
        \\log.push(work(node,task,2,1),node.run);
        \\const q={run:add},alias=Object.create(q);
        \\alias.x=7;
        \\try{work(q,alias,3,1)}catch(e){log.push(e.name,q.run)}
        \\log.join()
    , "loop-hoists-an.js");
    try std.testing.expectEqualStrings("38,3,21,2,0,1,17,1,TypeError,0", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.hoisted >= 2);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
}

test "SSA loop checks the undetectable object protector before the first iteration and resumes after prior stores" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{ .dialect = .{ .d8 = true, .native_syntax = true } });
    defer vm.deinit();
    const result = try vm.eval(
        \\function read(item) {return item==null?10:item.x}
        \\function scan(base,state,n) {
        \\  state.starts++;
        \\  let t=0;
        \\  for(let i=0;i<n;i++) {
        \\    state.steps++;
        \\    let p=base[i&3];
        \\    t+=read(p);
        \\    if(p!=null)t+=p.x
        \\  }
        \\  return t;
        \\}
        \\function repeat(a,s,n){let total=0;for(let k=0;k<n;k++)total+=scan(a,s,4);return total}
        \\let s={starts:0,steps:0},a=[{x:1},null,{x:2},undefined],log=[];
        \\log.push(repeat(a,s,400),s.starts,s.steps);
        \\let u=%GetUndetectable();
        \\a[0]=u;
        \\log.push(repeat(a,s,1),s.starts,s.steps,u==null,u===undefined);
        \\log.push(repeat(a,s,200),s.starts,s.steps);
        \\log.join()
    , "loop-checks-the.js");
    try std.testing.expectEqualStrings("10400,400,1600,34,401,1604,true,false,6800,601,2404", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 500);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
    try std.testing.expect(!vm.protectors.no_html_dda);
}

test "SSA loop loads and bounds survive transitions on freshly allocated receivers" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function Point(x){this.x=x}
        \\function scan(holder,buf,out,n){
        \\  let sum=0;
        \\  for(let i=0;i<n;i++){
        \\    const p=new Point(i);
        \\    p.doubled=i+i;
        \\    out.last=p;
        \\    sum+=holder.child.n+buf[1]+p.x+p.doubled;
        \\  }
        \\  return sum;
        \\}
        \\function batch(h,b,s,n,k){let a;for(let i=0;i<k;i++)a=scan(h,b,s,n);return a}
        \\const holder={child:{n:4}},buf=[1,3],out={last:null},log=[];
        \\log.push(batch(holder,buf,out,8,400),out.last.x);
        \\Object.defineProperty(holder.child,"n",{get(){log.push("get"+out.last.x);return 6}});
        \\log.push(batch(holder,buf,out,0,1),batch(holder,buf,out,2,1));
        \\log.join()
    , "loop-loads-and.js");
    try std.testing.expectEqualStrings("140,7,get0,get1,0,21", result.bytes());
    try std.testing.expect(vm.stats.ssa_constructors > 1000);
    try std.testing.expect(vm.stats.ssa_transitions > 1000);
    try std.testing.expect(vm.stats.ssa.hoisted >= 4);
    try std.testing.expect(vm.stats.ssa.bounds_removed > 0);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA cold loop bodies preserve header inputs across an exit before the first backedge" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function scan(s,x,step) {
        \\  s.calls=Math.max(0,s.calls+1);
        \\  let n=4;
        \\  while(x>0){
        \\    s.seen=n;
        \\    n=step(n);
        \\    x--;
        \\  }
        \\  return s.calls+n;
        \\}
        \\function run(s,x,step,n){let r;for(let i=0;i<n;i++)r=scan(s,x,step);return r}
        \\const s={calls:0,seen:0},log=[];
        \\function more(n){log.push(s.calls,n,s.seen);return n+3}
        \\log.push(run(s,0,more,400),run(s,2,more,1),s.calls,s.seen);
        \\log.join()
    , "cold-loop-bodies.js");
    try std.testing.expectEqualStrings("401,4,4,401,7,7,404,411,401,7", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa_retrains > 0);
    try std.testing.expect(vm.stats.inline_bailouts == 1);
}

test "SSA loop bodies with many short branches use the enclosing region budget" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function scan(o,limit){
        \\  let v=0;
        \\  while(v<limit){
        \\    if(v===0)o.calls=Math.max(0,o.calls+1);
        \\    if(v===1)o.n=o.n+o.x;
        \\    if(v===2)o.n=o.n+o.y;
        \\    if(v===3)o.n=o.n+o.z.value;
        \\    if(v===4)o.n=o.n+o.x;
        \\    if(v===5)o.n=o.n+o.y;
        \\    if(v===6)o.n=o.n+o.x;
        \\    v+=1;
        \\  }
        \\  return o.n;
        \\}
        \\function run(o,l,n){let last;for(let i=0;i<n;i++)last=scan(o,l);return last}
        \\const o={n:1,x:2,y:3,z:{value:5},calls:0},log=[];
        \\log.push(run(o,7,400),o.calls,run(o,0,1));
        \\Object.defineProperty(o.z,"value",{get(){log.push(o.calls,o.n);return 20}});
        \\log.push(run(o,7,1),o.calls);
        \\log.join()
    , "loop-bodies-with.js");
    try std.testing.expectEqualStrings("6801,400,6801,401,6806,6833,401", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.inline_bailouts == 1);
}

test "SSA loop carried numbers and strings share the proofs at entry and the backedge" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function scan(o,n) {
        \\  let i=0,acc=1,text="X";
        \\  while(i<n) {
        \\    o.r=Math.max(0,o.r+1);
        \\    acc=acc+o.v;
        \\    text=text+"a";
        \\    i++;
        \\  }
        \\  return text+":"+acc;
        \\}
        \\function run(o,n,k){let r;for(let j=0;j<k;j++)r=scan(o,n);return r}
        \\const o={r:0,v:2},log=[];
        \\log.push(run(o,4,400),run(o,0,1),o.r);
        \\o.v={valueOf(){log.push("v",o.r);return 3}};
        \\log.push(run(o,2,1),o.r);
        \\log.join()
    , "loop-carried-numbers.js");
    try std.testing.expectEqualStrings("Xaaaa:9,X:1,1600,v,1601,v,1602,Xaa:7,1602", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.guards_removed >= 5);
    try std.testing.expect(vm.stats.inline_bailouts == 1);
}

test "SSA loop values with an unchecked latch arm retain the per iteration type guard" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function scan(s,step,n) {
        \\  let x=1,r=0;
        \\  for(let i=0;i<n;i++){
        \\    s.calls=Math.max(0,s.calls+1);
        \\    r=r+x*2;
        \\    if(i===1)x=step;
        \\    else x=x+1;
        \\  }
        \\  return r;
        \\}
        \\function run(s,v,n){let r;for(let j=0;j<n;j++)r=scan(s,v,4);return r}
        \\const s={calls:0},log=[];
        \\log.push(run(s,3,400),s.calls);
        \\const key={valueOf(){log.push(s.calls);return 7}};
        \\log.push(run(s,key,1),s.calls);
        \\log.join()
    , "loop-values-with.js");
    try std.testing.expectEqualStrings("20,1600,1603,1603,36,1604", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.inline_bailouts == 1);
}

test "SSA joins forward a loop update to a second store without replaying either branch" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function round(s,n){
        \\  s.total=1;const t=s.output;
        \\  for(let i=0;i<n;i++){
        \\    if(i&1)s.total=s.total+5;
        \\    else s.total=s.total*2;
        \\    t.last=Math.max(s.total,0);
        \\  }
        \\  return s.total+t.last;
        \\}
        \\function run(s,n,count){let r;for(let i=0;i<count;i++)r=round(s,n);return r}
        \\const s={total:0,output:{last:0}},log=[];
        \\log.push(run(s,6,400),s.total,s.output.last);
        \\Object.defineProperty(s.output,"last",{set(v){log.push("set",v,s.total);if(v>10)throw v}});
        \\try{run(s,6,1)}catch(e){log.push(e,s.total)}
        \\log.join()
    , "joins-forward-a.js");
    try std.testing.expectEqualStrings("86,43,43,set,2,2,set,7,7,set,14,14,14,14", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.loads_removed > 0);
    try std.testing.expect(vm.stats.inline_bailouts == 1);
}

test "SSA loop method buckets check the full prototype revision on a shape hit" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function plus(i){return this.x+i}
        \\function sub(i){return this.x-i}
        \\function mult(i){return this.x*2}
        \\function loop(items,s){
        \\  let t=0;
        \\  for(let i=0;i<items.length;i++){s.n++;t+=items[i].m(i)}
        \\  return t;
        \\}
        \\function run(items,s,n){let t;for(let i=0;i<n;i++)t=loop(items,s);return t}
        \\const items=[],p=[{m:plus},{m:sub},{m:mult}],s={n:0},log=[];
        \\for(let i=0;i<24;i++){
        \\  const o=Object.create(p[i%3]);o.x=i;
        \\  if(i%3===1)o.y=1;
        \\  if(i%3===2)o.z=2;
        \\  items.push(o)
        \\}
        \\log.push(run(items,s,400),s.n);
        \\Object.setPrototypeOf(items[6],{get m(){log.push("get",this.x,s.n);return sub}});
        \\log.push(run(items,s,1),s.n);
        \\log.join()
    , "loop-method-buckets.js");
    try std.testing.expectEqualStrings("368,9600,get,6,9607,356,9624", result.bytes());
    try std.testing.expect(vm.stats.ssa_method_hits > 7000);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA loop transitions invalidate preheader proofs on a previous trip" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let s={n:0},log=[];
        \\Object.prototype.flag=3;
        \\function fill(a,b,s){
        \\    "use strict";
        \\    let r=a.flag;
        \\    for(let i=0;i<3;i++){
        \\        r+=a.flag;
        \\        s.n++;
        \\        b[i].flag=5+i;
        \\    }
        \\    return r+a.flag;
        \\}
        \\function run(o,b){return fill(o,b,s)}
        \\let sum=0;
        \\for(let i=0;i<440;i++){
        \\    let a={v:1};
        \\    sum+=run(a,[a,{v:2},{v:3}]);
        \\}
        \\log.push(sum,s.n);
        \\let a={v:4},b=Object.preventExtensions({v:5}),c={v:6};
        \\try{run(a,[a,b,c])}catch(e){log.push(e instanceof TypeError,s.n,a.flag,b.flag,c.flag)}
        \\delete Object.prototype.flag;
        \\log.join()
    , "loop-transitions-invalidate.js");
    try std.testing.expectEqualStrings("9240,1320,true,1322,5,3,3", result.bytes());
    try std.testing.expect(vm.stats.ssa_transitions > 1000);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA loop method hits reuse a nested lookup and retain the actual closure on side exits" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function make(k){return function(i){return this.x+i+k}}
        \\function primary(i){return this.next(i)}
        \\function sub(i){return this.x-i}
        \\function mul(i){return this.x*2}
        \\function loop(items,s){
        \\    let total=0;
        \\    for(let i=0;i<items.length;i++){s.n++;total+=items[i].run(i)}
        \\    return total;
        \\}
        \\function batch(items,s,n){let t;for(let i=0;i<n;i++)t=loop(items,s);return t}
        \\let base={next:make(3)},a=Object.create(base),s={n:0},items=[],log=[];
        \\a.run=primary;
        \\let parents=[a,{run:sub},{run:mul}];
        \\for(let i=0;i<24;i++){
        \\    let o=Object.create(parents[i%3]);o.x=i+1;items.push(o)
        \\}
        \\log.push(batch(items,s,400),s.n);
        \\base.next=make(12);
        \\log.push(batch(items,s,2),s.n);
        \\let alias=Object.create(a);
        \\Object.defineProperty(alias,"x",{get(){log.push("x",s.n);return 91}});
        \\items[6]=alias;
        \\log.push(batch(items,s,1),s.n);
        \\Object.defineProperty(base,"next",{get(){log.push("get",s.n);throw 33}});
        \\try{batch(items,s,1)}catch(e){log.push(e,s.n)}
        \\log.join()
    , "loop-method-hits.js");
    try std.testing.expectEqualStrings("424,9600,496,9648,x,9655,580,9672,get,9673,33,9673", result.bytes());
    try std.testing.expect(vm.stats.ssa_method_hits > 9500);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA loop method hits recheck a nested method changed through a prototype alias" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function make(k){return function(i){return k+this.x}}
        \\function use(i){return this.next(i)}
        \\function sub(i){return this.x-i}
        \\function plus(i){return this.x+i}
        \\function update(items,proto,values){
        \\    let sum=0;
        \\    for(let i=0;i<items.length;i++){
        \\        proto.next=values[i&1];
        \\        sum+=items[i].run(i)
        \\    }
        \\    return sum;
        \\}
        \\function batch(items,proto,values,n){
        \\    let total=0;for(let j=0;j<n;j++)total+=update(items,proto,values);return total
        \\}
        \\let values=[make(2),make(10)],p={run:use,next:values[0]},items=[],parents=[p,{run:sub},{run:plus}];
        \\for(let j=0;j<24;j++){let o=Object.create(parents[j%3]);o.x=j;items.push(o)}
        \\[batch(items,p,values,400),p.next===values[1]].join()
    , "loop-method-hits.js");
    try std.testing.expectEqualStrings("132800,true", result.bytes());
    try std.testing.expect(vm.stats.ssa_method_hits > 6900);
}

test "SSA loop invariants occupying the full register file survive an indexed exit" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[],s={steps:0},data={a:1,b:2,c:3,d:4,e:5,f:6,g:7,h:8,k:9,l:10,m:11,n:12},v=[1,2,3];
        \\function sum(o,s,v){
        \\    const a=o.a,b=o.b,c=o.c,d=o.d,e=o.e,f=o.f,g=o.g,h=o.h,k=o.k,l=o.l,m=o.m,n=o.n;
        \\    let total=0;
        \\    for(let i=0;i<3;i++){
        \\        s.steps++;
        \\        total+=v[i]+a+b+c+d+e+f+g+h+k+l+m+n;
        \\    }
        \\    return total;
        \\}
        \\function run(o,s,v){return sum(o,s,v)}
        \\for(let i=0;i<440;i++)run(data,s,v);
        \\Object.defineProperty(v,1,{get(){
        \\    log.push(s.steps);data.a=117;data.n=212;return 7;
        \\}});
        \\log.push(run(data,s,v),s.steps,data.a,data.n);
        \\log.join()
    , "loop-invariants-occupying.js");
    try std.testing.expectEqualStrings("1322,245,1323,117,212", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA loop preheaders guard the live closure and its bound prefix before the first trip" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[],s={calls:0,steps:0};
        \\function make(f,g){
        \\    return function work(s,n){
        \\        s.calls++;
        \\        let out=0;
        \\        for(let i=0;i<n;i++){
        \\            s.steps++;
        \\            out+=f(i)+g.call(null,i,3);
        \\        }
        \\        return out;
        \\    };
        \\}
        \\function run(f,s,n){return f(s,n)}
        \\const product=Math.imul.bind(null,-2);
        \\const first=make(product,Math.max);
        \\for(let i=0;i<430;i++)run(first,s,5);
        \\log.push(run(first,s,4),s.calls,s.steps);
        \\const arg={valueOf(){log.push("arg",s.calls,s.steps);return 7}};
        \\const other=make(Math.imul.bind(null,arg),Math.min);
        \\log.push(run(other,s,0),s.calls,s.steps);
        \\log.push(run(other,s,2),s.calls,s.steps);
        \\Object.defineProperty(Math.max,"call",{get(){
        \\    log.push("late",s.calls,s.steps);
        \\    return function(_,a,b){return a-b};
        \\}});
        \\log.push(run(first,s,2),s.calls,s.steps);
        \\log.join()
    , "loop-preheaders-guard.js");
    try std.testing.expectEqualStrings("0,431,2154,0,432,2154,arg,433,2155,arg,433,2156,8,433,2156,late,434,2157,late,434,2158,-7,434,2158", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.hoisted >= 8);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA preheader proofs refine earlier stores and retain the loop entry state on getter and global misses" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\var stamp=11;
        \\let log=[];
        \\function Node(n){this.n=n}
        \\Node.prototype.value=function(){return this.n};
        \\function save(owner,source,value,n){
        \\    owner.current=source;
        \\    for(let i=0;i<n;i++){
        \\        owner.ticks+=source.value();
        \\        owner.flag=stamp;
        \\        owner.last=value;
        \\    }
        \\    return owner.ticks;
        \\}
        \\function run(s,o,v,n){return save(s,o,v,n)}
        \\const s={current:null,ticks:0,flag:0,last:null},node=new Node(2);
        \\for(let i=0;i<405;i++)run(s,node,node,5);
        \\const value={v:21};
        \\log.push(run(s,node,value,3),s.current===node,s.flag,s.last===value);
        \\stamp={v:33};
        \\log.push(run(s,node,value,2),s.flag.v);
        \\log.push(run(s,null,node,0),s.current===null);
        \\let other=new Node(5);
        \\Object.defineProperty(other,"value",{get(){log.push("getter",s.current===other,s.ticks);throw 99}});
        \\try{run(s,other,node,4)}catch(e){log.push(e,s.ticks,s.last===value)}
        \\log.join()
    , "preheader-proofs-refine.js");
    try std.testing.expectEqualStrings("4056,true,11,true,4060,33,4060,true,getter,true,4060,99,4060,true", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.hoisted >= 3);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
}

test "SSA bounds use exact scheduled global indices and resume before a resized or retyped access" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\var key=4;
        \\let log=[],s={n:0,sum:0};
        \\function get(a){return a[key]}
        \\function work(a,n,s){
        \\    for(let i=0;i<n;i++){
        \\        s.n++;
        \\        s.sum+=get(a);
        \\    }
        \\    return s.sum;
        \\}
        \\function run(a,n,s){return work(a,n,s)}
        \\let a=[1,2,3,4,5];
        \\for(let i=0;i<408;i++)run(a,5,s);
        \\log.push(run(a,3,s),s.n);
        \\let short=[7];
        \\Object.defineProperty(short,"4",{get(){log.push("get",s.n);return 99}});
        \\log.push(run(short,1,s),s.n);
        \\key=-0;
        \\log.push(run(a,3,s),s.n);
        \\key={toString(){log.push("key",s.n);return "2"}};
        \\log.push(run(a,2,s),s.n);
        \\log.join()
    , "bounds-use-exact.js");
    try std.testing.expectEqualStrings("10215,2043,get,2044,10314,2044,10317,2047,key,2048,key,2049,10323,2049", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.bounds_removed > 0);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA bounded additive induction checks length once and resumes on shorter inputs and missing elements" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let s={n:0,writes:0},log=[];
        \\function get(a,i){return a[i]}
        \\function put(a,i,v){a[i]=v}
        \\function loop(a,b,s){
        \\    let sum=0;
        \\    for(let i=0;i<6;i++){
        \\        ++s.n;
        \\        let value=get(a,i);
        \\        put(b,i,value+1);
        \\        ++s.writes;
        \\        sum+=value;
        \\    }
        \\    return sum;
        \\}
        \\function run(a,b,s){return loop(a,b,s)}
        \\const a=[1,2,3,4,5,6],b=[s.n,0,0,0,0,0];
        \\for(let i=0;i<420;i++)run(a,b,s);
        \\log.push(run(a,b,s),b.join(":"),s.n,s.writes);
        \\let short=[7,8,9];
        \\log.push(run(a,short,s),short.join(":"),s.n,s.writes);
        \\log.push(run([2,3],b,s),s.n,s.writes);
        \\let trap=[2,3,,5,6,7];
        \\Object.defineProperty(trap,"2",{get(){log.push("trap",s.n,s.writes,b[0],b[1]);throw 17}});
        \\try{run(trap,b,s)}catch(e){log.push(e,s.n,s.writes)}
        \\log.join()
    , "bounded-additive-induction.js");
    try std.testing.expectEqualStrings("21,2:3:4:5:6:7,2526,2526,21,2:3:4:5:6:7,2532,2532,NaN,2538,2538,trap,2541,2540,3,4,17,2541,2540", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.bounds_removed > 0);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA dynamic induction steps keep the integral check and invoke a fractional getter exactly once" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[],s={ticks:0};
        \\function get(a,i){return a[i]}
        \\function loop(a,step,s){
        \\    let sum=0;
        \\    for(let i=0;i<=3;i+=step){
        \\        ++s.ticks;
        \\        sum+=get(a,i);
        \\    }
        \\    return sum;
        \\}
        \\function run(a,step,s){return loop(a,step,s)}
        \\const a=[1,2,3,4];
        \\for(let i=0;i<440;i++)run(a,1,s);
        \\Object.defineProperty(a,"1.5",{get(){log.push("half",s.ticks);return 9}});
        \\log.push(run(a,1.5,s),s.ticks);
        \\let b=[2,3,4,5];
        \\b["0.5"]=3;b["1.5"]=5;b["2.5"]=7;
        \\log.push(run(b,0.5,s),s.ticks);
        \\log.join()
    , "dynamic-induction-steps.js");
    try std.testing.expectEqualStrings("half,1762,14,1763,29,1770", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.bounds_removed == 0);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA length and index calls share a backing check and keep holes and sparse getters observable" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[],s={n:0,v:0};
        \\function size(q){return q.a.length}
        \\function at(q,i){return q.a[i]}
        \\function scan(q,s){
        \\    let value=0;
        \\    for(let i=0;i<size(q);i++){
        \\        s.n++;
        \\        const item=at(q,i);
        \\        s.v=item;
        \\        if(item!==undefined)value+=item;
        \\    }
        \\    return value;
        \\}
        \\function run(q,s){return scan(q,s)}
        \\const q={a:[1,2,3,4,5]};
        \\for(let i=0;i<455;i++)run(q,s);
        \\log.push(run(q,s),s.v,s.n);
        \\q.a=[7,8];q.a.length=11;
        \\log.push(run(q,s),s.v,s.n);
        \\q.a=[9,,10,5];
        \\log.push(run(q,s),s.n,s.v);
        \\q.a=[2,3,4];
        \\Object.defineProperty(q.a,"1",{get(){log.push("get",s.n,s.v);throw 42}});
        \\try{run(q,s)}catch(e){log.push(e,s.n,s.v)}
        \\log.join()
    , "length-and-index.js");
    try std.testing.expectEqualStrings("15,5,2280,15,,2291,24,2295,5,get,2297,2,42,2297,2", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 350);
    try std.testing.expect(vm.stats.ssa.bounds_removed > 0);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA length on a distinct receiver never proves bounds for a shorter array" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[],s={n:0};
        \\function size(a){return a.length}
        \\function at(b,i){return b[i]}
        \\function scan(a,b,s){
        \\    let value=0;
        \\    for(let i=0;i<size(a);i++){s.n++;value+=at(b,i)}
        \\    return value;
        \\}
        \\function run(a,b,s){return scan(a,b,s)}
        \\const a=[1,2,3,4],b=[3,4,5,6];
        \\for(let i=0;i<423;i++)run(a,b,s);
        \\log.push(run(a,b,s),s.n,run(a,[7],s),s.n);
        \\log.join()
    , "length-on-a.js");
    try std.testing.expectEqualStrings("18,1696,NaN,1700", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 350);
    try std.testing.expect(vm.stats.ssa.bounds_removed == 0);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA short loops retain backing checks across transitions on fresh constructor results" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\const log=[],s={n:0,held:null};
        \\function Thing(x){this.x=x}
        \\function size(q){return q.a.length}
        \\function get(q,i){return q.a[i]}
        \\function scan(q,s){
        \\    let total=0;
        \\    for(let i=0;i<size(q);i++){
        \\        ++s.n;
        \\        const value=new Thing(get(q,i));
        \\        value.index=i;
        \\        s.held=value;
        \\        total+=value.x;
        \\    }
        \\    return total;
        \\}
        \\function run(q,s){return scan(q,s)}
        \\const q={a:[1,2,3]};
        \\for(let i=0;i<427;i++)run(q,s);
        \\log.push(run(q,s),s.n,s.held.index,s.held.x);
        \\q.a=[];
        \\log.push(run(q,s),s.n);
        \\q.a=[8,4];
        \\Object.defineProperty(q.a,"1",{get(){log.push("get",s.n,s.held.x);throw 19}});
        \\try{run(q,s)}catch(e){log.push(e,s.n,s.held.index)}
        \\q.a=[5];
        \\Object.defineProperty(Thing.prototype,"index",{set(v){log.push("set",s.n,this.x);throw 20}});
        \\try{run(q,s)}catch(e){log.push(e,s.n,s.held.x)}
        \\log.join()
    , "short-loops-retain.js");
    try std.testing.expectEqualStrings("6,1284,2,3,0,1284,get,1286,8,19,1286,0,set,1287,5,20,1287,8", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa_transitions > 1000);
    try std.testing.expect(vm.stats.ssa.bounds_removed > 0);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
}

test "SSA loop constructor checks precede effects and retain live forwarded initializers" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[],s={n:0,last:null};
        \\function Box(){this.init.apply(this,arguments)}
        \\Box.prototype.init=function(x){this.value=x};
        \\function Other(x){this.value=x+100}
        \\function fill(o,s,n){
        \\    let total=0;
        \\    for(let i=0;i<n;i++){
        \\        ++s.n;
        \\        let b=new o.C(i);
        \\        s.last=b;
        \\        total+=b.value;
        \\    }
        \\    return total;
        \\}
        \\function run(o,s,n){return fill(o,s,n)}
        \\const o={C:Box};
        \\for(let i=0;i<420;i++)run(o,s,3);
        \\log.push(run(o,s,2),s.n,s.last.value);
        \\o.C=Other;
        \\log.push(run(o,s,0),run(o,s,2),s.n,s.last.value);
        \\o.C=Box;
        \\Box.prototype.init=function(x){log.push("init",x,s.n);throw 23};
        \\try{run(o,s,1)}catch(e){log.push(e,s.n,s.last.value)}
        \\Object.defineProperty(o,"C",{get(){log.push("get",s.n);throw 72}});
        \\log.push(run(o,s,0));
        \\try{run(o,s,1)}catch(e){log.push(e,s.n)}
        \\log.join()
    , "loop-constructor-checks.js");
    try std.testing.expectEqualStrings("1,1262,1,0,201,1264,101,init,0,1265,23,1265,101,0,get,1266,72,1266", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa_constructors > 900);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
}

test "SSA revisited loop receivers recheck prototype changes and reject primitive keys" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[],s={n:0,v:0};
        \\function Node(x){this.x=x;this.next=null}
        \\Node.prototype.step=function(){return this.x};
        \\function walk(head,s,limit){
        \\    let node=head;
        \\    for(;node!=null;){
        \\        const value=node.step();
        \\        ++s.n;
        \\        s.v+=value;
        \\        if(s.n>=limit)break;
        \\        node=node.next;
        \\    }
        \\    return s.v;
        \\}
        \\function run(p,s,n){return walk(p,s,n)}
        \\const a=new Node(1),b=new Node(2);
        \\a.next=b;b.next=a;
        \\for(let i=0;i<370;i++)run(a,s,s.n+48);
        \\log.push(run(a,s,s.n+5),s.n);
        \\let many=a;
        \\for(let i=1;i<=48;i++){
        \\    const h=new Node(i);
        \\    h.next=many;
        \\    many=h;
        \\}
        \\log.push(run(many,s,s.n+78),s.n);
        \\b.next=null;
        \\log.push(run(a,s,s.n+50),s.n);
        \\const c=new Node(8);
        \\b.next=c;
        \\Object.setPrototypeOf(c,{get step(){log.push("get",s.n,s.v);throw 72}});
        \\try{run(a,s,s.n+5)}catch(e){log.push(e,s.n,s.v)}
        \\b.next=3;
        \\try{run(a,s,s.n+5)}catch(e){log.push(e.name,s.n,s.v)}
        \\Node.prototype.step=function(){return this.x+100};
        \\b.next=null;
        \\log.push(run(a,s,s.n+5),s.n);
        \\log.join()
    , "revisited-loop-receivers.js");
    try std.testing.expectEqualStrings("26647,17765,27868,17843,27871,17845,get,17847,27874,72,17847,27874,TypeError,17849,27877,28080,17851", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
}

test "SSA feedback exits can reenter a long loop twice without replaying conversions" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\const log=[],s={n:0};
        \\function unusual(k){return {valueOf(){log.push(s.n,k);return k}}}
        \\function scan(s,n,a,b,c,d){
        \\    let sum=0;
        \\    for(let i=0;i<n;i++){
        \\        s.n++;
        \\        sum+=i===63?a:1;
        \\        sum+=i===150?b:1;
        \\        sum+=i===240?c:1;
        \\        sum+=i===330?d:1;
        \\    }
        \\    return sum;
        \\}
        \\log.push(scan(s,410,unusual(2),unusual(3),unusual(4),unusual(5)),s.n);
        \\log.join()
    , "feedback-exits-can.js");
    try std.testing.expectEqualStrings("64,2,151,3,241,4,331,5,1650,410", result.bytes());
    try std.testing.expect(vm.stats.loop_transfers == 3);
    try std.testing.expect(vm.stats.deoptimizations == 3);
    try std.testing.expect(vm.stats.optimized_compilations == 3);
}

test "SSA long scans reuse two checked prototype paths and resume nested targets once" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\const log=[];
        \\function A(x){this.x=x}
        \\function B(x){this.x=x;this.extra=1}
        \\A.prototype.first=function(){return this.x};
        \\B.prototype.first=function(){return -this.x};
        \\A.prototype.read=function(){return this.first()+1};
        \\B.prototype.read=function(){return this.first()+3};
        \\function walk(arr,s){
        \\  let sum=0;
        \\  for(let i=0;i<arr.length;i++){
        \\    s.n++;
        \\    sum+=arr[i].read();
        \\  }
        \\  return sum;
        \\}
        \\function run(arr,s){return walk(arr,s)}
        \\const arr=[],s={n:0};
        \\for(let i=0;i<50;i++)arr.push(i%4===0?new B(i):new A(i));
        \\for(let i=0;i<400;i++)run(arr,s);
        \\log.push(run(arr,s),s.n);
        \\A.prototype.first=function(){return this.x+10};
        \\log.push(run(arr,s),s.n);
        \\arr[29]=Object.create({get read(){log.push("get",s.n);throw 11}});
        \\try{run(arr,s)}catch(e){log.push(e,s.n)}
        \\log.join()
    , "long-scans-reuse.js");
    try std.testing.expectEqualStrings("677,20050,1047,20100,get,20130,11,20130", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa_method_hits > 15000);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA loop receiver proofs cover sibling methods but preserve a changed prototype and primitive failure" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function Node(x){this.x=x;this.next=null;this.peer=null}
        \\Node.prototype.read=function(){return this.x};
        \\Node.prototype.extra=function(){return this.x+2};
        \\function walk(p,s,n){
        \\  let sum=0;
        \\  while(p!=null){
        \\    sum+=p.read();s.hits++;let q=p.peer;
        \\    sum+=q.extra();if(s.hits>=n)break;
        \\    p=p.next
        \\  }
        \\  return sum
        \\}
        \\function run(p,s,n){return walk(p,s,n)}
        \\let a=new Node(1),b=new Node(2),s={hits:0},log=[];
        \\a.next=b;b.next=a;a.peer=a;b.peer=a;
        \\for(let i=0;i<400;i++)run(a,s,s.hits+48);
        \\log.push(run(a,s,s.hits+5),s.hits);
        \\b.peer=b;log.push(run(a,s,s.hits+2),s.hits);
        \\let c=new Node(9);
        \\Object.setPrototypeOf(c,{get extra(){log.push("get",s.hits);throw 91}});
        \\b.peer=c;try{run(a,s,s.hits+4)}catch(e){log.push(e)}
        \\b.peer=null;try{run(a,s,s.hits+4)}catch(e){log.push(e.name,s.hits)}
        \\log.join()
    , "loop-receiver-proofs.js");
    try std.testing.expectEqualStrings("22,19205,10,19207,get,19209,91,TypeError,19211", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 350);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
}

test "SSA loop dispatch keeps a narrower method guard behind its target and zero-trip test" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function Left(value,link){this.value=value;this.link=link}
        \\function Right(value,link){this.extra=2;this.value=value;this.link=link}
        \\Left.prototype.minus=function(){return this.value-1};
        \\Left.prototype.read=function(){return this.minus()};
        \\Right.prototype.read=function(){return this.value+this.extra};
        \\function sum(node){let s=0;while(node!=null){s+=node.read();node=node.link}return s}
        \\function run(node){return sum(node)}
        \\let x=new Left(8,null),y=new Right(3,x),total=0;
        \\for(let i=0;i<480;i++)total+=run(i%3===0?null:i%3===1?y:x);
        \\let log=[total,run(y),run(null)];
        \\Object.defineProperty(Left.prototype,"minus",{get(){log.push(this.value);return function(){return 17}}});
        \\log.push(run(null),run(y),run(x));
        \\log.join()
    , "loop-dispatch-keeps.js");
    try std.testing.expectEqualStrings("3040,12,0,8,8,0,22,17", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 250);
    try std.testing.expect(vm.stats.ssa_disabled == 0);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA trained dispatch before and inside a loop expands once and recovers at a late target" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function inc(s,x){s.a++;s.b++;s.c++;s.d++;s.e++;s.f++;s.g++;s.h++;s.i++;s.n++;return x+2}
        \\function dec(s,x){s.a++;s.b++;s.c++;s.d++;s.e++;s.f++;s.g++;s.h++;s.i++;s.n++;return x-1}
        \\function apply(s,a,b,c,d,e,f,g,h){
        \\    let y=a(s,0);y=b(s,y);y=c(s,y);y=d(s,y);
        \\    y=e(s,y);y=f(s,y);y=g(s,y);return h(s,y);
        \\}
        \\function repeat(s,a,b,c,d,e,f,g,h,n){
        \\    let y=apply(s,a,b,c,d,e,f,g,b);
        \\    while(n-->0)y+=apply(s,a,b,c,d,e,f,g,h);
        \\    return y;
        \\}
        \\function drive(s,a,b,c,d,e,f,g,h,n){return repeat(s,a,b,c,d,e,f,g,h,n)}
        \\let s={a:0,b:0,c:0,d:0,e:0,f:0,g:0,h:0,i:0,n:0},total=0,log=[];
        \\for(let i=0;i<16;i++){
        \\    repeat(s,inc,dec,inc,dec,inc,dec,inc,dec,1);
        \\    repeat(s,dec,inc,dec,inc,dec,inc,dec,inc,1);
        \\}
        \\function late(s,x){log.push(x,s.n);s.a++;s.b++;s.c++;s.d++;s.e++;s.f++;s.g++;s.h++;s.i++;s.n++;return x+20}
        \\for(let i=0;i<400;i++)total+=drive(s,inc,dec,inc,dec,inc,dec,inc,i===398?late:dec,i%3);
        \\log.push(total,s.a,s.n);
        \\log.join()
    , "trained-dispatch-before.js");
    try std.testing.expectEqualStrings("5,6887,5,6895,3238,6904,6904", result.bytes());
    try std.testing.expect(vm.stats.known_calls < 500);
    try std.testing.expect(vm.stats.ssa.calls > 100);
    try std.testing.expect(vm.stats.inline_bailouts >= 1);
}

test "SSA checked loop receivers supply wide fields on hits and fills before a getter exit" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{ .threshold = 64 });
    defer vm.deinit();
    const result = try vm.eval(
        \\function Cell(k) {
        \\    this.k=k; this.a=1; this.b=2; this.c=3; this.d=4; this.next=null;
        \\}
        \\Cell.prototype.read=function(){return this.k+this.a+this.b+this.c+this.d};
        \\function walk(p,stop) {
        \\    let total=0;
        \\    while(p!=null) {
        \\        total+=p.read();
        \\        if(total>=stop) break;
        \\        p=p.next;
        \\    }
        \\    return total;
        \\}
        \\function run(p,n){return walk(p,n)}
        \\const a=new Cell(1), b=new Cell(3);
        \\a.next=b; b.next=a;
        \\for(let i=0;i<500;i++) run(a,3000);
        \\const log=[run(b,40),run(a,40),run(null,3)];
        \\b.k=8;
        \\log.push(run(a,40));
        \\let calls=0;
        \\Object.defineProperty(b,"k",{get(){calls++;return 4}});
        \\log.push(run(a,40),calls);
        \\b.next=null;
        \\log.push(run(b,80),calls);
        \\log.join()
    , "checked-loop-receivers.js");
    try std.testing.expectEqualStrings("48,48,0,40,50,2,14,3", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 320);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
    try std.testing.expect(vm.stats.reconstructed_frames >= 2);
}

test "SSA preincrement uses the same backing proof across length and index calls" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function len(b){return b.a.length}
        \\function get(b,i){return b.a[i]}
        \\function scan(b,s) {
        \\    let sum=0,i=-1;
        \\    while(++i<len(b)){
        \\        s.n++;
        \\        sum+=get(b,i);
        \\    }
        \\    return sum;
        \\}
        \\function run(b,s){return scan(b,s)}
        \\const b={a:[3,7,9,4]},log=[],s={n:0};
        \\for(let i=0;i<400;i++)run(b,s);
        \\log.push(run(b,s),s.n);
        \\Object.defineProperty(b.a,2,{get(){log.push("get",s.n);return 30}});
        \\log.push(run(b,s),s.n);
        \\b.a=[];
        \\log.push(run(b,s),s.n);
        \\log.join()
    , "preincrement-uses-the.js");
    try std.testing.expectEqualStrings("23,1604,get,1607,44,1608,0,1608", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.bounds_removed > 0);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA reversed loop comparisons cover a commuted stride and deopt before a short input" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function get(b,i){return b.a[i]}
        \\function scan(b,s) {
        \\    let sum=0,i=-2;
        \\    while(4>(i=2+i)){
        \\        s.n++;
        \\        sum+=get(b,i);
        \\    }
        \\    return sum;
        \\}
        \\function run(b,s){return scan(b,s)}
        \\const b={a:[3,7,9,4]},log=[],s={n:0};
        \\for(let i=0;i<400;i++)run(b,s);
        \\log.push(run(b,s),s.n);
        \\Object.defineProperty(b.a,2,{get(){log.push("get",s.n);return 30}});
        \\log.push(run(b,s),s.n);
        \\b.a=[];
        \\log.push(run(b,s),s.n);
        \\log.join()
    , "reversed-loop-comparisons.js");
    try std.testing.expectEqualStrings("12,802,get,804,33,804,NaN,806", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.bounds_removed > 0);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA negative first index retains the key check on a late branch" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function len(b){return b.a.length}
        \\function get(b,i){return b.a[i]}
        \\function scan(b,s) {
        \\    let sum=0,i=-2;
        \\    while(++i<len(b)){
        \\        if(!s.skip || i>=0){
        \\            s.n++;
        \\            sum+=get(b,i);
        \\        }
        \\    }
        \\    return sum;
        \\}
        \\function run(b,s){return scan(b,s)}
        \\const b={a:[3,7,9,4]},log=[],s={n:0,skip:true};
        \\for(let i=0;i<400;i++)run(b,s);
        \\log.push(run(b,s),s.n);
        \\s.skip=false;
        \\Object.defineProperty(b.a,"-1",{get(){log.push("get",s.n);return 30}});
        \\log.push(run(b,s),s.n);
        \\b.a=[];
        \\log.push(run(b,s),s.n);
        \\log.join()
    , "negative-first-index.js");
    try std.testing.expectEqualStrings("23,1604,get,1605,53,1609,NaN,1610", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.bounds_removed == 0);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA loop break guard supplies a length bound on the taken edge" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function len(b){return b.a.length}
        \\function get(b,i){return b.a[i]}
        \\function scan(b,s) {
        \\    let sum=0,i=-1;
        \\    while(true){
        \\        if(++i>=len(b))break;
        \\        s.n++;
        \\        sum+=get(b,i);
        \\    }
        \\    return sum;
        \\}
        \\function run(b,s){return scan(b,s)}
        \\const b={a:[3,7,9,4]},log=[],s={n:0};
        \\for(let i=0;i<400;i++)run(b,s);
        \\log.push(run(b,s),s.n);
        \\Object.defineProperty(b.a,2,{get(){log.push("get",s.n);return 30}});
        \\log.push(run(b,s),s.n);
        \\b.a=[];
        \\log.push(run(b,s),s.n);
        \\log.join()
    , "loop-break-guard.js");
    try std.testing.expectEqualStrings("23,1604,get,1607,44,1608,0,1608", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.bounds_removed > 0);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA loop break guard with a second predecessor preserves the inherited out of bounds read" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function len(b){return b.a.length}
        \\function get(b,i){return b.a[i]}
        \\function scan(b,s) {
        \\    let sum=0,i=-1;
        \\    while(true){
        \\        if(++i>=len(b) && i!==s.extra)break;
        \\        s.n++;
        \\        sum+=get(b,i);
        \\    }
        \\    return sum;
        \\}
        \\function run(b,s){return scan(b,s)}
        \\const b={a:[3,7,9,4]},log=[],s={n:0,extra:-1};
        \\for(let i=0;i<400;i++)run(b,s);
        \\log.push(run(b,s),s.n);
        \\s.extra=4;
        \\log.push(run(b,s),s.n);
        \\Object.setPrototypeOf(b.a,{get 4(){log.push("get",s.n);return 30}});
        \\log.push(run(b,s),s.n);
        \\b.a=[];
        \\log.push(run(b,s),s.n);
        \\log.join()
    , "loop-break-guard.js");
    try std.testing.expectEqualStrings("23,1604,NaN,1609,get,1614,53,1614,0,1614", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.bounds_removed == 0);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA saved length checks its physical backing before a scan across calls" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function len(b){return b.a.length}
        \\function get(b,i){return b.a[i]}
        \\function scan(b,s) {
        \\    let sum=0,i=0,n=len(b);
        \\    while(i<n){
        \\        s.n++;
        \\        sum+=get(b,i++);
        \\    }
        \\    return sum;
        \\}
        \\function run(b,s){return scan(b,s)}
        \\const b={a:[3,7,9,4]},log=[],s={n:0};
        \\for(let i=0;i<400;i++)run(b,s);
        \\log.push(run(b,s),s.n);
        \\Object.defineProperty(b.a,2,{get(){log.push("get",s.n);return 30}});
        \\log.push(run(b,s),s.n);
        \\b.a=[1,2];b.a.length=8;
        \\log.push(run(b,s),s.n);
        \\b.a=[];
        \\log.push(run(b,s),s.n);
        \\log.join()
    , "saved-length-checks.js");
    try std.testing.expectEqualStrings("23,1604,get,1607,44,1608,NaN,1616,0,1616", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.bounds_removed > 0);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA saved length cannot cover a read after a pop through another argument" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function len(b){return b.a.length}
        \\function get(b,i){return b.a[i]}
        \\function shrink(t){return t.pop()}
        \\function scan(b,s) {
        \\    let sum=0,i=0,n=len(b);
        \\    shrink(s.alias);
        \\    while(i<n){
        \\        s.n++;
        \\        sum+=get(b,i++);
        \\    }
        \\    return sum;
        \\}
        \\function run(b,s){return scan(b,s)}
        \\const b={a:[3,7,9,4]},log=[],s={n:0,alias:[0,1,2,3]};
        \\for(let i=0;i<400;i++){run(b,s);s.alias.push(i)}
        \\s.alias=b.a;
        \\log.push(run(b,s),s.n,b.a.length);
        \\s.alias=[];
        \\Object.defineProperty(b.a,2,{get(){log.push("get",s.n);return 30}});
        \\log.push(run(b,s),s.n);
        \\b.a=[1,2];b.a.length=8;
        \\log.push(run(b,s),s.n);
        \\b.a=[];
        \\log.push(run(b,s),s.n);
        \\log.join()
    , "saved-length-cannot.js");
    try std.testing.expectEqualStrings("NaN,1604,3,get,1607,40,1607,NaN,1615,0,1615", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.bounds_removed == 0);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA saved length from another array does not cover a shorter backing" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function len(b){return b.other.length}
        \\function get(b,i){return b.a[i]}
        \\function scan(b,s) {
        \\    let sum=0,i=0,n=len(b);
        \\    while(i<n){
        \\        s.n++;
        \\        sum+=get(b,i++);
        \\    }
        \\    return sum;
        \\}
        \\function run(b,s){return scan(b,s)}
        \\const b={a:[3,7,9,4],other:[5,6,7,8]},log=[],s={n:0};
        \\for(let i=0;i<400;i++)run(b,s);
        \\log.push(run(b,s),s.n);
        \\Object.defineProperty(b.a,2,{get(){log.push("get",s.n);return 30}});
        \\log.push(run(b,s),s.n);
        \\b.a=[1,2];b.a.length=8;
        \\log.push(run(b,s),s.n);
        \\b.a=[];
        \\log.push(run(b,s),s.n);
        \\log.join()
    , "saved-length-from.js");
    try std.testing.expectEqualStrings("23,1604,get,1607,44,1608,NaN,1612,NaN,1616", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.bounds_removed == 0);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA reverse scans check the initial length and preserve holes and empty arrays" {
    if (!bc.supported) return error.SkipZigTest;
    const full = "23,1604,get,1606,44,1608,0,1608";
    const fixed = "23,1604,get,1606,44,1608,NaN,1612";
    const Case = struct { []const u8, []const u8 };
    inline for ([_]Case{
        .{ "for(let i=len(b); --i>=0;) ", full },
        .{ "for(let i=len(b)-1; i>=0; i--) ", full },
        .{ "for(let i=len(b); i--;) ", full },
        .{ "for(let i=len(b); i-- > 0;) ", full },
        .{ "for(let i=4; --i>=0;) ", fixed },
        .{ "for(let i=3; i>=0; i--) ", fixed },
        .{ "for(let i=len(b); (i-=2)>=0;) ", "12,802,get,803,33,804,0,804" },
    }) |case| {
        var vm = try rt.Engine.init(std.testing.allocator, .{});
        defer vm.deinit();
        const result = try vm.eval(
            \\function len(b){return b.a.length}
            \\function get(b,i){return b.a[i]}
            \\function scan(b,s){let sum=0;
        ++ case[0] ++
            \\    {s.n++;sum+=get(b,i)}
            \\    return sum;
            \\}
            \\function run(b,s){return scan(b,s)}
            \\const b={a:[3,7,9,4]},log=[],s={n:0};
            \\for(let i=0;i<400;i++)run(b,s);
            \\log.push(run(b,s),s.n);
            \\Object.defineProperty(b.a,2,{get(){log.push("get",s.n);return 30}});
            \\log.push(run(b,s),s.n);
            \\b.a=[];
            \\log.push(run(b,s),s.n);
            \\log.join()
        , "reverse-scan.js");
        try std.testing.expectEqualStrings(case[1], result.bytes());
        try std.testing.expect(vm.stats.ssa_hits > 300);
        try std.testing.expect(vm.stats.ssa.bounds_removed > 0);
        try std.testing.expect(vm.stats.inline_bailouts > 0);
    }
}

test "SSA reverse scans keep the check for a postdecrement that can reach minus one" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function len(b){return b.a.length}
        \\function get(b,i){return b.a[i]}
        \\function scan(b,s) {
        \\    let sum=0,i=len(b);
        \\    while(i-->=0){
        \\        if(!s.skip||i>=0){s.n++;sum+=get(b,i)}
        \\    }
        \\    return sum;
        \\}
        \\function run(b,s){return scan(b,s)}
        \\const b={a:[3,7,9,4]},log=[],s={n:0,skip:true};
        \\for(let i=0;i<400;i++)run(b,s);
        \\log.push(run(b,s),s.n);
        \\s.skip=false;
        \\Object.defineProperty(b.a,"-1",{get(){log.push("get",s.n);return 30}});
        \\log.push(run(b,s),s.n);
        \\b.a=[];
        \\log.push(run(b,s),s.n);
        \\log.join()
    , "reverse-scans-keep.js");
    try std.testing.expectEqualStrings("23,1604,get,1609,53,1609,NaN,1610", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.bounds_removed == 0);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA reverse scans reject a truth test that can start below zero" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function len(b){return b.a.length}
        \\function get(b,i){return b.a[i]}
        \\function scan(b,s) {
        \\    let sum=0,i=len(b)-1;
        \\    while(i-- && s.n<2000){
        \\        s.n++;
        \\        sum+=get(b,i);
        \\    }
        \\    return sum;
        \\}
        \\function run(b,s){return scan(b,s)}
        \\const b={a:[3,7,9,4]},log=[],s={n:0};
        \\for(let i=0;i<400;i++)run(b,s);
        \\log.push(run(b,s),s.n);
        \\Object.defineProperty(b.a,2,{get(){log.push("get",s.n);return 30}});
        \\log.push(run(b,s),s.n);
        \\b.a=[];s.n=1999;
        \\Object.defineProperty(b.a,"-2",{get(){log.push("last",s.n);return 49}});
        \\log.push(run(b,s),s.n);
        \\log.join()
    , "reverse-scans-reject.js");
    try std.testing.expectEqualStrings("19,1203,get,1204,40,1206,last,2000,49,2000", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.bounds_removed == 0);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA branch copies reserve a shared input through its last use and later recovery" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function mix(t,o,s) {
        \\    s.n=Math.max(0,s.n+1);
        \\    let x,y,z;
        \\    if(t===0){
        \\        const k=o.a;
        \\        x=3; y=k; z=k;
        \\    }else if(t===1) {
        \\        const k=o.b, l=o.d;
        \\        x=k; y=l; z=5;
        \\    }else{
        \\        const k=o.c;
        \\        x=k; y=9; z=o.d;
        \\    }
        \\    s.last=z;
        \\    return (x*100+y)*100+z;
        \\}
        \\function run(t,o,s){return mix(t,o,s)}
        \\const o={a:11,b:22,c:33,d:44},s={n:0,last:0},log=[];
        \\for(let i=0;i<510;i++)run(i%3,o,s);
        \\for(let t=0;t<3;t++)log.push(run(t,o,s),s.last);
        \\Object.defineProperty(o,"d",{get(){log.push("get",s.n,s.last);return 71}});
        \\log.push(run(1,o,s),s.last,run(2,o,s),s.last,s.n);
        \\log.join()
    , "branch-copies-reserve.js");
    try std.testing.expectEqualStrings("31111,11,224405,5,330944,44,get,514,44,get,515,5,227105,5,330971,71,515", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 400);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA preheader keeps branch layout differences and restores the loop on a late getter" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function accumulate(row,weights,extra,stats) {
        \\    let total=0;
        \\    for(let i=0;i<weights.length;i++){
        \\        stats.n++;
        \\        total+=row.x*weights[i];
        \\        if(extra)total+=row.y;
        \\        total+=row.z;
        \\    }
        \\    return total;
        \\}
        \\function run(row,w,extra,s){return accumulate(row,w,extra,s)}
        \\const s={n:0},a={x:2,y:7,z:4},b={x:3,q:8,z:5},w=[2,5,7],log=[];
        \\for(let k=0;k<520;k++)run(k%2?a:b,w,k%2===1,s);
        \\log.push(run(a,w,true,s),run(b,w,true,s),s.n);
        \\Object.defineProperty(a,"y",{get(){log.push(s.n);return 1}});
        \\log.push(run(a,w,true,s),s.n);
        \\log.join()
    , "preheader-keeps-branch.js");
    try std.testing.expectEqualStrings("61,NaN,1566,1567,1568,1569,43,1569", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 400);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA enumeration resumes after a transition without repeating a loop prefix" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function visit(o, s) {
        \\    let total = 0;
        \\    s.n++;
        \\    for (let k in o) {
        \\        s.count += 1;
        \\        total += 2;
        \\        o.tag = total;
        \\    }
        \\    return total;
        \\}
        \\function run(o, s) { return visit(o, s) + 1; }
        \\const s = {n:0, count:0}, log = [];
        \\for(let i=0;i<600;i++) run({a:1,b:2,tag:1},s);
        \\log.push(run({a:1,b:2,tag:1},s),s.n,s.count);
        \\const a={a:1,b:2,c:3};
        \\log.push(run(a,s),s.n,s.count,Object.keys(a),a.tag);
        \\const b={z:8};
        \\log.push(run(b,s),s.n,s.count,Object.keys(b),b.tag);
        \\log.join()
    , "enumeration-resumes-after.js");
    try std.testing.expectEqualStrings("7,601,1803,7,602,1806,a,b,c,tag,6,3,603,1807,z,tag,2", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa_enumerations > 300);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
    try std.testing.expect(vm.stats.reconstructed_frames > 0);
}

test "SSA enumeration validates inherited names before opening a snapshot" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function walk(o, s) {
        \\    let n = 0;
        \\    s.calls++;
        \\    for (let k in o) {
        \\        s.hits++;
        \\        n += k.length;
        \\    }
        \\    return n;
        \\}
        \\function run(o, s) { return walk(o, s) + 10; }
        \\const s={calls:0,hits:0},o={abba:2,cc:4,xyz:7},log=[];
        \\for(let i=0;i<600;i++) run(o,s);
        \\log.push(run(o,s),s.calls,s.hits);
        \\Object.defineProperty(Object.prototype,"visible",{configurable:true,enumerable:true,value:9});
        \\try {
        \\    log.push(run(o,s),s.calls,s.hits);
        \\    Object.defineProperty(Object.prototype,"visible",{enumerable:false});
        \\    log.push(run(o,s),s.calls,s.hits);
        \\    log.push(run(Object.create(null),s),s.calls,s.hits);
        \\} finally { delete Object.prototype.visible; }
        \\log.join()
    , "enumeration-validates-inherited.js");
    try std.testing.expectEqualStrings("19,601,1803,26,602,1807,19,603,1810,10,604,1810", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa_enumerations > 300);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
    try std.testing.expect(vm.stats.reconstructed_frames > 0);
}

test "SSA paired method guards preserve captured callees and completed loop effects" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function make(z){return function(i){return this.x+z+i}}
        \\function first(i){return this.next(i)}
        \\function second(i){return this.x-i}
        \\function walk(items,s){
        \\    let total=0;
        \\    for(let i=0;i<items.length;i++){
        \\        s.calls++;
        \\        total+=items[i].run(i);
        \\    }
        \\    return total;
        \\}
        \\function outer(a,s,n){let t;for(let i=0;i<n;i++)t=walk(a,s);return t}
        \\const log=[],items=[],s={calls:0},a={run:first,next:make(4)},b={run:second};
        \\for(let i=0;i<40;i++){
        \\    const x=Object.create(i%3?b:a);
        \\    x.x=i+1;
        \\    items.push(x);
        \\}
        \\log.push(outer(items,s,270),s.calls);
        \\a.next=make(123);
        \\log.push(outer(items,s,2),s.calls);
        \\let v=items[21];
        \\Object.defineProperty(v,"x",{get(){log.push("late",s.calls);return 5}});
        \\log.push(outer(items,s,1),s.calls);
        \\Object.defineProperty(b,"run",{get(){log.push("get",s.calls);throw 23}});
        \\try{outer(items,s,1)}catch(e){log.push(e,s.calls)}
        \\log.join()
    , "paired-method-guards.js");
    try std.testing.expectEqualStrings("642,10800,2308,10880,late,10902,2291,10920,get,10922,23,10922", result.bytes());
    try std.testing.expect(vm.stats.ssa_method_hits > 8500);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA paired method guards reject shadowed receiver fields after warmup" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function plus(i){return this.x+i}
        \\function minus(i){return this.x-i}
        \\function sum(v,s){
        \\    let r=0;
        \\    for(let i=0;i<v.length;i++){
        \\        s.done++;
        \\        r+=v[i].f(i);
        \\    }
        \\    return r;
        \\}
        \\function repeat(v,s,n){let t;for(let i=0;i<n;i++)t=sum(v,s);return t}
        \\let a={f:plus},b={f:minus},s={done:0},log=[],v=[];
        \\for(let i=0;i<36;i++){
        \\    let x=Object.create(i&1?a:b);x.x=i;v.push(x);
        \\}
        \\log.push(repeat(v,s,280),s.done);
        \\v[25].f=minus;
        \\log.push(repeat(v,s,1),s.done);
        \\Object.defineProperty(v[24],"f",{get(){log.push("own",s.done);throw 41}});
        \\try{repeat(v,s,1)}catch(e){log.push(e,s.done)}
        \\log.join()
    , "paired-method-guards.js");
    try std.testing.expectEqualStrings("648,10080,598,10116,own,10141,41,10141", result.bytes());
    try std.testing.expect(vm.stats.ssa_method_hits > 8100);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA sequential loops preserve completed stores across a nested exit in the second loop" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function mix(r,x){return r.v+x}
        \\function two(r,s,a,b){
        \\    let i=0,j=0,t=0;
        \\    while(i<a.length){
        \\        r.n++;
        \\        t+=mix(r,a[i++].x);
        \\    }
        \\    const saved=r.n;
        \\    while(j<b.length){
        \\        s.n++;
        \\        t+=mix(s,b[j++].x)+saved;
        \\    }
        \\    return t+s.n;
        \\}
        \\function run(r,s,a,b){return 2+two(r,s,a,b)}
        \\const r={v:3,n:0},s={v:4,n:0},a=[1,2,3,4].map(x=>({x})),b=[6,7,8].map(x=>({x})),log=[];
        \\for(let i=0;i<240;i++)run(r,s,a,b);
        \\log.push(run(r,r,a,b),r.n,s.n);
        \\log.push(run(r,s,[],b),r.n,s.n);
        \\b[1].x={valueOf(){log.push("convert",r.n,s.n);r.n=-1;return 9}};
        \\log.push(run(r,s,a,b),r.n,s.n);
        \\Object.defineProperty(b,0,{get(){log.push("read",r.n,s.n);throw 83}});
        \\try{run(r,s,a,b)}catch(e){log.push(e,r.n,s.n)}
        \\log.join()
    , "sequential-loops-preserve.js");
    try std.testing.expectEqualStrings("3913,967,720,3659,967,723,convert,971,725,3698,-1,726,read,3,727,83,3,727", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 180);
    try std.testing.expect(vm.stats.ssa.calls >= 3);
    try std.testing.expect(vm.stats.ssa.bounds_removed >= 2);
    try std.testing.expect(vm.stats.reconstructed_frames >= 2);
}

test "SSA disjoint loop headers handle breaks and early returns independently" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function choose(a,b,max,which){
        \\    let n=0,i=0,j=0;
        \\    if(which!==3)while(i<a.length){
        \\        a[i].visited++;
        \\        if(i===max)break;
        \\        n+=a[i++].x;
        \\    }
        \\    if(which!==2) while(j<b.length){
        \\        b[j].visited++;
        \\        if(j===max)return n;
        \\        n+=b[j++].x;
        \\    }
        \\    return n+i+j;
        \\}
        \\function run(a,b,k,flag){return 2+choose(a,b,k,flag)}
        \\const x={visited:0,x:1},y={visited:3,x:5},a=[x,y,x],b=[y,x,x,y],log=[];
        \\for(let i=0;i<300;i++)run(a,b,2,i&1);
        \\log.push(run(a,b,3,1),run(a,b,2,0),x.visited,y.visited);
        \\Object.defineProperty(y,"x",{get(){log.push("get",x.visited,y.visited);throw 27}});
        \\try{run(a,b,5,true)}catch(e){log.push(e)}
        \\try{run(a,b,4,false)}catch(e){log.push(e)}
        \\log.join()
    , "disjoint-loop-headers.js");
    try std.testing.expectEqualStrings("16,14,1208,608,get,1209,609,27,get,1210,610,27", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 220);
    try std.testing.expect(vm.stats.ssa.bounds_removed >= 4);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA direct dispatch ranks four methods and keeps closures and completed loop effects" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function plus(z){return function(n){return this.x+n+z}}
        \\function diff(n){return n-this.x}
        \\function prod(n){return n*this.x}
        \\function mask(n){return n^this.x}
        \\function scan(a,s){
        \\    let total=0;
        \\    for(let i=0;i<a.length;i++){
        \\        s.calls++;
        \\        total+=a[i].run(i)
        \\    }
        \\    return total
        \\}
        \\function main(a,s,n){let sum=0;for(let i=0;i<n;i++)sum+=scan(a,s);return sum}
        \\let ps=[{run:plus(9)},{run:diff},{run:prod},{run:mask}],s={calls:0},a=[],log=[];
        \\for(let i=0;i<48;i++){let o=Object.create(ps[i<4?i:i%4==0?i%3:2]);o.x=i+1;a.push(o)}
        \\log.push(main(a,s,220),s.calls);
        \\ps[0].run=plus(31);
        \\log.push(main(a,s,2),s.calls);
        \\Object.setPrototypeOf(a[31],ps[3]);
        \\log.push(main(a,s,1),s.calls);
        \\Object.defineProperty(a[28],"x",{get(){log.push("x",s.calls);return 43}});
        \\log.push(main(a,s,1),s.calls);
        \\Object.defineProperty(ps[3],"run",{get(){log.push("late",s.calls);throw 7}});
        \\try{main(a,s,1)}catch(e){log.push(e,s.calls)}
        \\log.join()
    , "direct-dispatch-ranks.js");
    try std.testing.expectEqualStrings("7081360,10560,64552,10656,31347,10704,x,10733,31333,10752,late,10756,7,10756", result.bytes());
    try std.testing.expect(vm.stats.ssa_method_hits > 8000);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA inlined selectors recover the first choice and effects when an input getter or target changes" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function first(){return this.forward?this.a:this.b}
        \\function last(){return this.forward?this.b:this.a}
        \\function move(){this.first().x=this.last().x;return this}
        \\function apply(all,s){for(let i=0;i<all.length;i++){s.hits++;all[i].move()}}
        \\function loop(all,s,n){for(let k=0;k<n;k++)apply(all,s)}
        \\function inc(){this.a.x++}
        \\let plain={first:first,last:last,move:move},other={move:inc},items=[],s={hits:0},log=[];
        \\for(let i=0;i<36;i++){
        \\    let t=Object.create(i%3?plain:other);
        \\    t.forward=!!(i&1);t.a={x:i};t.b={x:100+i};items.push(t)
        \\}
        \\loop(items,s,220);
        \\log.push(s.hits,items[13].a.x,items[20].b.x,items[27].a.x);
        \\items[13].b.x=91;items[20].a.x=13;
        \\loop(items,s,1);
        \\log.push(s.hits,items[13].a.x,items[20].b.x,items[27].a.x);
        \\Object.defineProperty(items[13].b,"x",{get(){log.push("get",s.hits);return 14}});
        \\loop(items,s,1);
        \\log.push(s.hits,items[13].a.x,items[27].a.x);
        \\plain.last=function(){log.push("late",s.hits);throw 41};
        \\try{loop(items,s,1)}catch(e){log.push(e,s.hits,items[0].a.x)}
        \\log.join()
    , "inlined-selectors-recover.js");
    try std.testing.expectEqualStrings("7920,113,20,247,7956,91,13,248,get,7970,7992,14,249,late,7994,41,7994,223", result.bytes());
    try std.testing.expect(vm.stats.ssa_method_hits > 8000);
    try std.testing.expect(vm.stats.ssa.branches_fused >= 3);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA sibling method checks restore the first call before effects and reload changed captures" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function phase(i){this.v++;return this.v+i}
        \\function finish(k){return function(i){return this.v-k+i}}
        \\function work(i){let n=this.begin(i);return n+this.end(i)}
        \\function spare(i){return this.v-i}
        \\function visit(a,s){let n=0;for(let i=0;i<a.length;i++){s.calls++;n+=a[i].run(i)}return n}
        \\function loop(a,s,r){let v=0;for(let i=0;i<r;i++)v+=visit(a,s);return v}
        \\let s={calls:0},log=[],a=[],p={run:work,begin:phase,end:finish(2)},q={run:spare};
        \\for(let i=0;i<40;i++){let t=Object.create(i%3?p:q);t.v=i;a.push(t)}
        \\log.push(loop(a,s,240),s.calls,a[1].v);
        \\p.end=finish(7);
        \\log.push(loop(a,s,2),s.calls,a[1].v);
        \\p.end=function(){log.push("call",this.v,s.calls);throw 47};
        \\try{loop(a,s,1)}catch(e){log.push(e,s.calls,a[1].v)}
        \\let gets=0;
        \\Object.defineProperty(p,"end",{get(){if(!gets++)log.push("get",this.v,s.calls);return finish(73)}});
        \\log.push(loop(a,s,1),s.calls,a[1].v,gets)
        \\log.join()
    , "sibling-method-checks.js");
    try std.testing.expectEqualStrings("1978080,9600,241,28808,9680,243,call,244,9682,47,9682,244,get,245,9684,12768,9722,245,26", result.bytes());
    try std.testing.expect(vm.stats.ssa_method_hits > 16000);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA caller owns the series leaf after a different script clears the callee image" {
    if (!bc.supported) return error.SkipZigTest;
    const Object = @import("heap.zig").Object;
    var vm = try rt.Engine.init(std.testing.allocator, .{ .dialect = .{ .d8 = true, .native_syntax = true } });
    defer vm.deinit();
    const callee = try vm.eval(
        \\function series(n, k) {
        \\    let result=0;
        \\    for(let i=n;i>0;i--)result+=i*k;
        \\    return result;
        \\}
        \\for(let i=0;i<90;i++)series(50,i);
        \\series
    , "series-target.js");
    const target = Object.from(callee).functionCode().?;
    try std.testing.expect(target.optimized.?.series.len > 0);
    const caller = try vm.eval(
        \\let reduce=series, count=0;
        \\function use(n,x){count++;return reduce(n,x)}
        \\for(let i=0;i<320;i++)use(50,i);
        \\use
    , "series-caller.js");
    const code = Object.from(caller).functionCode().?;
    try std.testing.expect(code.owner != target.owner);
    const local = code.optimized.?.inline_data.?.series.items;
    try std.testing.expectEqual(1, local.len);
    try std.testing.expect(local[0] != &target.optimized.?.series[0]);
    _ = try vm.eval("%ClearFunctionFeedback(series)", "retire-target.js");
    try std.testing.expect(target.optimized == null);
    try vm.collect();
    const hits = vm.stats.series_pairs;
    const total = try vm.eval("use(45,4)", "private-series.js");
    try std.testing.expectEqual(4140, total.asNum());
    try std.testing.expectEqual(hits + 1, vm.stats.series_pairs);
    try std.testing.expect(target.optimized == null);
    const late = try vm.eval(
        \\const seen=[];
        \\reduce=function(n,x){seen.push(count,n,x);throw "changed"};
        \\try{use(88,3)}catch(e){seen.push(e,count)}
        \\seen.join()
    , "changed-callee.js");
    try std.testing.expectEqualStrings("322,88,3,changed,322", late.bytes());
}

test "SSA fixed numeric reductions use the evaluated operands or miss before any conversion" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[],s={n:0},effects=0;
        \\function calc(limit,step,base){
        \\    let out=base;
        \\    for(let i=1;i<=limit;i++)out+=i*(i-step);
        \\    return out;
        \\}
        \\let reducer=calc;
        \\function use(s,n,k,x){s.n++;return reducer(n,k,x)}
        \\let total=0;
        \\for(let i=0;i<570;i++)total+=use(s,150+(i%3),i%7,3);
        \\log.push(total,s.n);
        \\log.push(use(s,37.5,2,3),Object.is(use(s,0,3,-0),-0));
        \\log.push(use(s,50,9007199254740990,4));
        \\log.push(use(s,64,{valueOf(){effects++;return 3}},2),effects);
        \\try{use(s,{valueOf(){log.push("limit",s.n);throw 15}},1,2)}catch(e){log.push(e,s.n)}
        \\reducer=new Proxy(calc,{apply(t,r,a){log.push("proxy",s.n);return a[0]}});
        \\log.push(use(s,52,3,4),s.n);
        \\log.join("|")
    , "fixed-numeric-reductions.js");
    try std.testing.expectEqualStrings("641176625|570|16172|true|-11484179049794722000|83202|64|limit|575|15|575|proxy|576|52|576", result.bytes());
    try std.testing.expect(vm.stats.series_pairs >= 510);
    try std.testing.expect(vm.stats.inline_hits > 420);
    try std.testing.expect(vm.stats.known_calls < 720);
}

test "SSA nested reductions share a checked result but still run coercions and throw from the original call" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let s={n:0,prior:0},log=[],effects=0;
        \\function sum(n,k,v){let a=v;for(let i=1;i<=n;i++)a+=i*k;return a}
        \\function pair(s,n,k,v){
        \\    s.n++;
        \\    const a=sum(n,k,v);
        \\    s.prior=a;
        \\    const b=sum(n,k,v);
        \\    return a+b;
        \\}
        \\function call(s,n,k,v){return pair(s,n,k,v)}
        \\let total=0;
        \\for(let i=0;i<640;i++)total+=call(s,60+(i&3),i&7,5);
        \\log.push(total,s.n,s.prior);
        \\const key={valueOf(){effects++;return effects<=38?3:4}};
        \\log.push(call(s,38,key,2),s.n,s.prior,effects);
        \\const fail={valueOf(){log.push(s.n,s.prior);throw 23}};
        \\try{call(s,50,fail,6)}catch(e){log.push(e,s.n)}
        \\log.push(call(s,32,5,7),s.n,s.prior);
        \\log.join("|")
    , "nested-reductions-share.js");
    try std.testing.expectEqualStrings("8718400|640|14117|5191|641|2225|76|642|2225|23|642|5294|643|2647", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 450);
    try std.testing.expect(vm.stats.ssa.expressions_removed > 0);
    try std.testing.expect(vm.stats.series_pairs < 900);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
    try std.testing.expect(vm.stats.reconstructed_frames >= 2);
}

test "SSA nested reduction reuse includes the third operand and preserves a preceding write on a late conversion" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let s={n:0,before:0},log=[];
        \\function count(n,k,start){let a=start;for(let j=n;j>0;j--)a+=k*j;return a}
        \\function fold(s,n,k,a,b){
        \\    s.n++;
        \\    const f=count(n,k,a);
        \\    s.before=f;
        \\    return f-count(n,k,b);
        \\}
        \\function invoke(s,n,k,a,b){return fold(s,n,k,a,b)+1}
        \\function use(s,n,k,a,b){return invoke(s,n,k,a,b)+2}
        \\let t=0;
        \\for(let j=0;j<640;j++)t+=use(s,50,2,j,j+3);
        \\log.push(t,s.n,s.before);
        \\let obj={valueOf(){log.push("value",s.n,s.before);throw "late"}};
        \\try{use(s,52,3,6,obj)}catch(e){log.push(e,s.n,s.before)}
        \\log.push(use(s,51,2,3,10),s.n,s.before);
        \\log.join("|")
    , "nested-reduction-reuse.js");
    try std.testing.expectEqualStrings("0|640|3189|value|641|4140|late|641|4140|-4|642|2655", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 450);
    try std.testing.expect(vm.stats.ssa.depth >= 3);
    try std.testing.expect(vm.stats.series_pairs >= 1200);
    try std.testing.expect(vm.stats.reconstructed_frames >= 2);
}

test "SSA repeated array reads pin the backing and recover both frames before an accessor" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function pair(a,i,j,s) {
        \\    const left=a[i];
        \\    s.n=s.n+1;
        \\    return left+a[j];
        \\}
        \\function walk(a,n,s) {
        \\    let sum=0;
        \\    for(let k=0;k<n;k++)sum+=pair(a,k&3,(k+1)&3,s);
        \\    return sum;
        \\}
        \\function top(a,n,s){return walk(a,n,s)}
        \\const state={n:0}, a=[1,2,3,4],log=[];
        \\for(let i=0;i<400;i++)top(a,44,state);
        \\log.push(top(a,4,state),state.n);
        \\Object.defineProperty(a,1,{get(){log.push(state.n);return 17}});
        \\log.push(top(a,4,state),state.n);
        \\log.join("|")
    , "repeated-array-reads.js");
    try std.testing.expectEqualStrings("20|17604|17605|17605|50|17608", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
    try std.testing.expect(vm.stats.reconstructed_frames >= 2);
}

test "SSA loop checks array receivers before stores and resumes holes at the read" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{ .threshold = 96 });
    defer vm.deinit();
    const result = try vm.eval(
        \\function Node(k){this.k=k;this.next=null}
        \\Node.prototype.read=function(){return this.k};
        \\Node.prototype.add=function(n){return this.k+n};
        \\function step(a,i,s){
        \\    const v=a[i];
        \\    if(v==null)return v;
        \\    s.n=s.n+1;
        \\    return v.add(s.n)
        \\}
        \\function walk(t,a,s){
        \\    let sum=0;
        \\    while(t!=null){
        \\        const k=t.read();
        \\        const u=step(a,k,s);
        \\        const v=step(a,1-k,s);
        \\        if(u!=null)sum+=u+v;
        \\        t=t.next;
        \\    }
        \\    return sum
        \\}
        \\function run(t,a,s){return walk(t,a,s)}
        \\const x=new Node(0), y=new Node(1), s={n:0}, a=[x,y],log=[];
        \\let head=null;
        \\for(let i=0;i<40;i++){let t=new Node(i&1);t.next=head;head=t}
        \\for(let i=0;i<140;i++){s.n=0;run(head,a,s)}
        \\function call(){s.n=0;log.push(run(head,a,s),s.n)}
        \\call();a[1]=null;call();a[1]=undefined;call();
        \\const other=Object.create(Node.prototype);
        \\Object.defineProperty(other,"add",{get(){if(s.n<5)log.push(s.n);return Node.prototype.add}});
        \\Object.setPrototypeOf(y,other);
        \\a[1]=y;call();
        \\delete a[1];
        \\const inherited=Object.create(Array.prototype);
        \\Object.defineProperty(inherited,1,{get(){if(s.n<5)log.push(s.n);return x}});
        \\Object.setPrototypeOf(a,inherited);call();
        \\log.join("|")
    , "loop-checks-array.js");
    try std.testing.expectEqualStrings("3280|80|420|40|NaN|40|1|4|3280|80|0|3|4|3240|80", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 4000);
    try std.testing.expect(vm.stats.reconstructed_frames > vm.stats.inline_bailouts);
}

test "SSA counted writes inherit a checked read but guard the initial slot and preserve conversion order" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function sweep(dst, src, i, stop, cursor, low, high, x) {
        \\  for (; i < stop; ++i)
        \\    x = dst[cursor] = (src[cursor] + (x + dst[++cursor] + dst[++low] + dst[++high])) * 0.25;
        \\  return [i,cursor,low,high,Math.round(x*256),Object.is(i,-0),Object.is(cursor,-0)].join();
        \\}
        \\let a = [], b = [];
        \\for (let i=0;i<128;i++) {a[i]=i; b[i]=i+2}
        \\for (let k=0;k<100;k++) sweep(a,b,0,24,40,4,75,1);
        \\let log = [sweep(a,b,-0,0,-0,0,0,1)];
        \\for (let j=0;j<128;j++) a[j]=j;
        \\delete a[40];
        \\log.push(sweep(a,b,0,4,40,4,75,1),a[40]);
        \\a[44]={valueOf(){log.push(a[43],a[45]);return 44}};
        \\log.push(sweep(a,b,0,8,40,4,75,1),Math.round(a[43]*256),Math.round(a[46]*256));
        \\Object.defineProperty(Array.prototype,40,{set(v){log.push("put",v)}, configurable:true});
        \\try {
        \\  delete a[40];
        \\  log.push(sweep(a,b,0,3,40,4,75,1),Object.hasOwn(a,40));
        \\} finally {delete Array.prototype[40]}
        \\log.join("|")
    , "counted-writes-inherit.js");
    try std.testing.expectEqualStrings("0,0,0,0,256,true,true|4,44,8,79,14853,false,false|41.25|58.01953125|45|8,48,12,83,16271,false,false|15161|15933|put|45.134765625|3,43,7,78,15759,false,false|false", result.bytes());
    try std.testing.expect(vm.stats.register_loop_entries >= 80);
    try std.testing.expect(vm.stats.element_hits >= 8000);
}

test "SSA parallel indices in expanded reads recover the completed prefix and zero trip signs" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function load(a, i) { return a[i] }
        \\function total(a, b, i, j, k, limit) {
        \\  let x = 0;
        \\  while (i < limit) {
        \\    x += load(a, j++) * load(b, ++k);
        \\    i++;
        \\  }
        \\  return [i,j,k,x,Object.is(j,-0)].join();
        \\}
        \\let a = [], b = [], trace = [];
        \\for (let i = 0; i < 80; ++i) { a[i] = i; b[i] = 2 }
        \\for (let t = 0; t < 120; ++t) total(a,b,1,4,24,21);
        \\trace.push(total(a,b,1,4,24,21),total(a,b,-0,-0,-0,0));
        \\b[31] = {valueOf(){ trace.push("convert"); a[11] = 100; return 3 }};
        \\trace.push(total(a,b,1,4,24,21));
        \\delete b[31];
        \\trace.push(total(a,b,1,4,24,21));
        \\trace.join("|")
    , "parallel-indices-in.js");
    try std.testing.expectEqualStrings("21,24,44,540,false|0,0,0,0,true|convert|21,24,44,728,false|21,24,44,NaN,false", result.bytes());
    try std.testing.expect(vm.stats.register_loop_entries >= 100);
    try std.testing.expect(vm.stats.inline_hits >= 3500);
}

test "SSA preheader follows guarded closures to their own captured cells" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const check = try vm.eval(
        \\function scale(bias,factor){
        \\  return function convert(x){return (x+bias)*factor}
        \\}
        \\let replace;
        \\function series(convert){
        \\  function value(x){return convert(x)+2}
        \\  replace = f => {convert=f};
        \\  return function sum(n,base){
        \\    let total=0;
        \\    for(let i=0;i<n;++i) total+=value(i+base);
        \\    return total;
        \\  }
        \\}
        \\const sum=series(scale(-3.75,1.5));
        \\function batch(n,base){return sum(n,base)}
        \\for(let i=0;i<500;++i) batch(32,i);
        \\batch(8,4)
    , "captures.js");
    try std.testing.expectEqual(@as(f64, 61), check.asNum());
    try std.testing.expect(vm.stats.ssa_hits >= 100);
    try std.testing.expect(vm.stats.ssa.hoisted >= 8);

    const changed = try vm.eval(
        \\replace(scale(1,2));
        \\const next=batch(8,4);
        \\replace(null);
        \\const empty=batch(0,4);
        \\let failed=false;
        \\try{batch(1,4)}catch(e){failed=e instanceof TypeError}
        \\replace(x=>x);
        \\[next,empty,failed,batch(4,0)].join()
    , "replace.js");
    try std.testing.expectEqualStrings("152,0,true,14", changed.bytes());
}

test "SSA scan cursors preserve indices and prior effects on a later hole" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const answer = try vm.eval(
        \\const a=[],b=[],log=[];
        \\for(let i=0;i<80;i++){a.push(i);b.push(2*i)}
        \\function at(q,i){return q.a[i]}
        \\function size(q){return q.a.length}
        \\function scan(q,s){
        \\    let total=0;
        \\    for(let i=0;i<size(q);i++){
        \\        s.i=i;s.n++;
        \\        total+=at(q,i);
        \\    }
        \\    return total;
        \\}
        \\function run(q,s){return scan(q,s)}
        \\const q={a},s={i:0,n:0};
        \\for(let j=0;j<400;j++)run(q,s);
        \\q.a=b;log.push(run(q,s),s.i,s.n);
        \\q.a=[];log.push(run(q,s),s.n);
        \\q.a=a;
        \\const p=Object.create(Array.prototype);
        \\Object.defineProperty(p,42,{get(){log.push("get",s.i,s.n);a.length=44;return 100}});
        \\Object.setPrototypeOf(a,p);
        \\delete a[42];
        \\log.push(run(q,s),s.i,s.n);
        \\q.a=b;
        \\Object.defineProperty(b,56,{get(){log.push(s.i);throw 99}});
        \\try{run(q,s)}catch(e){log.push(e,s.n)}
        \\log.join()
    , "scan-exit.js");
    try std.testing.expectEqualStrings("6320,79,32080,0,32080,get,42,32123,1004,43,32124,56,99,32181", answer.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 350);
    try std.testing.expect(vm.stats.ssa.bounds_removed != 0);
    try std.testing.expect(vm.stats.inline_bailouts != 0);
}

test "SSA fixed reads after a loop keep the live bounds and element checks" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function set(o,i){o.q=i+1}
        \\function fill(obj){
        \\    for(let i=0;i<obj.a.length;i++)set(obj.a[i],i);
        \\    return obj.a[27].q;
        \\}
        \\function run(obj){return fill(obj)}
        \\const a=[],o={a};
        \\for(let i=0;i<120;i++)a.push({q:0});
        \\for(let j=0;j<300;j++)run(o);
        \\run(o)
    , "fixed-load.js");
    try std.testing.expectEqual(@as(f64, 28), warm.asNum());
    try std.testing.expect(vm.stats.ssa_hits > 240);
    const result = try vm.eval(
        \\const log=[];
        \\a.length=5;
        \\a[4].q=0;
        \\try{run(o)}catch(e){log.push(e.name,a[4].q)}
        \\const p=Object.create(Array.prototype);
        \\Object.defineProperty(p,27,{get(){log.push("get",a[4].q);return {q:99}}});
        \\Object.setPrototypeOf(a,p);
        \\log.push(run(o));
        \\log.join()
    , "fixed-short.js");
    try std.testing.expectEqualStrings("TypeError,5,get,5,99", result.bytes());
}
