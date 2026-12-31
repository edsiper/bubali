//! Call feedback, inlining, recovery and stack inspection.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const recovery = @import("jit_resume.zig");

test "SSA native guards resume a nested load after a committed write exactly once" {
    if (!bc.supported) return error.SkipZigTest;
    const io = std.testing.io;
    const Shell = @import("shell.zig").Shell;
    var vm = try rt.Engine.init(std.testing.allocator, .{ .io = io });
    defer vm.deinit();
    var shell = Shell{ .started = std.Io.Clock.awake.now(io), .expose_gc = true };
    defer shell.deinit(&vm);
    try shell.install(&vm);
    const warm = try vm.eval(
        \\function leaf(o,i){return o.a[i]+o.x}
        \\function middle(o,i){o.x+=1;return leaf(o,i)+o.a[i]+o.x+o.y}
        \\function top(o,i){return middle(o,i)+10}
        \\const receiver={x:0,y:1,a:[7,8]};
        \\let result, seen=[];
        \\for(let j=0;j<350;j++) result=top(receiver,1);
        \\[result,receiver.x].join()
    , "inline.js");
    try std.testing.expectEqualStrings("727,350", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 100);
    try std.testing.expect(vm.stats.ssa.depth >= 2);
    try std.testing.expect(vm.stats.ssa.bounds_removed > 0);
    const exits = vm.stats.inline_bailouts;
    const frames = vm.stats.reconstructed_frames;
    const check = try vm.eval(
        \\Object.defineProperty(receiver.a,1,{get(){gc();seen.push(receiver.x);return 5}});
        \\[top(receiver,1),receiver.x,seen].join()
    , "hole.js");
    try std.testing.expectEqualStrings("723,351,351,351", check.bytes());
    try std.testing.expectEqual(exits + 1, vm.stats.inline_bailouts);
    try std.testing.expectEqual(frames + 2, vm.stats.reconstructed_frames);
}

test "SSA branch returns feed nested uses and an exceptional side exit preserves stores" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function leaf(o,x,k){
        \\  if(x==null)return o.a[k];
        \\  if(x>=0)return (x ^ o.b) + o.a[k];
        \\  o.b+=1;throw 17;
        \\}
        \\function pick(o,x,k){return leaf(o,x,k)+o.b}
        \\function top(o,x,k){try{return pick(o,x,k)+1}catch(e){return e+o.b}}
        \\const obj={a:[5,6],b:3}; top(obj,-2,1); obj.b=3;
        \\let result;
        \\for(let i=0;i<400;i++)result=top(obj,i%2 ? null : 7,i%2);
        \\[result,top(obj,7,0),top(obj,undefined,1)].join()
    , "joins.js");
    try std.testing.expectEqualStrings("10,13,10", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 100);
    const frames = vm.stats.reconstructed_frames;
    const changed = try vm.eval(
        \\[top(obj,-1,1),obj.b,top(obj,7,0)].join()
    , "throw.js");
    try std.testing.expectEqualStrings("21,4,13", changed.bytes());
    try std.testing.expect(vm.stats.reconstructed_frames >= frames + 2);
}

test "SSA retrains repeated exceptional exits without replay or recompile storms" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function work(o,fail){
        \\  o.count++;
        \\  const x=o.array[0];
        \\  if(fail)throw x;
        \\  return o.count+x;
        \\}
        \\function attempt(o,b){try{return work(o,b)}catch(e){return -e}}
        \\const object={count:0,array:[9]};
        \\let x;
        \\for(let i=0;i<350;i++)x=attempt(object,false);
        \\x
    , "warm.js");
    try std.testing.expectEqual(@as(f64, 359), warm.asNum());
    try std.testing.expect(vm.stats.ssa_hits > 100);
    const failures = try vm.eval(
        \\let total=0;
        \\for(let i=0;i<250;i++)total+=attempt(object,true);
        \\[object.count,total,attempt(object,false)].join()
    , "exits.js");
    try std.testing.expectEqualStrings("600,-2250,610", failures.bytes());
    try std.testing.expect(vm.stats.ssa_retrains >= 1);
    try std.testing.expectEqual(1, vm.stats.ssa_disabled);
    try std.testing.expectEqual(8, vm.stats.inline_bailouts);
}

test "SSA cold side exits preserve prior stores and resume the first untrained operation" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function work(o,rare){
        \\  o.n++;
        \\  if(rare)return o.cold(o.n);
        \\  return o.values[0]+o.n;
        \\}
        \\function top(o,b){return work(o,b)*2}
        \\const obj={n:0,values:[5],cold(n){return n+7}};
        \\let result;
        \\for(let i=0;i<400;i++)result=top(obj,false);
        \\result
    , "warm.js");
    try std.testing.expectEqual(@as(f64, 810), warm.asNum());
    try std.testing.expect(vm.stats.ssa_hits > 100);
    const exits = vm.stats.inline_bailouts;
    const rare = try vm.eval(
        \\[top(obj,true),obj.n,top(obj,false)].join()
    , "rare.js");
    try std.testing.expectEqualStrings("816,401,814", rare.bytes());
    try std.testing.expectEqual(exits + 1, vm.stats.inline_bailouts);
}

test "SSA dispatch merges four trained targets and resumes an unseen fifth after one store" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function plus(o,i){return o.a[i]+1}
        \\function minus(o,i){return o.a[i]-1}
        \\function mul(o,i){return o.a[i]*3}
        \\function div(o,i){return o.a[i]/2}
        \\function dispatch(o,f,i){o.n++;return f(o,i)+o.a[i]+o.n}
        \\function outer(o,f,i){return dispatch(o,f,i)}
        \\const functions=[plus,minus,mul,div];
        \\const obj={n:0,a:[4,6]};
        \\let result=0,seen=0;
        \\for(let i=0;i<400;i++)result+=outer(obj,functions[i%4],i%2);
        \\[result,obj.n].join()
    , "dispatch.js");
    try std.testing.expectEqualStrings("84700,400", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.calls >= 5);
    try std.testing.expect(vm.stats.inline_bailouts < 4);
    const exits = vm.stats.inline_bailouts;
    const miss = try vm.eval(
        \\function fifth(o,i){seen++;o.a[i]=20;return o.n}
        \\const result2=outer(obj,fifth,1);
        \\[result2,seen,obj.n,outer(obj,plus,1)].join()
    , "fifth.js");
    try std.testing.expectEqualStrings("822,1,401,443", miss.bytes());
    try std.testing.expectEqual(exits + 1, vm.stats.inline_bailouts);
}

test "SSA captured cells belong to the live closure and a TDZ exit preserves earlier writes" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function factory(x) {
        \\  function use(o){o.n++;return z+o.a[0]+z}
        \\  if(x===undefined)return use;
        \\  let z=x;
        \\  use.update=v=>z=v;
        \\  return use;
        \\}
        \\function outer(fn,o){return fn(o)}
        \\const obj={n:0,a:[2]}, first=factory(3), second=factory(8), early=factory();
        \\let sum=0;
        \\for(let i=0;i<400;i++)sum+=outer(i%2?first:second,obj);
        \\[sum,obj.n].join()
    , "captures.js");
    try std.testing.expectEqualStrings("5200,400", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 200);
    try std.testing.expect(vm.stats.ssa.loads_removed > 0);
    const before = vm.stats.inline_bailouts;
    try vm.collect();
    const changed = try vm.eval(
        \\first.update(99);
        \\let err;
        \\try{outer(early,obj)}catch(e){err=e.name}
        \\[err,outer(first,obj),outer(second,obj),obj.n].join()
    , "tdz.js");
    try std.testing.expectEqualStrings("ReferenceError,200,18,403", changed.bytes());
    try std.testing.expectEqual(before + 1, vm.stats.inline_bailouts);
}

test "SSA arrows restore lexical this and new.target from each evaluated closure" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function factory(x){
        \\  this.bias=x;
        \\  return o=>{o.n++;return o.a[0]+this.bias+(new.target?x:0)};
        \\}
        \\function run(o){return o.fn(o)}
        \\const a=new factory(2), b=factory.call({},8), o={a:[1],n:0,fn:a};
        \\let sum=0;
        \\for(let i=0;i<400;i++){o.fn=i%2?a:b;sum+=run(o)}
        \\[sum,o.n].join()
    , "arrows.js");
    try std.testing.expectEqualStrings("2800,400", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 100);
    try vm.collect();
    const before = vm.stats.inline_bailouts;
    const late = try vm.eval(
        \\let reads=0;
        \\Object.defineProperty(o.a,0,{get(){reads++;return 3}});
        \\o.fn=a;const x=run(o);o.fn=b;
        \\[x,run(o),o.n,reads].join()
    , "lexical-recovery.js");
    try std.testing.expectEqualStrings("7,11,402,2", late.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > before);
}

test "SSA forwards adjacent callee and receiver reads with a constant index and supports resumed entries" {
    if (!bc.supported) return error.SkipZigTest;
    for ([_]bool{ false, true }) |counters| {
        var vm = try rt.Engine.init(std.testing.allocator, .{ .inline_counters = counters });
        defer vm.deinit();
        const warm = try vm.eval(
            \\function bump(o){o.n++;return o.link.buf[1]+o.link.read()}
            \\function run(o){return bump(o)}
            \\const o={n:0,link:{buf:[4,7],read(){return this.buf[0]}}};
            \\let sum=0;
            \\for(let i=0;i<400;i++)sum+=run(o);
            \\[sum,o.n].join()
        , "receiver.js");
        try std.testing.expectEqualStrings("4400,400", warm.bytes());
        try std.testing.expect(vm.stats.forwarded_reads >= 2);
        if (counters) try std.testing.expect(vm.stats.ssa_hits > 100);
        try vm.collect();
        const late = try vm.eval(
            \\let events=[];
            \\Object.defineProperty(o.link,"buf",{get(){events.push("buf");return [3,8]}});
            \\Object.defineProperty(o.link,"read",{get(){events.push("read");return function(){
            \\  events.push(this===o.link);return this.buf[0]
            \\}}});
            \\[run(o),o.n,events.join()].join()
        , "reload.js");
        try std.testing.expectEqualStrings("11,401,buf,read,true,buf", late.bytes());
    }
}

test "SSA projected calls count logical depth without overflowing the recovery chain" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function A(){this.init.apply(this,arguments)}
        \\function B(){this.init.apply(this,arguments)}
        \\function C(n){this.items=new Array(n)}
        \\A.prototype.init=function(n){this.x=new B(n)};
        \\B.prototype.init=function(n){this.y=new C(n)};
        \\function make(o,n){o.count++;return new A(n)}
        \\function run(o,n){return make(o,n)}
        \\const o={count:0};
        \\let first;
        \\for(let i=0;i<400;i++)first=run(o,2);
        \\[o.count,first.x instanceof B,first.x.y instanceof C,first.x.y.items.length].join()
    , "deep-new.js");
    try std.testing.expectEqualStrings("400,true,true,2", warm.bytes());
    try std.testing.expect(vm.stats.ssa.depth >= 9);
    try std.testing.expect(vm.stats.ssa_constructors > 200);
    try vm.collect();
    const limit = vm.options.max_call_depth;
    vm.options.max_call_depth = 6;
    const overflow = try vm.eval(
        \\let result;
        \\try{run(o,3)}catch(e){result=e.name}
        \\result
    , "deep-new-limit.js");
    vm.options.max_call_depth = limit;
    try std.testing.expectEqualStrings("RangeError", overflow.bytes());
    const late = try vm.eval(
        \\let seen=0;
        \\Object.defineProperty(B.prototype,"y",{set(v){seen++;this.other=v}});
        \\const last=run(o,4);
        \\[last.x.other.items.length,seen,o.count,first.x.y.items.length].join()
    , "deep-new-miss.js");
    try std.testing.expectEqualStrings("4,1,402,2", late.bytes());
}

