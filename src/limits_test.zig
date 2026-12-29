//! Host permissions, shared allowances and the cost of native work.
const std = @import("std");
const t = std.testing;
const rt = @import("vm.zig");
const VM = rt.Engine;
const Shell = @import("shell.zig").Shell;
const Permissions = @import("limits.zig").Permissions;

fn expectJs(options: rt.Options, expected: []const u8, source: []const u8) !void {
    var vm = try VM.init(t.allocator, options);
    defer vm.deinit();
    const value = vm.eval(source, "limits.js") catch |err| {
        if (err == error.Exception) std.debug.print("{s}\n", .{try vm.valueText(vm.temp(), vm.exception)});
        return err;
    };
    try t.expectEqualStrings(expected, try vm.string(value));
}

const attempt = "const f=g=>{try{return String(g())}catch(e){return e.name}};";

test "the untrusted profile denies every permission and sets every limit" {
    const o = rt.Options.untrusted;
    try t.expect(o.fuel != 0 and o.max_heap_bytes != 0 and o.max_workers != 0);
    try t.expectEqual(Permissions.none, o.permissions);
    try t.expect(o.jit == .off and !o.can_block and o.module_dir == null);
    try expectJs(o, "EvalError,EvalError,EvalError,EvalError,EvalError,EvalError,7", attempt ++
        \\const sources=[()=>eval("1"),()=>(0,eval)("1"),()=>Function("return 1")(),()=>new (async()=>{}).constructor("1"),
        \\  ()=>Reflect.construct((function*(){}).constructor,["1"]),()=>(()=>{}).constructor("1"),()=>eval(7)];
        \\sources.map(f).join()
    );
    try expectJs(o, "TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,86400000", attempt ++
        \\[()=>Date.now(),()=>new Date(),()=>Date(),()=>Temporal.Now.instant(),()=>new Intl.DateTimeFormat("en").format(),
        \\ ()=>console.time("x"),()=>+new Date(86400000)].map(f).join()
    );
    try expectJs(o, "TypeError,undefined,undefined,undefined,undefined", attempt ++
        \\[f(Math.random),typeof WebAssembly,typeof SharedArrayBuffer,typeof Worker,typeof read].join()
    );
    try expectJs(o, "UTC,RangeError,+05:30", attempt ++
        \\[Temporal.Now.timeZoneId(),f(()=>new Intl.DateTimeFormat("en",{timeZone:"America/Santiago"})),
        \\ new Intl.DateTimeFormat("en",{timeZone:"+05:30"}).resolvedOptions().timeZone].join()
    );
    try expectJs(o, "TypeError", attempt ++ "f(()=>new ShadowRealm().evaluate('1'))");
}

test "the host chooses the clock and the random sequence" {
    var o = rt.Options.untrusted;
    o.permissions.clock = .{ .fixed = 1234567 };
    o.permissions.entropy = .{ .seed = 42 };
    const source = "[Date.now(),+new Date(),Temporal.Now.instant().epochMilliseconds,Math.random()!==Math.random(),Math.random()].join()";
    var first: [100]u8 = undefined;
    var len: usize = 0;
    for ([_]u64{ 42, 42, 0 }, 0..) |seed, i| {
        o.permissions.entropy.seed = seed;
        var vm = try VM.init(t.allocator, o);
        defer vm.deinit();
        const s = (try vm.eval(source, "host.js")).bytes();
        try t.expect(std.mem.startsWith(u8, s, "1234567,1234567,1234567,true,0."));
        if (i == 0) {
            @memcpy(first[0..s.len], s);
            len = s.len;
        } else try t.expectEqual(i == 1, std.mem.eql(u8, first[0..len], s));
    }
}

test "the host can evaluate and grant eval on its own" {
    var o = rt.Options.untrusted;
    o.permissions.eval = true;
    try expectJs(o, "3,4", "[eval('1+2'),Function('return 4')()].join()");
}

test "native work spends fuel" {
    for ([_][]const u8{
        "JSON.parse('['+'1,'.repeat(3000000)+'1]')",
        "JSON.stringify('x'.repeat(30000000))",
        "eval('var a=[' + '{a:1,b:[2,3]},'.repeat(200000) + ']')",
        "Function('return ' + '1+'.repeat(500000)+'1')",
        "Array(3e6).join('ab')",
        "'x'.repeat(30000000).normalize('NFD')",
        "let s='ab'.repeat(20000); Array.from({length:3000},(_, i)=>s+i).sort()",
        "'a'.repeat(2000000).replaceAll('a',()=>'b')",
        "new Float64Array(200000).map((_, i)=>-i).sort()",
        "/(a|b|ab)*c/.exec('ab'.repeat(50000))",
    }) |source| {
        var vm = try VM.init(t.allocator, .{ .fuel = 60000, .max_heap_bytes = 512 * 1024 * 1024, .jit = .off });
        defer vm.deinit();
        t.expectError(error.ExecutionLimit, vm.eval(source, "work.js")) catch |err| {
            std.debug.print("not charged: {s}\n", .{source});
            return err;
        };
    }
}

