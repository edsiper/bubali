//! Background compilation with changes between the copy of the compiler's
//! inputs and the installation of the image.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const background = @import("jit_background.zig");
const Shell = @import("shell.zig").Shell;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const Setup = struct {
    vm: rt.Engine,
    shell: Shell,

    fn init(s: *Setup) !*background.Background {
        if (!background.supported) return error.SkipZigTest;
        const io = std.testing.io;
        s.vm = try rt.Engine.init(std.testing.allocator, .{ .io = io, .jit_background = .on });
        errdefer s.vm.deinit();
        s.shell = .{ .started = std.Io.Clock.awake.now(io), .expose_gc = true };
        try s.shell.install(&s.vm);
        const b = background.Background.start(&s.vm) orelse return error.NoThread;
        s.vm.background = b;
        b.hold.store(true, .release);
        return b;
    }
    fn deinit(s: *Setup) void {
        s.shell.deinit(&s.vm);
        s.vm.deinit();
    }
    fn run(s: *Setup, expected: []const u8, source: []const u8) !void {
        try std.testing.expectEqualStrings(expected, (try s.vm.eval(source, "background.js")).bytes());
    }
};

test "a held compilation leaves the function in its lower tier until it is installed" {
    var s: Setup = undefined;
    const b = try s.init();
    defer s.deinit();
    try s.run("600", "function add(o,n){return o.x+n} const o={x:1}; let t=0; for(let i=0;i<300;i++)t+=add(o,1); String(t)");
    try expect(b.stats.jobs > 0);
    try expectEqual(0, b.stats.installed);
    try expectEqual(0, s.vm.stats.optimized_compilations);
    b.settle();
    try s.run("a1,3", "for(let i=0;i<300;i++)t+=add(o,1); [add({x:'a'},1),add({y:0,x:2},1)].join()");
    try expect(b.stats.installed > 0);
    try expect(s.vm.stats.optimized_entries > 0);
    try expectEqual(0, b.stats.stale + b.stats.failed);
}

test "collections while a copy is pending keep its image usable" {
    var s: Setup = undefined;
    const b = try s.init();
    defer s.deinit();
    try s.run("1200",
        \\class P{constructor(x){this.x=x;this.next=null} get(){return this.x}}
        \\function make(i){const p=new P(i&3);p.next=new P(1);return p.get()+p.next.get()}
        \\let t=0; for(let i=0;i<480;i++)t+=make(i); String(t)
    );
    try expect(b.stats.jobs > 0);
    try s.run("ok", "for(let i=0;i<4;i++){gc();let a=[];for(let j=0;j<5000;j++)a.push({j,s:'v'+j})} 'ok'");
    b.settle();
    try s.run("1200", "t=0;gc();for(let i=0;i<480;i++){t+=make(i);if(i%97==0)gc()} String(t)");
    try expect(b.stats.installed > 0);
}

test "freeing a program cancels queued and finished compilations of its functions" {
    for ([_]bool{ false, true }) |compiled| {
        var s: Setup = undefined;
        const b = try s.init();
        defer s.deinit();
        const code = try s.vm.compile("(function(){function f(o){return o.x*2} let t=0;for(let i=0;i<300;i++)t+=f({x:i});return String(t)})()", "gone.js");
        try std.testing.expectEqualStrings("89700", (try s.vm.run(code)).bytes());
        try expect(b.stats.jobs > 0);
        if (compiled) b.settle();
        s.vm.releaseCode(code);
        try s.vm.collect();
        try expect(s.vm.stats.programs_freed > 0);
        try expectEqual(b.stats.jobs, b.stats.canceled);
        b.settle();
        try s.run("6", "String([1,2,3].reduce((a,b)=>a+b))");
    }
}

test "an engine can exit with queued compilations" {
    var s: Setup = undefined;
    const b = try s.init();
    defer s.deinit();
    try s.run("300", "function one(o){return o.v} let t=0;for(let i=0;i<300;i++)t+=one({v:1});String(t)");
    try expect(b.stats.jobs > 0);
}

test "a lexical number that changes before installation is read again" {
    var s: Setup = undefined;
    const b = try s.init();
    defer s.deinit();
    try s.run("900", "let k=3; function scaled(o){return o.x*k} let t=0;for(let i=0;i<300;i++)t+=scaled({x:1});String(t)");
    try expect(b.stats.jobs > 0);
    b.settle();
    try s.run("1500", "k=5;t=0;for(let i=0;i<300;i++)t+=scaled({x:1});String(t)");
    try expect(b.stats.stale > 0);
}

test "a global that becomes read-only before installation is not written by inlined code" {
    var s: Setup = undefined;
    const b = try s.init();
    defer s.deinit();
    try s.run("300",
        \\var total=0;
        \\function put(n){total=n}
        \\function outer(o){put(o.x);return total}
        \\let last;for(let i=1;i<=300;i++)last=outer({x:i});String(last)
    );
    try expect(b.stats.jobs > 0);
    b.settle();
    try s.run("300,300", "Object.defineProperty(globalThis,'total',{writable:false}); for(let i=0;i<300;i++)last=outer({x:7});[last,total].join()");
    try expect(b.stats.stale > 0);
}