test "SSA forwarded constructor budget accounts for the body of each projected initializer" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function Vec(){this.init.apply(this,arguments)}
        \\Vec.prototype.init=function(x,y,z){this.x=x;this.y=y;this.z=z};
        \\function plus(v,n){return new Vec(v.x+n,v.y+n,v.z+n)}
        \\function chain(a){
        \\  a=plus(a,1);a=plus(a,2);a=plus(a,3);a=plus(a,4);a=plus(a,5);
        \\  a=plus(a,6);a=plus(a,7);a=plus(a,8);a=plus(a,9);a=plus(a,10);a=plus(a,11);a=plus(a,12);
        \\  return a;
        \\}
        \\function run(a){return chain(a)}
        \\const first=new Vec(1,2,3);
        \\let last;
        \\for(let i=0;i<300;i++)last=run(first);
        \\[first.x,last instanceof Vec,last.x,last.y,last.z].join()
    , "projection-cost.js");
    try std.testing.expectEqualStrings("1,true,79,80,81", result.bytes());
    try std.testing.expect(vm.stats.ssa.calls >= 49);
    try std.testing.expect(vm.stats.ssa.depth >= 5);
    try std.testing.expect(vm.stats.ssa_constructors > 2000);
    const late = try vm.eval(
        \\let hits=0;
        \\Vec.prototype.init=function(x,y,z){hits++;this.x=x;this.y=y;this.z=z+1};
        \\[run(first).z,hits].join()
    , "projection-cost-replace.js");
    try std.testing.expectEqualStrings("93,12", late.bytes());
}

test "SSA tail transfers reconstruct the surviving caller and the final evaluated arguments" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function leaf(x,obj,y){this.reads++;return obj.value+x+y}
        \\function mid(h,o,n){"use strict";h.calls++;return h.invoke(n+2,o,n*3)}
        \\function relay(o,h,n){"use strict";return mid(h,o,n+1)}
        \\function run(h,o,n){return relay(o,h,n)+4}
        \\const h={invoke:leaf,calls:0,reads:0},o={value:5};
        \\let r;
        \\function batch(h,o,n,count){let v;for(let i=0;i<count;i++)v=run(h,o,n);return v}
        \\r=batch(h,o,2,400);
        \\[r,h.calls,h.reads].join()
    , "tail-transfer.js");
    try std.testing.expectEqualStrings("23,400,400", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 200);
    try std.testing.expect(vm.stats.tail_calls >= 800);
    const recovered = vm.stats.reconstructed_frames;
    try vm.collect();
    const late = try vm.eval(
        \\const log=[];
        \\Object.defineProperty(o,"value",{get(){
        \\  const args=leaf.arguments;
        \\  log.push(leaf.caller===run,args.length,args[0],args[1]===this,args[2],h.reads);
        \\  return 10
        \\}});
        \\[batch(h,o,5,1),log.join(),h.calls].join()
    , "tail-after.js");
    try std.testing.expectEqualStrings("40,true,3,8,true,18,401,401", late.bytes());
    try std.testing.expect(vm.stats.reconstructed_frames > recovered);
    try std.testing.expectEqual(0, vm.call_depth);
}

test "SSA tail target miss transfers from the restored frame without replaying writes" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function f(x,y){return this.n+x+Math.max(y,1)}
        \\function step(o,x){"use strict";o.n++;return o.f(x+1,x+2)}
        \\function run(o,x){return step(o,x)+100}
        \\const o={n:0,f};
        \\let a;
        \\function batch(o,x,count){let v;for(let i=0;i<count;i++)v=run(o,x);return v}
        \\a=batch(o,1,400);
        \\a
    , "tail-call.js");
    try std.testing.expectEqual(505, warm.asNum());
    try std.testing.expect(vm.stats.ssa_hits > 200);
    const tail = vm.stats.tail_calls;
    const late = try vm.eval(
        \\let failure;
        \\o.f=function changed(x,y){throw [changed.caller===run,this===o,this.n,x,y].join()};
        \\try{batch(o,4,1)}catch(e){failure=e}
        \\[failure,o.n].join()
    , "tail-before.js");
    try std.testing.expectEqualStrings("true,true,401,5,6,401", late.bytes());
    try std.testing.expectEqual(tail + 1, vm.stats.tail_calls);
    try std.testing.expectEqual(0, vm.call_depth);
}

test "SSA reflection retains reassigned sloppy parameters that are dead after a branch" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{ .dialect = .{ .d8 = true } });
    defer vm.deinit();
    const warm = try vm.eval(
        \\function probe(o,n,flag){
        \\  if(flag)n+=10;else n-=2;
        \\  o.reads++;
        \\  return Math.max(o.x,0);
        \\}
        \\function forward(o,n,flag){"use strict";return probe(o,n+1,flag)}
        \\function batch(o,n,count){
        \\  let total=0;
        \\  for(let i=0;i<count;i++)total+=forward(o,n,i%2===0);
        \\  return total
        \\}
        \\const obj={reads:0,x:3};
        \\batch(obj,1,400)
    , "reflected.js");
    try std.testing.expectEqual(1200, warm.asNum());
    try std.testing.expect(vm.stats.ssa_hits > 200);
    const exits = vm.stats.inline_bailouts;
    const result = try vm.eval(
        \\const seen=[];
        \\Object.defineProperty(obj,"x",{get(){
        \\  const a=probe.arguments;seen.push(a[0]===this,a[1],a[2],this.reads);
        \\  return 4
        \\}});
        \\[batch(obj,7,2),seen.join()].join()
    , "late-reflected.js");
    try std.testing.expectEqualStrings("8,true,18,true,401,true,6,false,402", result.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > exits);
}

test "SSA forwarded calls preserve the actual closure, thisArg and shifted operands on exit" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{ .dialect = .{ .d8 = true } });
    defer vm.deinit();
    const warm = try vm.eval(
        \\function make(n){return function read(v,x){this.steps++;return this.data.x+v+x+n}}
        \\function other(v,x){this.steps++;return this.data.x+v-x}
        \\function via(s,fn,v){s.calls++;return fn.call(s.receiver,v+1,3)+1}
        \\function run(s,fn,v,n){let a;for(let i=0;i<n;i++)a=via(s,fn,v);return a}
        \\const a=make(1),b=make(9),data={x:7},r={data,steps:0},s={receiver:r,calls:0};
        \\via(s,a,2);via(s,other,2);
        \\[run(s,a,2,200),run(s,b,2,100),run(s,other,2,100),s.calls,r.steps].join()
    , "via-call.js");
    try std.testing.expectEqualStrings("15,23,8,402,402", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 320);
    const exits = vm.stats.reconstructed_frames;
    try vm.collect();
    const after = try vm.eval(
        \\const log=[];
        \\Object.defineProperty(data,"x",{get(){
        \\  let args=b.arguments;
        \\  log.push(args.length,args[0],args[1],r.steps,s.calls,b.caller===via);
        \\  return 17
        \\}});
        \\log.push(run(s,b,10,1));
        \\log.join()
    , "via-getter.js");
    try std.testing.expectEqualStrings("2,11,3,403,403,true,41", after.bytes());
    try std.testing.expect(vm.stats.reconstructed_frames >= exits + 2);
    const changed = try vm.eval(
        \\const alt=new Proxy(a,{apply(t,self,args){return self.steps+args[0]-args[1]}});
        \\log.length=0;log.push(run(s,alt,4,1));
        \\b.call=function(self,x,y){log.push(this===b,self===r,x,y);throw 27};
        \\try{run(s,b,5,1)}catch(e){log.push(e)}
        \\log.push(s.calls,r.steps);log.join()
    , "via-changed.js");
    try std.testing.expectEqualStrings("406,true,true,6,3,27,405,403", changed.bytes());
    try std.testing.expectEqual(0, vm.call_depth);
}

test "SSA forwarded strict tail transfer keeps only surviving callers and the final operands" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function leaf(s,n){s.reads++;return s.data.value+n}
        \\function relay(s,n){"use strict";s.calls++;return leaf(s,n+this)}
        \\function via(s,n){"use strict";return relay.call(3,s,n+4)}
        \\function run(s,n,count){let a;for(let i=0;i<count;i++)a=via(s,n);return a}
        \\const s={calls:0,reads:0,data:{value:7}},log=[];
        \\run(s,2,400)
    , "via-strict.js");
    try std.testing.expectEqual(16, warm.asNum());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.tail_calls >= 400);
    const exits = vm.stats.reconstructed_frames;
    const after = try vm.eval(
        \\Object.defineProperty(s.data,"value",{get(){
        \\  const a=leaf.arguments;
        \\  log.push(a.length,a[0]===s,a[1],s.calls,s.reads);
        \\  throw "caught"
        \\}});
        \\try{run(s,10,1)}catch(e){log.push(e)}
        \\log.join()
    , "via-tail-exit.js");
    try std.testing.expectEqualStrings("2,true,17,401,401,caught", after.bytes());
    try std.testing.expect(vm.stats.reconstructed_frames >= exits + 2);
    try std.testing.expectEqual(0, vm.call_depth);
}

test "SSA forwarded calls with no arguments retain the native stack charge and strict receiver" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\const s={calls:0,steps:0,data:{x:3}};
        \\function read(){"use strict";s.steps++;return this===undefined?s.data.x:-1}
        \\function via(fn,s){s.calls++;return fn.call()}
        \\function run(fn,s,n){let a;for(let i=0;i<n;i++)a=via(fn,s);return a}
        \\run(read,s,400)
    , "via-empty.js");
    try std.testing.expectEqual(3, warm.asNum());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    const limit = vm.options.max_call_depth;
    vm.options.max_call_depth = 3;
    const shallow = try vm.eval("try{run(read,s,1)}catch(e){e.name}", "via-limit.js");
    vm.options.max_call_depth = limit;
    try std.testing.expectEqualStrings("RangeError", shallow.bytes());
    const exits = vm.stats.reconstructed_frames;
    const late = try vm.eval(
        \\Object.defineProperty(s.data,"x",{get(){return 11}});
        \\[run(read,s,1),s.calls,s.steps].join()
    , "via-zero-exit.js");
    try std.testing.expectEqualStrings("11,402,401", late.bytes());
    try std.testing.expect(vm.stats.reconstructed_frames >= exits + 2);
    try std.testing.expectEqual(0, vm.call_depth);
}

test "SSA budgets dispatch by alternate target and restores a late miss after earlier arms" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function plus(s,n){s.x++;return n+1}
        \\function minus(s,n){s.x++;return n-1}
        \\function mix(s,a,b,c,d,e,f){return f(s,e(s,d(s,c(s,b(s,a(s,0))))))}
        \\function run(s,p,q,fn,n){let t;for(let i=0;i<n;i++)t=mix(s,p,q,p,q,p,fn);return t}
        \\const s={x:0},log=[];
        \\mix(s,plus,minus,plus,minus,plus,minus);
        \\mix(s,minus,plus,minus,plus,minus,plus);
        \\[run(s,plus,minus,minus,200),run(s,minus,plus,plus,200),s.x].join()
    , "binary-arms.js");
    try std.testing.expectEqualStrings("0,0,2412", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.calls >= 13);
    const exits = vm.stats.inline_bailouts;
    const late = try vm.eval(
        \\const last=(s,n)=>{log.push(s.x,n);s.x++;return n+7};
        \\log.push(run(s,plus,minus,last,1),s.x);
        \\log.join()
    , "sixth-arm.js");
    try std.testing.expectEqualStrings("2417,1,8,2418", late.bytes());
    try std.testing.expectEqual(exits + 1, vm.stats.inline_bailouts);
}

