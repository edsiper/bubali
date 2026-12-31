//! Layouts, prototypes, stores and allocation across inline calls.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const shapes = @import("shapes.zig");

test "SSA joins merge branch values and kill aliasable reads on either edge" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function choose(a,b,i){
        \\  const x = a.x;
        \\  let r;
        \\  if(i < 0){ b.x=9; r=x*3; }
        \\  else { r=x-1; }
        \\  return r + a.x + a.y + a.z[0];
        \\}
        \\function run(a,b,i){return choose(a,b,i)}
        \\const a={x:4,y:10,z:[2]}, b={x:8,y:3,z:[2]};
        \\for(let j=0;j<400;j++)run(a,b,j%2 ? j : -j);
        \\[run(a,b,NaN),run(a,b,-1),run(a,a,-1),run(a,b,0)].join()
    , "merge.js");
    try std.testing.expectEqualStrings("19,28,33,29", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 100);
    try std.testing.expectEqual(0, vm.stats.inline_bailouts);
}

test "SSA polymorphic fields select live embedded and out of line storage" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function inc(x){return x+this.base}
        \\function mix(o,p,i){
        \\  const x=o.base;
        \\  o.total=o.inc(x)+p.a[i];
        \\  return o.total+x;
        \\}
        \\function run(o,p,i){return mix(o,p,i)}
        \\const a={base:1,total:0}, b={x:0,y:1,total:0,z:2,base:3};
        \\Object.setPrototypeOf(a,{inc:inc});
        \\Object.setPrototypeOf(b,{name:1,inc:inc});
        \\const data={a:[3,4]};
        \\let sum=0;
        \\for(let j=0;j<400;j++)sum+=run(j%2 ? b : a,data,j%2);
        \\[sum,a.total,b.total].join()
    , "two-layouts.js");
    try std.testing.expectEqualStrings("3800,5,10", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 250);
    try std.testing.expect(vm.stats.inline_bailouts < 4);
    const changed = try vm.eval(
        \\Object.getPrototypeOf(b).inc=function(x){return x+11};
        \\[run(a,data,1),run(b,data,0),b.total].join()
    , "replace.js");
    try std.testing.expectEqualStrings("7,20,17", changed.bytes());
}

test "SSA path proofs guard revisions and reload different slots from a live holder" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function sum(o,p,i){return o.first+o.second+p[i]+o.first}
        \\function outer(o,p,i){return sum(o,p,i)}
        \\function holder(){}
        \\holder.first=4;holder.second=7;
        \\const prototype={first:2,second:3};
        \\const child=Object.create(prototype);
        \\const vals=[4];
        \\let result;
        \\for(let j=0;j<400;j++)result=outer(child,vals,0);
        \\result
    , "paths.js");
    try std.testing.expectEqual(@as(f64, 11), warm.asNum());
    try std.testing.expect(vm.stats.ssa_hits > 100);
    try std.testing.expect(vm.stats.ssa.guards_removed >= 2);
    try vm.collect();
    const changed = try vm.eval(
        \\prototype.second=20;
        \\const x=outer(child,vals,0);
        \\Object.defineProperty(prototype,"second",{get(){return 3}});
        \\const y=outer(child,vals,0);
        \\[x,y,outer(holder,vals,0)].join()
    , "relocate.js");
    try std.testing.expectEqualStrings("28,11,19", changed.bytes());
}

test "SSA constructors retain instance identity across a late guard and check live initializers" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function Create(){this.init.apply(this,arguments)}
        \\function init(x,y,z){this.x=x?x:0;this.y=y;this.z=z}
        \\Create.prototype.init=init;
        \\function make(o){o.n++;return new Create(o.n,o.ref,-0)}
        \\function use(o){const p=make(o);o.last=p;const k=o.bonus;return p}
        \\function outer(o){return use(o)}
        \\const obj={n:0,ref:{},last:null,bonus:4};
        \\let saved, r;
        \\for(let i=0;i<400;i++)r=outer(obj);
        \\[r===obj.last,r.x,r.y===obj.ref,Object.is(r.z,-0)].join()
    , "construct.js");
    try std.testing.expectEqualStrings("true,400,true,true", warm.bytes());
    try std.testing.expect(vm.stats.ssa_constructors > 100);
    const exits = vm.stats.inline_bailouts;
    const late = try vm.eval(
        \\let reads=0;
        \\Object.defineProperty(obj,"bonus",{get(){reads++;saved=this.last;this.last=null;return 3}});
        \\const p=outer(obj);
        \\[p===saved,obj.n,p.x,p.y===obj.ref,Object.is(p.z,-0),reads].join()
    , "identity.js");
    try std.testing.expectEqualStrings("true,401,401,true,true,1", late.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > exits);
    try vm.collect();
    const changed = try vm.eval(
        \\let calls=0;
        \\Create.prototype.init=function(x){calls++;this.x=x*2};
        \\const a=outer(obj).x;
        \\Create.prototype={init};
        \\const apply=Function.prototype.apply;
        \\Function.prototype.apply=function(self,args){calls++;self.x=args[0]-1};
        \\const b=outer(obj).x;
        \\Function.prototype.apply=apply;
        \\Object.defineProperty(Create.prototype,"x",{set(v){calls++;this.y0=v*3},get(){return this.y0}});
        \\[a,b,outer(obj).x,calls,reads,obj.n].join()
    , "init-guards.js");
    try std.testing.expectEqualStrings("804,402,1212,3,4,404", changed.bytes());
}

test "SSA constructor projections guard numeric inputs before conversion and reload the prototype" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function Pair(x,y){this.x=x<0?-1:1;this.y=y+1}
        \\function make(o,y){o.calls++;return new Pair(o.x,y)}
        \\function run(o,y){return make(o,y)}
        \\const o={x:0,calls:0};
        \\for(let i=0;i<350;i++)run(o,i);
        \\[run(o,2).x,run(o,3).y,o.calls].join()
    , "pair.js");
    try std.testing.expectEqualStrings("1,4,352", warm.bytes());
    try std.testing.expect(vm.stats.ssa_constructors > 100);
    try vm.collect();
    const late = try vm.eval(
        \\o.x=-1;
        \\let effects=0;
        \\const newProto={};
        \\Pair.prototype=newProto;
        \\const q=run(o,{valueOf(){effects++;return 42}});
        \\[q.x,q.y,o.calls,effects,Object.getPrototypeOf(q)===newProto].join()
    , "numeric-projection.js");
    try std.testing.expectEqualStrings("-1,43,353,1,true", late.bytes());
}

test "SSA composed initializers guard both live constructors and apply chains before allocation" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function makeClass(){return function(){this.init.apply(this,arguments)}}
        \\var Parent=makeClass(), Child=makeClass();
        \\var ns={data:{Child}};
        \\Parent.prototype.init=function(x){this.child=new ns.data.Child(x,4)};
        \\Child.prototype.init=function(x,y){this.x=x;this.y=y+1};
        \\function make(x){return new Parent(x)}
        \\const ref={};
        \\let a,b;
        \\for(let i=0;i<400;i++)a=make(ref);
        \\b=make(ref);
        \\[b instanceof Parent,b.child instanceof Child,a!==b,a.child!==b.child,b.child.x===ref,b.child.y].join()
    , "composed.js");
    try std.testing.expectEqualStrings("true,true,true,true,true,5", warm.bytes());
    try std.testing.expect(vm.stats.ssa_constructors > 200);
    try vm.collect();
    const late = try vm.eval(
        \\const events=[];
        \\const saved=Child.prototype.init;
        \\Child.prototype.init=function(x,y){events.push("init");this.x=x*2};
        \\const x=make(3).child.x;
        \\Child.prototype.init=saved;
        \\const alt=makeClass();
        \\alt.prototype.init=function(x,y){events.push("other");this.x=x+y};
        \\ns.data.Child=alt;
        \\const y=make(4).child.x;
        \\ns.data.Child=Child;
        \\Object.defineProperty(Child.prototype,"x",{configurable:true,set(v){events.push("inner");this.value=v*3}});
        \\Object.defineProperty(Parent.prototype,"child",{configurable:true,set(v){events.push("outer");this.result=v}});
        \\const z=make(5).result.value;
        \\delete Parent.prototype.child;
        \\delete Child.prototype.x;
        \\const original=Function.prototype.apply;
        \\Function.prototype.apply=function(o,args){events.push("apply");return Reflect.apply(this,o,args)};
        \\const k=make(6).child.x;
        \\Function.prototype.apply=original;
        \\[x,y,z,k,events.join()].join()
    , "composed-miss.js");
    try std.testing.expectEqualStrings("6,8,15,6,init,other,inner,outer,apply,apply", late.bytes());
    const abrupt = try vm.eval(
        \\Object.defineProperty(ns,"data",{get(){events.push("get");throw "stop"}});
        \\try{make(7)}catch(e){events.push(e)}
        \\events.slice(-2).join()
    , "throwing-path.js");
    try std.testing.expectEqualStrings("get,stop", abrupt.bytes());
}

test "SSA composed constructor guard inside a call never repeats earlier writes or key lookups" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function Child(x){this.value=x+2}
        \\function Parent(){this.init.apply(this,arguments)}
        \\var lib={Child};
        \\Parent.prototype.init=function(x){this.child=new lib.Child(x)};
        \\function make(o){o.n++;return new Parent(o.n)}
        \\function outer(o){return make(o)}
        \\const obj={n:0};
        \\let p;
        \\for(let i=0;i<400;i++)p=outer(obj);
        \\[obj.n,p.child.value].join()
    , "child.js");
    try std.testing.expectEqualStrings("400,402", warm.bytes());
    try std.testing.expect(vm.stats.ssa_constructors > 200);
    const exits = vm.stats.inline_bailouts;
    const result = try vm.eval(
        \\let count=0;
        \\Object.defineProperty(lib,"Child",{get(){count++;return Child}});
        \\[outer(obj).child.value,obj.n,count].join()
    , "late-child.js");
    try std.testing.expectEqualStrings("403,401,1", result.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > exits);
}

test "SSA new Array in a direct initializer preserves holes and checks the live intrinsic after writes" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function Bag(n){this.items=new Array(n)}
        \\function make(o,n){o.n++;return new Bag(n)}
        \\function run(o,n){return make(o,n)}
        \\const o={n:0};
        \\let a,b;
        \\for(let i=0;i<400;i++)a=run(o,2);
        \\b=run(o,4);
        \\[a instanceof Bag,Array.isArray(b.items),a.items!==b.items,b.items.length,0 in b.items,o.n].join()
    , "array-child.js");
    try std.testing.expectEqualStrings("true,true,true,4,false,401", warm.bytes());
    try std.testing.expect(vm.stats.ssa_constructors > 200);
    try std.testing.expect(vm.stats.array_allocations > 200);
    try vm.collect();
    const late = try vm.eval(
        \\const item={valueOf(){throw "coercion"}};
        \\const values=[run(o,item).items[0]===item,run(o,-0).items.length,run(o,5).items.length];
        \\for(const n of [-1,1.5,NaN,4294967296])try{run(o,n)}catch(e){values.push(e instanceof RangeError)}
        \\const original=Array;
        \\let calls=0;
        \\Array=new Proxy(original,{construct(t,args){calls++;return {length:args[0]+7}}});
        \\values.push(run(o,3).items.length,o.n,calls);
        \\Array=original;
        \\values.join()
    , "array-child-miss.js");
    try std.testing.expectEqualStrings("true,0,5,true,true,true,true,10,409,1", late.bytes());
}

test "SSA new Array composes empty and populated arrays without losing identities or signed zero" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function Collection(){this.list=new Array()}
        \\function pair(o,x){const c=new Collection();c.list.push(Array(o,x,-0));return c}
        \\function wrap(o,x){return pair(o,x)}
        \\const obj={};
        \\let r;
        \\for(let i=0;i<400;i++)r=wrap(obj,7);
        \\const p=r.list[0];
        \\[r.list.length,p.length,p[0]===obj,p[1],Object.is(p[2],-0),wrap(obj,9).list!==r.list].join()
    , "empty-child.js");
    try std.testing.expectEqualStrings("1,3,true,7,true,true", warm.bytes());
    try std.testing.expect(vm.stats.ssa_constructors > 200);
    const result = try vm.eval(
        \\let hits=0;
        \\Object.defineProperty(Collection.prototype,"list",{set(a){this.value=a;hits++},get(){return this.value}});
        \\[wrap(obj,8).list[0][1],hits].join()
    , "empty-child-miss.js");
    try std.testing.expectEqualStrings("8,1", result.bytes());
}

test "SSA refills computed reads and guards additions after cold nested loops" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function read(row, name, out) {
        \\    let v;
        \\    while (row) {
        \\        if (name.indexOf("/") > 0) {
        \\            let path = name.split("/"), i = 0;
        \\            v = row.data;
        \\            while (i < path.length) v = v[path[i++]];
        \\            break;
        \\        }
        \\        if (name in row.data) {
        \\            v = row.data[name];
        \\            break;
        \\        }
        \\        row = row.parent;
        \\    }
        \\    out[name] = v;
        \\    return v;
        \\}
        \\function fill(row, out) { return read(row, "a", out) + read(row, "b", out); }
        \\let row = {data: {a: 9, b: 3}, parent: null}, sum = 0, writes = 0;
        \\for (let i = 0; i < 600; ++i) sum += fill(row, {});
        \\sum
    , "computed.js");
    try std.testing.expectEqual(7200, warm.asNum());
    try std.testing.expect(vm.stats.ssa_transitions > 800);
    const hits = vm.stats.ssa_transitions;
    const exits = vm.stats.inline_bailouts;
    try vm.collect();
    // Collection cleared the weak slots. Both reads can refill locally.
    try std.testing.expectEqual(12, (try vm.eval("fill(row, {})", "miss.js")).asNum());
    try std.testing.expectEqual(hits + 2, vm.stats.ssa_transitions);
    try std.testing.expectEqual(exits, vm.stats.inline_bailouts);
    const late = try vm.eval(
        \\const out = Object.create({ set b(v) { writes += v; } });
        \\const first = fill(row, out);
        \\const next = fill({data: {}, parent: row}, {});
        \\[first, next, out.a, writes, Object.hasOwn(out, "b")].join()
    , "changed.js");
    try std.testing.expectEqualStrings("12,12,9,3,false", late.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > exits);
}

