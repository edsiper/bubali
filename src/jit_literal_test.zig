//! Records and short arrays allocated by machine code. Comparing the number
//! of allocations prepared by the runtime shows which path ran.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const shapes = @import("shapes.zig");
const Heap = @import("heap.zig").Heap;
const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;

fn engine(options: rt.Options) !rt.Engine {
    if (!bc.supported) return error.SkipZigTest;
    return rt.Engine.init(std.testing.allocator, options);
}

fn check(vm: *rt.Engine, expected: []const u8, source: []const u8) !usize {
    const before = Heap.runtime_allocations;
    try expectEqualStrings(expected, (try vm.eval(source, "fresh.js")).bytes());
    return Heap.runtime_allocations - before;
}

test "warm literals take their storage in machine code inside and outside regions" {
    // The calls to parseInt keep the last functions out of a region.
    inline for (.{
        "function make(i){return {a:i,b:i+1}}",
        "function make(i){return {a:i,b:i+1,c:null,d:'x'}}",
        "function make(i){return {}}",
        "function make(i){return [i,i+1]}",
        "function make(i){return []}",
        "function make(i){return [1,2,3]}",
        "function make(i){return {a:i,b:[1,2,3,4,5,6]}}",
        "function make(i){return {a:i,b:[1,2,3,4,5,6],c:2}}",
        "var log={n:0,add(x){this.n=x}};function P(i){log.add(i);this.a=i;this.b=log.n} function make(i){return new P(i)}",
        "var odd=parseInt;function make(i){odd('1');return [i,i]}",
        "var odd=parseInt;function make(i){odd('1');return {a:i,b:i}}",
    }) |source| {
        var vm = try engine(.{});
        defer vm.deinit();
        _ = try check(&vm, "ok", source ++
            \\;var keep=[];for(let i=0;i<64;i++)keep.push(null);
            \\function run(n){for(let i=0;i<n;i++)keep[i&63]=make(i)}
            \\run(3000);run(3000);'ok'
        );
        const used = try check(&vm, "ok", "run(4000);'ok'");
        std.testing.expect(used < 1500) catch |err| {
            std.debug.print("{d} runtime allocations: {s}\n", .{ used, source });
            return err;
        };
    }
}

test "allocated literals survive collections and keep independent contents" {
    var vm = try engine(.{ .gc_interval = 37 });
    defer vm.deinit();
    _ = try check(&vm, "1200,1200,1200,0",
        \\function pair(i,o){return {i,o}}
        \\function wide(i,o){return {i,o,s:'k'+i,n:null,t:true}}
        \\function list(i,o){return [o,i,,'e'+i]}
        \\function Node(i,o){this.i=i;this.o=o}
        \\var all=[],bad=0;
        \\for(let i=0;i<1200;i++){
        \\  const o={at:i},p=pair(i,o),w=wide(i,p),a=list(i,w),n=new Node(i,a);
        \\  all.push(n);
        \\  if(i%3===0)p.extra=i;
        \\  if(i%5===0)a.push(i,i);
        \\  if(i%7===0)w.i=i+.5;
        \\}
        \\var nodes=0,lists=0,pairs=0;
        \\for(let i=0;i<1200;i++){
        \\  const n=all[i],a=n.o,w=a[0],p=w.o;
        \\  if(n instanceof Node&&n.i===i)nodes++;
        \\  if(Array.isArray(a)&&a[1]===i&&!(2 in a)&&a[3]==='e'+i&&a.length===(i%5?4:6))lists++;
        \\  if(p.i===i&&p.o.at===i&&p.extra===(i%3?undefined:i))pairs++;
        \\  if(w.i!==(i%7?i:i+.5)||w.s!=='k'+i||w.n!==null||w.t!==true||Object.keys(w).join()!=='i,o,s,n,t')bad++;
        \\}
        \\[nodes,lists,pairs,bad].join()
    );
    try vm.collect();
    _ = try check(&vm, "1199,e1199", "const z=all[1199].o;[z[1],z[3]].join()");
}