test "SSA polymorphic target checks reject non-functions and foreign realms before dispatch" {
    if (!bc.supported) return error.SkipZigTest;
    const io = std.testing.io;
    var vm = try rt.Engine.init(std.testing.allocator, .{ .io = io, .dialect = .{ .d8 = true } });
    defer vm.deinit();
    var shell = @import("shell.zig").Shell{ .started = std.Io.Clock.awake.now(io) };
    defer shell.deinit(&vm);
    try shell.install(&vm);
    const warm = try vm.eval(
        \\function add(s,x){return s.n+x}
        \\function sub(s,x){return s.n-x}
        \\function apply(s,fn,x){s.n++;return fn(s,x)}
        \\function run(s,fn,x,n){let a;for(let i=0;i<n;i++)a=apply(s,fn,x);return a}
        \\const s={n:0},log=[];
        \\apply(s,add,2);apply(s,sub,3);
        \\[run(s,add,4,200),run(s,sub,5,200)].join()
    , "dispatch-guards.js");
    try std.testing.expectEqualStrings("206,397", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    const exits = vm.stats.inline_bailouts;
    const late = try vm.eval(
        \\try{run(s,0,1,1)}catch(e){log.push(e.name,s.n)}
        \\const foreign=Realm.eval(Realm.createAllowCrossRealmAccess(),"(s,x)=>s.n*x");
        \\log.push(run(s,foreign,2,1),run(s,sub,6,1),s.n);
        \\log.join()
    , "dispatch-guards-change.js");
    try std.testing.expectEqualStrings("TypeError,403,808,399,405", late.bytes());
    try std.testing.expectEqual(exits + 2, vm.stats.inline_bailouts);
}

test "SSA callee proofs track the evaluated function across reassignment and repeated uses" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function make(c){return function(x){return c+x}}
        \\function shared(fn,n){return fn(n)}
        \\function sub(n){return 100-n}
        \\function pair(s,fn,n){const old=s.op(n);s.calls++;s.op=fn;return old+s.op(n+1)+shared(fn,n+2)}
        \\function run(s,fn,n){let a;for(let i=0;i<n;i++)a=pair(s,fn,3);return a}
        \\const a=make(1),b=make(10),s={op:a,calls:0},log=[];
        \\shared(sub,1);
        \\[run(s,a,400),run(s,b,1),s.calls].join()
    , "proof-closure.js");
    try std.testing.expectEqualStrings("15,33,401", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    const exits = vm.stats.inline_bailouts;
    const late = try vm.eval(
        \\const changed=new Proxy(sub,{apply(t,receiver,args){
        \\  log.push(s.op===changed,s.calls,args[0]);return t(args[0])
        \\}});
        \\log.push(run(s,changed,1),s.calls);log.join()
    , "proof-change.js");
    try std.testing.expectEqualStrings("true,402,4,true,402,5,204,402", late.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > exits);
}

test "SSA outer Function call dispatch guards the builtin and reconstructs shifted arguments" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{ .dialect = .{ .d8 = true } });
    defer vm.deinit();
    const result = try vm.eval(
        \\function factory(k){return function read(x,y){this.steps++;return this.data.x+x+y+k}}
        \\function sub(x,y){this.steps++;return this.data.x+x-y}
        \\function run(fn,r,n,x){let a;for(let i=0;i<n;i++)a=fn.call(r,x,3);return a}
        \\const a=factory(1),b=factory(5),r={steps:0,data:{x:7}},log=[];
        \\run(a,r,1,4);run(sub,r,1,4);
        \\log.push(run(a,r,300,4),run(b,r,100,5),run(sub,r,100,6),r.steps);
        \\Object.defineProperty(r.data,"x",{get(){
        \\  const args=b.arguments;
        \\  log.push(r.steps,args.length,args[0],args[1],b.caller===run);
        \\  throw 27
        \\}});
        \\try{run(b,r,1,9)}catch(e){log.push(e)}
        \\b.call=function(self,x,y){log.push(this===b,self===r,x,y);return 12};
        \\log.push(run(b,r,1,11),r.steps);
        \\const proxy=new Proxy(a,{apply(t,self,args){return args[0]-args[1]+self.steps}});
        \\log.push(run(proxy,r,1,17),r.steps);
        \\log.join()
    , "outer-function-call.js");
    try std.testing.expectEqualStrings("15,20,10,502,503,2,9,3,true,27,true,true,11,3,12,503,517,503", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 400);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
    try std.testing.expect(vm.stats.reconstructed_frames > 0);
    try std.testing.expect(vm.call_depth == 0);
}

test "SSA outer tail call accounts for the builtin and resumes a strict target once" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function read(){"use strict";s.reads++;return this===undefined?s.data.x:0}
        \\function run(){"use strict";return read.call()}
        \\const s={reads:0,data:{x:3}};
        \\for(let i=0;i<400;i++)run(i);
        \\s.reads
    , "outer-tail.js");
    try std.testing.expectEqual(400, warm.asNum());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    const limit = vm.options.max_call_depth;
    vm.options.max_call_depth = 2;
    const shallow = try vm.eval("try{run(0)}catch(e){e.name}", "outer-limit.js");
    vm.options.max_call_depth = limit;
    try std.testing.expectEqualStrings("RangeError", shallow.bytes());
    const frames = vm.stats.reconstructed_frames;
    const value = try vm.eval(
        \\Object.defineProperty(s.data,"x",{get(){return 13}});
        \\[run(1),s.reads].join()
    , "outer-tail-exit.js");
    try std.testing.expectEqualStrings("13,401", value.bytes());
    try std.testing.expectEqual(frames + 1, vm.stats.reconstructed_frames);
    try std.testing.expectEqual(0, vm.call_depth);
}

test "native call guards check the allocation kind before reading closure fields" {
    if (!bc.supported) return error.SkipZigTest;
    const Object = @import("heap.zig").Object;
    const V = bc.Value;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const pair = try vm.eval(
        \\function leaf(n) { return n * 3 }
        \\function invoke(fn, n) { return fn(n) + 1 }
        \\const row = {a: 0, b: 0, c: 0, d: 0};
        \\[leaf, row, invoke]
    , "callee-kind.js");
    try vm.retain(pair);
    defer vm.release(pair);
    const items = Object.from(pair).itemSlice();
    // Enter from the host so a caller's loop cannot inline invoke first.
    for (0..100) |i| _ = try vm.call(items[2], V.undef, &.{ items[0], V.int(i) });
    const fun = Object.from(items[0]);
    const row = Object.from(items[1]);
    try std.testing.expectEqual(.function, fun.header.storage);
    try std.testing.expect(Object.from(items[2]).functionCode().?.optimized != null);
    const code = fun.functionCode().?;
    try std.testing.expectEqual(@intFromPtr(fun) + Object.codeOffset(), @intFromPtr(&fun.data.function.code));
    try std.testing.expectEqual(@intFromPtr(fun) + Object.capturesOffset(), @intFromPtr(&fun.data.function.context.captures));
    try std.testing.expectEqual(@intFromPtr(fun) + Object.contextOffset(), @intFromPtr(&fun.data.function.context));
    // The same payload bytes can be ordinary numeric properties.
    for (&row.data.ordinary) |*v| v.* = .{ .bits = @intFromPtr(code) };
    try std.testing.expectEqual(null, row.functionCode());
    try vm.collect();
    const value = try vm.eval(
        \\let result;
        \\try { result = invoke(row, 7) } catch (err) { result = err.name }
        \\[result, invoke(leaf, 7)].join()
    , "changed-callee.js");
    try std.testing.expectEqualStrings("TypeError,22", value.bytes());
}

test "SSA cross-script calls retain their callee through collection and release it on feedback reset" {
    if (!bc.supported) return error.SkipZigTest;
    const Object = @import("heap.zig").Object;
    var vm = try rt.Engine.init(std.testing.allocator, .{ .dialect = .{ .d8 = true, .native_syntax = true } });
    defer vm.deinit();
    const top = try vm.eval(
        \\const row={n:0,x:4},log=[];
        \\let handler;
        \\function callHandler(o){return handler(o)+1}
        \\callHandler
    , "consumer.js");
    const code = Object.from(top).functionCode().?;
    _ = try vm.eval(
        \\handler=(function(k){
        \\  function read(o){return o.x+k}
        \\  return function(o){o.n++;return read(o)*2};
        \\})(3)
    , "producer.js");
    const warm = try vm.eval("for(let i=0;i<500;i++)callHandler(row);callHandler(row)", "warm.js");
    try std.testing.expectEqual(15, warm.asNum());
    try std.testing.expect(code.optimized.?.inline_data != null);
    const site = for (code.insts) |*ins| {
        if (ins.op == .call) break ins;
    } else return error.MissingCall;
    const owner = site.callTarget().?.owner.?;
    try std.testing.expect(owner != code.owner);
    try vm.collect();
    const before = vm.stats.inline_bailouts;
    const result = try vm.eval(
        \\Object.defineProperty(row,"x",{get(){log.push(this.n);return 9}});
        \\log.push(callHandler(row),row.n);
        \\handler=null;
        \\log.join()
    , "getter.js");
    try std.testing.expectEqualStrings("502,25,502", result.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > before);
    const retry = code.inline_retry.?;
    try std.testing.expect(retry.target == site.callTarget());
    try vm.collect();
    try std.testing.expect(site.callTarget().?.owner == owner);
    _ = try vm.eval("%ClearFunctionFeedback(callHandler)", "clear.js");
    try std.testing.expect(code.optimized == null and site.callTarget() == null and retry.target == null and retry.previous == null);
    try vm.collect();
    for (vm.programs.items) |program| try std.testing.expect(program.owner != owner);
}

test "SSA cross-script entry uses the live closure and reconstructs nested getters" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\const log=[],r={n:0,x:2};
        \\function apply(f,r){return f(r)+1}
        \\const make=Function("k","function read(a){return k+a.x}return function(a){a.n++;return read(a)*2}");
        \\const a=make(5),b=make(20);
        \\for(let i=0;i<500;i++)apply(a,r);
        \\log.push(apply(b,r),apply(a,r));
        \\Object.defineProperty(r,"x",{get(){log.push(this.n);if(this.n%2===0)throw "exit";return 8}});
        \\for(let i=0;i<4;i++)try{log.push(apply(i%2?b:a,r))}catch(e){log.push(e)}
        \\log.push(r.n);
        \\log.join()
    , "cross-script-entry-uses.js");
    try std.testing.expectEqualStrings("45,15,503,27,504,exit,505,27,506,exit,506", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA changing exit sites allow a fresh outer context without reopening the failed root" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const closure = try vm.eval(
        \\function work(o,b){
        \\  b=b|0;o.n++;const y=o.a[0];
        \\  if(b===1)throw 5;
        \\  if(b===2)throw 7;
        \\  return o.n+y;
        \\}
        \\function attempt(o,b){try{return work(o,b)}catch(e){return -e}}
        \\const obj={n:0,a:[9]};
        \\for(let i=0;i<350;i++)attempt(obj,0);
        \\attempt
    , "train.js");
    const code = @import("heap.zig").Object.from(closure).functionCode().?;
    const first = try vm.eval("attempt(obj,1);attempt(obj,1);attempt(obj,1);attempt(obj,1)", "first.js");
    try std.testing.expectEqual(-5, first.asNum());
    const second = try vm.eval("attempt(obj,2);attempt(obj,2);attempt(obj,2);attempt(obj,2)", "second.js");
    try std.testing.expectEqual(-7, second.asNum());
    try std.testing.expectEqual(8, vm.stats.inline_bailouts);
    try std.testing.expectEqual(1, vm.stats.ssa_disabled);
    const retry = code.inline_retry.?;
    try std.testing.expectEqual(recovery.Retry.Policy.disabled, recovery.Retry.policy(code, retry.pc, retry.target.?));
    try std.testing.expect(!recovery.Retry.blocksNested(code, retry.pc, retry.target.?));
    try vm.collect();
    const before = vm.stats.ssa_hits;
    const result = try vm.eval(
        \\let value=0;
        \\for(let j=0;j<400;j++)value=attempt(obj,0);
        \\[value,obj.n].join()
    , "other-context.js");
    try std.testing.expectEqualStrings("767,758", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > before + 300);
    try std.testing.expectEqual(8, vm.stats.inline_bailouts);
    try std.testing.expectEqual(1, vm.stats.ssa_disabled);
}