test "SSA transition guards inherited setters and resumes after earlier writes with the same receiver" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function Node(x){this.x=x;this.y=2}
        \\function attach(box,x,obj){
        \\  const n=new Node(x);
        \\  box.count++;
        \\  box.ref=n;
        \\  n.a=obj;n.b=x;n.c=obj;
        \\  return n;
        \\}
        \\function run(box,x,obj){return attach(box,x,obj)}
        \\const box={count:0,ref:null},obj={};
        \\let last;
        \\for(let i=0;i<500;i++)last=run(box,i,obj);
        \\[box.count,last===box.ref,last.x,last.a===last.c,last.b,Object.keys(last)].join()
    , "transition.js");
    try std.testing.expectEqualStrings("500,true,499,true,499,x,y,a,b,c", warm.bytes());
    try std.testing.expect(vm.stats.ssa_transitions > 600);
    const exits = vm.stats.inline_bailouts;
    try vm.collect();
    const late = try vm.eval(
        \\const events=[];
        \\Object.defineProperty(Node.prototype,"b",{set(v){
        \\  events.push(this===box.ref,this.a===obj,box.count,v);throw "stop"
        \\}});
        \\try{run(box,777,obj)}catch(e){events.push(e)}
        \\[events.join(),box.count,box.ref.x,Object.keys(box.ref),last.b].join()
    , "transition-miss.js");
    try std.testing.expectEqualStrings("true,true,501,777,stop,501,777,x,y,a,499", late.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > exits);
}

test "SSA transition kills layout proofs through aliases and conditional joins" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function Record(x){this.x=x;this.y=2}
        \\Record.prototype.extra=9;
        \\const ref=new Record(50);
        \\function read(flag,change,n){
        \\  const o=new Record(n);
        \\  const alias=flag?o:ref;
        \\  const first=alias.x;
        \\  if(change)o.extra=n;
        \\  o.info=alias;
        \\  return first+alias.extra+o.info.x;
        \\}
        \\function run(flag,change,n){return read(flag,change,n)}
        \\let sum=0;
        \\for(let i=0;i<600;i++)sum+=run(i%2===0,i%3===0,4);
        \\[sum,run(true,false,7),run(true,true,7),run(false,true,7),ref.extra].join()
    , "transition-join.js");
    try std.testing.expectEqualStrings("37300,23,21,109,9", result.bytes());
    try std.testing.expect(vm.stats.ssa_transitions > 600);
    try std.testing.expectEqual(0, vm.stats.ssa_disabled);
    try vm.collect();
    const late = try vm.eval(
        \\let hits=0;
        \\Object.defineProperty(Record.prototype,"extra",{
        \\  get(){hits++;return this.x+1},set(v){hits+=v}
        \\});
        \\[run(true,false,7),run(false,true,7),hits].join()
    , "transition-join-miss.js");
    try std.testing.expectEqualStrings("22,151,9", late.bytes());
}

test "SSA primitive and object alternates keep UTF-16 length, live data slots and getter exits" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\String.prototype.amount=5;
        \\function read(s,x){s.n++;const a=x.amount;return Math.max(x.length+a+x.amount,0)}
        \\function batch(s,v,n){let total=0;for(let i=0;i<n;i++)total+=read(s,v[i&1]);return total}
        \\const s={n:0},v=["💡a",{amount:2,length:6}];
        \\[batch(s,v,500),s.n].join()
    , "primitive-mixed.js");
    try std.testing.expectEqualStrings("5750,500", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 400);
    try std.testing.expect(vm.stats.ssa.loads_removed > 0);
    try vm.collect();
    const exits = vm.stats.inline_bailouts;
    const late = try vm.eval(
        \\String.prototype.amount=7;
        \\const a=batch(s,v,2),log=[];
        \\Object.defineProperty(String.prototype,"amount",{get(){'use strict';log.push(typeof this,s.n);return 3}});
        \\const b=batch(s,v,2);
        \\delete String.prototype.amount;
        \\[a,b,s.n,log.join()].join()
    , "primitive-miss.js");
    try std.testing.expectEqualStrings("27,19,504,string,503,string,503", late.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > exits);
}

test "SSA primitive reads guard complete prototype chains and negative lookups" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\Object.prototype.rate=4;
        \\function read(o,x){o.n++;return Math.max(x.rate+x.rate+(x.missing===undefined?1:0),0)}
        \\function batch(o,x,n){let r;for(let i=0;i<n;i++)r=read(o,x);return r}
        \\const o={n:0};
        \\[batch(o,3,400),o.n].join()
    , "primitive-negative.js");
    try std.testing.expectEqualStrings("9,400", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 200);
    try vm.collect();
    const result = try vm.eval(
        \\let calls=0;
        \\Object.defineProperty(Number.prototype,"missing",{get(){calls++;return false}});
        \\Object.prototype.rate=6;
        \\const first=batch(o,3,1);
        \\Object.defineProperty(Number.prototype,"rate",{get(){throw "stop"}});
        \\let error;
        \\try{batch(o,3,1)}catch(e){error=e}
        \\delete Object.prototype.rate;
        \\[first,calls,error,o.n].join()
    , "primitive-shadow.js");
    try std.testing.expectEqualStrings("12,1,stop,402", result.bytes());
}

test "SSA wide reads keep live offsets over many layouts and recover before accessors" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function read(s,o){s.calls++;return Math.max(o.x+o.y+o.x,0)}
        \\function batch(s,v,n){let sum=0;for(let i=0;i<n;i++)sum+=read(s,v[i&15]);return sum}
        \\const s={calls:0},v=[];
        \\for(let i=0;i<16;i++){
        \\  const o={};for(let j=0;j<(i&7);j++)o["p"+j]=j;
        \\  o["q"+i]=i;o.x=i;o.y=1;v.push(o);
        \\}
        \\[batch(s,v,512),s.calls].join()
    , "wide.js");
    try std.testing.expectEqualStrings("8192,512", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 450);
    try std.testing.expectEqual(0, vm.stats.ssa_disabled);
    try vm.collect();
    const late = try vm.eval(
        \\const log=[];
        \\v[5].x=50;
        \\log.push(batch(s,v,16));
        \\Object.defineProperty(v[5],"x",{get(){log.push(this===v[5],s.calls);return 20}});
        \\log.push(batch(s,v,6));
        \\v[0]=new Proxy({x:5,y:7},{get(t,k){log.push(k,s.calls);return t[k]}});
        \\log.push(batch(s,v,1),s.calls);
        \\log.join()
    , "wide-miss.js");
    try std.testing.expectEqualStrings("346,true,534,true,534,66,x,535,y,535,x,535,17,535", late.bytes());
}

test "SSA wide reads confirm absence on the live prototype chain after GC and mutation" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function read(s,o){s.calls++;const x=Math.max(1,s.x);return o.key===undefined?x:o.key}
        \\function batch(s,o,n){let v=0;for(let i=0;i<n;i++)v+=read(s,o);return v}
        \\const p={},t=Object.create(p),o=Object.create(t),s={calls:0,x:3};
        \\[batch(s,o,400),s.calls].join()
    , "absent.js");
    try std.testing.expectEqualStrings("1200,400", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 200);
    try vm.collect();
    const result = try vm.eval(
        \\p.key=9;
        \\const values=[batch(s,o,1)];
        \\Object.setPrototypeOf(t,{key:17});
        \\values.push(batch(s,o,1));
        \\Object.defineProperty(t,"key",{get(){values.push(this===o,s.calls);throw "stop"}});
        \\try{batch(s,o,1)}catch(e){values.push(e)}
        \\values.join()
    , "absent-miss.js");
    try std.testing.expectEqualStrings("9,17,true,403,stop", result.bytes());
}

test "SSA transitions on an input retain young values and recover before invalid receivers" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function update(s,obj,x){'use strict';s.n=Math.max(0,s.n+1);obj.link=x;return obj.link}
        \\function batch(s,obj,x,n){let r;for(let i=0;i<n;i++)r=update(s,i===n-1?obj:{x:1},x);return r}
        \\const s={n:0},root={x:1};
        \\[batch(s,{x:1},7,400),s.n].join()
    , "transition-input.js");
    try std.testing.expectEqualStrings("7,400", warm.bytes());
    try std.testing.expect(vm.stats.ssa_transitions > 300);
    try vm.collect();
    const hits = vm.stats.ssa_transitions;
    _ = try vm.eval("batch(s,root,{value:42},1);void 0", "transition-old.js");
    try std.testing.expectEqual(hits + 1, vm.stats.ssa_transitions);
    try vm.requestCollection(true);
    try vm.requestCollection(true);
    const result = try vm.eval(
        \\const log=[root.link.value,s.n];
        \\for(const o of [null,3,Object.preventExtensions({x:1})]){
        \\  try{batch(s,o,1,1)}catch(e){log.push(e.name,s.n)}
        \\}
        \\const p=new Proxy({x:1},{set(t,k,v){log.push(k,v,s.n);throw "stop"}});
        \\try{batch(s,p,3,1)}catch(e){log.push(e,s.n)}
        \\log.join()
    , "transition-input-miss.js");
    try std.testing.expectEqualStrings("42,401,TypeError,402,TypeError,403,TypeError,404,link,3,405,stop,405", result.bytes());
}

test "SSA shared receiver checks keep alternate holders and property offsets independent" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function read(s,o){s.calls++;const x=Math.max(0,o.x);o.y=x+o.z;return o.y}
        \\function run(s,items,n){let r=0;for(let i=0;i<n;i++)r+=read(s,items[i&3]);return r}
        \\const p=[{x:1},{x:2},{x:3},{x:4}];
        \\const v=[{y:0,z:1},{y:0,z:2},{z:3,y:0},{z:4,k:0,u:1,w:2,y:0}];
        \\for(let i=0;i<4;i++)Object.setPrototypeOf(v[i],p[i]);
        \\const s={calls:0};
        \\[run(s,v,400),s.calls,v[0].y,v[1].y,v[2].y,v[3].y].join()
    , "shared-receiver.js");
    try std.testing.expectEqualStrings("2000,400,2,4,6,8", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 350);
    try std.testing.expect(vm.stats.ssa.guards_removed >= 6);
    try vm.collect();
    const late = try vm.eval(
        \\const log=[];
        \\p[2].x=12;
        \\log.push(run(s,v,4));
        \\Object.defineProperty(p[1],"x",{get(){log.push("get",s.calls,this===v[1]);return 19}});
        \\Object.defineProperty(v[1],"y",{set(n){log.push("set",s.calls,n);throw "stop"}});
        \\try{run(s,v,4)}catch(e){log.push(e)}
        \\log.push(v[0].y,v[2].y,v[3].y);
        \\log.join()
    , "shared-receiver-exit.js");
    try std.testing.expectEqualStrings("29,get,406,true,set,406,21,stop,2,15,8", late.bytes());
}

test "SSA family stores guard the exact layout and remember an old receiver on widening" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const receiver = try vm.eval(
        \\class Cell{constructor(x){this.x=x}}
        \\function save(s,o,v){s.n=Math.max(0,s.n+1);o.x=v;return o.x}
        \\function run(s,o,v,n){let a;for(let i=0;i<n;i++)a=save(s,o,v);return a}
        \\const s={n:0},o=new Cell(3);
        \\run(s,o,1,400);
        \\o
    , "family-store.js");
    const Object = @import("heap.zig").Object;
    try std.testing.expect(shapes.Family.profiled(Object.from(receiver).shape));
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try vm.collect();
    _ = try vm.eval("run(s,o,{value:41},1);void 0", "family-remember.js");
    try vm.requestCollection(true);
    try vm.requestCollection(true);
    const changed = try vm.eval(
        \\const log=[o.x.value,s.n];
        \\const b=new Cell(0.5);
        \\log.push(run(s,b,3.5,1),b.x,run(s,o,9,1),o.x);
        \\Object.defineProperty(o,"x",{set(v){log.push(s.n,v,this===o);throw "stop"}});
        \\try{run(s,o,11,1)}catch(e){log.push(e)}
        \\log.join()
    , "family-exit.js");
    try std.testing.expectEqualStrings("41,401,3.5,3.5,9,9,404,11,true,stop", changed.bytes());
    try std.testing.expect(vm.stats.reconstructed_frames > 0);
}

test "SSA forwarded constructor fields respect aliasing, initializer effects and late setters" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function C(x,y){this.x=x;this.y=y}
        \\function use(p,s){const a=p.x+p.y;s.p.x=a+1;return p.x+p.y}
        \\function fresh(s,x){s.n++;const p=new C(x,x+1);s.p=p;return use(p,s)}
        \\function run(s,x,n){let a;for(let i=0;i<n;i++)a=fresh(s,x);return a}
        \\const s={p:null,n:0},log=[];
        \\const value=run(s,2,400),first=s.p;
        \\[value,first.x,first.y,s.n].join()
    , "constructor-alias.js");
    try std.testing.expectEqualStrings("9,6,3,400", warm.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try vm.collect();
    const exits = vm.stats.inline_bailouts;
    const late = try vm.eval(
        \\Object.defineProperty(C.prototype,"x",{
        \\  set(v){log.push("set",v,s.n);this._x=v*2},
        \\  get(){log.push("get",this._x);return this._x}
        \\});
        \\log.push(run(s,3,1),s.n,s.p===first,s.p.y,first.x);
        \\log.join()
    , "constructor-alias-late.js");
    try std.testing.expectEqualStrings("set,3,401,get,6,set,11,401,get,22,26,401,false,4,6", late.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > exits);
}

test "SSA forwards both initialized records across a tail call and recovers before a getter" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\"use strict";
        \\function Pair(x,y){this.x=x;this.y=y}
        \\function scale(p,k){const t=new Pair(0,0);t.x=p.x*k;t.y=p.y*k;return t}
        \\function sum(a,b){const t=new Pair(0,0);t.x=a.x+b.x;t.y=a.y+b.y;return t}
        \\function mix(a,b){return sum(scale(a,2),scale(b,3))}
        \\function run(a,b,n){let v;for(let i=0;i<n;i++)v=mix(a,b);return v}
        \\const a={x:5,y:9},b={x:8,y:3},v=run(a,b,700);
        \\[v.x,v.y].join()
    , "record-factories.js");
    try std.testing.expectEqualStrings("34,27", warm.bytes());
    try std.testing.expect(vm.stats.ssa_virtual_constructors > 1000);
    try vm.collect();
    const exits = vm.stats.inline_bailouts;
    const late = try vm.eval(
        \\let gets=0,sets=0,saved;
        \\Object.defineProperty(b,"y",{get(){
        \\    gets++;
        \\    Pair.prototype={set y(v){saved=this;this.raw=v+1;sets++},get y(){return this.raw}};
        \\    return 7;
        \\}});
        \\const changed=run(a,b,1);
        \\[changed.x,changed.y,gets,sets,saved===changed,changed instanceof Pair,v.y].join()
    , "record-factories-late.js");
    try std.testing.expectEqualStrings("34,40,1,2,true,true,27", late.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > exits);
}

