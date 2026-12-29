//! Heap behaviour that depends on when collections run. A store to a captured
//! binding must return its promoted cell to the scan list in every tier, and
//! unchanged cells must stay off it. Empty pages must go back to the system.
const std = @import("std");
const bubali = @import("root.zig");
const testing = std.testing;
const Engine = bubali.Engine;
const V = bubali.Value;

const modes = [_]bubali.JitMode{ .off, .baseline, .optimized, .auto };

fn minor(vm: *Engine) !void {
    const before = vm.heap.minor_collections;
    try vm.requestCollection(true);
    try testing.expectEqual(before + 1, vm.heap.minor_collections);
}

test "stores to promoted cells keep nursery values alive in every tier" {
    for (modes) |mode| {
        if (mode != .off and !bubali.jit_supported) continue;
        for ([_]usize{ 0, 7 }) |interval| {
            var vm = try Engine.init(testing.allocator, .{ .jit = mode, .threshold = 2, .gc_interval = interval });
            defer vm.deinit();
            _ = try vm.eval(
                \\var box=(()=>{let value={id:-1},n=0;return {
                \\  set(id){value={id,tag:"v"+id}},get(){return value.id+value.tag},
                \\  bump(){return ++n}}})();
                \\function local(k){let v=null;const read=()=>v;
                \\  for(let i=0;i<k;i++){v=[i,{i}];if(read()[1].i!==i)throw Error("lost "+i)}
                \\  return read}
                \\function run(k){let s="";for(let i=0;i<k;i++){box.set(i);box.bump();s=box.get()}return s}
                \\run(200);var kept=local(200);void 0
            , "warm.js");
            try vm.collect();
            for (0..12) |i| {
                _ = try vm.eval("run(3);kept=local(3);[[],[],{}];void 0", "mutate.js");
                if (i % 3 == 2) try vm.collect() else try minor(&vm);
                const result = try vm.eval("box.get()+':'+kept()[1].i", "check.js");
                try testing.expectEqualStrings("2v2:2", result.bytes());
            }
            try testing.expectEqual(237, (try vm.eval("box.bump()", "count.js")).asNum());
        }
    }
}

test "aging a nursery value keeps its promoted cell on the scan list" {
    var vm = try Engine.init(testing.allocator, .{ .jit = .off });
    defer vm.deinit();
    _ = try vm.eval("var c=(()=>{let v;return {set(x){v=x},get(){return v}}})();void 0", "a.js");
    try vm.collect();
    _ = try vm.eval("c.set({deep:{x:41}});void 0", "b.js");
    // The first pass leaves the value young. A second one promotes it.
    for (0..4) |_| {
        try minor(&vm);
        _ = try vm.eval("for(let i=0;i<50;i++)({i});void 0", "c.js");
        try testing.expectEqual(41, (try vm.eval("c.get().deep.x", "d.js")).asNum());
    }
}

test "derived constructors and mapped arguments write through promoted cells" {
    for (modes) |mode| {
        if (mode != .off and !bubali.jit_supported) continue;
        var vm = try Engine.init(testing.allocator, .{ .jit = mode, .threshold = 2, .gc_interval = 3 });
        defer vm.deinit();
        try testing.expect((try vm.eval(
            \\class A{constructor(x){this.x={x}}} class B extends A{constructor(x){const f=()=>this;
            \\  let junk=[];for(let i=0;i<9;i++)junk.push({i});super(x);junk=null;for(let i=0;i<9;i++)[{i}];this.me=f}}
            \\function m(a){const g=()=>a;for(let i=0;i<9;i++)[{i}];arguments[0]={y:a.y+1};for(let i=0;i<9;i++)[{i}];return g().y}
            \\let ok=true;for(let i=0;i<60;i++){const b=new B(i);ok=ok&&b.me()===b&&b.me().x.x===i&&m({y:i})===i+1}ok
        , "derived.js")).is(V.yes));
    }
}

test "minor collections skip promoted cells that have not changed" {
    var vm = try Engine.init(testing.allocator, .{ .jit = .off, .gc_interval = 1 << 20 });
    defer vm.deinit();
    _ = try vm.eval("var keep=[];for(let i=0;i<5000;i++){let v={i};keep.push({get:()=>v,set:x=>{v=x}})}void 0", "many.js");
    try vm.collect();
    const before = vm.heap.rescanned;
    _ = try vm.eval("keep[7].set({i:-7});void 0", "one.js");
    try minor(&vm);
    try testing.expect(vm.heap.rescanned - before < 100);
    try testing.expectEqual(-7, (try vm.eval("keep[7].get().i", "read.js")).asNum());
}

test "an explicit collection returns empty pages and keeps survivors" {
    var vm = try Engine.init(testing.allocator, .{});
    defer vm.deinit();
    _ = try vm.eval("var few=[];{let all=[];for(let i=0;i<60000;i++)all.push({i,t:'n'+i});few=[all[3],all[59999]]}void 0", "peak.js");
    try vm.collect();
    try testing.expect(vm.heap.pages.idle.items.len > 100);
    if (@import("builtin").os.tag == .linux and std.heap.pageSize() <= 32 * 1024)
        try testing.expect(vm.heap.pages.resident() < 8);
    const total = vm.heap.pages.total;
    try testing.expectEqualStrings("3n3,59999n59999,40000", (try vm.eval(
        "let again=[];for(let i=0;i<40000;i++)again.push({i});few.map(x=>x.i+x.t)+','+again.length",
        "again.js",
    )).bytes());
    try testing.expectEqual(total, vm.heap.pages.total);
}