test "SSA repeated receiver misses leave independent outer callers eligible" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const closure = try vm.eval(
        \\function work(o,item){o.n++;return o.a[0]+item.x}
        \\function attempt(o,item){try{return work(o,item)}catch(e){return -1}}
        \\const obj={n:0,a:[9]},good={x:2};
        \\for(let i=0;i<350;i++)attempt(obj,good);
        \\attempt
    , "warm.js");
    const code = @import("heap.zig").Object.from(closure).functionCode().?;
    for (0..2) |_| {
        const miss = try vm.eval("attempt(obj,null);attempt(obj,null);attempt(obj,null);attempt(obj,null)", "outside.js");
        try std.testing.expectEqual(-1, miss.asNum());
    }
    try std.testing.expectEqual(8, vm.stats.inline_bailouts);
    try std.testing.expectEqual(1, vm.stats.ssa_disabled);
    const retry = code.inline_retry.?;
    try std.testing.expect(retry.repeated and retry.previous.?.op == .get);
    try std.testing.expectEqual(recovery.Retry.Policy.disabled, recovery.Retry.policy(code, retry.pc, retry.target.?));
    try std.testing.expect(!recovery.Retry.blocksNested(code, retry.pc, retry.target.?));
    try vm.collect();
    const hits = vm.stats.ssa_hits;
    const result = try vm.eval(
        \\let value=0;
        \\for(let j=0;j<400;j++)value+=attempt(obj,good);
        \\[value,obj.n].join()
    , "inside.js");
    try std.testing.expectEqualStrings("4400,758", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > hits + 300);
    try std.testing.expectEqual(8, vm.stats.inline_bailouts);
    try std.testing.expectEqual(1, vm.stats.ssa_disabled);
}

test "SSA twelve binary sites share the region budget and recover at the last target" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function inc(s,x){s.n++;return x+2}
        \\function dec(s,x){s.n++;return x-1}
        \\function stages(s,a,b,c,d,e,f,g,h,i,j,k,l){let x=0;
        \\x=a(s,x);x=b(s,x);x=c(s,x);x=d(s,x);x=e(s,x);x=f(s,x);x=g(s,x);x=h(s,x);x=i(s,x);x=j(s,x);x=k(s,x);x=l(s,x);
        \\return x}
        \\function repeat(s,a,b,c,d,e,f,g,h,i,j,k,l,runs){let y;for(let t=0;t<runs;t++)y=stages(s,a,b,c,d,e,f,g,h,i,j,k,l);return y}
        \\let s={n:0},log=[];
        \\stages(s,inc,dec,inc,dec,inc,dec,inc,dec,inc,dec,inc,dec);stages(s,dec,inc,dec,inc,dec,inc,dec,inc,dec,inc,dec,inc);
        \\log.push(repeat(s,inc,dec,inc,dec,inc,dec,inc,dec,inc,dec,inc,dec,220),repeat(s,dec,inc,dec,inc,dec,inc,dec,inc,dec,inc,dec,inc,220),s.n);
        \\function late(s,x){log.push(x,s.n);s.n++;return x+10}
        \\log.push(repeat(s,inc,dec,inc,dec,inc,dec,inc,dec,inc,dec,inc,late,1),s.n);
        \\log.join()
    , "twelve-binary-sites.js");
    try std.testing.expectEqualStrings("6,6,5304,7,5315,17,5316", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.calls >= 25);
    try std.testing.expect(vm.stats.inline_bailouts == 1);
}

test "SSA recursive probes check the actual self binding and resume above an uncached call" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function make(){
        \\  let self=function(n){return n<2?n:self(n-1)+self(n-2)};
        \\  return {fn:self,replace(x){self=x}}
        \\}
        \\function step(s,fn,n){s.count=Math.max(0,s.count+1);return fn(n)+s.count}
        \\function batch(s,fn,n,k){let r;for(let j=0;j<k;j++)r=step(s,fn,n);return r}
        \\let a=make(),b=make(),s={count:0},log=[];
        \\for(let j=0;j<50;++j)a.fn(10);
        \\log.push(batch(s,a.fn,10,450),batch(s,b.fn,10,12),s.count);
        \\log.push(batch(s,b.fn,12,1),batch(s,a.fn,12,1),s.count);
        \\b.replace(function(n){log.push(s.count,n);return 2*n});
        \\log.push(batch(s,b.fn,10,1),s.count,batch(s,a.fn,10,1));
        \\log.join()
    , "recursive-probes-check.js");
    try std.testing.expectEqualStrings("505,517,462,607,608,464,465,9,465,8,499,465,521", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 380);
    try std.testing.expect(vm.stats.memo_hits > 400);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
    try std.testing.expect(vm.stats.reconstructed_frames >= 2);
}

test "SSA cached recursion respects the current depth and lifetime of the callee image" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{ .dialect = .{ .d8 = true, .native_syntax = true } });
    defer vm.deinit();
    const result = try vm.eval(
        \\function seq(n){return n<2?n:seq(n-1)+seq(n-2)}
        \\function step(b,n){b.n=Math.max(0,b.n+1);return seq(n)}
        \\function outer(b,n,k){let v;for(let i=0;i<k;++i)v=step(b,n);return v}
        \\const b={n:0};
        \\seq(16);
        \\outer(b,15,400)
    , "memo-depth.js");
    try std.testing.expectEqual(610, result.asNum());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    const exits = vm.stats.inline_bailouts;
    try vm.collect();
    vm.options.max_call_depth = 16;
    const limited = try vm.eval(
        \\let log=[];
        \\try{outer(b,15,1)}catch(e){log.push(e.name,b.n)}
        \\log.push(outer(b,14,1),b.n);
        \\log.join()
    , "memo-boundary.js");
    try std.testing.expectEqualStrings("RangeError,401,377,402", limited.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > exits);
    vm.options.max_call_depth = 128;
    const previous = vm.stats.inline_bailouts;
    _ = try vm.eval("%ClearFunctionFeedback(seq)", "clear-memo.js");
    try vm.collect();
    const again = try vm.eval(
        \\[outer(b,15,1),outer(b,15,120),b.n].join()
    , "new-memo.js");
    try std.testing.expectEqualStrings("610,610,523", again.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > previous);
}

test "SSA complete nested calls replace a one-armed shortcut without executing the skipped branch" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function visit(node,n){
        \\  let r=0;
        \\  for(let i=0;i<n;i++){node.visits++;r+=node.value}
        \\  return r
        \\}
        \\function maybe(node,n){
        \\  let offset=node.offset;
        \\  if(n<=0)return offset;
        \\  return visit(node,n)+node.offset
        \\}
        \\function batch(node,n,k){let t;for(let j=0;j<k;j++)t=maybe(node,n);return t}
        \\let node={visits:0,value:3,offset:5},log=[];
        \\log.push(batch(node,0,1),batch(node,4,400),node.visits);
        \\Object.defineProperty(node,"value",{get(){log.push(node.visits);return 9}});
        \\log.push(batch(node,0,1),batch(node,2,1),node.visits);
        \\log.join()
    , "complete-nested-calls.js");
    try std.testing.expectEqualStrings("5,17,1600,1601,1602,5,23,1602", result.bytes());
    try std.testing.expect(vm.stats.ssa.depth >= 2);
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.loads_removed > 0);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA outer strict tail transfer returns a second transfer to the original trampoline" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function done(x){return x+4}
        \\function act(s,o,x){"use strict";s.calls=Math.max(0,s.calls+1);return o.f(x+2)}
        \\function transit(s,o,x){"use strict";return act(s,o,x)}
        \\function test(s,o,x){return Reflect.apply(transit,null,[s,o,x])}
        \\const o={f:done},s={calls:0},log=[];
        \\let v;
        \\for(let i=0;i<400;i++)v=test(s,o,i);
        \\log.push(s.calls,v);
        \\o.f=function late(x){log.push(s.calls,x);return x*3};
        \\log.push(test(s,o,8),s.calls);
        \\log.join()
    , "outer-strict-tail.js");
    try std.testing.expectEqualStrings("400,405,401,10,30,401", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
    try std.testing.expect(vm.call_depth == 0);
    try std.testing.expect(vm.tail_roots == null);
}

test "SSA outer tail recovery hides the strict caller during reflection and collection" {
    if (!bc.supported) return error.SkipZigTest;
    const Shell = @import("shell.zig").Shell;
    const io = std.testing.io;
    var vm = try rt.Engine.init(std.testing.allocator, .{ .io = io });
    defer vm.deinit();
    var shell = Shell{ .started = std.Io.Clock.awake.now(io), .expose_gc = true };
    defer shell.deinit(&vm);
    try shell.install(&vm);
    const result = try vm.eval(
        \\function get(o,s,i){s.calls=Math.max(0,s.calls+1);return o.value+i}
        \\function forward(o,s,i){"use strict";return get(o,s,i)}
        \\function drive(o,s,i){return Reflect.apply(forward,null,[o,s,i])}
        \\const o={value:3},s={calls:0},log=[];
        \\let v;
        \\for(let i=0;i<400;i++)v=drive(o,s,i);
        \\log.push(s.calls,v);
        \\const second={value:9};
        \\Object.defineProperty(second,"value",{get(){
        \\  gc();log.push(get.caller===drive,get.arguments[2],s.calls);throw "stop";
        \\}});
        \\Object.defineProperty(o,"value",{get(){
        \\  log.push(get.caller===drive,get.arguments[2],s.calls);
        \\  try{drive(second,s,23)}catch(e){log.push(e,get.arguments[2])}
        \\  return 17;
        \\}});
        \\log.push(drive(o,s,5),s.calls);
        \\log.join()
    , "tail-root.js");
    try std.testing.expectEqualStrings("400,402,true,5,401,true,23,402,stop,5,22,402", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expectEqual(2, vm.stats.inline_bailouts);
    try std.testing.expectEqual(2, vm.stats.reconstructed_frames);
    try std.testing.expectEqual(402, vm.stats.tail_calls);
    try std.testing.expect(vm.tail_roots == null);
    try std.testing.expectEqual(0, vm.call_depth);
    try vm.collect();
}

test "SSA captured writes invalidate sibling closure loads at joins and on the next iteration" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function cell(v) {
        \\  function add(n) {v=v+n;return v}
        \\  function work(other,flag,o) {
        \\    const start=v;
        \\    if(flag)other.add(2);
        \\    const mark=v;
        \\    v=v+1;
        \\    return start+mark+v+o.end;
        \\  }
        \\  function count(n) {
        \\    let r=v;
        \\    for (let i=0;i<n;i++) {v=v+1;r=r+v}
        \\    return r+v;
        \\  }
        \\  return {add,work,count,get(){return v}}
        \\}
        \\function run(a,b,on,o,n){let r;for(let i=0;i<n;i++)r=a.work(b,on,o);return r}
        \\function sums(c,n){let r;for(let i=0;i<n;i++)r=c.count(3);return r}
        \\const a=cell(1),b=cell(10),o={end:5},log=[];
        \\log.push(run(a,a,true,o,400),run(a,b,true,o,1),run(a,b,false,o,1),a.get(),b.get());
        \\log.push(sums(b,400),b.get());
        \\Object.defineProperty(o,"end",{get(){log.push("getter",a.get(),b.get());throw b.get()}});
        \\try{run(a,a,true,o,1)}catch(e){log.push(e,a.get())}
        \\log.join()
    , "captured-writes-invalidate.js");
    try std.testing.expectEqualStrings("3604,3609,3612,1203,12,6054,1212,getter,1206,1212,1212,1206", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 650);
    try std.testing.expect(vm.stats.ssa.loads_removed > 0);
    try std.testing.expect(vm.stats.inline_bailouts == 1);
}