test "SSA elides a local point and recovers at new after method and setter changes" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function Point(x,y){this.x=x;this.y=y}
        \\Point.prototype.sum=function(){return this.x+this.y};
        \\function make(s,x){s.n++;return new Point(x,x+1).sum()}
        \\function run(s,x,n){let t;for(let i=0;i<n;i++)t=make(s,x);return t}
        \\const s={n:0},log=[];
        \\[run(s,7,400),s.n].join()
    , "virtual-point.js");
    try std.testing.expectEqualStrings("15,400", warm.bytes());
    try std.testing.expect(vm.stats.ssa_virtual_constructors > 300);
    try vm.collect();
    const exits = vm.stats.inline_bailouts;
    const changed = try vm.eval(
        \\Point.prototype.sum=function(){
        \\    log.push(s.n,this.x,this.y,this instanceof Point);
        \\    return this.y-this.x;
        \\};
        \\log.push(run(s,4,1));
        \\Object.defineProperty(Point.prototype,"x",{
        \\    set(v){log.push("set",v,s.n);this.v=v*3},get(){return this.v}
        \\});
        \\log.push(run(s,8,1));
        \\log.join()
    , "virtual-point-changed.js");
    try std.testing.expectEqualStrings("401,4,5,true,1,set,8,402,402,24,9,true,-15", changed.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > exits);
}

test "SSA virtual receivers forward their prototype until a setter exposes their identities" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function Item(x) { this.x = x }
        \\function chain(v) {
        \\    const a = new Item(v);
        \\    const b = new Item(a.x + 1);
        \\    return new Item(b.x + 2);
        \\}
        \\function step(n) {
        \\    let v;
        \\    for (let i = 0; i < n; i++) v = chain(i);
        \\    return v;
        \\}
        \\const one = step(700), made = [];
        \\one.x
    , "virtual-chain.js");
    try std.testing.expectEqual(@as(f64, 702), warm.asNum());
    try std.testing.expect(vm.stats.ssa_virtual_constructors > 1000);
    try std.testing.expect(vm.stats.constructor_hits > 1700);
    try vm.collect();
    const late = try vm.eval(
        \\const second = {set x(v) { made.push(this); this.y = v * 3 }, get x() { return this.y }};
        \\Item.prototype = {
        \\    set x(v) { made.push(this); this.y = v + 5; Item.prototype = second },
        \\    get x() { return this.y }
        \\};
        \\const two = step(1);
        \\[one.x, two.x, made.length, made[2] === two, made[0] instanceof Item,
        \\ made[1] instanceof Item, made[1] !== two].join()
    , "virtual-chain-changed.js");
    try std.testing.expectEqualStrings("702,60,3,true,false,true,true", late.bytes());
}

test "SSA chains keep only the consumer result and recheck a changed prototype" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function Point(x,y){this.x=x;this.y=y}
        \\Point.prototype.sum=function(){return this.x+this.y};
        \\Point.prototype.twice=function(){return this.sum()*2};
        \\function create(x){return new Point(x,x+1)}
        \\function scale(p){const out=new Point(0,0);out.x=p.x*2;out.y=p.y*2;return out}
        \\function add(p){return p.x+p.y}
        \\function run(n,s){
        \\  let t=0;
        \\  for(let i=0;i<n;i++){
        \\    s.count++;
        \\    t+=add(scale(create(i)));
        \\    t+=create(i).twice();
        \\  }
        \\  return t
        \\}
        \\const s={count:0},log=[];
        \\[run(400,s),s.count].join()
    , "consumer-chain.js");
    try std.testing.expectEqualStrings("640000,400", warm.bytes());
    try std.testing.expect(vm.stats.ssa_virtual_constructors > 900);
    try vm.collect();
    const late = try vm.eval(
        \\Object.defineProperty(Point.prototype,"sum",{
        \\  get(){log.push("get",s.count,this.x,this.y);return function(){return this.y-this.x}}
        \\});
        \\log.push(run(1,s));
        \\Object.defineProperty(Point.prototype,"x",{
        \\  set(v){log.push("set",v,s.count);this._x=v+1}, get(){return this._x}
        \\});
        \\log.push(run(1,s),s.count);
        \\log.join()
    , "consumer-chain-changed.js");
    try std.testing.expectEqualStrings("get,401,0,1,4,set,0,402,set,0,402,set,2,402,set,0,402,get,402,1,1,5,402", late.bytes());
}

test "SSA constructor reuse reloads the live prototype and preserves both objects after a side exit" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function Cell(x){this.x=x}
        \\function pair(s,C,x){s.first=new C(x);s.second=new C(x+1);return s.check.x}
        \\function run(s,C,x,n){let t;for(let i=0;i<n;i++)t=pair(s,C,x);return t}
        \\const s={first:null,second:null,check:{x:9}},log=[];
        \\run(s,Cell,2,400)
    , "instance-proof.js");
    try std.testing.expectEqual(9, warm.asNum());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try vm.collect();
    const exits = vm.stats.inline_bailouts;
    const late = try vm.eval(
        \\Cell.prototype={id:17};
        \\Object.defineProperty(s.check,"x",{get(){
        \\  log.push(s.first!==s.second,s.first.id,s.second.id,s.first.x,s.second.x);
        \\  throw "stop"
        \\}});
        \\try{run(s,Cell,7,1)}catch(e){log.push(e)}
        \\log.join()
    , "instance-proof-change.js");
    try std.testing.expectEqualStrings("true,17,17,7,8,stop", late.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > exits);
}

test "SSA constructor reuse stops at aliasing initializer writes even on one path" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function C(){this.init.apply(this,arguments)}
        \\function set(x){this.x=x}
        \\function change(x){this.x=x+30}
        \\C.prototype={init:set};
        \\function both(C,s,h,fn,x,flag){
        \\  s.a=new C(x);
        \\  if(flag)h.init=fn;
        \\  s.b=new C(x+1);
        \\  return s.a.x+s.b.x
        \\}
        \\function run(s,h,fn,n){let a;for(let i=0;i<n;i++)a=both(C,s,h,fn,2,(i&1)===0);return a}
        \\const s={a:null,b:null};
        \\run(s,C.prototype,set,400)
    , "initializer-join.js");
    try std.testing.expectEqual(5, warm.asNum());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    const exits = vm.stats.inline_bailouts;
    const after = try vm.eval(
        \\[run(s,C.prototype,change,1),s.a.x,s.b.x,s.a!==s.b].join()
    , "initializer-alias.js");
    try std.testing.expectEqualStrings("35,2,33,true", after.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > exits);
}

test "SSA prototype sharing rechecks a deep chain across collections and exits at the exact iteration" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function Node(value,next){this.value=value;this.next=next}
        \\const parent={getValue(){return this.value}},middle=Object.create(parent);
        \\Node.prototype=Object.create(middle);
        \\function sum(p,o){let n=0;while(p!=null){o.n++;n+=p.getValue();p=p.next}return n}
        \\function top(p,o){return sum(p,o)}
        \\const b=new Node(7,null), a=new Node(3,b),o={n:0},log=[];
        \\let answer;for(let i=0;i<400;i++)answer=top(a,o);answer
    , "shared-chain.js");
    try std.testing.expectEqual(10, warm.asNum());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.hoisted >= 2);
    const exits = vm.stats.inline_bailouts;
    try vm.collect();
    const after = try vm.eval(
        \\const other=Object.create(middle);
        \\Object.defineProperty(other,"getValue",{get(){log.push(this===b,o.n);throw "stop"}});
        \\Object.setPrototypeOf(b,other);
        \\try{top(a,o)}catch(e){log.push(e)}
        \\Object.setPrototypeOf(b,Node.prototype);
        \\Object.setPrototypeOf(middle,{getValue(){log.push(this.value,o.n);return 2*this.value}});
        \\log.push(top(a,o),top(null,o),o.n);log.join()
    , "shared-chain-exit.js");
    try std.testing.expectEqualStrings("true,802,stop,3,803,7,804,20,0,804", after.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > exits);
}

test "SSA literal allocation preserves shared references and spills across a nested getter exit" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function create(s,x){
        \\  s.entered++;
        \\  const o={x:x+1,token:s.token,rec:s};
        \\  const a=[o,,s.token,o,x,x+2,x+3,x+4,x+5,x+6,x+7,x+8,x+9,x+10,x+11,x+12,x+13];
        \\  const packet={first:o,items:a};
        \\  s.packet=packet;
        \\  return packet;
        \\}
        \\function consume(s,t,x){
        \\  const pair=create(s,x);
        \\  s.seen++;
        \\  return pair.first.x+t.value+pair.items[16]
        \\}
        \\function run(s,t,x,n){let r=0;for(let i=0;i<n;i++)r+=consume(s,t,x+i);return r}
        \\const s={entered:0,seen:0,token:{value:1},packet:null},t={value:3},log=[];
        \\log.push(run(s,t,0,400),s.entered,s.seen);
        \\const saved=s.packet;
        \\let observed;
        \\const late={get value(){
        \\  observed=s.packet;
        \\  log.push(s.entered,s.seen,saved!==observed,observed.items[3]===observed.first);
        \\  observed.items[16]=100;
        \\  return 2;
        \\}};
        \\log.push(run(s,late,6,1),observed===s.packet,s.packet.items[0].token===s.token);
        \\const bad={get value(){log.push(s.entered,s.seen);throw s.packet}};
        \\try{run(s,bad,1,1)}catch(e){log.push(e===s.packet,s.entered,s.seen)}
        \\log.push(saved.first.x,1 in saved.items,saved.first.rec===s,observed.items[16]);
        \\log.join()
    , "literal-allocation-preserves.js");
    try std.testing.expectEqualStrings("166400,400,400,401,401,true,true,109,true,true,402,402,true,402,402,400,false,true,100", result.bytes());
    try std.testing.expect(vm.stats.ssa_literals >= 900);
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA literal allocation keeps program constants immutable and stored aliases live across collections" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{ .gc_interval = 29 });
    defer vm.deinit();
    const warm = try vm.eval(
        \\function build(state,x){
        \\  state.count++;
        \\  const original=[11,22,33,44,55,66,77,88,99];
        \\  const token={};
        \\  const parts=[x,token,,original,token,x+1];
        \\  return {parts,original,token};
        \\}
        \\function collectAll(s,out,n){
        \\  for(let i=0;i<n;i++)out[i]=build(s,i)
        \\}
        \\const state={count:0},out=[];
        \\collectAll(state,out,350);
        \\out[0].original[0]=0;
        \\out[1].parts[2]=9;
        \\out[2].token.id=42;
        \\state.count
    , "literals-gc.js");
    try std.testing.expectEqual(@as(f64, 350), warm.asNum());
    try std.testing.expect(vm.stats.ssa_literals > 100);
    try vm.collect();
    const check = try vm.eval(
        \\let valid=0;
        \\for(let i=0;i<out.length;i++){
        \\  const p=out[i], a=p.parts;
        \\  if(a[0]!==i || a[5]!==i+1 || p.token!==a[1] || a[4]!==a[1])break;
        \\  if(a[3]!==p.original || p.original[0]!== (i===0?0:11) || p.original[8]!==99)break;
        \\  if((2 in a)!==(i===1) || (p.token.id===42)!==(i===2))break;
        \\  valid++;
        \\}
        \\[valid,state.count,out[2].parts[1].id].join()
    , "literals-gc-check.js");
    try std.testing.expectEqualStrings("350,350,42", check.bytes());
}