test "a hot numeric method still spends a call and obeys the depth limit" {
    const V = @import("value.zig").Value;
    for ([_]@import("bytecode.zig").Mode{ .off, .baseline, .auto, .optimized }) |tier| {
        if (!@import("bytecode.zig").supported and tier != .off) continue;
        var vm = try VM.init(t.allocator, .{ .fuel = 100000, .jit = tier });
        defer vm.deinit();
        const mul = try vm.eval("function mul(x,y) { return Math.imul(x,y) } mul", "product.js");
        try vm.retain(mul);
        defer vm.release(mul);
        const args = &[_]V{ V.int(7), V.int(6) };
        for (0..100) |_| try t.expectEqual(V.int(42), try vm.call(mul, V.undef, args));
        if (tier == .auto or tier == .optimized) try t.expect(vm.stats.fast_calls > 0);
        vm.unpaid_work = 0;
        vm.fuel = 2;
        try t.expectEqual(V.int(42), try vm.call(mul, V.undef, args));
        try t.expectEqual(0, vm.fuelLeft());
        vm.fuel = 1;
        try t.expectError(error.ExecutionLimit, vm.call(mul, V.undef, args));
        vm.renewFuel();
        vm.options.max_call_depth = 1;
        try t.expectError(error.Exception, vm.call(mul, V.undef, args));
    }
}

test "numeric calls preserve conversions, exact arity and target replacement while metered" {
    try expectJs(.{ .fuel = 500000 }, "42,20,1,42,-Infinity,9,6,11",
        \\const ops = { product: Math.imul };
        \\function multiply(a,b) { return ops.product(a,b) }
        \\for (let i=0; i<120; i++) multiply(i,2);
        \\let calls = 0;
        \\const result = [multiply(7,6), multiply({valueOf(){ calls++; return 5 }},4), calls];
        \\ops.product = (x,y) => x+y;
        \\result.push(multiply(39,3), 1/Math.min(+0,-0), Math.max(1,3,9), Math.hypot(2,4,4));
        \\ops.product = Math.imul;
        \\try { multiply(3n,4) } catch (e) { if (e instanceof TypeError) result.push(11) }
        \\result.join()
    );
}

test "an interrupt stops native work and the parser" {
    const units: [200000][4]u8 = @splat("x=1;".*);
    const big: []const u8 = @ptrCast(&units);
    var stop: std.atomic.Value(bool) = .init(true);
    var vm = try VM.init(t.allocator, .{ .interrupt = &stop });
    defer vm.deinit();
    try t.expectError(error.ExecutionLimit, vm.compile(big, "big.js"));
    try t.expectError(error.ExecutionLimit, vm.work(1));
    stop.store(false, .release);
    vm.releaseCode(try vm.compile(big, "big.js"));
}

test "temporary storage counts towards the heap limit" {
    for ([_][]const u8{
        "eval('['+'{a:1,b:[2,3]},'.repeat(300000)+']')",
        "Function('return ['+'{a:1,b:[2,3]},'.repeat(300000)+']')",
        "Array.from({length:3000000},(_,i)=>i).join('--')",
    }) |source| {
        var counting = std.heap.DebugAllocator(.{ .enable_memory_limit = true }).init;
        defer _ = counting.deinit();
        const limit = 32 * 1024 * 1024;
        var vm = try VM.init(counting.allocator(), .{ .max_heap_bytes = limit, .jit = .off });
        defer vm.deinit();
        // GC metadata, stacks and a retained page are outside the limit.
        counting.requested_memory_limit = limit + 12 * 1024 * 1024;
        try t.expectError(error.MemoryLimit, vm.eval(source, "scratch.js"));
        try t.expectEqual(3, (try vm.eval("1+2", "after.js")).asNum());
        const b = vm.heap.budget.?;
        try t.expect(b.used + b.working < 4 * 1024 * 1024);
    }
}

const Run = struct { fuel: u64 = 0, heap: usize = 0, workers: u32 = 0, permissions: Permissions = .{}, restricted: bool = true, interrupt: ?*const std.atomic.Value(bool) = null };