test "SSA captured stores stop at an uninitialized cell after earlier writes" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function factory(early){
        \\  function replace(state,next) {
        \\    state.writes=Math.max(0,state.writes+1);
        \\    cell=next;
        \\    return cell;
        \\  }
        \\  if(early)return replace;
        \\  let cell=0;
        \\  return replace;
        \\}
        \\function run(fn,o,v,n){let r;for(let i=0;i<n;i++)r=fn(o,v);return r}
        \\const good=factory(false),bad=factory(true),o={writes:0},log=[];
        \\log.push(run(good,o,37,400),o.writes);
        \\try{run(bad,o,9,1)}catch(e){log.push(e.name,o.writes)}
        \\const v={mark:3};
        \\log.push(run(good,o,v,1)===v,o.writes);
        \\log.join()
    , "captured-stores-stop.js");
    try std.testing.expectEqualStrings("37,400,ReferenceError,401,true,402", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.inline_bailouts == 1);
}

test "SSA captured writes publish a young object to a promoted cell without a live argument" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    _ = try vm.eval(
        \\function make(){
        \\    let value;
        \\    function write(x){value=x}
        \\    function read(){return value}
        \\    return {write,read};
        \\}
        \\function run(c,x,n){for(let i=0;i<n;i++)c.write(x)}
        \\const c=make();
        \\run(c,1,400);
    , "capture-prelude.js");
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try vm.collect();
    const hits = vm.stats.ssa_hits;
    _ = try vm.eval("run(c,{child:{x:42}},1)", "publish.js");
    try std.testing.expect(vm.stats.ssa_hits > hits);
    try vm.requestCollection(true);
    try vm.requestCollection(true);
    const result = try vm.eval("c.read().child.x", "retained.js");
    try std.testing.expectEqual(42, result.asNum());
}

test "SSA deep monomorphic chains recover every caller on leaf completion and throw" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function f1(s){return f2(s)+1}
        \\function f2(s){return f3(s)+2}
        \\function f3(s){return f4(s)+3}
        \\function f4(s){return f5(s)+4}
        \\function f5(s){return f6(s)+5}
        \\function f6(s){return f7(s)+6}
        \\function f7(s){return f8(s)+7}
        \\function f8(s){return f9(s)+8}
        \\function f9(s){s.count++;return s.box.x}
        \\function run(s){return f1(s)}
        \\const s={count:0,box:{x:7}},log=[];
        \\for(let i=0;i<400;i++)run(s);
        \\log.push(run(s),s.count);
        \\Object.defineProperty(s.box,"x",{configurable:true,get(){log.push("get",s.count);return 9}});
        \\log.push(run(s),s.count);
        \\Object.defineProperty(s.box,"x",{get(){log.push("throw",s.count);throw 5}});
        \\try{run(s)}catch(e){log.push(e,s.count)}
        \\log.join()
    , "deep-monomorphic-chains.js");
    try std.testing.expectEqualStrings("43,401,get,402,45,402,throw,403,5,403", result.bytes());
    try std.testing.expect(vm.stats.ssa.depth == recovery.max_depth);
    try std.testing.expect(vm.stats.reconstructed_frames == 2 * recovery.max_depth);
    try std.testing.expect(vm.stats.ssa_hits > 300);

    // A changed stack limit must take effect before any inlined write.
    vm.options.max_call_depth = 6;
    const limited = try vm.eval(
        \\let failure;
        \\try{run(s)}catch(e){failure=e.name}
        \\[failure,s.count].join()
    , "deep-chain-limited.js");
    try std.testing.expectEqualStrings("RangeError,403", limited.bytes());
}

test "SSA cold call exits preserve evaluated arguments and retire a repeatedly taken split" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function rare(o,n){return arguments[0].box.value+n}
        \\function inner(o,flag){
        \\  o.n++;
        \\  if(flag)return rare(o,o.n);
        \\  return Math.max(o.n,10);
        \\}
        \\function outer(o,flag){return inner(o,flag)+1}
        \\const o={n:0,box:{value:7}},log=[];
        \\log.push(outer(o,true));
        \\for(let i=0;i<400;i++)outer(o,false);
        \\log.push(outer(o,false),o.n);
        \\Object.defineProperty(o.box,"value",{get(){log.push("getter",o.n);return 5},configurable:true});
        \\log.push(outer(o,true),o.n);
        \\Object.defineProperty(o.box,"value",{get(){log.push("throw",o.n);throw 19}});
        \\try{outer(o,true)}catch(e){log.push(e,o.n)}
        \\for(let i=0;i<16;i++)try{outer(o,true)}catch(e){if(e!==19)throw e}
        \\log.push(o.n,outer(o,false));
        \\log.slice(0,10).concat(log.slice(-3)).join()
    , "cold-call-exits.js");
    try std.testing.expectEqualStrings("9,403,402,getter,403,409,403,throw,404,19,420,420,422", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.inline_bailouts == 4);
    try std.testing.expect(vm.stats.ssa_retrains > 0);
}

test "SSA recursive base cases leave side effects and recursive arguments on their original path" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[], x={v:2}, s={steps:0};
        \\function tree(n,o){
        \\    if(n===0)return {value:o.v+1};
        \\    return {l:tree(n-1,o),r:tree(n-1,o)};
        \\}
        \\function grow(n,o){return tree(n,o)}
        \\function effect(n,o,t){
        \\    if(t)o.steps++;
        \\    if(n===0)return 1;
        \\    return effect(n-1,o,t)+1;
        \\}
        \\function count(n,o,t){return effect(n,o,t)}
        \\let sum=0;
        \\for(let i=0;i<420;i++){
        \\    let z=grow(2,x);
        \\    sum+=z.l.r.value+z.r.l.value+count(2,s,i%2===0);
        \\}
        \\log.push(sum,s.steps);
        \\let h=0;
        \\Object.defineProperty(x,"v",{get(){h++;if(h===3)throw 19;return 4}});
        \\try{grow(2,x)}catch(e){log.push(e,h)}
        \\let d={valueOf(){log.push("depth");return 1}};
        \\let z=grow(d,x);
        \\log.push(h,z.l.value,z.r.value,z.l===z.r);
        \\log.join()
    , "recursive-base-cases.js");
    try std.testing.expectEqualStrings("3780,630,19,3,depth,depth,5,5,5,false", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 1000);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA persistent spill slots retain original operands and published objects across helper calls" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[],s={left:null,right:null,calls:0},obj={seed:5,tail:2};
        \\function allocate(o,s){
        \\    let seed=o.seed;
        \\    s.calls++;
        \\    let a={x:seed},b={x:seed+2};
        \\    s.left=a;s.right=b;
        \\    return o.tail+seed+a.x+b.x;
        \\}
        \\function run(o,s){return allocate(o,s)}
        \\for(let i=0;i<450;i++)run(obj,s);
        \\Object.defineProperty(obj,"tail",{get(){
        \\    log.push(s.calls,s.left.x,s.right.x,s.left!==s.right);
        \\    obj.seed=90;s.left.x=11;return 7;
        \\}});
        \\log.push(run(obj,s),obj.seed,s.calls);
        \\log.join()
    , "persistent-spill-slots.js");
    try std.testing.expectEqualStrings("451,5,7,true,30,90,451", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 350);
    try std.testing.expect(vm.stats.ssa_literals > 700);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA inlined global assignments forward into the caller and precede a getter exit" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\globalThis.inlineValue=1;
        \\function advance(s,x){s.n=Math.max(0,s.n+1);inlineValue+=x;return inlineValue}
        \\function outer(s,x){let a=advance(s,x);return a+s.tail+inlineValue}
        \\function run(s,n){let t=0;for(let i=0;i<n;i++)t+=outer(s,1);return t}
        \\let s={n:0,tail:2},log=[run(s,400),s.n,inlineValue];
        \\Object.defineProperty(s,"tail",{get(){log.push(inlineValue,s.n);return 10}});
        \\log.push(run(s,2),s.n,inlineValue);
        \\Object.defineProperty(globalThis,"inlineValue",{get(){return 9},set(v){log.push("set",s.n,v)}});
        \\log.push(run(s,1),s.n,inlineValue);
        \\delete globalThis.inlineValue;
        \\log.join()
    , "inlined-global-assignments.js");
    try std.testing.expectEqualStrings("162000,400,401,402,401,403,402,1630,402,403,set,403,10,9,403,28,403,9", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 320);
    try std.testing.expect(vm.stats.ssa.loads_removed >= 2);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
    try std.testing.expect(vm.stats.global_invalidations >= 1);
}

test "SSA global writer invalidation retires the owning caller and respects a read only descriptor" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\globalThis.inlineDelta=0;
        \\function put(s,v){s.n=Math.max(0,s.n+1);inlineDelta+=v;return inlineDelta}
        \\function top(s,n){let t=0;for(let i=0;i<n;i++){let a=put(s,1);t+=a+inlineDelta}return t}
        \\function invoke(s,n){return top(s,n)}
        \\let s={n:0},events=[invoke(s,500),s.n,inlineDelta];
        \\Object.defineProperty(globalThis,"inlineDelta",{writable:false});
        \\events.push(invoke(s,4),s.n,inlineDelta);
        \\delete globalThis.inlineDelta;
        \\events.join()
    , "global-writer-invalidation.js");
    try std.testing.expectEqualStrings("250500,500,500,4000,504,500", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 440);
    try std.testing.expect(vm.stats.ssa.loads_removed >= 1);
    try std.testing.expect(vm.stats.global_invalidations >= 1);
}