test "SSA literal forwarding keeps alias stores and length changes observable" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function inspect(o,a,b,y,x) {
        \\  const first=o.n+a[0]+a[2]+a.length+b[1];
        \\  y.n=x+10;
        \\  a[0]=x+1;
        \\  const changed=a[0]+o.n;
        \\  a.pop();
        \\  return first+changed+a.length
        \\}
        \\function pack(s,x) {
        \\  const o={n:x+1,label:s.label},a=[x,2,x+3],b=[10,20,30,40,50,60];
        \\  s.a=a;s.obj=o;
        \\  return inspect(o,a,b,s.obj,x);
        \\}
        \\function run(s,n){let total=0;for(let i=0;i<n;i++)total+=pack(s,i);return total}
        \\const s={a:null,obj:null,label:"ok"},log=[];
        \\log.push(run(s,400),s.obj.n,s.obj.label,s.a.length,s.a[0]);
        \\const old=s.obj,prior=s.a;
        \\const pop=Array.prototype.pop;
        \\Array.prototype.pop=function(){log.push(this===s.a,s.obj.n,this[0]);this.length=1;return 0};
        \\try{log.push(run(s,1),s.a.length)}finally{Array.prototype.pop=pop}
        \\log.push(prior!==s.a,old!==s.obj,prior.join(),old.n);
        \\log.join()
    , "literal-forwarding-keeps.js");
    try std.testing.expectEqualStrings("415000,409,ok,2,400,true,10,1,39,1,true,true,400,2,409", result.bytes());
    try std.testing.expect(vm.stats.ssa_literals > 800);
    try std.testing.expect(vm.stats.ssa.bounds_removed >= 3);
    try std.testing.expect(vm.stats.ssa.loads_removed >= 5);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA short records keep layout changes, identity and late prototype setters observable" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function Point(a,b,c,d){this.a=a;this.b=b;this.c=c;this.d=d}
        \\function make(s,x,v){const p=new Point(x,x+1,v,s);s.n++;return p}
        \\function run(s,x,v,n){let p;for(let i=0;i<n;i++)p=make(s,x,v);return p}
        \\const s={n:0},log=[];
        \\const a=run(s,2,5,400);
        \\const b=run(s,2.5,a,1);
        \\const c=run(s,4,"abc",1);
        \\a.b=91;
        \\log.push(a.a,a.b,b.b,b.c===a,b.c.b,c.c,c.d===s,a!==b,s.n,Object.keys(c).join());
        \\const proto={p:1};Point.prototype=proto;
        \\const d=run(s,1.5,c,3);log.push(Object.getPrototypeOf(d)===proto,d.p,d.c===c);
        \\Object.defineProperty(proto,"a",{set(v){log.push("set",s.n);this.out=v*2}});
        \\const e=run(s,5,a,1);
        \\log.push(e.out,e.b,e.c===a,"a" in e,s.n);
        \\log.join()
    , "short-records-keep.js");
    try std.testing.expectEqualStrings("2,91,3.5,true,91,abc,true,true,402,a,b,c,d,true,1,true,set,405,10,6,true,true,406", result.bytes());
    try std.testing.expect(vm.stats.ssa_constructors > 300);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA single link dispatch validates both live prototype revision and receiver shape" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function lookup(s,o){s.n=Math.max(0,s.n+1);return o.key+o.bias}
        \\function run(s,o,n){let z;for(let i=0;i<n;i++)z=lookup(s,o);return z}
        \\const p={key:10},q={key:20},r={key:30};
        \\const a={bias:1},b={bias:2},c={z:1,bias:3},d={y:1,bias:4};
        \\Object.setPrototypeOf(a,p);Object.setPrototypeOf(b,q);
        \\Object.setPrototypeOf(c,p);Object.setPrototypeOf(d,r);
        \\const s={n:0},log=[];
        \\for(const o of [a,b,c,d])lookup(s,o);
        \\for(const o of [a,b,c,d])log.push(run(s,o,140));
        \\q.key=17;log.push(run(s,b,1));
        \\Object.setPrototypeOf(d,q);log.push(run(s,d,1));
        \\c.key=41;log.push(run(s,c,1));
        \\Object.defineProperty(p,"key",{get(){log.push("get",s.n,this===a);return 6}});
        \\log.push(run(s,a,1));
        \\Object.setPrototypeOf(b,null);log.push(run(s,b,1),s.n);
        \\log.join()
    , "single-link-dispatch.js");
    try std.testing.expectEqualStrings("11,22,13,34,19,21,44,get,568,true,7,NaN,569", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 400);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA projected returns skip only the callee literal and recover the actual value at a later getter" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function pick(s,item,b){
        \\  if(b)return [s.n++,item,++s.n][1];
        \\  return {a:s.n++,v:item,c:++s.n}.v
        \\}
        \\function read(s,item,b){const v=pick(s,item,b);return v.x+s.n}
        \\function run(s,item,n){let r=0;for(let i=0;i<n;i++)r+=read(s,item,i&1);return r}
        \\const s={n:0},x={x:5},log=[];
        \\read(s,x,1);read(s,x,0);
        \\log.push(run(s,x,400),s.n);
        \\Object.defineProperty(x,"x",{get(){log.push(this===x,s.n);return 7}});
        \\log.push(run(s,x,2),s.n);
        \\log.join()
    , "projected-returns-skip.js");
    try std.testing.expectEqualStrings("164000,804,true,806,true,808,1628,808", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.literal_returns > 300);
    try std.testing.expect(vm.stats.ssa_literals == 0);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA polymorphic path reuse reloads slots after alias writes and exits before a replaced getter" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function first(o){return o.a}
        \\function next(s,o,alias,value){
        \\  const a=first(o);s.n++;alias.x=value;
        \\  return a+o.b+o.x
        \\}
        \\function run(s,o,p,v,n){let last;for(let i=0;i<n;i++)last=next(s,o,p,v);return last}
        \\const common={a:2,b:3},p={x:4},q={x:7};
        \\Object.setPrototypeOf(p,common);Object.setPrototypeOf(q,common);
        \\const a={t:1},b={k:1},s={n:0},log=[];
        \\Object.setPrototypeOf(a,p);Object.setPrototypeOf(b,q);
        \\next(s,a,p,5);next(s,b,q,9);
        \\log.push(run(s,a,p,10,210),run(s,b,q,20,210));
        \\common.b=14;
        \\log.push(run(s,a,p,25,1),run(s,b,p,18,1));
        \\Object.setPrototypeOf(a,q);
        \\log.push(run(s,a,p,33,1));
        \\Object.defineProperty(common,"b",{get(){log.push("get",this===b,s.n,q.x);return 1}});
        \\log.push(run(s,b,q,15,1),s.n);
        \\log.join()
    , "polymorphic-path-reuse.js");
    try std.testing.expectEqualStrings("15,25,41,36,36,get,true,426,15,18,426", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA dynamic keys reuse guarded own values and resume before key conversion" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function lookup(o,k,t){t.n++;const x=o[k];return x+o[k]}
        \\function read(o,k,t){return lookup(o,k,t)+1}
        \\const o={a:2,b:7},t={n:0},log=[];
        \\const key={[Symbol.toPrimitive](hint){log.push(hint,t.n);return "a"}};
        \\const keys=["a","b",key];
        \\let result;
        \\for(let i=0;i<=700;i++)result=read(o,keys[i===700?2:i&1],t);
        \\log.push(result);
        \\const stop={toString(){log.push("stop",t.n);throw 42}};
        \\try{read(o,stop,t)}catch(e){log.push(e)}
        \\Object.defineProperty(o,"a",{get(){log.push("get",t.n);return 4}});
        \\log.push(read(o,"a",t),read([9],0,t));
        \\const p=new Proxy(o,{get(o,k){log.push("proxy",k,t.n);return 8}});
        \\log.push(read(p,"b",t));
        \\try{read(null,key,t)}catch(e){log.push(e.name)}
        \\const symbol=Symbol();
        \\log.push(read({[symbol]:3},symbol,t),t.n);
        \\log.join()
    , "dynamic-keys-reuse.js");
    try std.testing.expectEqualStrings("string,701,string,701,5,stop,702,42,get,703,get,703,9,19,proxy,b,705,proxy,b,705,17,TypeError,7,707", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.loads_removed > 0);
    try std.testing.expect(vm.stats.runtime_key_hits > 200);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA dynamic keys invalidate on a possible aliasing store and reload after a full collection" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function pair(o,k,p,n,b){
        \\  const x=o[k];
        \\  if(b)p.a=n;
        \\  return x*100+o[k];
        \\}
        \\const a={a:2,b:5,c:0,d:0,e:0},p={a:3,b:7,c:0,d:0,e:0},keys=["a","b"];
        \\function wrapped(o,k,p,n,b){return pair(o,k,p,n,b)+0}
        \\function drive(o,k,p,n,b,count){
        \\  let r;
        \\  for(let i=0;i<count;i++)r=wrapped(o,count>1?keys[i&1]:k,p,n,count>1?i%3>0:b);
        \\  return r;
        \\}
        \\drive(a,null,p,20,false,450);
        \\drive(a,keys[0],a,9,true,1)
    , "alias.js");
    try std.testing.expectEqual(209, warm.asNum());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    const before = vm.stats.inline_bailouts;
    try vm.collect();
    const value = try vm.eval(
        \\[drive(a,keys[0],a,11,true,1),drive(a,keys[1],a,70,true,1),
        \\ drive(a,keys[0],p,6,true,1),drive(a,keys[0],a,18,false,1)].join()
    , "alias-after-gc.js");
    try std.testing.expectEqualStrings("911,505,7070,7070", value.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > before);
}

test "SSA sibling receivers share a guarded prototype and exit at the new getter or method" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\const log=[],o={n:0};
        \\function Node(x,next,peer){this.x=x;this.next=next;this.peer=peer}
        \\const root={more(){return this.next},read(){return this.x}};
        \\Node.prototype=Object.create(root);
        \\const peer=new Node(4,null,null);
        \\const b=new Node(3,null,peer),a=new Node(2,b,peer);
        \\function sum(o,p){
        \\  let total=0;
        \\  while(p!==null){
        \\    o.n++;
        \\    const next=p.more();
        \\    total+=p.peer.read()+p.read();
        \\    p=next;
        \\  }
        \\  return total;
        \\}
        \\function run(o,p){return sum(o,p)}
        \\let result=0;
        \\for(let j=0;j<450;j++)result=run(o,a);
        \\log.push(result,o.n);
        \\const alt={get read(){log.push("getter",this.x,o.n);return function(){return this.x*3}}};
        \\const late=new Node(7,null,null);
        \\Object.setPrototypeOf(late,alt);b.peer=late;
        \\log.push(run(o,a),o.n);
        \\b.peer=peer;
        \\root.read=function(){log.push("call",this.x,o.n);return this.x*2};
        \\log.push(run(o,null),run(o,a),o.n);
        \\log.join()
    , "sibling-receivers-share.js");
    try std.testing.expectEqualStrings("13,900,getter,7,902,30,902,call,4,903,call,2,903,call,4,904,call,3,904,0,26,904", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.hoisted >= 4);
    try std.testing.expect(vm.stats.inline_bailouts >= 1);
}

test "SSA dominating receiver shapes suggest a checked loop prototype without authorizing a load" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\const log=[];
        \\function Counter(x){this.x=x;this.starts=0;this.visits=0}
        \\Counter.prototype.read=function(){return this.x};
        \\function walk(o,p){
        \\  o.starts++;
        \\  let s=0;
        \\  while(p!=null){o.visits++;s+=p.item.read();p=p.next}
        \\  return s;
        \\}
        \\function run(o,p){return walk(o,p)}
        \\const a=new Counter(2),b=new Counter(3),c=new Counter(5);
        \\const list={item:b,next:{item:c,next:null}};
        \\let total;
        \\for(let i=0;i<430;i++)total=run(a,list);
        \\log.push(total,a.starts,a.visits);
        \\const alternate={get read(){log.push("get",this.x,a.visits);return function(){return this.x*3}}};
        \\Object.setPrototypeOf(c,alternate);
        \\log.push(run(a,list),a.starts,a.visits);
        \\Object.setPrototypeOf(c,Counter.prototype);
        \\Object.setPrototypeOf(a,alternate);
        \\log.push(run(a,null),a.starts,a.visits,run(a,list),a.starts,a.visits);
        \\log.join()
    , "dominating-receiver-shapes.js");
    try std.testing.expectEqualStrings("8,430,860,get,5,862,18,431,862,0,432,862,8,433,864", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.hoisted >= 2);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
}

test "SSA revision indexed inherited slots check the full shape and reload mutable values" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function read(s,o){s.n=Math.max(0,s.n+1);return o.key+o.x}
        \\function run(s,o,n){let z=0;for(let i=0;i<n;i++)z+=read(s,o);return z}
        \\const s={n:0},log=[];
        \\const pp=[{key:3},{key:5},{key:8},{key:13}];
        \\const list=pp.map((p,i)=>Object.setPrototypeOf({x:i+1},p));
        \\for(const o of list)read(s,o);
        \\for(const o of list)log.push(run(s,o,160));
        \\pp[2].key=20;log.push(run(s,list[2],1));
        \\const odd={x:1,extra:0};
        \\Object.setPrototypeOf(odd,pp[0]);odd.key=31;
        \\log.push(run(s,odd,1));
        \\delete odd.key;log.push(run(s,odd,1));
        \\Object.defineProperty(pp[0],"key",{get(){log.push(s.n,this===list[0]);return 50}});
        \\log.push(run(s,list[0],1));
        \\Object.setPrototypeOf(list[1],null);log.push(run(s,list[1],1),s.n);
        \\log.join()
    , "revision-indexed-method.js");
    try std.testing.expectEqualStrings("640,1120,1760,2720,23,32,4,648,true,51,NaN,649", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 500);
    try std.testing.expect(vm.stats.ssa.path_tables > 0);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA shape indexed inherited slots reject a matching shape with a different prototype" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function read(s,o){s.n=Math.max(0,s.n+1);return o.key+o.x}
        \\function run(s,o,n){let z=0;for(let i=0;i<n;i++)z+=read(s,o);return z}
        \\const s={n:0},log=[],p={key:7};
        \\const list=[{x:1},{x:2,y:1},{x:3,y:1,z:1},{x:4,y:1,z:1,w:0}];
        \\for(const o of list){Object.setPrototypeOf(o,p);read(s,o)}
        \\for(const o of list)log.push(run(s,o,160));
        \\p.key=11;log.push(run(s,list[3],1));
        \\Object.setPrototypeOf(list[2],{key:18});
        \\log.push(run(s,list[2],1),s.n);
        \\log.join()
    , "shape-indexed-method.js");
    try std.testing.expectEqualStrings("1280,1440,1600,1760,15,21,646", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 500);
    try std.testing.expect(vm.stats.ssa.path_tables > 0);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA old receivers skip barriers for tagged numbers and singletons without hiding later references" {
    if (!bc.supported) return error.SkipZigTest;
    const Object = @import("heap.zig").Object;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const owner = try vm.eval(
        \\function save(b,v,w){
        \\  b.n=Math.max(0,b.n+1);
        \\  b.flag=b.n>0;
        \\  b.missing=undefined;
        \\  b.nil=null;
        \\  b.first=v;
        \\  b.again=v;
        \\  b.last=w;
        \\  return b.n;
        \\}
        \\function run(b,v,w,n){let r;for(let i=0;i<n;i++)r=save(b,v,w);return r}
        \\const box={n:0,flag:false,missing:0,nil:0,first:0,again:0,last:0};
        \\run(box,1,3,400);
        \\box
    , "old-fields.js");
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try vm.collect();
    try std.testing.expect(Object.from(owner).flags.clean);
    const hits = vm.stats.ssa_hits;
    const exits = vm.stats.inline_bailouts;
    const value = try vm.eval(
        \\run(box,-4.5,NaN,1);
        \\run(box,true,false,1);
        \\run(box,null,undefined,1)
    , "old-immediates.js");
    try std.testing.expectEqual(403, value.asNum());
    try std.testing.expect(vm.stats.ssa_hits >= hits + 3);
    try std.testing.expectEqual(exits, vm.stats.inline_bailouts);
    try std.testing.expect(Object.from(owner).flags.clean);
    _ = try vm.eval("run(box,0,{x:42},1)", "old-reference.js");
    try std.testing.expect(!Object.from(owner).flags.clean);
    try std.testing.expectEqual(exits, vm.stats.inline_bailouts);
    try vm.requestCollection(true);
    try vm.requestCollection(true);
    const answer = try vm.eval("[box.n,box.flag,box.missing===undefined,box.nil===null,box.first,box.again,box.last.x].join()", "old-alias.js");
    try std.testing.expectEqualStrings("404,true,true,true,0,0,42", answer.bytes());
}