fn runShell(r: Run, source: []const u8, buf: []u8) ![]const u8 {
    var threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var out = std.Io.Writer.fixed(buf);
    var vm = try VM.init(std.heap.smp_allocator, .{
        .io = io,
        .fuel = r.fuel,
        .max_heap_bytes = r.heap,
        .max_workers = r.workers,
        .permissions = r.permissions,
        .interrupt = r.interrupt,
        .output = &out,
        .error_output = &out,
    });
    defer vm.deinit();
    var shell = Shell{ .started = std.Io.Clock.awake.now(io), .restricted = r.restricted };
    defer shell.deinit(&vm);
    try shell.install(&vm);
    _ = vm.eval(source, "main.js") catch |err| return if (err == error.Exception) (try vm.valueText(vm.temp(), vm.exception)) else err;
    try shell.runEvents(&vm);
    return out.buffered();
}

const worker_source =
    \\const w=new Worker(function(){ onmessage=e=>{
    \\  let n=0; for(let i=0;i<e.data;i++) n+=i; postMessage(n); close() }},{type:"function"});
    \\
;

test "workers spend their parent's fuel" {
    var buf: [400]u8 = undefined;
    const source = worker_source ++ "w.postMessage(20000); print(w.getMessage()); let n=0; for(let i=0;i<20000;i++)n+=i; print(n)";
    try t.expectEqualStrings("199990000\n199990000\n", try runShell(.{ .fuel = 200000 }, source, &buf));
    // Enough for either side alone.
    try t.expectError(error.ExecutionLimit, runShell(.{ .fuel = 30000 }, source, &buf));
}

test "workers share the heap limit and give it back" {
    var buf: [400]u8 = undefined;
    const source =
        \\function run(){
        \\  const w=new Worker(function(){ let keep=[]; for(let i=0;i<12;i++) keep.push(new Uint8Array(1<<20)); postMessage(keep.length) },{type:"function"});
        \\  const n=w.getMessage(); w.terminateAndWait(); return n;
        \\}
        \\
    ;
    try t.expectEqualStrings("12,12,12\n", try runShell(.{ .heap = 24 << 20 }, source ++ "print([run(),run(),run()].join())", &buf));
    const held = "let mine=[]; for(let i=0;i<16;i++) mine.push(new Uint8Array(1<<20)); print(run()); mine.length";
    try t.expect(std.mem.indexOf(u8, try runShell(.{ .heap = 24 << 20 }, source ++ held, &buf), "Worker stopped: MemoryLimit") != null);
}

test "queued messages count towards the shared heap limit" {
    var buf: [400]u8 = undefined;
    try t.expectError(error.MemoryLimit, runShell(.{ .heap = 32 << 20 },
        \\const w=new Worker(function(){ onmessage=()=>{ for(;;); } },{type:"function"});
        \\for(let i=0;i<1000;i++) w.postMessage(new Uint8Array(1<<20));
    , &buf));
}

test "the number of workers is limited across generations" {
    var buf: [400]u8 = undefined;
    try t.expectEqualStrings("RangeError: Worker limit reached", try runShell(.{ .workers = 3 },
        \\for(let i=0;i<4;i++) new Worker(function(){},{type:"function"}).terminateAndWait();
    , &buf));
    try t.expectEqualStrings("RangeError\n", try runShell(.{ .workers = 1 },
        \\const w=new Worker(function(){ try { new Worker(function(){},{type:"function"}); postMessage("no") } catch(e) { postMessage(e.name) } },{type:"function"});
        \\print(w.getMessage());
    , &buf));
}

test "workers inherit permissions and the parent's interrupt" {
    var buf: [400]u8 = undefined;
    var allowed = Permissions.none;
    allowed.workers = true;
    try t.expectEqualStrings("TypeError,TypeError,EvalError,undefined,undefined\n", try runShell(.{ .permissions = allowed },
        \\const w=new Worker(function(){
        \\  const f=g=>{try{return String(g())}catch(e){return e.name}};
        \\  postMessage([f(()=>Date.now()),f(Math.random),f(()=>eval("1")),typeof WebAssembly,typeof setTimeout].join())
        \\},{type:"function"}); print(w.getMessage());
    , &buf));
    try t.expectEqualStrings("EvalError,TypeError,1\n", try runShell(.{ .permissions = allowed },
        \\const f=g=>{try{return String(g())}catch(e){return e.name}};
        \\const g=function(){postMessage(1)}; g.toString=()=>"function(){postMessage(2)}";
        \\print([f(()=>new Worker("postMessage(1)",{type:"string"})),f(()=>new Worker(new Proxy(g,{}),{type:"function"})),
        \\  new Worker(g,{type:"function"}).getMessage()].join());
    , &buf));
    // Nothing terminates this worker except the flag of the first engine.
    var stop: std.atomic.Value(bool) = .init(false);
    const timer = try std.Thread.spawn(.{}, struct {
        fn run(flag: *std.atomic.Value(bool)) void {
            const io = std.Io.Threaded.global_single_threaded.io();
            std.Io.sleep(io, .fromMilliseconds(100), .awake) catch {};
            flag.store(true, .release);
        }
    }.run, .{&stop});
    defer timer.join();
    const result = runShell(.{ .interrupt = &stop }, "const w=new Worker(function(){for(;;);},{type:'function'}); w.getMessage()", &buf);
    try t.expect(result == error.ExecutionLimit or result == error.Terminated);
}