test "a field that widens before installation retires the copied assumption" {
    var s: Setup = undefined;
    const b = try s.init();
    defer s.deinit();
    try s.run("45150",
        \\class N{constructor(v){this.v=v}}
        \\function sum(a){let t=0;for(let i=0;i<a.length;i++)t+=a[i].v;return t}
        \\const a=[];for(let i=1;i<=300;i++)a.push(new N(i));
        \\let r;for(let i=0;i<60;i++)r=sum(a);String(r)
    );
    try expect(b.stats.jobs > 0);
    b.settle();
    // The same object is reached through two names.
    try s.run("45149.5,0xy", "const alias=a[0];alias.v=.5;for(let i=0;i<60;i++)r=sum(a);alias.v='xy';[r,sum([{v:0},a[0]])].join()");
}

test "a buffer detached before installation is not read" {
    var s: Setup = undefined;
    const b = try s.init();
    defer s.deinit();
    try s.run("600",
        \\const bytes=new Uint8Array(new ArrayBuffer(8)).fill(2);
        \\function at(i){return bytes[i]}
        \\let t=0;for(let i=0;i<300;i++)t+=at(i&7);String(t)
    );
    try expect(b.stats.jobs > 0);
    b.settle();
    try s.run("undefined", "bytes.buffer.transfer();let v;for(let i=0;i<300;i++)v=at(i&7);String(v)");
}

test "throws and side exits after a background installation run each effect once" {
    var s: Setup = undefined;
    const b = try s.init();
    defer s.deinit();
    const source =
        \\var log=[];
        \\function leaf(o){o.n++; if(o.n%50==0)throw new Error('e'+o.n); return o.x}
        \\function middle(o){try{return leaf(o)}finally{o.f++}}
        \\function top(o){try{return middle(o)+1}catch(e){log.push(e.message);return 0}}
        \\var o={n:0,f:0,x:1},t=0;for(let i=0;i<400;i++)t+=top(o);
        \\[t,o.n,o.f,log.length,log[7]].join()
    ;
    try s.run("784,400,400,8,e400", source);
    try expect(b.stats.jobs > 0);
    b.settle();
    try s.run("784,400,400,8,e400", "o={n:0,f:0,x:1};t=0;log=[];for(let i=0;i<400;i++)t+=top(o);[t,o.n,o.f,log.length,log[7]].join()");
    try expect(b.stats.installed > 0);
    try s.run("7,1,1", "let seen=[];const g={n:0,f:0,get x(){gc();seen.push(this.n,this.f+1);return 6}};[top(g),seen].join()");
}

test "a call target learned while waiting is compiled before installation" {
    var s: Setup = undefined;
    const b = try s.init();
    defer s.deinit();
    try s.run("600",
        \\function twice(x){return x*2}
        \\function late(o,f){return f?twice(o.x):o.x*2}
        \\let t=0;for(let i=0;i<300;i++)t+=late({x:1},i>200);String(t)
    );
    try expect(b.stats.jobs > 0);
    b.settle();
    try s.run("600", "t=0;for(let i=0;i<300;i++)t+=late({x:1},true);String(t)");
    try expect(b.stats.repeated > 0);
    b.settle();
    try s.run("600", "t=0;for(let i=0;i<300;i++)t+=late({x:1},true);String(t)");
    try expect(b.stats.installed > 0);
    try expect(s.vm.stats.inline_hits > 200);
}

test "limits and a shared heap budget keep compilation on the engine's thread" {
    if (!background.supported) return error.SkipZigTest;
    for ([_]rt.Options{
        .{ .jit_background = .on, .fuel = 1 << 40 },
        .{ .jit_background = .on, .max_heap_bytes = 1 << 28 },
        .{ .jit_background = .on, .jit = .optimized },
        .{ .jit_background = .on, .profile = true },
    }) |options| {
        var vm = try rt.Engine.init(std.testing.allocator, options);
        defer vm.deinit();
        _ = try vm.eval("function f(o){return o.x} let t=0;for(let i=0;i<500;i++)t+=f({x:1});t", "limits.js");
        try expect(vm.background == null);
    }
}

test "machine code from a copy matches direct compilation" {
    if (!background.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{ .jit_background = .check });
    defer vm.deinit();
    const result = try vm.eval(
        \\class A{constructor(x){this.x=x} get(i){return this.x+i}}
        \\class B extends A{get(i){return super.get(i)*2}}
        \\let scale=2; var total=0;
        \\const words=['a','b','c','d'], bytes=new Uint8Array(64).fill(3);
        \\function pick(s){switch(s){case 'a':return 1;case 'b':return 2;case 'c':return 3;case 'd':return 4}return 0}
        \\function view(n){let t=0;for(let i=0;i<n;i++)t+=bytes[i];return t}
        \\function step(o,i){total+=o.get(i)*scale;return {a:i,b:[i,o.x],c:pick(words[i&3])}}
        \\let r;for(let i=0;i<600;i++){r=step(i%3?new A(i):new B(i),i);total+=view(i&63)+r.b[1]+r.c}
        \\String(total)
    , "check.js");
    const expected = blk: {
        var plain = try rt.Engine.init(std.testing.allocator, .{ .jit = .off });
        defer plain.deinit();
        const value = try plain.eval(
            \\let t=0;for(let i=0;i<600;i++){t+=(i%3?2*i:4*i)*2;t+=3*(i&63)+i+1+(i&3)}String(t)
        , "sum.js");
        break :blk try std.testing.allocator.dupe(u8, value.bytes());
    };
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, result.bytes());
    const counts = vm.background_check.?.counts;
    try expect(counts.same > 3);
    try expectEqual(0, counts.different);
    try expectEqual(0, counts.stale);
    try expectEqual(0, counts.leaks);
}