test "SSA enrollment preserves spilled values through overflow and later getter recovery" {
    if (!bc.supported) return error.SkipZigTest;
    const Object = @import("heap.zig").Object;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const owner = try vm.eval(
        \\function publish(b,d,v,last){
        \\  const a=d.a,c=d.c,e=d.e,f=d.f,g=d.g,h=d.h,i=d.i,j=d.j,k=d.k,l=d.l,m=d.m,n=d.n;
        \\  b.count=Math.max(0,b.count+1);
        \\  b.child=v;
        \\  b.same=v;
        \\  return a+c+e+f+g+h+i+j+k+l+m+n+b.child.x+last.y;
        \\}
        \\function run(b,d,v,last,n){let r;for(let i=0;i<n;i++)r=publish(b,d,v,last);return r}
        \\const box={count:0,child:null,same:null},data={a:1,c:2,e:3,f:4,g:5,h:6,i:7,j:8,k:9,l:10,m:11,n:12};
        \\const last={y:3};
        \\run(box,data,{x:5},last,400);
        \\box
    , "old-live-fields.js");
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try vm.collect();
    try std.testing.expect(Object.from(owner).flags.clean);
    const set = vm.realm.remembered;
    const hits = vm.stats.ssa_hits;
    const exits = vm.stats.inline_bailouts;
    // Reject growth of the remembered set alone. The collector still
    // has its normal allocator and must handle overflow on a minor GC.
    var fail = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    set.deinit();
    set.* = .{ .allocator = fail.allocator() };
    defer set.allocator = std.testing.allocator;
    const result = try vm.eval("run(box,data,{x:23},last,1)", "old-overflow.js");
    try std.testing.expectEqual(104, result.asNum());
    try std.testing.expect(vm.stats.ssa_hits > hits);
    try std.testing.expectEqual(exits, vm.stats.inline_bailouts);
    try std.testing.expect(set.overflow);
    try std.testing.expect(!Object.from(owner).flags.clean);
    set.allocator = std.testing.allocator;
    try vm.requestCollection(true);
    try vm.requestCollection(true);
    try std.testing.expect(!set.overflow);
    try std.testing.expectEqual(23, (try vm.eval("box.same.x", "survived.js")).asNum());
    try vm.collect();
    try std.testing.expect(Object.from(owner).flags.clean);
    const observed = try vm.eval(
        \\let reads=0;
        \\let total=run(box,data,{x:32},{get y(){reads++;return box.count}},1);
        \\[total,box.count,box.child.x,box.child===box.same,reads].join()
    , "old-getter.js");
    try std.testing.expectEqualStrings("512,402,32,true,1", observed.bytes());
    try std.testing.expect(vm.stats.inline_bailouts > exits);
    try vm.requestCollection(true);
    try std.testing.expectEqual(32, (try vm.eval("box.child.x", "second-minor.js")).asNum());
}

test "SSA growing property feedback refreshes a sparse miss and bounds polymorphic retries" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const closure = try vm.eval(
        \\function step(s,r){s.n=Math.max(0,s.n+1);return r.x+s.n}
        \\function run(s,r,n){let result;for(let i=0;i<n;i++)result=step(s,r);return result}
        \\const s={n:0},a={x:1},b={before:0,x:2},c=Object.create({x:3}),d={x:4,y:0};
        \\run(s,a,400);
        \\run
    , "training-shape.js");
    try std.testing.expect(vm.stats.ssa_hits > 300);
    const code = @import("heap.zig").Object.from(closure).functionCode().?;
    const exits = vm.stats.inline_bailouts;
    const first = try vm.eval("run(s,b,1);run(s,a,100);run(s,b,1)", "second-shape.js");
    try std.testing.expectEqual(504, first.asNum());
    try std.testing.expectEqual(exits + 1, vm.stats.inline_bailouts);
    try std.testing.expectEqual(1, code.inline_retry.?.widened);
    try vm.collect();
    const second = try vm.eval("run(s,c,1);run(s,b,100);run(s,c,1)", "inherited-shape.js");
    try std.testing.expectEqual(607, second.asNum());
    try std.testing.expectEqual(exits + 2, vm.stats.inline_bailouts);
    try std.testing.expectEqual(2, code.inline_retry.?.widened);
    const last = try vm.eval("run(s,d,1);run(s,a,100);run(s,d,1)", "limit-shape.js");
    try std.testing.expectEqual(710, last.asNum());
    try std.testing.expectEqual(2, code.inline_retry.?.widened);
    try std.testing.expectEqual(0, vm.stats.ssa_disabled);
}

test "SSA checked caller receiver forwards the live owner and retries a replaced field only once" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function read(s){s.reads++;return this.owner.total+this.owner.total}
        \\function dispatch(s,node){this.total+=2;return node.read(s)+this.total}
        \\function run(root,node,s,n){let t;for(let i=0;i<n;++i)t=root.dispatch(s,node);return t}
        \\let root={total:0,dispatch},other={total:25,dispatch},node={owner:root,read},s={reads:0},log=[];
        \\log.push(run(root,node,s,400),s.reads);
        \\node.owner=other;
        \\log.push(run(root,node,s,1),s.reads,root.total);
        \\node.owner={get total(){log.push(s.reads);return 5}};
        \\log.push(run(root,node,s,1),s.reads);
        \\node.owner=null;
        \\try{run(root,node,s,1)}catch(e){log.push(e.name,s.reads,root.total)}
        \\node.owner=other;
        \\log.push(run(root,node,s,200),s.reads);
        \\log.join()
    , "checked-caller-receiver.js");
    try std.testing.expectEqualStrings("2400,400,852,401,802,402,402,814,402,TypeError,403,806,1256,603", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 500);
    try std.testing.expect(vm.stats.ssa.loads_removed >= 6);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
    try std.testing.expect(vm.stats.ssa_retrains > 0);
}

test "SSA constructor literal uses pre-overwrite inputs and preserves one shared child after a setter exit" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function Box(v,parent){this.v=v;this.data={entry:this.v};this.copy=this.data;this.v=0;this.parent=parent}
        \\function build(s,v){s.n++;let o=new Box(v,s);s.last=o;return o.data}
        \\function batch(s,v,n){let t;for(let i=0;i<n;++i)t=build(s,v);return t}
        \\let s={n:0,last:null},a={x:5},b={x:9},log=[];
        \\let first=batch(s,a,400);
        \\log.push(first.entry===a,first===s.last.copy,s.n,s.last.v,s.last.parent===s);
        \\let next=batch(s,b,1);
        \\log.push(next.entry===b,next===s.last.copy,next!==first,first.entry.x,s.n);
        \\Object.defineProperty(Box.prototype,"copy",{configurable:true,set(v){log.push(this.v.x,s.n,v===this.data);this.observed=v}});
        \\let last=batch(s,a,1);
        \\log.push(last===s.last.observed,s.n,s.last.v);
        \\Object.defineProperty(Box.prototype,"v",{set(v){log.push(v.x,s.n);throw 73}});
        \\try{batch(s,b,1)}catch(e){log.push(e,s.n,last===s.last.data)}
        \\log.join()
    , "constructor-literal-uses.js");
    try std.testing.expectEqualStrings("true,true,400,0,true,true,true,true,5,401,5,402,true,true,402,0,9,403,73,403,true", result.bytes());
    try std.testing.expect(vm.stats.ssa_constructors > 300);
    try std.testing.expect(vm.stats.ssa_constructors == vm.stats.ssa_literals);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
}

test "SSA constructor array literals capture arguments once and never alias another allocation" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function Record(x,y){let a=[x,y,x];this.items=a;this.other=a}
        \\function pack(s,x,y){s.n++;let v=new Record(x,y);s.v=v;return v.items}
        \\function batch(s,x,n){let v;for(let i=0;i<n;i++)v=pack(s,x,i);return v}
        \\let s={v:null,n:0},v={id:6},log=[],a=batch(s,v,400);
        \\log.push(a===s.v.other,a[0]===a[2],a[1],s.n);
        \\let b=batch(s,v,1);
        \\log.push(a!==b,a[1],b[1],b[2].id,s.n);
        \\Object.defineProperty(Record.prototype,"items",{set(x){throw x}});
        \\try{batch(s,v,1)}catch(e){log.push(e[0]===v,e[1],s.n,b===s.v.items)}
        \\log.join()
    , "constructor-array-literals.js");
    try std.testing.expectEqualStrings("true,true,399,400,true,399,0,6,401,true,0,402,true", result.bytes());
    try std.testing.expect(vm.stats.ssa_constructors > 300);
    try std.testing.expect(vm.stats.ssa_constructors == vm.stats.ssa_literals);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA constructor literal rejects a self reference or coercion before publication" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function Owner(){this.box={link:this}}
        \\function Coerce(){this.box={};this.y=+this.box}
        \\function make(s){s.visits++;return new Owner}
        \\function num(s){s.visits++;return new Coerce}
        \\function batch(s,n){let a,b;for(let i=0;i<n;i++){a=make(s);b=num(s)}return [a.box.link===a,Number.isNaN(b.y),s.visits]}
        \\let s={visits:0};
        \\batch(s,400).join()
    , "constructor-literal-rejects.js");
    try std.testing.expectEqualStrings("true,true,800", result.bytes());
    try std.testing.expect(vm.stats.ssa_constructors == 0);
}

test "SSA direct constructors with nested literals preserve operands on getter and delegation misses" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function Pair(x){this.pair=[x,x];this.alias=this.pair}
        \\function Wrapped(){this.init.apply(this,arguments)}
        \\Wrapped.prototype.init=function(v){this.point={v:v}};
        \\let events=[], item={name:"one"}, saved, count=0;
        \\for(let i=0;i<600;i++){
        \\  if(i===598) Object.defineProperty(Pair.prototype,"pair",{set(x){events.push(x.length,x[0]===item);this.kept=x},get(){return this.kept}});
        \\  if(i===599) Wrapped.prototype.init=function(v){this.point={v:"other"};events.push(v.name)};
        \\  let p=new Pair((count++,item)), w=new Wrapped((count++,item));
        \\  if(i>597) events.push(p.alias[0].name,p.alias===p.pair,p.alias!==saved,w.point.v===item);
        \\  saved=p.pair;
        \\}
        \\events.push(count);
        \\events.join()
    , "direct-constructors-with.js");
    try std.testing.expectEqualStrings("2,true,one,true,true,true,2,true,one,one,true,true,false,1200", result.bytes());
    try std.testing.expect(vm.stats.ssa_constructors > 1000);
    try std.testing.expect(vm.stats.ssa_constructors == vm.stats.ssa_literals);
    try std.testing.expect(vm.stats.forwarded_constructors > 500);
}

test "SSA constructor validation reloads live initializer and apply slots after a partial cache refresh" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function Point(){this.start.apply(this,arguments)}
        \\function begin(x){this.x=x;this.y=x+1}
        \\Point.prototype.start=begin;
        \\function other(x){this.y=3*x}
        \\let events=[],hits=0,prior;
        \\function make(x){return new Point(x)}
        \\for(let i=0;i<650;i++) prior=make(i);
        \\events.push(prior.x,prior.y);
        \\Point.prototype.start=other;
        \\events.push(make(7).y,make(8).y);
        \\Point.prototype.start=begin;
        \\events.push(make(9).y);
        \\const original=Function.prototype.apply;
        \\Function.prototype.apply=function(self,args){hits++;self.y=args[0]+10};
        \\let a=make(4),b=make(5);
        \\Function.prototype.apply=original;
        \\events.push(hits,a.y,b.y,make(10).y);
        \\begin.apply=function(self,args){hits++;self.y=args[0]-1};
        \\events.push(make(8).y,hits);
        \\delete begin.apply;
        \\let root=Object.create(null);
        \\Object.setPrototypeOf(Point.prototype,root);
        \\events.push(make(3).x,make(4).y);
        \\Object.defineProperty(root,"x",{set(v){events.push("set",v);this.v=v},configurable:true});
        \\let c=make(35);
        \\events.push(c.v,c.y);
        \\delete root.x;
        \\events.push(make(1).x);
        \\Object.setPrototypeOf(root,{set y(value){events.push("parent",value);throw this.x}});
        \\try{make(88)}catch(e){events.push(e)}
        \\Point.prototype={start:begin};
        \\events.push(make(10).y,prior instanceof Point);
        \\events.join()
    , "constructor-validation-reloads.js");
    try std.testing.expectEqualStrings("649,650,21,24,10,2,14,15,11,7,3,3,5,set,35,35,36,1,parent,89,88,11,false", result.bytes());
    try std.testing.expect(vm.stats.ssa_constructors > 550);
    try std.testing.expect(vm.stats.forwarded_constructors > 600);
}