test "SSA conditional global writes invalidate loop and join values across nested calls" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\globalThis.inlineSum=2;
        \\function step(s){s.n=Math.max(0,s.n+1);inlineSum+=2;return inlineSum}
        \\function sum(s,n){let t=0;for(let i=0;i<n;i++){
        \\  let old=inlineSum;if(i&1)step(s);
        \\  t+=old+inlineSum
        \\}return t}
        \\function run(s,n){return sum(s,n)}
        \\let s={n:0},log=[];
        \\for(let i=0;i<370;i++)run(s,8);
        \\log.push(run(s,5),s.n,inlineSum);
        \\Object.defineProperty(globalThis,"inlineSum",{get(){log.push("r",s.n);return 5},set(x){log.push("w",x);throw "stop"}});
        \\try{run(s,3)}catch(e){log.push(e,s.n)}
        \\delete globalThis.inlineSum;
        \\log.join()
    , "conditional-global-writes.js");
    try std.testing.expectEqualStrings("29640,1482,2966,r,1482,r,1482,r,1482,r,1483,w,7,stop,1483", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.depth >= 3);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA partial inlining covers a trained helper while a cold root branch can still exit" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function measure(s){s.count=Math.max(0,s.count+1);return s.value}
        \\function choose(s,n){if(s.active)return s.hook(n);if(n===1)return measure(s);return 7}
        \\function batch(s,n){let sum=0;for(let i=0;i<n;i++)sum+=choose(s,i&3);return sum}
        \\let events=[],s={active:false,count:0,value:4,hook(n){events.push(n,this.count);return n}};
        \\events.push(batch(s,600),s.count);
        \\s.active=true;events.push(batch(s,3),s.count);
        \\s.active=false;Object.defineProperty(s,"value",{get(){events.push(s.count);return 10}});
        \\events.push(batch(s,4),s.count);
        \\events.join()
    , "partial-inlining-covers.js");
    try std.testing.expectEqualStrings("3750,150,0,150,1,150,2,150,3,150,151,31,151", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 500);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA disjoint receiver feedback exits at a reassigned method after its prior store" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[];
        \\function Left(){this.x=5}
        \\function Right(){this.y=9}
        \\Left.prototype.read=function(s){s.hits++;return this.x};
        \\Right.prototype.read=function(s){s.hits+=2;return this.y};
        \\Object.defineProperty(Left.prototype,"y",{get(){log.push(this.x,stats.hits);return 30}});
        \\function read(obj,s){return obj.read(s)}
        \\function narrow(obj,s){return obj.x+read(obj,s)}
        \\function run(obj,s){return narrow(obj,s)}
        \\let a=new Left(),b=new Right(),stats={hits:0},total=0;
        \\for(let i=0;i<16;i++){read(a,stats);read(b,stats)}
        \\for(let i=0;i<641;i++){
        \\    if(i===640){log.push(total,stats.hits);Left.prototype.read=Right.prototype.read}
        \\    total+=run(a,stats);
        \\}
        \\log.push(total,stats.hits);
        \\log.join()
    , "disjoint-receiver-feedback.js");
    try std.testing.expectEqualStrings("6400,688,5,690,6435,690", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 550);
    try std.testing.expect(vm.stats.known_calls < 50);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
    try std.testing.expect(vm.stats.reconstructed_frames >= 4);
}

test "SSA monomorphic tail entry preserves each arrow receiver and removes its frame before transfer" {
    if (!bc.supported) return error.SkipZigTest;
    // The two-loop body fits one SSA region. A third loop forces
    // the monomorphic call path with the same receiver and results.
    inline for (.{ false, true }) |extra_loop| {
        const transfer = if (extra_loop)
            \\        for(let j=0;j<3;j++) n+=j;
            \\        return o.call(x+n-4);
        else
            \\        return o.call(x+n-1);
        ;
        var vm = try rt.Engine.init(std.testing.allocator, .{});
        defer vm.deinit();
        const result = try vm.eval(
            \\function f(x) {
            \\    "use strict";
            \\    if (x<0) throw this.n;
            \\    return this.n+x;
            \\}
            \\function make() {
            \\    "use strict";
            \\    return (o,x) => {
            \\        if (x===0) return this.n+1;
            \\        let n=0;
            \\        for(let j=0;j<x;j++) n++;
            \\        for(let j=0;j<2;j++) n+=j;
        ++ transfer ++
            \\    }
            \\}
            \\const a=make.call({n:76}),b=make.call({n:99});
            \\const obj={n:44,call:f},log=[];
            \\function run(fn,o,x){return fn(o,x)}
            \\for(let k=0;k<600;k++)run(k%2?a:b,obj,k%11);
            \\log.push(run(b,obj,0),run(a,obj,3));
            \\try{run(a,obj,-5)}catch(e){log.push(e)}
            \\log.push(run((o,x)=>o.n*x,obj,2));
            \\log.join()
        , "monomorphic-tail-entry.js");
        try std.testing.expectEqualStrings("100,50,44,88", result.bytes());
        if (extra_loop) {
            try std.testing.expect(vm.stats.known_calls > 900);
        } else {
            try std.testing.expect(vm.stats.ssa_hits > 500);
            try std.testing.expect(vm.stats.known_calls < 40);
            try std.testing.expect(vm.stats.inline_bailouts > 0);
        }
        try std.testing.expect(vm.stats.tail_calls > 450);
        try std.testing.expect(vm.register_top == 0);
        try std.testing.expect(vm.call_depth == 0);
    }
}

test "SSA tail argument storage survives mixed arity chains and managed frame removal" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function tally(a,b,c,d,e,f,g) {
        \\    "use strict";
        \\    return arguments.length+":"+(a|0)+":"+(g|0);
        \\}
        \\function chain(n,x) {
        \\    "use strict";
        \\    if (n===0) return tally(x,1,2,3,4,5,6);
        \\    if(n%5===0) return chain(n-1,x+1,2,3,4,5,6,7,8);
        \\    if(n%5===1) return chain(n-1,x+2,2,3);
        \\    if(n%5===2) return chain(n-1,x+3);
        \\    if(n%5===3) return chain(n-1,x+4,1);
        \\    return chain(n-1,x+5,1,2,3,4);
        \\}
        \\function top(n) {return chain(n,7)}
        \\const log=[];
        \\for(let i=0;i<144;i++)top(i%7);
        \\log.push(top(0),top(49),top(150));
        \\function step(obj, other) {
        \\    "use strict";
        \\    return end(...[other,obj]);
        \\}
        \\function end(left, right) { return left.n*10+right.n; }
        \\function dive(n) {
        \\    if (n===0) return step({n:7},{n:9});
        \\    return 1+dive(n-1);
        \\}
        \\log.push(dive(201));
        \\log.join()
    , "tail-argument-storage.js");
    try std.testing.expectEqualStrings("7:7:6,7:156:6,7:457:6,298", result.bytes());
    try std.testing.expect(vm.stats.known_calls > 210);
    try std.testing.expect(vm.stats.tail_calls > 750);
    try std.testing.expect(vm.register_top == 0);
    try std.testing.expect(vm.call_depth == 0);
    try std.testing.expect(vm.managed_depth == 0);
}

test "SSA terminal transfer consumes each evaluated argument once and resumes before a proxy" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function final(x,s) {
        \\    "use strict";
        \\    if(x<0)throw s.n;
        \\    return [x,s.n,arguments.length,this===undefined,
        \\            arguments[2]===undefined,arguments[3],arguments[4]].join(":");
        \\}
        \\function relay(fn,x,s) {
        \\    "use strict";
        \\    s.n=Math.max(0,s.n+1);
        \\    return fn(x+2,s,undefined,17,x);
        \\}
        \\function top(fn,x,s){return relay(fn,x,s)}
        \\const s={n:0},log=[];
        \\for(let j=0;j<550;j++)top(final,j,s);
        \\log.push(top(final,6,s));
        \\const proxy=new Proxy(final,{apply(t,r,x){log.push(r===undefined,x[0],s.n);return 100}});
        \\log.push(top(proxy,9,s),s.n);
        \\try{top(final,-7,s)}catch(e){log.push("caught",e)}
        \\try{top(null,4,s)}catch(e){log.push(e.name)}
        \\log.push(top((a,o)=>o.n+a,8,s),s.n);
        \\log.join()
    , "terminal-transfer-consumes.js");
    try std.testing.expectEqualStrings("8:551:5:true:true:17:6,true,11,552,100,552,caught,553,TypeError,565,555", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 470);
    try std.testing.expect(vm.stats.tail_calls > 510);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
    try std.testing.expect(vm.register_top == 0);
    try std.testing.expect(vm.call_depth == 0);
}

test "SSA terminal call failure reaches a handler in the physical caller" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function stop(n,state){if(n<0)throw state.k;return arguments.length+n}
        \\function route(n,state){"use strict";state.k=Math.max(state.k+1,1);return stop(n,state)}
        \\function guarded(n,state){try{return route(n,state)+1}catch(e){return "caught"+e}}
        \\const state={k:0},log=[];
        \\for(let i=0;i<361;i++)guarded(i,state);
        \\log.push(guarded(-1,state),guarded(17,state),state.k);
        \\log.join()
    , "terminal-call-failure.js");
    try std.testing.expectEqualStrings("caught362,20,363", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.tail_calls > 340);
    try std.testing.expect(vm.call_depth == 0);
}

test "SSA retraining leaves a failing tail callee outside the surviving wrapper" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function leaf(x,obj,s){ s.m=Math.max(0,s.m+1); return obj.k+x; }
        \\function wrap(slot,x,obj,s) { "use strict"; s.n=Math.max(0,s.n+1); return slot.call(x+1,obj,s); }
        \\function run(slot,x,obj,s){return wrap(slot,x,obj,s)+1}
        \\const slot={call:leaf},good={k:4},s={n:0,m:0},log=[];
        \\function batch(n,target){let v;for(let i=0;i<n;i++)v=run(slot,i,target,s);return v}
        \\log.push(batch(520,good),s.n,s.m);
        \\let seen=0;
        \\const bad={get k(){seen++;return s.n}};
        \\log.push(batch(250,bad),seen,s.n,s.m);
        \\log.push(batch(100,good),seen,s.n,s.m);
        \\log.join()
    , "retraining-leaves-a.js");
    try std.testing.expectEqualStrings("525,520,520,1021,250,770,770,105,250,870,870", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 730);
    try std.testing.expect(vm.stats.ssa_retrains > 0);
    try std.testing.expect(vm.stats.inline_bailouts > 0 and vm.stats.inline_bailouts <= 18);
    try std.testing.expect(vm.stats.tail_calls == 870);
    try std.testing.expect(vm.register_top == 0);
    try std.testing.expect(vm.call_depth == 0);
}

test "SSA wide literal operands survive a nested getter and throw after a committed increment" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function step(s, o, x) {
        \\    let sum = x;
        \\    for (let i = 0; i < 3; i++) sum += x + i;
        \\    s.n += 1;
        \\    const a = {
        \\        v0: sum+0, v1: x, v2: x, v3: x, v4: x, v5: x, v6: x, v7: x,
        \\        v8: x, v9: x, v10: x, v11: x, v12: x, v13: x, v14: x, v15: x,
        \\        v16: x, v17: x, v18: x, v19: x, v20: x, v21: x, v22: x, v23: x,
        \\        v24: x, v25: x, v26: x, v27: x, v28: x, v29: x, v30: x, v31: x,
        \\        v32: x, v33: x, v34: x, v35: x, v36: x, v37: x, v38: x, v39: sum+39,
        \\        v40: x, v41: x, v42: x, v43: x, v44: x, v45: x, v46: x, v47: x,
        \\        v48: x, v49: x, v50: x, v51: x, v52: x, v53: x, v54: x, v55: x,
        \\        v56: x, v57: x, v58: x, v59: x, v60: x, v61: x, v62: x, v63: sum+63,
        \\        v64: sum+64, v65: x, v66: x, v67: x, v68: x, v69: x, v70: x, v71: x,
        \\        v72: x, v73: x, v74: x, v75: x, v76: x, v77: x, v78: x, v79: x,
        \\        v80: x, v81: x, v82: x, v83: x, v84: x, v85: x, v86: x, v87: x,
        \\        v88: x, v89: x, v90: x, v91: x, v92: x, v93: x, v94: x, v95: x,
        \\        v96: x, v97: x, v98: x, v99: x, v100: x, v101: x, v102: x, v103: x,
        \\        v104: x, v105: x, v106: x, v107: x, v108: x, v109: x, v110: x, v111: x,
        \\        v112: x, v113: x, v114: x, v115: x, v116: x, v117: x, v118: x, v119: x,
        \\        v120: x, v121: x, v122: x, v123: x, v124: x, v125: sum+125, v126: sum+126, v127: o.y,
        \\    };
        \\    return a.v0 + a.v63 + a.v64 + a.v125 + a.v126 + a.v127;
        \\}
        \\function wrap(s, o, x) { return 10 + step(s, o, x); }
        \\function top(s, o, x) { return 1 + wrap(s, o, x); }
        \\const s = {n:0}, o = {y:4}, log = [];
        \\for (let i = 0; i < 401; i++) top(s, o, i % 10);
        \\log.push(top(s, o, 7), s.n);
        \\Object.defineProperty(o, "y", { get() {
        \\    log.push(s.n);
        \\    if (s.n === 404) throw s.n;
        \\    return 9;
        \\} });
        \\log.push(top(s, o, 8), s.n);
        \\try { top(s, o, 9); } catch(e) { log.push("throw", e); }
        \\log.push(s.n);
        \\log.join()
    , "wide-literal-operands.js");
    try std.testing.expectEqualStrings("548,402,403,573,403,404,throw,404,404", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa_literals > 300);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
    try std.testing.expect(vm.stats.reconstructed_frames >= 4);
}

