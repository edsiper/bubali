//! Objects created by the runtime with a fixed set of properties, and new
//! properties assigned to plain objects. Both skip the generic definition
//! path, so compare every observable result in each tier and across GCs.
const std = @import("std");
const bubali = @import("root.zig");
const testing = std.testing;
const Engine = bubali.Engine;

const modes = [_]bubali.JitMode{ .off, .baseline, .optimized, .auto };

fn expect(source: []const u8, want: []const u8) !void {
    for (modes) |mode| {
        if (mode != .off and !bubali.jit_supported) continue;
        for ([_]usize{ 0, 1 }) |interval| {
            var vm = try Engine.init(testing.allocator, .{ .jit = mode, .threshold = 2, .gc_interval = interval });
            defer vm.deinit();
            for (0..3) |_| try testing.expectEqualStrings(want, (try vm.eval(source, "record.js")).bytes());
            try vm.collect();
            try testing.expectEqualStrings(want, (try vm.eval(source, "record.js")).bytes());
        }
    }
}

test "arguments objects keep their properties through reads and edits" {
    try expect(
        \\(()=>{
        \\  function s(){"use strict";return arguments}
        \\  function m(a,b){arguments[0]=9;b=7;return [a,arguments[1],arguments]}
        \\  const out=[];
        \\  for(let k=0;k<4;k++){
        \\    const a=s({v:k},2,3);
        \\    out.push(a.length,a[0].v,a[2],a[3],Object.getOwnPropertyNames(a).join("/"),[...a].length);
        \\    try{a.callee}catch(e){out.push(e.name)}
        \\    a[Symbol.for("q")]=4;a.x=1;a[1]=5;delete a[0];
        \\    out.push(Object.keys(a).join("/"),a[0],a[1],a[2],a[Symbol.for("q")]);
        \\    const [p,q,r]=m(1,2,3);
        \\    out.push(p,q,r.callee===m,Object.isFrozen(Object.freeze(r)),r[2]);
        \\    const g=s(1);Object.defineProperty(g,"0",{get(){return 42}});
        \\    out.push(g[0],s().length,s(1,2,3,4,5,6,7,8).length,s(1,2,3,4,5,6,7,8,9,10)[9]);
        \\  }
        \\  return out.slice(0,out.length/4).join()+":"+out.length
        \\})()
    , "3,0,3,,0/1/2/length/callee,3,TypeError,1/2/x,,5,3,4,9,7,true,true,3,42,0,8,10:84");
}

test "bound functions keep editable length and name" {
    try expect(
        \\(()=>{let r="";for(let i=0;i<4;i++){
        \\  const b=function foo(x,y,z){return this.k+x+y+z}.bind({k:1},2);
        \\  r=b.name+b.length+JSON.stringify(Object.getOwnPropertyDescriptor(b,"name"));
        \\  b.length=9;r+=b.length;Object.defineProperty(b,"length",{value:8});b.extra=5;delete b.name;
        \\  r+=b.length+Object.getOwnPropertyNames(b).join("/")+b(3,4)+b.bind()(1,1)}
        \\return r})()
    , "bound foo2{\"value\":\"bound foo\",\"writable\":false,\"enumerable\":false,\"configurable\":true}28length/extra105");
}

test "assigning a new property respects the prototype chain and extensibility" {
    try expect(
        \\(()=>{let r="";const key=(a,b)=>a+b;for(let i=0;i<4;i++){r="";
        \\  const p=Object.create({set zz(v){r+="s"+v},get ro(){return 1}});
        \\  p[key("z","z")]=3;p[key("r","o")]=4;r+=Object.keys(p).length;
        \\  (()=>{"use strict";try{p[key("r","o")]=4}catch(e){r+=e.name}})();
        \\  const q=Object.create(Object.freeze({fz:1}));q[key("f","z")]=2;r+=q.fz;
        \\  const n=Object.preventExtensions({});n[key("a","b")]=1;r+=n.ab;
        \\  const t=Object.create(new Proxy({},{set(o,k,v,x){r+="t"+k;return Reflect.set(o,k,v,x)}}));
        \\  t[key("h","i")]=1;r+=Object.keys(t);
        \\  const o={};o[Symbol.for("s")]=5;o[3]=1;o[1]=2;o.b=3;r+=Object.keys(o).join("/")+o[Symbol.for("s")];
        \\  const w={};for(let j=0;j<30;j++)w[key("k",j)]=j;r+=Object.keys(w).length+w.k29;
        \\  const d={};d[key("__pro","to__")]={y:7};r+=d.y+Object.keys(d).length}
        \\return r})()
    , "s30TypeError1undefinedthihi1/3/b5597");
}

test "deep callbacks stop with a RangeError before the native stack ends" {
    const Run = struct {
        fn deep(result: *(anyerror!void)) void {
            result.* = expectDeep();
        }
        fn expectDeep() !void {
            for (modes) |mode| {
                if (mode != .off and !bubali.jit_supported) continue;
                var vm = try Engine.init(testing.allocator, .{ .jit = mode, .threshold = 2 });
                defer vm.deinit();
                const value = try vm.eval(
                    \\(()=>{const steps=[f=>f(),f=>[2,1].sort(()=>{f();return 0}),f=>[1].map(f),f=>"a".replace(/a/g,f),
                    \\  f=>JSON.stringify({toJSON:f}),f=>JSON.parse("1",f),f=>new Proxy({},{get:f}).x,f=>Reflect.apply(f,null,[]),
                    \\  f=>f.bind(null)(),f=>new(class A extends(class{constructor(){f()}}){}),f=>eval("f()"),f=>Array.from([1],f)];
                    \\let n=0;for(const step of steps){const go=()=>step(go);try{go()}catch(e){n+=e instanceof RangeError}}
                    \\return n+"/"+steps.length})()
                , "deep.js");
                try testing.expectEqualStrings("12/12", value.bytes());
            }
        }
    };
    // The size of the main thread's stack on Linux and macOS.
    var result: anyerror!void = {};
    const thread = try std.Thread.spawn(.{ .stack_size = 8 * 1024 * 1024 }, Run.deep, .{&result});
    thread.join();
    try result;
}