test "SSA contiguous constructor inputs use the live prototype and resume at an inherited setter" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function Row(a,b,c){this.x=a;this.y=b;this.z=c}
        \\function make(state,n){
        \\  state.n++;
        \\  const row=new Row(n+1,n+2,n+3);
        \\  state.ref=row;
        \\  return row.x+row.y+row.z;
        \\}
        \\function run(s,n){let r;for(let i=0;i<n;++i)r=make(s,i);return r}
        \\const log=[],s={n:0,ref:null};
        \\log.push(run(s,400),s.ref.z);
        \\const first=s.ref;
        \\Row.prototype={live:true};
        \\log.push(run(s,1),s.ref.live,first===s.ref);
        \\Object.defineProperty(Row.prototype,"y",{set(v){log.push(s.n,v,this.x);this.store=v},get(){return this.store*3}});
        \\log.push(run(s,1),s.n,s.ref.z);
        \\log.join()
    , "contiguous-constructor-inputs.js");
    try std.testing.expectEqualStrings("1203,402,6,true,false,402,2,1,10,402,3", result.bytes());
    try std.testing.expect(vm.stats.ssa_constructors > 300);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA forwarded constructor guards cover own and inherited apply accessors after warmup" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function Pixel(){this.set.apply(this,arguments)}
        \\function init(v){this.x=v;this.y=v+1}
        \\Pixel.prototype.set=init;
        \\function make(n){return new Pixel(n)}
        \\function loop(k){let p;for(let i=0;i<k;i++)p=make(i);return p.x+p.y}
        \\const log=[loop(400)],apply=Function.prototype.apply;
        \\Object.defineProperty(init,"apply",{configurable:true,get(){log.push("own");return apply}});
        \\log.push(loop(1));
        \\delete init.apply;
        \\log.push(loop(20));
        \\Object.defineProperty(Function.prototype,"apply",{configurable:true,get(){log.push("proto");return apply}});
        \\log.push(loop(1));
        \\Object.defineProperty(Function.prototype,"apply",{configurable:true,value:apply,writable:true});
        \\log.push(loop(20));
        \\log.join()
    , "forwarded-constructor-guards.js");
    try std.testing.expectEqualStrings("799,own,1,39,proto,1,39", result.bytes());
    try std.testing.expect(vm.stats.ssa_constructors > 300);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA transition chains guard prototypes before creating fields and preserve the last store on failure" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function Cell(x){this.x=x}
        \\function make(x,p,s){
        \\  const c=new Cell(x);
        \\  c.first=p;
        \\  s.calls=Math.max(0,s.calls+1);
        \\  c.next=x+1;
        \\  c.end=s;
        \\  return c;
        \\}
        \\function run(x,p,s,n){let r;for(let i=0;i<n;i++)r=make(x,p,s);return r}
        \\const s={calls:0},p={v:10},log=[];
        \\const a=run(1,p,s,400);
        \\log.push(a.x,a.first.v,a.next,a.end===s,s.calls);
        \\const b=run(3.5,{v:5},s,1);
        \\log.push(b.x,b.first.v,b.next,b.end===s,s.calls);
        \\Object.defineProperty(Cell.prototype,"next",{set(v){log.push(s.calls,this.x,this.first.v,v);throw this}});
        \\try{run(7,p,s,1)}catch(c){log.push(c.first===p,"end" in c,s.calls)}
        \\log.join()
    , "transition-chains-guard.js");
    try std.testing.expectEqualStrings("1,10,2,true,400,3.5,5,4.5,true,401,402,7,10,8,true,false,402", result.bytes());
    try std.testing.expect(vm.stats.ssa_transitions > 900);
    try std.testing.expect(vm.stats.ssa.guards_removed >= 9);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA joins recover stored field values from either receiver and reject an aliasing write" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function swap(p,q,on,y) {
        \\  let o;
        \\  if(on){p.x=y;o=p}
        \\  else {q.x=y+10;o=q}
        \\  return o.x+Math.max(0,o.x);
        \\}
        \\function update(o,other,on){
        \\  const v=o.x;
        \\  if(on)o.x=Math.max(0,v+1);
        \\  else other.x=v+2;
        \\  return o.x;
        \\}
        \\function one(p,q,flag,y,n){let x;for(let i=0;i<n;i++)x=swap(p,q,flag,y);return x}
        \\function two(p,q,flag,n){let x;for(let i=0;i<n;i++)x=update(p,q,flag);return x}
        \\const p={x:1},q={y:2,x:3},log=[];
        \\for(let j=0;j<4;j++){one(p,q,j===0,3,1);two(p,q,j===1,1)}
        \\log.push(one(p,q,true,4,400),one(p,q,false,7,1),p.x,q.x);
        \\log.push(two(p,q,true,400),two(p,q,false,1),q.x,two(p,p,false,1));
        \\Object.defineProperty(q,"x",{get(){log.push("read");return 31},set(v){log.push("write",v)}});
        \\log.push(one(p,q,false,5,1),p.x);
        \\log.join()
    , "joins-recover-stored.js");
    try std.testing.expectEqualStrings("8,34,4,17,404,404,406,406,write,15,read,read,62,406", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 650);
    try std.testing.expect(vm.stats.ssa.loads_removed >= 2);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA cold constructor split keeps the incremented input through a throwing inherited setter" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function Box(n){this.x=arguments[0]*3}
        \\function make(o,on){
        \\  o.calls++;
        \\  if (on) return new Box(++o.built).x;
        \\  return Math.abs(o.calls);
        \\}
        \\function test(o,on){return make(o,on)+1}
        \\const o={calls:0,built:0},log=[test(o,true)];
        \\for(let i=0;i<400;i++)test(o,false);
        \\log.push(test(o,true),o.calls,o.built);
        \\Object.defineProperty(Box.prototype,"x",{set(v){log.push("set",v,o.calls,o.built);throw 47}});
        \\try{test(o,true)}catch(e){log.push(e,o.calls,o.built)}
        \\log.join()
    , "cold-constructor-split.js");
    try std.testing.expectEqualStrings("4,7,402,2,set,9,403,3,47,403,3", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.inline_bailouts == 2);
}

test "SSA destructured fields forward through defaults and resume at each original nullish check" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function take(s,o){ s.n++;const {x,y:{z=8}}=o;return x+z+o.x }
        \\function run(s,o,count){let x;for(let j=0;j<count;j++)x=take(s,o);return x}
        \\let s={n:0},o={x:3,y:{z:2}},log=[];
        \\log.push(run(s,o,400),s.n);
        \\o.y.z=undefined;log.push(run(s,o,1),s.n);
        \\o.y=null;
        \\try{run(s,o,1)}catch(e){log.push(e.name,s.n)}
        \\let i=0;
        \\Object.defineProperty(o,"x",{get(){log.push("get",s.n);return ++i}});
        \\o.y={z:3};log.push(run(s,o,1),s.n);
        \\try{run(s,null,1)}catch(e){log.push(e.name,s.n)}
        \\log.join()
    , "destructured-fields-forward.js");
    try std.testing.expectEqualStrings("8,400,14,401,TypeError,402,get,403,get,403,6,403,TypeError,404", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.loads_removed > 0);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
}

test "SSA mixed transitions check extensibility and resume after the completed overwrite" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[],s={count:0},p={score:3};
        \\function Row(n){this.tag=n}
        \\Row.prototype=p;
        \\function adjust(o,s,a){
        \\    "use strict";
        \\    for(let i=0;i<2;i++)s.count+=i;
        \\    let prev=o.score;
        \\    o.score=a;
        \\    o.done=s.count;
        \\    return prev+o.done+o.score.v;
        \\}
        \\function batch(o,s,a){return adjust(o,s,a)}
        \\let sum=0;
        \\for(let i=0;i<460;i++){
        \\    let o=new Row(i);
        \\    if(i&1)o.score=5;
        \\    sum+=batch(o,s,{v:i});
        \\}
        \\log.push(sum,s.count);
        \\let frozen=new Row(3);
        \\frozen.score=5;
        \\Object.preventExtensions(frozen);
        \\try{batch(frozen,s,{v:7})}catch(e){log.push(e instanceof TypeError,frozen.score.v,s.count,"done" in frozen)}
        \\Object.defineProperty(p,"score",{get(){log.push("get",this.tag);return 4},set(v){log.push("set",this.tag,v.v,s.count);throw 31}});
        \\let last=new Row(9);
        \\try{batch(last,s,{v:11})}catch(e){log.push(e,s.count,"done" in last)}
        \\log.join()
    , "mixed-transitions-check.js");
    try std.testing.expectEqualStrings("213440,460,true,7,461,false,get,9,set,9,11,462,31,462,false", result.bytes());
    try std.testing.expect(vm.stats.ssa_transitions > 550);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA transition feedback selects an inline that handles both missing and existing fields" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[],s={calls:0};
        \\function assign(r,s,v){s.calls++;r.x=v;return r.x+s.calls}
        \\function call(r,s,v){return assign(r,s,v)}
        \\let sum=0;
        \\for(let i=0;i<480;i++)sum+=call(i&1?{k:i}:{k:i,x:0},s,i);
        \\log.push(s.calls,sum);
        \\let target={k:3};
        \\Object.defineProperty(Object.prototype,"x",{set(v){log.push("set",v,s.calls);throw 17},configurable:true});
        \\try{call(target,s,13)}catch(e){log.push(e,s.calls)}
        \\delete Object.prototype.x;
        \\log.join()
    , "transition-feedback-selects.js");
    try std.testing.expectEqualStrings("480,230400,set,13,481,17,481", result.bytes());
    try std.testing.expect(vm.stats.ssa_transitions >= 200);
    try std.testing.expect(vm.stats.ssa_hits > 400);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA object spread resumes with the evaluated source and empty target" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[],s={calls:0,saved:null},src={a:20,b:22};
        \\function clone(src,s){
        \\    s.calls++;
        \\    const o={...src};
        \\    s.saved=o;
        \\    return o.a+o.b;
        \\}
        \\function run(src,s){return clone(src,s)}
        \\for(let i=0;i<430;i++)run(src,s);
        \\let old=s.saved;
        \\log.push(run(src,s),s.saved!==old,s.saved!==src,s.calls);
        \\let key=Symbol();
        \\const late={get a(){log.push("get",s.calls);return 5},b:7,[key]:93};
        \\log.push(run(late,s),s.saved[key],Object.keys(s.saved).join(":"));
        \\let keep=s.saved;
        \\try{run({get a(){throw 91},b:2},s)}catch(e){log.push(e,s.calls,s.saved===keep)}
        \\let proxy=new Proxy(src,{ownKeys(o){log.push("keys",s.calls);return ["b","a"]}});
        \\log.push(run(proxy,s),Object.keys(s.saved).join(":"),s.calls);
        \\log.join()
    , "object-spread-resumes.js");
    try std.testing.expectEqualStrings("42,true,true,431,get,432,12,93,a:b,91,433,true,keys,434,42,b:a,434", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.record_copies >= 431);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA assign checks inherited permissions and preserves preceding effects on fallback" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[],s={calls:0,saved:null},src={x:20,y:22};
        \\function clone(src,s){
        \\    s.calls++;
        \\    const dst=Object.assign({},src);
        \\    s.saved=dst;
        \\    return dst.x+dst.y;
        \\}
        \\function run(src,s){return clone(src,s)}
        \\for(let i=0;i<430;i++)run(src,s);
        \\const prev=s.saved;
        \\log.push(run(src,s),s.saved!==prev,s.saved!==src,s.calls);
        \\Object.defineProperty(Object.prototype,"y",{configurable:true,set(v){
        \\    log.push("setter",v,this.x,s.calls);
        \\    Object.defineProperty(this,"y",{value:v+1});
        \\}});
        \\log.push(run(src,s),s.calls);
        \\delete Object.prototype.y;
        \\let keep=s.saved;
        \\try{run({x:3,get y(){log.push("get",s.calls);throw 9}},s)}
        \\catch(e){log.push(e,s.saved===keep)}
        \\const original=Object.assign;
        \\Object.assign=function(dst,o){
        \\    log.push(this===Object,s.calls,Object.keys(dst).length,o===src);
        \\    return {x:1,y:2};
        \\};
        \\log.push(run(src,s),s.calls);
        \\Object.assign=original;
        \\log.join()
    , "assign-checks-inherited.js");
    try std.testing.expectEqualStrings("42,true,true,431,setter,22,20,432,43,432,get,433,9,true,true,434,0,true,3,434", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.record_copies >= 431);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA assign proof checks source layout and prototype permission changes independently" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[],s={n:0},src={a:10,b:2};
        \\function assign(src,s){s.n++;return Object.assign({},src)}
        \\function run(src,s){return assign(src,s)}
        \\for(let i=0;i<420;i++)run(src,s);
        \\Object.defineProperty(Object.prototype,"c",{value:7,writable:false,configurable:true});
        \\try{run({a:1,c:2},s)}catch(e){log.push(e.name,s.n)}
        \\delete Object.prototype.c;
        \\Object.defineProperty(src,"b",{enumerable:false});
        \\log.push(Object.keys(run(src,s)).join(":"),s.n);
        \\Object.defineProperty(Object.prototype,"a",{value:8,writable:false,configurable:true});
        \\try{run(src,s)}catch(e){log.push(e.name,s.n)}
        \\delete Object.prototype.a;
        \\log.push(run(src,s).a,s.n);
        \\log.join()
    , "assign-proof-checks.js");
    try std.testing.expectEqualStrings("TypeError,421,a,422,TypeError,423,10,424", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.record_copies >= 420);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA descriptor writes recheck relocated attributes and recover once for a setter or strict error" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[],s={calls:0},o={x:0,y:2,z:3};
        \\Object.defineProperty(o,"z",{writable:false,configurable:false});
        \\function store(obj,v,s){
        \\    "use strict";
        \\    ++s.calls;
        \\    obj.x=v;
        \\    const copy={...obj};
        \\    return copy.x+obj.x+copy.y;
        \\}
        \\function run(obj,v,s){return store(obj,v,s)}
        \\for(let i=0;i<430;i++)run(o,i,s);
        \\delete o.x;o.x=0;
        \\log.push(run(o,17,s),o.x,o.y,s.calls);
        \\let ref={a:23};
        \\Object.defineProperty(o,"x",{get(){log.push("get");return 8},set(v){log.push("set",v.a,s.calls)}});
        \\log.push(run(o,ref,s),s.calls);
        \\Object.defineProperty(o,"x",{value:42,writable:false});
        \\try{run(o,9,s)}catch(e){log.push(e.name,s.calls,o.x)}
        \\log.join()
    , "descriptor-writes-recheck.js");
    try std.testing.expectEqualStrings("36,17,2,431,set,23,432,get,get,18,432,TypeError,433,42", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 350);
    try std.testing.expect(vm.stats.dictionary_writes > 400);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
}