test "a field that changes representation leaves machine code before the allocation" {
    var vm = try engine(.{});
    defer vm.deinit();
    _ = try check(&vm, "600,number,number,string,object,undefined,0.5,-0,1",
        \\var calls=0;
        \\function make(x,y){calls++;return {x,y}}
        \\function run(x,y){return make(x,y)}
        \\var last;for(let i=0;i<594;i++)last=run(i,i);
        \\const out=[typeof last.x];
        \\const half=run(.5,1),text=run('a',1),nil=run(null,1),gone=run(undefined,1),zero=run(-0,1),one=run(1,1);
        \\out.push(typeof half.x,typeof text.x,typeof nil.x,typeof gone.x,half.x,Object.is(zero.x,-0)?'-0':0,one.x);
        \\[calls].concat(out).join()
    );
}

test "constructor receivers follow a replaced prototype and a different new target" {
    var vm = try engine(.{});
    defer vm.deinit();
    _ = try check(&vm, "1500,1,2,7,2,true",
        \\function Point(x){this.x=x}
        \\Point.prototype.tag=function(){return 1};
        \\function make(x){return new Point(x)}
        \\function run(n){let t=0;for(let i=0;i<n;i++)t+=make(i).tag();return t}
        \\const total=run(1500),old=make(1);
        \\Point.prototype={tag(){return 2}};
        \\const next=make(2);
        \\class Child extends Point{tag(){return 7}}
        \\Point.prototype=null;
        \\const plain=make(3);
        \\Point.prototype={tag(){return 2}};
        \\[total,old.tag(),next.tag(),Reflect.construct(Point,[1],class{tag(){return 7}}).tag(),make(4).tag(),
        \\ Object.getPrototypeOf(plain)===Object.prototype].join()
    );
}

test "a deferred array becomes visible once and stops further deferral" {
    var vm = try engine(.{});
    defer vm.deinit();
    _ = try check(&vm, "1500,true,false,9,1,15",
        \\function make(i){return {i,items:[1,2,3,4,5]}}
        \\const all=[];for(let i=0;i<1500;i++)all.push(make(i));
        \\const a=all[1400],b=all[1401],first=a.items;
        \\first[0]=9;
        \\let sum=0;for(const v of make(1).items)sum+=v;
        \\[all.length,a.items===first,a.items===b.items,a.items[0],b.items[0],sum].join()
    );
}

test "literals use the prototypes of the function's own realm" {
    var vm = try engine(.{});
    defer vm.deinit();
    const shell = @import("shell.zig");
    var host = shell.Shell{ .started = std.Io.Clock.awake.now(std.testing.io) };
    try host.install(&vm);
    defer host.deinit(&vm);
    _ = try check(&vm, "0,1000",
        \\const r=Realm.createAllowCrossRealmAccess();
        \\const far=Realm.eval(r,'(function(i){return [{i,j:i},[i,i]]})');
        \\const protos=Realm.eval(r,'[Object.prototype,Array.prototype]');
        \\function near(i){return [{i,j:i},[i,i]]}
        \\let bad=0,seen=0;
        \\for(let i=0;i<1000;i++){
        \\  const a=far(i),b=near(i);seen++;
        \\  if(Object.getPrototypeOf(a[0])!==protos[0]||Object.getPrototypeOf(a[1])!==protos[1])bad++;
        \\  if(Object.getPrototypeOf(b[0])!==Object.prototype||Object.getPrototypeOf(b[1])!==Array.prototype)bad++;
        \\}
        \\[bad,seen].join()
    );
}

test "a heap budget and profiling keep literals on the accounted path" {
    for ([_]rt.Options{ .{ .max_heap_bytes = 64 << 20 }, .{ .profile = true } }) |options| {
        var vm = try engine(options);
        defer vm.deinit();
        const used = try check(&vm, "3000",
            \\function make(i){return {i,j:[i,i]}}
            \\let n=0;for(let i=0;i<3000;i++)n+=make(i).j.length/2;
            \\String(n)
        );
        try expect(used >= 6000);
    }
}