test "a restricted shell offers nothing beyond its permissions" {
    var buf: [400]u8 = undefined;
    try t.expectEqualStrings("\n", try runShell(.{ .permissions = .none },
        \\print(["Worker","setTimeout","performance","read","load","readbuffer","writeFile","readline","quit","Realm","os","d8","gc","importScripts"].filter(n=>n in globalThis).join())
    , &buf));
}

test "snapshots do not bring back denied globals or spent fuel" {
    var allowed = try VM.init(t.allocator, .{ .fuel = 100000, .jit = .off });
    defer allowed.deinit();
    _ = try allowed.eval("let n=0; for(let i=0;i<1000;i++) n++", "save.js");
    const image = try allowed.saveSnapshot(t.allocator);
    defer t.allocator.free(image);
    try t.expectError(error.SnapshotIncompatible, VM.fromSnapshot(t.allocator, .untrusted, image));
    var copy = try VM.fromSnapshot(t.allocator, .{ .jit = .off }, image);
    defer copy.deinit();
    try t.expectEqual(allowed.fuel, copy.fuel);
}

test "renewed fuel reaches engines that already share theirs" {
    var threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var vm = try VM.init(std.heap.smp_allocator, .{ .io = io, .fuel = 60000, .jit = .off });
    defer vm.deinit();
    var shell = Shell{ .started = std.Io.Clock.awake.now(io), .restricted = true };
    defer shell.deinit(&vm);
    try shell.install(&vm);
    _ = try vm.eval("new Worker(function(){},{type:'function'}).terminateAndWait()", "start.js");
    const code = try vm.compile("{let n=0; for(let i=0;i<20000;i++) n++}", "loop.js");
    defer vm.releaseCode(code);
    for (0..4) |_| {
        vm.renewFuel();
        _ = try vm.run(code);
    }
    try t.expectError(error.ExecutionLimit, while (true) {
        _ = vm.run(code) catch |err| break @as(rt.Error!void, err);
    });
}

test "charging for work does not change results around split surrogates" {
    const source =
        \\let out=[], long="x".repeat(300);
        \\for (const s of ["","\ud834","\udd1e","𝄞b","a𝄞","𝄞𝄞é\ud834","\udd1e𝄞a𝄞",long+"𝄞"+long+"𝄞é"])
        \\  for (const n of ["","\ud834","\udd1e","𝄞","b","é","a𝄞","\udd1e𝄞",long,long+"𝄞"]) {
        \\    for (const i of [undefined,-1,0,1,2,3,301,302,303,1e9])
        \\      out.push(s.indexOf(n,i),s.lastIndexOf(n,i),s.includes(n,i),s.startsWith(n,i),s.endsWith(n,i));
        \\    out.push(JSON.stringify(s.split(n)),s.split(n,2).length,s.replace(n,"<$&$`$'>"),s.replaceAll(n,(m,i)=>m.length+":"+i),s.trim()===s,s.isWellFormed());
        \\  }
        \\for (const s of ["𝄞b","ab𝄞","𝄞",long+"𝄞"+long]) for (const f of ["u","gu","yu","gdu","g","y","giu"]) for (const p of ["","y","b","^","$","𝄞",".","(.)\\1?","[^x]"])
        \\  for (let i=0;i<4;i++) { const r=RegExp(p,f); r.lastIndex=i; const m=r.exec(s); out.push(m&&m.index+m[0],r.lastIndex,s.replace(r,"-"),s.search(r)); }
        \\out.join("|")
    ;
    var plain = try VM.init(t.allocator, .{});
    defer plain.deinit();
    const expected = (try plain.eval(source, "plain.js")).bytes();
    for ([_]rt.Options{ .{ .fuel = 1 << 40 }, .{ .fuel = 1 << 40, .jit = .off }, .{ .max_heap_bytes = 1 << 28 } }) |o| {
        var vm = try VM.init(t.allocator, o);
        defer vm.deinit();
        try t.expectEqualStrings(expected, (try vm.eval(source, "charged.js")).bytes());
    }
}