test "SSA descriptor writes through a loop alias invalidate exact loads across a join" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[],s={calls:0},obj={x:0,a:2};
        \\Object.defineProperty(obj,"a",{configurable:false});
        \\function update(p,q,n,s){
        \\    let sum=0;
        \\    for(let i=0;i<n;i++){
        \\        ++s.calls;
        \\        sum+=p.x;
        \\        if(i&1)q.x=i;
        \\        sum+=p.x;
        \\    }
        \\    return sum;
        \\}
        \\function run(p,q,n,s){return update(p,q,n,s)}
        \\for(let i=0;i<430;i++){obj.x=0;run(obj,obj,6,s)}
        \\log.push(run(obj,obj,8,s),s.calls,obj.x);
        \\let alt={a:7,x:0};
        \\Object.defineProperty(alt,"a",{configurable:false});
        \\log.push(run(obj,alt,8,s),s.calls,obj.x,alt.a,alt.x);
        \\Object.freeze(alt);
        \\log.push(run(obj,alt,4,s),s.calls,alt.x);
        \\log.join()
    , "descriptor-writes-through.js");
    try std.testing.expectEqualStrings("58,2588,7,112,2596,7,7,7,56,2600,7", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 350);
    try std.testing.expect(vm.stats.dictionary_writes > 1200);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA fresh frozen literal keeps its identity and fields across a late conversion and method replacement" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[],s={calls:0,held:null};
        \\function lock(x,s){
        \\    s.calls++;
        \\    const r=Object.freeze({x:x,y:2});
        \\    s.held=r;
        \\    return r.x+r.y;
        \\}
        \\function run(x,s){return lock(x,s)}
        \\for(let i=0;i<420;i++)run(i,s);
        \\let first=s.held;
        \\log.push(run(8,s),Object.isFrozen(s.held),first===s.held,first.x,s.held.x,s.calls);
        \\let v={valueOf(){log.push(Object.isFrozen(s.held),s.held.x===v,s.calls);return 20}};
        \\log.push(run(v,s),s.calls);
        \\const freeze=Object.freeze;
        \\let changed;
        \\try{
        \\    Object.freeze=function(r){log.push("custom",r.x,s.calls);r.x++;return {x:30,y:r.x}};
        \\    changed=run(7,s);
        \\}finally{Object.freeze=freeze}
        \\log.push(changed,Object.isFrozen(s.held),s.held.y,s.calls);
        \\log.join()
    , "fresh-frozen-literal.js");
    try std.testing.expectEqualStrings("10,true,false,419,8,421,true,true,422,22,422,custom,7,423,38,false,8,423", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa.loads_removed >= 2);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
}

test "SSA fresh sealed literals allow checked writes and resume before a throwing input" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[],s={calls:0,held:null};
        \\function seal(v,s){
        \\    "use strict";
        \\    ++s.calls;
        \\    let p={x:v,y:2},q=Object.seal(p);
        \\    q.x=v+2;
        \\    s.held=p;
        \\    return p.x+q.y;
        \\}
        \\function run(v,s){return seal(v,s)}
        \\for(let i=0;i<430;i++)run(i,s);
        \\log.push(run(3,s),s.calls,s.held.x,Object.isSealed(s.held),Object.isFrozen(s.held));
        \\const before=s.held;
        \\try{run({valueOf(){throw s.calls}},s)}catch(e){log.push(e,before===s.held)}
        \\log.join()
    , "fresh-sealed-literals.js");
    try std.testing.expectEqualStrings("7,431,5,true,false,432,true", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA constant constructor defaults preserve identity and recheck a late inherited setter" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let s={n:0,held:null},log=[];
        \\function Color(r,g,b){this.r=r||0;this.g=g||0;this.b=b||0}
        \\function build(s,x){
        \\    ++s.n;
        \\    const c=new Color(0,0,6);
        \\    s.held=c;
        \\    return c.r+c.g+c.b+x;
        \\}
        \\function run(s,x){return build(s,x)}
        \\for(let i=0;i<440;i++)run(s,1);
        \\const before=s.held;
        \\log.push(run(s,2),Object.is(s.held.r,0),s.held!==before,s.n,before.b);
        \\log.push(run(s,{valueOf(){log.push(s.held.b,s.n);return 5}}));
        \\Object.defineProperty(Color.prototype,"b",{set(v){log.push("set",v,s.n);throw v}});
        \\try{run(s,1)}catch(e){log.push(e,s.n,s.held.b)}
        \\log.join()
    , "constant-constructor-defaults.js");
    try std.testing.expectEqualStrings("8,true,true,441,6,6,442,11,set,6,443,6,443,6", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa_constructors > 300);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
}

test "SSA caller field reuse stops at a possible aliasing constructor store" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\const log=[],s={n:0,last:null};
        \\function Item(x){this.x=x}
        \\function Other(x){this.x=x+30}
        \\const table={inner:{Ctor:Item}};
        \\function build(s,o,f,n){
        \\    let value=new table.inner.Ctor(1);
        \\    const old=value.x;
        \\    o.Ctor=f;
        \\    for(let i=0;i<n;i++){
        \\        ++s.n;
        \\        value=new table.inner.Ctor(i);
        \\        s.last=value;
        \\    }
        \\    return old+value.x;
        \\}
        \\function run(s,o,f,n){return build(s,o,f,n)}
        \\const obj={Ctor:Item};
        \\for(let i=0;i<426;i++)run(s,obj,Item,3);
        \\log.push(run(s,table.inner,Other,2),s.n,s.last.x);
        \\table.inner.Ctor=Item;
        \\let reads=0;
        \\Object.defineProperty(table.inner,"Ctor",{get(){
        \\    if(++reads===2)throw 38;
        \\    return Item;
        \\}});
        \\try{run(s,obj,Item,1)}catch(e){log.push(e,s.n,s.last.x,reads)}
        \\log.join()
    , "caller-field-reuse.js");
    try std.testing.expectEqualStrings("32,1280,31,38,1281,31,2", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.ssa_constructors > 1000);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
}

test "SSA enumerate compact own keys before fallback at a descriptor change" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function collect(row,state) {
        \\  ++state.calls;
        \\  const keys=Object.keys(row);
        \\  state.latest=keys;
        \\  return keys.length;
        \\}
        \\const state={calls:0,latest:null}, row={alpha:3,beta:4}, log=[];
        \\let previous, count=0;
        \\for(let i=0;i<=600;++i) {
        \\  count+=collect(i===600 ? {get alpha(){throw 1},beta:4} : row,state);
        \\  if(state.latest===previous || state.latest[0]!=="alpha") throw Error("alias");
        \\  previous=state.latest;
        \\  previous[0]="mutated";
        \\}
        \\log.push(count,previous[0]);
        \\function inspect(row){log.push(collect(row,state),state.latest.join("|"))}
        \\inspect({b:1,22:1,3:1,a:2,[Symbol()]:3});
        \\inspect(Object.defineProperty({get k(){throw 1}},"hidden",{value:1}));
        \\inspect([1,,3]);
        \\try { collect(new Proxy(row,{ownKeys(){log.push("trap");throw "once"}}),state) } catch(e){log.push(e)}
        \\Object.keys=()=>["replaced"];
        \\inspect(row);
        \\log.push(state.calls);
        \\log.join()
    , "enumerate-compact-own.js");
    try std.testing.expectEqualStrings("1202,mutated,4,3|22|b|a,1,k,2,0|2,trap,once,1,replaced,606", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 300);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA keyed dictionary writes forward across calls and restore the original conversion operands" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\"use strict";
        \\const keys=Array.from({length:4},(_,i)=>"k"+i),log=[],s={n:0};
        \\function set(o,key,value) {o[key]=value}
        \\function read(o,key){return o[key]}
        \\function run(o,key,value,s) {
        \\    ++s.n;
        \\    set(o,key,value);
        \\    return read(o,key);
        \\}
        \\const d=Object.defineProperty(Object.create(null),"tag",{value:true});
        \\for(const k of keys)d[k]=0;
        \\for(let i=0;i<=640;++i)if(run(d,i===640?{toString(){log.push("late",s.n);return keys[0]}}:keys[i&3],i,s)!==i)throw i;
        \\log.push(d.k3,s.n);
        \\const k=keys[2];
        \\for(let i=0;i<160;++i)d["long"+i]=i;
        \\log.push(run(d,k,710,s),d.k2);
        \\Object.defineProperty(d,k,{set(v){log.push("set",v,s.n)},get(){log.push("get",s.n);return 22}});
        \\log.push(run(d,k,803,s));
        \\Object.defineProperty(d,k,{writable:false,value:9});
        \\try{run(d,k,804,s)}catch(e){log.push(e.name,s.n,d.k2)}
        \\const prop={toString(){log.push("key",s.n);return keys[0]}};
        \\log.push(run(d,prop,12,s),s.n);
        \\log.join()
    , "keyed-dictionary-writes.js");
    try std.testing.expectEqualStrings("late,641,late,641,639,641,710,710,set,803,643,get,643,22,TypeError,644,9,key,645,key,645,12,645", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 500);
    try std.testing.expect(vm.stats.ssa.loads_removed > 0);
    try std.testing.expect(vm.stats.dictionary_hits > 500);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA compact keyed writes invalidate aliased reads through joins and recover at accessors" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\const log=[],keys=Array.from({length:2},(_,i)=>"a"+i);
        \\function write(o,k,v){o[k]=v;return o[k]}
        \\function mutate(row,t,k,v,ok) {
        \\    const before=row.a0;
        \\    const prev=row[k];
        \\    if(ok)write(t,k,v);
        \\    return before*10000+prev*100+row.a0+row[k];
        \\}
        \\const row={a0:1,a1:2},other={a0:3,a1:4};
        \\let checksum=0;
        \\for(let i=0;i<700;i++){
        \\  checksum+=mutate(row,i&2?row:other,keys[i&1],i%71,i%5!==0);
        \\}
        \\log.push(checksum,row.a0,row.a1,other.a0,other.a1);
        \\let calls=0;
        \\const proto={set a0(v){++calls},get a0(){return 17}};
        \\let alt=Object.create(proto);
        \\log.push(mutate(row,alt,keys[0],16,true),calls);
        \\let x=17;
        \\Object.defineProperty(row,keys[0],{get(){log.push("get");return x},set(v){log.push("set");x=v}});
        \\log.push(mutate(row,row,keys[0],33,true),x);
        \\log.join()
    , "compact-keyed-writes.js");
    try std.testing.expectEqualStrings("241256946,59,60,57,58,596018,1,get,get,set,get,get,get,171766,33", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 500);
    try std.testing.expect(vm.stats.runtime_key_hits > 900);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA computed stores resume before the old to young barrier on a primed dictionary" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    _ = try vm.eval(
        \\const d=Object.defineProperty(Object.create(null),"fixed",{value:true});
        \\const keys=Array.from({length:2},(_,i)=>"field"+i);
        \\for(const key of keys)d[key]=0;
        \\function update(o,k,v,s){s.count++;o[k]=v;return o[k]}
        \\function driver(o,keys,v,s,n) {
        \\   let x;for(let i=0;i<n;i++)x=update(o,keys[i&1],v,s);
        \\   return x
        \\}
        \\let s={count:0};driver(d,keys,3,s,640)
    , "prime-dict.js");
    try std.testing.expect(vm.stats.ssa_hits > 500);
    try vm.collect();
    try std.testing.expect(vm.heap.canCollectYoung());
    const exits = vm.stats.inline_bailouts;
    const result = try vm.eval(
        \\function peek(o,k){return o[k]}
        \\peek(d,keys[0]);
        \\driver(d,keys,{x:77},s,1).x
    , "update-old-dict.js");
    try std.testing.expectEqual(77, result.asNum());
    try std.testing.expect(vm.stats.inline_bailouts > exits);
    const minors = vm.heap.minor_collections;
    vm.heap.threshold = vm.heap.live;
    try vm.safepoint();
    try std.testing.expectEqual(minors + 1, vm.heap.minor_collections);
    const later = try vm.eval("[d.field0.x,d.field1,s.count].join()", "after-young.js");
    try std.testing.expectEqualStrings("77,3,641", later.bytes());
}

test "SSA fixed-width constructors retain signed zero and resume at a late setter" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function One(x){this.x=x}
        \\function Two(x,y){this.x=x;this.y=y}
        \\function Three(x,y,z){this.x=x;this.y=y;this.z=z}
        \\function Four(x,y,z,q){this.x=x;this.y=y;this.z=z;this.q=q}
        \\function Five(x,y,z,q,w){this.x=x;this.y=y;this.z=z;this.q=q;this.w=w}
        \\function build(s) {
        \\    s.a=new One(-0);
        \\    s.b=new Two(2.5,3);
        \\    s.c=new Three(3.75,4,5);
        \\    s.d=new Four(4.25,5,6,7);
        \\    s.e=new Five(5,6,7,8,9);
        \\    return s.d;
        \\}
        \\function run(s) { return build(s); }
        \\const s={a:null,b:null,c:null,d:null,e:null}, log=[];
        \\for(let i=0;i<600;i++)run(s);
        \\const a=s.a,b=s.b,c=s.c,d=s.d,e=s.e;
        \\const result=run(s);
        \\log.push(Object.is(a.x,-0),b.x,b.y,c.x,c.z,d.x,d.q,e.w);
        \\log.push(a===s.a,b===s.b,c===s.c,d===s.d,e===s.e,result===s.d);
        \\Object.defineProperty(Four.prototype,"q",{set(v){
        \\    log.push("set",this.x,this.z,v,s.c.z);
        \\    throw 23;
        \\}});
        \\const prev=s.c;
        \\try {run(s)} catch(err) {log.push(err,s.c===prev,s.d===result)}
        \\log.join()
    , "fixed-width-constructors-retain.js");
    try std.testing.expectEqualStrings("true,2.5,3,3.75,5,4.25,7,9,false,false,false,false,false,true,set,4.25,6,7,5,23,false,true", result.bytes());
    try std.testing.expect(vm.stats.ssa_constructors > 2000);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
    try std.testing.expect(vm.stats.reconstructed_frames > 0);
}

test "SSA enclosing fields preserve child arguments and resume before a changed setter" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\const log=[], holder={key:17};
        \\function Cell(x,y){this.x=x;this.y=y}
        \\function Box(x,y){
        \\    this.head=x;
        \\    this.cell=new Cell(x,y);
        \\    this.tail=y;
        \\    this.tag=holder.key;
        \\    this.count=1;
        \\}
        \\function make(s,x,y){s.calls++;s.last=new Box(x,y);return s.last}
        \\function run(s,x,y){return make(s,x,y)}
        \\let s={calls:0,last:null}, ref={a:42};
        \\for(let i=0;i<420;i++)run(s,ref,i);
        \\let a=s.last,b=run(s,ref,777);
        \\log.push(a!==b,a.cell!==b.cell,a.cell.x===ref,b.tail,b.tag,Object.keys(a).join("/"));
        \\Object.defineProperty(Box.prototype,"head",{configurable:true,set(v){
        \\    log.push("head",v===ref,s.calls);
        \\    holder.key=29;
        \\    this.private=v;
        \\}});
        \\Object.defineProperty(Cell.prototype,"y",{configurable:true,set(v){
        \\    log.push("child",this.x===ref,v);this.seen=v;
        \\}});
        \\let c=run(s,ref,-7);
        \\log.push(c.private===ref,c.cell.seen,c.tag,c.count);
        \\Object.defineProperty(holder,"key",{get(){log.push("get",s.calls);throw 9}});
        \\try{run(s,ref,3)}catch(e){log.push(e,s.last===c)}
        \\log.join()
    , "enclosing-fields-preserve.js");
    try std.testing.expectEqualStrings("true,true,true,777,17,head/cell/tail/tag/count,head,true,422,child,true,-7,true,-7,29,1,head,true,423,child,true,3,get,423,9,true", result.bytes());
    try std.testing.expect(vm.stats.ssa_constructors > 300);
    try std.testing.expect(vm.stats.constructor_hits > 700);
    try std.testing.expect(vm.stats.inline_bailouts >= 1);
}