test "bound functions trace their arguments and pending names across property changes" {
    for (modes) |mode| {
        if (mode != .off and !bubali.jit_supported) continue;
        var vm = try Engine.init(testing.allocator, .{ .jit = mode, .threshold = 2, .gc_interval = 7 });
        defer vm.deinit();
        const value = try vm.eval(
            \\function plus(x,y,z){return this.n+x.n+y.n+z}
            \\Object.defineProperty(plus,"length",{value:Infinity});
            \\const a=plus.bind({n:10},{n:20});
            \\const b=a.bind(null,{n:30});
            \\Object.defineProperty(a,"name",{value:"renamed"});
            \\b
        , "bind.js");
        try vm.collect();
        const b = @import("heap.zig").Object.from(value);
        try testing.expectEqual(@as(u31, 2), b.props.callable().?.bound_prefixes);
        try testing.expect(b.props.valuePtr("name", false) == null);
        try testing.expectEqualStrings("bound bound plus", (try vm.get(value, "name")).bytes());
        try testing.expectEqual(@as(u31, 0), b.props.callable().?.bound_prefixes);
        try vm.collect();
        const result = try vm.eval(
            \\const c=b.bind(null,4);
            \\Object.defineProperty(b,"name",{get(){return "changed"}});
            \\[a.name,b.name,b.length,b(2),c.name,c(),b.bind(null).name].join()
        , "use.js");
        try testing.expectEqualStrings("renamed,changed,Infinity,62,bound bound bound plus,64,bound changed", result.bytes());
        try testing.expect(b.props.callable() == null);
    }
}

test "callable properties stay compact until their shape changes" {
    for (modes) |mode| {
        if (mode != .off and !bubali.jit_supported) continue;
        var vm = try Engine.init(testing.allocator, .{ .jit = mode, .threshold = 2, .gc_interval = 5 });
        defer vm.deinit();
        _ = try vm.eval("var mk=i=>function F(a,b){return i};var f=mk(1),arrow=(a)=>a,m={get x(){return 1},['k'+1](){}};void 0", "make.js");
        const f = @import("heap.zig").Object.from(try vm.eval("f", "f.js"));
        try testing.expect(f.props.callable() != null);
        // Plain value and attribute changes need no descriptors.
        _ = try vm.eval("f.prototype={z:1};Object.defineProperty(f,'length',{value:{n:9}});Object.defineProperty(f,'name',{writable:true});f.name='N';void 0", "edit.js");
        try testing.expect(f.props.callable() != null);
        const result = try vm.eval(
            \\let out=[];const show=(o,k)=>{const d=Object.getOwnPropertyDescriptor(o,k);return d&&[k,typeof d.value,+d.writable,+d.enumerable,+d.configurable].join("/")};
            \\out.push(f.prototype.z,f.length.n,f.name,Object.getOwnPropertyNames(f).join());
            \\out.push(show(f,"length"),show(f,"name"),show(f,"prototype"),show(f,"arguments"),show(f,"caller"));
            \\out.push(show(arrow,"length"),show(arrow,"name"),show(arrow,"prototype"));
            \\out.push(m.k1.name,Object.getOwnPropertyDescriptor(m,"x").get.name);
            \\const g=mk(2);g.extra=1;delete g.length;Object.defineProperty(g,"name",{get(){return "dyn"}});
            \\out.push(Object.getOwnPropertyNames(g).join(),g.name,g.length);
            \\const h=Object.freeze(mk(3));out.push(show(h,"prototype"),Object.isFrozen(h));
            \\let threw=0;try{"use strict";Object.defineProperty(f,"caller",{value:1})}catch(e){threw=e instanceof TypeError}
            \\out.push(threw,Object.getOwnPropertyDescriptor(mk(4),"caller").value);
            \\class S{static #p=5;static read(){return S.#p}static name="own"}out.push(S.read(),S.name);
            \\const n=[].map;Object.defineProperty(n,"name",{value:"renamed"});out.push(n.name,n.length,mk(5).bind(0,1).name,mk(5).bind(0,1).length);
            \\out.join(" ")
        , "check.js");
        try testing.expectEqualStrings("1 9 N length,name,arguments,caller,prototype " ++
            "length/object/0/0/1 name/string/1/0/1 prototype/object/1/0/0 arguments/object/0/0/0 caller/object/0/0/0 " ++
            "length/number/0/0/1 name/string/0/0/1  k1 get x " ++
            "name,arguments,caller,prototype,extra dyn 0 prototype/object/0/0/0 true true  5 own renamed 1 bound F 1", result.bytes());
        // Cached reads must follow values that change in place.
        try testing.expectEqualStrings("ok", (try vm.eval(
            \\function names(o){return o.name+o.length}
            \\let q=mk(6),ans="ok";for(let i=0;i<80;i++){Object.defineProperty(q,"name",{value:"q"+i});Object.defineProperty(q,"length",{value:i});
            \\  if(names(q)!=="q"+i+i)ans="stale "+i;q.prototype={i};if(!(new q().i===i))ans="proto "+i}
            \\ans
        , "ic.js")).bytes());
    }
}