test "SSA disjoint inherited paths resume a borrowed method at the read after its write" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\const log=[];
        \\function Local(){this.base=11}
        \\function Remote(){this.code=4}
        \\Object.setPrototypeOf(Remote.prototype,{limit:31});
        \\Object.defineProperty(Local.prototype,"limit",{get(){log.push("get",this.base,s.hits);return 7}});
        \\Local.prototype.read=function(s){s.hits++;return this.base};
        \\Remote.prototype.read=function(s){s.hits+=5;return this.limit};
        \\function read(o,s){return o.read(s)}
        \\function narrow(o,s){return o.base+read(o,s)}
        \\function run(o,s){return narrow(o,s)}
        \\const a=new Local(),b=new Remote(),s={hits:0};
        \\for(let i=0;i<16;i++){read(a,s);read(b,s)}
        \\let total=0;
        \\for(let j=0;j<=650;j++){
        \\    if(j===650){log.push(total,s.hits);Local.prototype.read=Remote.prototype.read}
        \\    total+=run(a,s);
        \\}
        \\log.push(total,s.hits);
        \\log.join()
    , "disjoint-inherited-paths.js");
    try std.testing.expectEqualStrings("14300,746,get,11,751,14318,751", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 550);
    try std.testing.expect(vm.stats.known_calls < 50);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
    try std.testing.expect(vm.stats.reconstructed_frames >= 4);
}

test "conditional constructors keep the receiver across a cold branch and a late setter" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function Row(options, x) {
        \\  this.id = x;
        \\  this.done = false;
        \\  if (options.extra) this.more = [x, this];
        \\}
        \\function create(options, x) {return new Row(options, x)}
        \\const flags = {extra: false};
        \\let sum = 0;
        \\for (let i = 0; i < 400; ++i) sum += create(flags, i).id;
        \\sum
    , "conditional-new.js");
    try std.testing.expectEqual(79800, warm.asNum());
    try std.testing.expect(vm.stats.ssa_constructors > 300);
    try vm.collect();
    const misses = vm.stats.reconstructed_frames;
    const late = try vm.eval(
        \\flags.extra = true;
        \\const first = create(flags, 7);
        \\let seen, sets = 0;
        \\Object.defineProperty(Row.prototype, "done", { set(value) {
        \\  ++sets;
        \\  seen = this;
        \\  flags.extra = value;
        \\}});
        \\const last = create(flags, 13);
        \\[first.id, first.more[0], first.more[1] === first, first instanceof Row,
        \\ last.id, last === seen, sets, Object.hasOwn(last, "more")].join()
    , "conditional-setter.js");
    try std.testing.expectEqualStrings("7,7,true,true,13,true,1,false", late.bytes());
    try std.testing.expect(vm.stats.reconstructed_frames > misses);
}

test "SSA constructor forwarding charges native depth while reconstructing only JavaScript frames" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function fifth(s,input){s.leaf++;this.x=input.x}
        \\function fourth(s,input){fifth.call(this,s,input);this.after=1}
        \\function third(s,input){fourth.call(this,s,input)}
        \\function second(s,input){third.call(this,s,input)}
        \\function first(s,input){second.call(this,s,input)}
        \\function Box(s,input){s.entries++;s.seen=this;first.call(this,s,input);this.type=new.target}
        \\function make(s,input){return new Box(s,input)}
        \\const log=[],s={entries:0,leaf:0,seen:null},v={x:7};
        \\let old;
        \\for(let i=0;i<400;i++)old=make(s,v);
        \\log.push(s.entries,s.leaf,old.x,old.after,old.type===Box);
        \\Object.defineProperty(v,"x",{get(){
        \\    log.push("read",s.entries,s.leaf,s.seen!==old,s.seen instanceof Box);
        \\    return 25;
        \\}});
        \\let x=make(s,v);
        \\log.push(x===s.seen,x.x,x.after,x.type===Box,s.entries,s.leaf);
        \\log.join()
    , "constructor-forwarding-charges.js");
    try std.testing.expectEqualStrings("400,400,7,1,true,read,401,401,true,true,true,25,1,true,401,401", result.bytes());
    try std.testing.expect(vm.stats.ssa_constructors > 300);
    try std.testing.expect(vm.stats.ssa.depth >= 11);
    try std.testing.expectEqual(6, vm.stats.reconstructed_frames);
    try std.testing.expectEqual(1, vm.stats.inline_bailouts);
    const limit = vm.options.max_call_depth;
    vm.options.max_call_depth = 8;
    defer vm.options.max_call_depth = limit;
    const overflow = try vm.eval(
        \\let errorName;
        \\try{make(s,v)}catch(e){errorName=e.name}
        \\[errorName,s.entries,s.leaf].join()
    , "constructor-forwarding-limit.js");
    try std.testing.expectEqualStrings("RangeError,402,401", overflow.bytes());
}

test "SSA native return restores the wrapper for conversion, reentry and a throwing callback" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let out=[];
        \\const test=/z/;
        \\function show(text,fn) {
        \\    "use strict";
        \\    if(text==null)return "";
        \\    if(!test.test(text))return text;
        \\    return text.replace("z",fn);
        \\}
        \\function fmt(text,fn){try{return show(text,fn)}catch(e){return e.name||e}}
        \\let n=0;
        \\for(let i=0;i<650;i++)n+=fmt(i%3?"one":"zz","ok").length;
        \\out.push(n,fmt(null,"never"),fmt("zzz",function(x,i,v){out.push(x,i,v,new Error("frame").stack.includes("show"));return "!";}));
        \\out.push(fmt("z",function(){throw "stop"}));
        \\const old=String.prototype.replace;
        \\String.prototype.replace=function(p,x){"use strict";out.push(this,p,x);return "@"};
        \\out.push(fmt("z","?"));
        \\String.prototype.replace=old;
        \\test.exec=function(t){out.push("exec",t);throw 42};
        \\out.push(fmt("z","x"));
        \\out.join("|")
    , "native-return-restores.js");
    try std.testing.expectEqualStrings("z|0|zzz|true|1950||!zz|stop|z|z|?|@|exec|z|42", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 500);
    try std.testing.expect(vm.stats.reconstructed_frames > 140);
    try std.testing.expect(vm.stats.inline_bailouts < 12);
    try std.testing.expect(vm.call_depth == 0);
    try std.testing.expect(vm.register_top == 0);
}

test "SSA strict tail chains reenter optimized targets and preserve a getter bailout inside the final frame" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{ .max_call_depth = 12 });
    defer vm.deinit();
    const result = try vm.eval(
        \\"use strict";
        \\function load(s,x){
        \\  s.reads++;
        \\  return s.value.n+x
        \\}
        \\function odd(m,s,ref,value,t){
        \\  if(arguments.length!==5||ref!==s.value||value!==s.reads||t!==m+1)throw "args";
        \\  return even(m-1,s)
        \\}
        \\function even(n,s){
        \\  const x=load(s,n);
        \\  if(!n)return x;
        \\  return odd(n-1,s,s.value,s.reads,n)
        \\}
        \\function call(n,s){
        \\  try{return even(n,s)+1}catch(e){return String(e)}
        \\}
        \\let s={value:{n:8},reads:0},log=[];
        \\for(let i=0;i<50;i++)call(4,s);
        \\log.push(s.reads,call(12,s),s.reads);
        \\let accesses=0;
        \\Object.defineProperty(s.value,"n",{get(){
        \\  if(++accesses===3)throw "stop";
        \\  return 7
        \\}});
        \\log.push(call(12,s),accesses,s.reads,call(2,s),accesses,s.reads);
        \\log.join()
    , "strict-tail-chains.js");
    try std.testing.expectEqualStrings("150,9,157,stop,3,160,8,5,162", result.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > 0);
    try std.testing.expect(vm.stats.reconstructed_frames > 1);
    try std.testing.expect(vm.stats.direct_calls > 70);
    try std.testing.expect(vm.stats.tail_calls == 218);
    try std.testing.expect(vm.register_top == 0 and vm.call_depth == 0);
}

test "SSA strict tail transfers recycle mixed argument buffers and keep the final receiver" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{ .max_call_depth = 10 });
    defer vm.deinit();
    const result = try vm.eval(
        \\"use strict";
        \\function left(n,s){
        \\  s.n++;
        \\  if(n===0)return s.finish(s.n,s);
        \\  return right(n-1,s,n,s.key,s.n,n+3,s.key,arguments.length)
        \\}
        \\function right(n,s,p,key,k,w,obj,count){
        \\  if(key!==s.key||obj!==key||p!==n+1||k!==s.n||w!==p+3||count!==2||arguments.length!==8)throw "bad args";
        \\  return left(n-1,s)
        \\}
        \\function wrap(n,s){
        \\  try{return left(n,s)+1}catch(e){return "caught "+e}
        \\}
        \\const s={n:0,key:{},finish(n,self){return this===self?n:-n}},log=[];
        \\for(let i=0;i<40;i++)wrap(6,s);
        \\log.push(wrap(60,s),s.n);
        \\s.finish=function(n){throw n};
        \\log.push(wrap(60,s),s.n);
        \\s.finish=((n,t)=>n+t.n).bind(null);
        \\log.push(wrap(2,s),s.n);
        \\log.join()
    , "strict-tail-transfers.js");
    try std.testing.expectEqualStrings("192,191,caught 222,222,449,224", result.bytes());
    try std.testing.expect(vm.stats.direct_calls > 160);
    try std.testing.expect(vm.stats.tail_calls == 404);
    try std.testing.expect(vm.register_top == 0 and vm.call_depth == 0);
}

test "SSA selects a bounded arguments index without losing tagged values" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\"use strict";
        \\function read(k) { return arguments[k]; }
        \\function at(i, x) { return read((i & 3) + 1, x, 4, 7, i); }
        \\let n = 0;
        \\for (let i = 0; i < 500; ++i) n += at(i, 2);
        \\const o = {};
        \\[n, at(4, o) === o, Object.is(at(4, -0), -0)].join()
    , "arguments-index.js");
    try std.testing.expectEqualStrings("33000,true,true", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.depth >= 2);
}