test "SSA enclosing initializer defaults retain the actual operand and recover on a late setter" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\const log=[];
        \\function Leaf(){this.x=new Array()}
        \\function Bag(tag,n,ref){
        \\    this.value=n||11;
        \\    this.ref=ref&&42;
        \\    this.child=new Leaf();
        \\    this.a=tag;
        \\    this.b=ref;
        \\    this.c=n;
        \\    this.d=true;
        \\    this.e=8;
        \\}
        \\function make(s,k,n,r){s.n++;return new Bag(k,n,r)}
        \\function run(s,k,n,r){return make(s,k,n,r)}
        \\let s={n:0},a={},last;
        \\for(let i=0;i<430;i++)last=run(s,i,i&7,a);
        \\let b=run(s,-1,NaN,null);
        \\log.push(b.child!==last.child,b.child.x!==last.child.x,b.value,b.ref,b.a,b.b,b.c,b.d,b.e);
        \\let c=run(s,7,-0,a);
        \\log.push(c.value,c.ref,c.b===a,Object.is(c.c,-0),c.child.x.length);
        \\Object.defineProperty(Bag.prototype,"d",{set(v){
        \\    log.push("last",v,this.a,this.value,this.ref,this.child instanceof Leaf,this.child.x.length,s.n);
        \\    throw 27;
        \\}});
        \\try{run(s,"t",3,a)}catch(e){log.push(e)}
        \\log.join()
    , "enclosing-initializer-defaults.js");
    try std.testing.expectEqualStrings("true,true,11,,-1,,NaN,true,8,11,42,true,true,0,last,true,t,3,42,true,0,433,27", result.bytes());
    try std.testing.expect(vm.stats.constructor_hits > 700);
    try std.testing.expect(vm.stats.ssa_constructors > 300);
    try std.testing.expect(vm.stats.inline_bailouts >= 1);
}

test "SSA resumable construction keeps the escaped receiver and new target through a collecting getter" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{ .io = std.testing.io });
    defer vm.deinit();
    const Shell = @import("shell.zig").Shell;
    var shell = Shell{ .started = std.Io.Clock.awake.now(std.testing.io), .expose_gc = true };
    defer shell.deinit(&vm);
    try shell.install(&vm);
    const result = try vm.eval(
        \\const log=[];
        \\function write(s,target,input) {
        \\    s.writes++;
        \\    s.seen=target;
        \\    target.a=input.x;
        \\}
        \\function Entry(s,input) {
        \\    s.calls++;
        \\    this.origin=new.target;
        \\    write(s,this,input);
        \\    this.last=s.writes;
        \\    return 30;
        \\}
        \\function make(s,input){return new Entry(s,input)}
        \\const s={calls:0,writes:0,seen:null},input={x:12};
        \\let last;
        \\for(let i=0;i<450;i++)last=make(s,input);
        \\log.push(s.calls,s.writes,s.seen===last,last.a,last.last,last.origin===Entry);
        \\Object.defineProperty(input,"x",{get(){
        \\    log.push("get",s.calls,s.writes,s.seen!==last,s.seen.origin===Entry,s.seen instanceof Entry);
        \\    if (typeof gc==="function") gc();
        \\    s.seen.tag=41;
        \\    return 18;
        \\}});
        \\let obj=make(s,input);
        \\log.push(obj===s.seen,obj.tag,obj.a,obj.last,obj.origin===Entry);
        \\Object.defineProperty(Entry.prototype,"last",{set(v){
        \\    log.push("set",this===s.seen,this.a,v);
        \\    throw this;
        \\}});
        \\try {make(s,input)} catch(e) {log.push("throw",e===s.seen,e.tag,e.a)}
        \\log.push(s.calls,s.writes);
        \\log.join()
    , "resumable-construction-keeps.js");
    try std.testing.expectEqualStrings("450,450,true,12,450,true,get,451,451,true,true,true,true,41,18,451,true,get,452,452,true,true,true,set,true,18,452,throw,true,41,18,452,452", result.bytes());
    try std.testing.expect(vm.stats.ssa_constructors > 300);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
    try std.testing.expect(vm.stats.reconstructed_frames >= 3);
}

test "SSA resumable construction returns a replacement object after a forwarded call exit" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\const log=[];
        \\function Base(s,v) {
        \\    s.seen=this;
        \\    s.n++;
        \\    this.x=v.x;
        \\}
        \\function Record(s,v) {
        \\    Base.call(this,s,v);
        \\    this.ctor=new.target;
        \\    return {value:this.x,owner:this,type:new.target};
        \\}
        \\function create(s,v){return new Record(s,v)}
        \\let s={seen:null,n:0},v={x:7},old;
        \\function report(x){log.push(s.n,x!==s.seen,x.owner===s.seen,x.value,x.type===Record,s.seen.ctor===Record)}
        \\for(let i=0;i<500;i++)old=create(s,v);
        \\report(old);
        \\const proto={};
        \\Record.prototype=proto;
        \\Object.defineProperty(v,"x",{get(){
        \\    log.push("get",s.n,s.seen!==old.owner,Object.getPrototypeOf(s.seen)===proto);
        \\    return 41;
        \\}});
        \\report(create(s,v));
        \\Object.defineProperty(Base,"call",{get(){
        \\    log.push("call",s.n);
        \\    return function(t,a,b){a.seen=t;t.x=99};
        \\}});
        \\report(create(s,v));
        \\log.join()
    , "resumable-construction-returns.js");
    try std.testing.expectEqualStrings("500,true,true,7,true,true,get,501,true,true,501,true,true,41,true,true,call,501,501,true,true,99,true,true", result.bytes());
    try std.testing.expect(vm.stats.ssa_constructors > 300);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
    try std.testing.expect(vm.stats.reconstructed_frames >= 3);
}

test "SSA fixed additions preserve the instance and every earlier effect across a setter exit" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[],s={n:0},p={v:9};
        \\function Cell(p){this.start=p}
        \\function fill(s,p,t){
        \\    s.n++;
        \\    const o=new Cell(p);
        \\    o.a=p;
        \\    o.b=true;
        \\    o.c=s;
        \\    o.d=p;
        \\    o.e=s;
        \\    s.last=o;
        \\    o.total=t+1;
        \\    return o;
        \\}
        \\function build(s,p,t){return fill(s,p,t)}
        \\let o;
        \\for(let i=0;i<520;i++)o=build(s,p,i);
        \\log.push(s.n,o.start===p,o.a===p,o.c===s,o.e===s,o.total,Object.keys(o).join("."));
        \\o=build(s,1.75,4);
        \\log.push(s.n,o.a,o.d,o.total);
        \\const prior=s.last;
        \\Object.defineProperty(Cell.prototype,"b",{set(v){
        \\    log.push("set",s.n,this.start===p,this.a===p,v);
        \\    if(typeof gc==="function")gc();
        \\    throw this;
        \\}});
        \\try{build(s,p,7)}catch(e){log.push(e.a===p,"c" in e,s.last===prior,s.n)}
        \\log.join("|")
    , "fixed-additions-preserve.js");
    try std.testing.expectEqualStrings("520|true|true|true|true|520|start.a.b.c.d.e.total|521|1.75|1.75|5|set|522|true|true|true|true|false|true|522", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 350);
    try std.testing.expect(vm.stats.ssa_transitions > 2000);
    try std.testing.expect(vm.stats.inline_bailouts > 0);
}

test "SSA skips unobserved false results and materializes them for a new setter" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\(function(){
        \\  function Quote() { this.details = null }
        \\  Quote.prototype = {ok:false, actor:null, price:0};
        \\  function Tier(weight) { this.weight = weight }
        \\  Tier.prototype.offer = function(k) {
        \\    let q = new Quote();
        \\    q.actor = this;
        \\    let price = this.weight * k + 3;
        \\    if (price > 0) { q.ok = true; q.price = price }
        \\    else q.ok = false;
        \\    return q;
        \\  };
        \\  function choose(items,k) {
        \\    let best = new Quote();
        \\    best.price = 50000;
        \\    for (let i = 0; i < items.length; ++i) {
        \\      const q = items[i].offer(k);
        \\      if (q.ok && q.price < best.price) best = q;
        \\    }
        \\    return best;
        \\  }
        \\  const items = [];
        \\  for (let i = -10; i <= 5; ++i) items.push(new Tier(i));
        \\  let total = 0;
        \\  for (let i = 0; i < 600; ++i) total += choose(items,i%3+4).price;
        \\  const rejected = [];
        \\  Object.defineProperty(Quote.prototype,"ok",{set(value){
        \\    if (!value) rejected.push(this);
        \\    Object.defineProperty(this,"ok",{value});
        \\  }});
        \\  const a = choose(items,4), b = choose(items,4);
        \\  return [total,a.price,b.price,a!==b,rejected.length,rejected[0].actor===items[0],
        \\          rejected[0].details===null,rejected[0]!==rejected[10]].join();
        \\})()
    , "discarded-results.js");
    try std.testing.expectEqualStrings("1800,3,3,true,20,true,true,true", result.bytes());
    try std.testing.expect(vm.stats.ssa_discarded > 1000);
    try std.testing.expect(vm.stats.ssa_virtual_constructors >= vm.stats.ssa_discarded);
    try std.testing.expect(vm.stats.inline_bailouts != 0);
}

test "SSA links an adjacent call with an extra initialized argument" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function Vec(x,y){this.x=x;this.y=y}
        \\function make(i){return new Vec(i+1,i*3)}
        \\function total(p,k){return p.x+p.y+k}
        \\function run(n,k){
        \\    let v=0;
        \\    for(let i=0;i<n;i++)v+=total(make(i),k);
        \\    return v
        \\}
        \\run(720,3)
    , "factory-argument.js");
    try std.testing.expectEqual(@as(f64, 1038240), warm.asNum());
    try std.testing.expect(vm.stats.ssa_virtual_constructors > 600);
    try vm.collect();
    const late = try vm.eval(
        \\const log=[];
        \\Vec.prototype={set x(x){log.push(x);this.z=2*x},get x(){return this.z}};
        \\[run(3,7),log.join()].join()
    , "factory-argument-late.js");
    try std.testing.expectEqualStrings("42,1,2,3", late.bytes());
}

test "numeric constructors can reclaim constants while twelve outputs stay live" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function Wide(n) {
        \\  this.a=n+1; this.b=n+2; this.c=n+3; this.d=n+4;
        \\  this.e=n+5; this.f=n+6; this.g=n+7; this.h=n+8;
        \\  this.i=n+9; this.j=n+10; this.k=n+11; this.l=n+12;
        \\}
        \\function make(n) { return new Wide(n); }
        \\let last;
        \\for(let i=0;i<400;++i)last=make(i);
        \\Object.values(last).join()
    , "wide.js");
    try std.testing.expectEqualStrings("400,401,402,403,404,405,406,407,408,409,410,411", result.bytes());
    try std.testing.expect(vm.stats.constructor_hits > 300);
}

test "SSA virtual receiver checks two inherited methods against one live prototype" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\"use strict";
        \\function Point(x,y){this.x=x;this.y=y}
        \\Point.prototype.sum=function(){return this.x+this.y};
        \\Point.prototype.twice=function(){return this.sum()*2};
        \\function make(s,x){s.n++;return new Point(x,x+1).twice()}
        \\function run(s,x,n){let t;for(let i=0;i<n;i++)t=make(s,x);return t}
        \\const state={n:0};
        \\[run(state,7,400),state.n].join()
    , "two-methods.js");
    try std.testing.expectEqualStrings("30,400", warm.bytes());
    try std.testing.expect(vm.stats.ssa_virtual_constructors > 300);
    try vm.collect();
    const changed = try vm.eval(
        \\const seen=[];
        \\Object.defineProperty(Point.prototype,"sum",{get(){
        \\    seen.push(this);
        \\    return function(){return this.y-this.x};
        \\}});
        \\const after=run(state,4,2);
        \\[after,state.n,seen.length,seen[0]!==seen[1],seen[0].x,seen[1].y].join()
    , "two-methods-changed.js");
    try std.testing.expectEqualStrings("2,402,2,true,4,5", changed.bytes());
}

test "computed additions keep the exact name and remember a promoted receiver" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const warm = try vm.eval(
        \\function add(target, key, value) { target[key] = value; return target; }
        \\function attach(target, key, value) { return add(target, key, value); }
        \\const older = {id: 1};
        \\let misses = 0;
        \\for (let i = 0; i < 700; ++i) {
        \\    const name = (i & 1 ? "!field-a" : "!field-b").slice(1);
        \\    const o = attach({id: i}, name, i);
        \\    if (o[name] !== i || o.id !== i || Object.keys(o)[1] !== name) ++misses;
        \\}
        \\misses
    , "append.js");
    try std.testing.expectEqual(0, warm.asNum());
    try std.testing.expect(vm.stats.transition_hits > 0);
    try vm.collect();
    _ = try vm.eval(
        \\attach(older, "field-a", {n: 17}); void 0
    , "promoted.js");
    try vm.requestCollection(true);
    try vm.requestCollection(true);
    const result = try vm.eval(
        \\const log = [older["field-a"].n];
        \\Object.defineProperty(Object.prototype, "field-b", {
        \\    configurable: true, set(v) { log.push(v); this.seen = v; }
        \\});
        \\const o = attach({id: 3}, "field-b", 4);
        \\delete Object.prototype["field-b"];
        \\log.push(o.seen, Object.hasOwn(o, "field-b"), attach({id: 5}, "field-b", 6)["field-b"]);
        \\log.join()
    , "inherited.js");
    try std.testing.expectEqualStrings("17,4,4,false,6", result.bytes());
}