test "SSA arguments reduction retries a late conversion after a committed store" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\"use strict";
        \\function sum() {
        \\    let n = 0;
        \\    for (let i = 0; i < arguments.length; i++) n += arguments[i];
        \\    return n;
        \\}
        \\function invoke(s, x) { s.count++; return sum(1,2,3,4,5,6,7,x); }
        \\let s = { count: 0 }, effects = 0, n = 0;
        \\const box = { valueOf() { effects++; return 2; } };
        \\for (let i = 0; i < 500; i++) n += invoke(s, i === 499 ? box : i);
        \\[n, s.count, effects].join()
    , "arguments-recovery.js");
    try std.testing.expectEqualStrings("138253,500,1", result.bytes());
    try std.testing.expect(vm.stats.register_loops > 0);
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.loads_removed >= 8);
    try std.testing.expect(vm.stats.reconstructed_frames > 0);
}

test "strict numeric tail cycles use constant depth and preserve metering" {
    if (!bc.supported) return error.SkipZigTest;
    for ([_]u64{ 0, 300000 }) |fuel| {
        var vm = try rt.Engine.init(std.testing.allocator, .{
            .threshold = 3,
            .max_call_depth = 8,
            .fuel = fuel,
        });
        defer vm.deinit();
        const result = try vm.eval(
            \\"use strict";
            \\function up(n,a,b){return n<=0?a+b:down(n-1,b,a+1)}
            \\function down(n,a,b){if(n<=0)return a-b;return up(n-1,b,a-1)}
            \\function self(n,x){return n<=0?x:self(n-1,x+n)}
            \\let r;
            \\for(let i=0;i<40;i++) r = up(41,4,2) + self(17,0);
            \\[r,up(1024,4,2)].join()
        , "tail-cycle.js");
        try std.testing.expectEqualStrings("110,6", result.bytes());
        if (fuel == 0) {
            try std.testing.expect(vm.stats.recursive_hits > 2000);
        } else {
            try std.testing.expectEqual(0, vm.stats.recursive_hits);
            try std.testing.expectError(error.ExecutionLimit, vm.eval("self(-1,2);up(1e9,1,2)", "tail-limit.js"));
        }
    }
}

test "SSA entry handles a first realm switch inside a getter and subsequent calls" {
    if (!bc.supported) return error.SkipZigTest;
    const io = std.testing.io;
    var vm = try rt.Engine.init(std.testing.allocator, .{ .io = io, .dialect = .{ .d8 = true } });
    defer vm.deinit();
    var shell = @import("shell.zig").Shell{ .started = std.Io.Clock.awake.now(io) };
    defer shell.deinit(&vm);
    try shell.install(&vm);
    const warm = try vm.eval(
        \\function inc(x){return x + 1}
        \\function add(t, x){return t.fn(x) + t.fn(x+1)}
        \\function use(t, x){return add(t, x) + add(t, x+2)}
        \\function run(t, n){let s=0; for(let i=0;i<n;i++)s+=use(t,i); return s}
        \\const local={fn:inc}, holder={fn:inc};
        \\String(run(holder,400))
    , "realm-entry.js");
    try std.testing.expectEqualStrings("323200", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 100);
    try std.testing.expect(!vm.switched_realm);
    const late = try vm.eval(
        \\let reads=0, nested, other;
        \\Object.defineProperty(holder,"fn",{get(){
        \\    if(++reads===1){
        \\        const id=Realm.createAllowCrossRealmAccess();
        \\        other=Realm.eval(id,"({fn(x){return x+10}})");
        \\        nested=use(other,3)+use(local,3);
        \\    }
        \\    return reads%2 ? inc : other.fn;
        \\}});
        \\[use(holder,1),reads,nested,run(local,400),run(other,400)].join()
    , "realm-change.js");
    try std.testing.expect(vm.switched_realm);
    try std.testing.expectEqualStrings("32,4,80,323200,337600", late.bytes());
}

test "SSA sort wrappers stop reusing captures on an inline exit" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const wrapper = try vm.eval(
        \\const rows=Array.from({length:79},(_,id)=>({keys:[id*31%13,id],id}));
        \\function byKey(a,b,signs){
        \\  const x=a.keys,y=b.keys;
        \\  for(let i=0;i<x.length;++i){
        \\    if(x[i]<y[i])return -signs[i];
        \\    if(x[i]>y[i])return signs[i];
        \\  }
        \\  return 0;
        \\}
        \\const compare=(function(){
        \\  let current=byKey, direction=[1,1], calls=0;
        \\  function wrapper(a,b){return current(a,b,direction)}
        \\  for(let i=0;i<40;++i)rows.slice().sort(wrapper);
        \\  wrapper.test=function(){
        \\    const input=rows.slice();
        \\    input[17]={id:17,get keys(){
        \\      direction=[-1,-1];
        \\      current=function(a,b,s){++calls; return -byKey(a,b,s)};
        \\      return rows[17].keys;
        \\    }};
        \\    const out=input.sort(wrapper);
        \\    return calls>0 && out.every((x,i)=>!i||byKey(out[i-1],x,[1,1])<0);
        \\  };
        \\  return wrapper;
        \\})();
        \\compare
    , "sort-wrapper.js");
    const code = @import("heap.zig").Object.from(wrapper).functionCode().?;
    const storage = code.optimized.?.inline_data.?;
    try std.testing.expect(storage.comparator_call != bc.none);
    try vm.collect();
    const before = vm.stats.inline_bailouts;
    const result = try vm.eval("compare.test()", "sort-wrapper-exit.js");
    try std.testing.expect(result.is(bc.Value.yes));
    try std.testing.expect(vm.stats.inline_bailouts > before);
    try std.testing.expectEqual(0, vm.stats.fallbacks);
}

test "SSA reuses a private callback across calls and refreshes its captured cells" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer vm.deinit();
    const warm = try vm.eval(
        \\function dispatch(x,fn){return fn(x)}
        \\function use(k,n){return dispatch(n,function(v){return k+v})}
        \\function run(k,n){
        \\  let total=0;
        \\  for(let i=0;i<n;i++)total+=use(i+k,7);
        \\  return total;
        \\}
        \\run(3,1024)
    , "private-callback.js");
    try std.testing.expectEqual(@as(f64, 1024 * (10 + 511.5)), warm.asNum());
    const reused = vm.stats.ssa_reused_closures;
    try std.testing.expect(reused > 0);
    try vm.collect();
    const fresh = try vm.eval("run(7,1024)", "after-gc.js");
    try std.testing.expectEqual(@as(f64, 1024 * (14 + 511.5)), fresh.asNum());
    try std.testing.expect(vm.stats.ssa_reused_closures > reused);

    // The old target no longer matches. Each miss must expose a distinct
    // function and retain the binding from the invocation that created it.
    const count = try vm.eval(
        \\const saved=[];
        \\dispatch=function(x,fn){saved.push(fn);return fn(x)};
        \\run(5,100);
        \\new Set(saved).size
    , "expose-callback.js");
    try std.testing.expectEqual(100, count.asNum());
    try vm.collect();
    const ok = try vm.eval("saved.every((fn,i)=>fn(9)===14+i)", "retained-cells.js");
    try std.testing.expect(ok.is(bc.Value.yes));
    try std.testing.expectEqual(0, vm.stats.fallbacks);
}

test "SSA sort wrappers release the comparison frame on success and exception" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const wrapper = try vm.eval(
        \\const rows=Array.from({length:113},(_,i)=>({keys:[i*43%113]}));
        \\const sort=(function(){
        \\  let sign=[1];
        \\  let fn=function(a,b,order){
        \\    const left=a.keys, right=b.keys;
        \\    for(let i=0;i<left.length;++i){
        \\      if(left[i]<right[i])return -order[i];
        \\      if(left[i]>right[i])return order[i];
        \\    }
        \\    return 0;
        \\  };
        \\  function compare(a,b){return fn(a,b,sign)}
        \\  function sorted(input){return input.sort(compare)}
        \\  for(let i=0;i<48;i++)sorted(rows.slice());
        \\  compare.sort=sorted;
        \\  return compare;
        \\})();
        \\sort
    , "sort-pair.js");
    const code = @import("heap.zig").Object.from(wrapper).functionCode().?;
    const image = code.optimized orelse return error.TestUnexpectedResult;
    const storage = image.inline_data orelse return error.TestUnexpectedResult;
    try std.testing.expect(storage.comparator_call != bc.none);
    try std.testing.expectEqual(0, code.optimized_depth);
    try vm.collect();
    const ok = try vm.eval(
        \\let calls=0;
        \\const input=rows.slice();
        \\input[47]={get keys(){
        \\  ++calls;
        \\  if(sort.sort(rows.slice())[0].keys[0]!==0)throw Error("nested sort");
        \\  throw 17;
        \\}};
        \\let caught;
        \\try{sort.sort(input)}catch(e){caught=e;}
        \\caught===17 && calls===1 && sort.sort(rows.slice()).every((x,i)=>x.keys[0]===i)
    , "sort-unwind.js");
    try std.testing.expect(ok.is(bc.Value.yes));
    try std.testing.expect(vm.frame == null);
    try std.testing.expectEqual(0, vm.call_depth);
    try std.testing.expectEqual(0, vm.register_top);
    try std.testing.expectEqual(0, code.optimized_depth);
    try std.testing.expectEqual(0, vm.stats.fallbacks);
}

test "inlined character reads reload a wide window and check the trailing surrogate" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function pair(s, i) { return s.charCodeAt(i) + s.codePointAt(i); }
        \\function read(s, i) { return pair(s, i); }
        \\function text(a, b) { return "a".repeat(255) + a + b + "b".repeat(300); }
        \\let errors = 0;
        \\for (let i = 0; i < 800; ++i) {
        \\    const s = text("\ud83d", "\ude00");
        \\    if (read(s, 255) !== 0xd83d + 0x1f600 || read(s, 256) !== 2 * 0xde00) ++errors;
        \\}
        \\errors
    , "characters.js");
    try std.testing.expectEqual(0, warm.asNum());
    try vm.collect();
    const result = try vm.eval(
        \\const first = text("\ud83d", "x"), other = text("\ud83d", "\ude01");
        \\[read(first,255), read(other,255.75), read(first,255), read(other,512),
        \\ read("\ud83d",0), read("",0), read(other,-1)].join()
    , "window.js");
    try std.testing.expectEqualStrings("110714,183870,110714,196,110714,NaN,NaN", result.bytes());
}

test "a private callback can borrow its binding only for the same register range" {
    if (!bc.supported) return error.SkipZigTest;
    const V = bc.Value;
    var vm = try rt.Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer vm.deinit();
    const use = try vm.eval(
        \\(function () {
        \\    function dispatch(x, fn) { return fn(x); }
        \\    function use(value, n) {
        \\        var result = dispatch(n, function (v) { return value + v; });
        \\        return result;
        \\    }
        \\    for (let i = 0; i < 128; ++i) use(i, 7);
        \\    return use;
        \\})()
    , "private-binding.js");
    try vm.retain(use);
    defer vm.release(use);
    try vm.collect();
    _ = try vm.call(use, V.undef, &.{ V.int(5), V.int(2) });
    // The first call after collection made a new closure and cell.
    // Repeated calls can reuse both. No live cell may be lost.
    const epoch = vm.heap.collections;
    const first = vm.heap.live;
    const reused = vm.stats.ssa_reused_closures;
    for (0..128) |i| {
        const result = try vm.call(use, V.undef, &.{ V.int(i), V.int(2) });
        try std.testing.expectEqual(V.int(i + 2).bits, result.bits);
    }
    try std.testing.expectEqual(epoch, vm.heap.collections);
    try std.testing.expectEqual(reused + 128, vm.stats.ssa_reused_closures);
    for (vm.heap.members[first..vm.heap.live]) |h| try std.testing.expect(h.kind != .cell);
}
