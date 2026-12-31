//! End-to-end checks of bubali-sandbox. Arguments: the runner, and its test
//! build that can make system calls as an attacker would.
const std = @import("std");
const bubali = @import("bubali");
const sandbox = bubali.sandbox;
const Outcome = sandbox.Outcome;
const a = std.heap.smp_allocator;

var runner: []const u8 = undefined;
var prober: []const u8 = undefined;

fn echo(_: ?*anyopaque, alloc: std.mem.Allocator, request: sandbox.Request) anyerror![]const u8 {
    const name = request.name;
    if (std.mem.eql(u8, name, "fail")) return error.Secret;
    if (std.mem.eql(u8, name, "big")) return alloc.alloc(u8, 2 << 20);
    if (std.mem.eql(u8, name, "bytes")) return "\xff\x00\xc3";
    return request.argument;
}
const handler: sandbox.Handler = .{ .names = &.{ "echo", "fail", "big", "bytes" }, .call = echo };

const Case = struct {
    name: []const u8,
    source: []const u8,
    want: Outcome,
    out: ?[]const u8 = null,
    message: []const u8 = "",
    o: sandbox.Options = .{ .exe = "" },
    probe: bool = false,
    /// Allowed time, startup and scheduling delays included.
    max_ms: u64 = 4000,
    min_ms: u64 = 0,
    max_rss: usize = 0,
};

const strict = sandbox.Options{ .exe = "", .level = .strict };
const isolated = sandbox.Options{ .exe = "" };

fn with(base: sandbox.Options, change: anytype) sandbox.Options {
    var o = base;
    inline for (@typeInfo(@TypeOf(change)).@"struct".field_names) |name| @field(o, name) = @field(change, name);
    return o;
}

const attempt = "const f=g=>{try{return String(g())}catch(e){return e.name}};";
const denied = attempt ++
    \\print([()=>Date.now(),()=>new Date(),()=>Math.random(),()=>eval("1"),()=>Function("1"),()=>Temporal.Now.instant()].map(f).join());
    \\print(["WebAssembly","SharedArrayBuffer","Worker","setTimeout","performance","read","load","readbuffer","writeFile","readline","quit","os","Realm","d8","host","process","require","fetch"].filter(n=>n in globalThis).length);
    \\import("/etc/passwd").then(()=>print("loaded"),e=>print(e.name));
;
const denied_out = "TypeError,TypeError,TypeError,EvalError,EvalError,TypeError\n0\nTypeError\n";

const cases = [_]Case{
    .{ .name = "isolated runs", .source = "print([1,2,3].map(x=>x*2).join())", .want = .ok, .out = "2,4,6\n", .o = isolated },
    .{ .name = "strict runs", .source = "print([1,2,3].map(x=>x*2).join())", .want = .ok, .out = "2,4,6\n", .o = strict },
    .{ .name = "isolated denies all", .source = denied, .want = .ok, .out = denied_out, .o = isolated },
    .{ .name = "strict denies all", .source = denied, .want = .ok, .out = denied_out, .o = strict },
    .{ .name = "compiled code runs", .source = "function g(i){return i*3|0} let n=0; for(let i=0;i<3e7;i++) n=(n+g(i))|0; print(n)", .want = .ok, .out = "1539553984\n", .o = isolated },
    .{ .name = "grants", .source = attempt ++ "print([f(()=>eval('2+3')),f(()=>Date.now()),f(()=>typeof Math.random()),typeof WebAssembly].join())", .want = .ok, .out = "5,77,number,object\n", .o = with(isolated, .{ .eval = true, .random = true, .wasm = true, .clock = .fixed, .fixed_clock_ms = 77 }) },
    .{ .name = "exception", .source = "throw new RangeError('no é')", .want = .exception, .message = "RangeError: no é", .o = isolated },
    .{ .name = "syntax error", .source = "let let", .want = .exception, .message = "script.js:1", .o = isolated },
    .{ .name = "rejection", .source = "Promise.reject(new Error('later'))", .want = .exception, .message = "Error: later", .o = isolated },
    .{ .name = "source from bytes", .source = "print('\xff')", .want = .ok, .o = isolated },

    .{ .name = "endless loop, JIT", .source = "for(;;);", .want = .timeout, .min_ms = 300, .max_ms = 900, .o = with(isolated, .{ .timeout_ms = 300 }) },
    .{ .name = "endless loop, strict", .source = "for(;;);", .want = .fuel, .o = strict },
    .{ .name = "endless regexp", .source = "/^(a|a)*$/.exec('a'.repeat(60)+'b');/(?=(a*)*b)\\1/.exec('a'.repeat(5000));for(;;)/(a*)*b/.exec('a'.repeat(30))", .want = .timeout, .max_ms = 900, .o = with(isolated, .{ .timeout_ms = 300 }) },
    .{ .name = "endless native work", .source = "let s='é'.repeat(4000000);for(;;)s.indexOf('zz')", .want = .timeout, .max_ms = 900, .o = with(isolated, .{ .timeout_ms = 300 }) },
    .{ .name = "endless promises", .source = "(async()=>{for(;;)await 1})()", .want = .timeout, .max_ms = 900, .o = with(isolated, .{ .timeout_ms = 300 }) },
    .{ .name = "endless timer", .source = "setTimeout(()=>{},1e9)", .want = .timeout, .max_ms = 900, .o = with(isolated, .{ .timeout_ms = 300, .clock = .system }) },
    .{ .name = "processor time", .source = "for(;;);", .want = .cpu_time, .min_ms = 900, .max_ms = 5000, .o = with(isolated, .{ .cpu_seconds = 1, .timeout_ms = 20000 }) },

    .{ .name = "heap", .source = "let a=[];for(;;)a.push({x:a.length})", .want = .memory, .max_rss = 110 << 20, .o = isolated },
    .{ .name = "heap, strict", .source = "let a=[];for(;;)a.push({x:a.length})", .want = .memory, .max_rss = 110 << 20, .o = strict },
    .{ .name = "one large buffer", .source = attempt ++ "print(f(()=>new ArrayBuffer(1e8).byteLength))", .want = .memory, .o = isolated },
    .{ .name = "address space", .source = "let a=[];for(;;)a.push({x:[a.length]})", .want = .memory, .max_rss = 100 << 20, .o = with(isolated, .{ .memory_bytes = 64 << 20, .heap_bytes = 1 << 30 }) },
    .{ .name = "string growth", .source = "let s='x';for(;;)s=(s+s).toUpperCase()", .want = .memory, .max_rss = 110 << 20, .o = isolated },
    .{ .name = "deep recursion", .source = "let n=0;function g(){n++;g()} try{g()}catch(e){print(e.name)}", .want = .ok, .out = "RangeError\n", .o = isolated },
    .{ .name = "deep recursion, strict", .source = "let n=0;function g(){n++;g()} try{g()}catch(e){print(e.name)}", .want = .ok, .out = "RangeError\n", .o = strict },

    // The stack counts towards the address space. It must not run out first.
    .{ .name = "deep recursion, little memory", .source = "let keep=[];const g=()=>{keep.push(new Uint8Array(4096).fill(1));return [1].map(()=>g()).length};for(;;)try{g()}catch(e){if(!(e instanceof RangeError))throw e}", .want = .memory, .o = with(isolated, .{ .memory_bytes = 8 << 20, .heap_bytes = 1 << 30 }) },
    .{ .name = "nested callbacks", .source = attempt ++ "let o={};o.toString=()=>[o].map(String).join();print(f(()=>String(o)),f(()=>JSON.stringify({toJSON(){return JSON.stringify(this)}})),f(()=>'a'.replace(/a/,function r(){return 'a'.replace(/a/,r)})))", .want = .ok, .out = "RangeError RangeError RangeError\n", .o = isolated },
    .{ .name = "nested source", .source = attempt ++ "const n=(a,b)=>f(()=>eval(a.repeat(20000)+'1'+b.repeat(20000)));print([n('(',')'),n('[',']'),n('{x:','}'),n('-',''),n('()=>','')].every(x=>typeof x==='string'))", .want = .ok, .out = "true\n", .o = with(isolated, .{ .eval = true }) },
    .{ .name = "nested data", .source = attempt ++ "print(f(()=>JSON.parse('['.repeat(1e6))),f(()=>{let a=[];for(let i=0;i<1e5;i++)a=[a];return JSON.stringify(a)}),f(()=>RegExp('('.repeat(1e5)+')'.repeat(1e5)).test('')).length>0)", .want = .ok, .o = isolated },

    .{ .name = "output limit", .source = "for(;;)print('0123456789')", .want = .output_limit, .out = "0123456789\n0123456789\n01", .o = with(isolated, .{ .max_output_bytes = 24 }) },
    .{ .name = "host calls", .source = "print(host.call('echo','é\\u0000😀')); print(host.call('bytes').length)", .want = .ok, .out = "é\x00😀\n3\n", .o = with(isolated, .{ .handler = handler }) },
    .{ .name = "host errors", .source = attempt ++ "const m=n=>{try{return host.call(n)}catch(e){return e.message}}; print(['fail','big','other','','x'.repeat(300)].map(m).join('|'),f(()=>host.call('echo','x'.repeat(2e6))),f(()=>host.call()))", .want = .ok, .out = "Host function failed|Host reply too large|Unknown host function|Unknown host function|Unknown host function RangeError TypeError\n", .o = with(isolated, .{ .handler = handler }) },
    .{ .name = "host call limit", .source = "for(;;)host.call('echo','')", .want = .call_limit, .o = with(isolated, .{ .handler = handler, .max_calls = 5 }) },
    .{ .name = "large messages", .source = "const s='é'.repeat(500000); let ok=true; for(let i=0;i<5;i++) ok&&=host.call('echo',s)===s; print(ok)", .want = .ok, .out = "true\n", .o = with(isolated, .{ .handler = handler }) },

    .{ .name = "workers", .source = "const w=[1,2,3].map(n=>{const w=new Worker(function(){onmessage=e=>{let n=0;for(let i=0;i<1e6;i++)n+=e.data;postMessage(n)}},{type:'function'});w.postMessage(n);return w}); print(w.map(w=>w.getMessage()).join()); w.forEach(w=>w.terminateAndWait())", .want = .ok, .out = "1000000,2000000,3000000\n", .o = with(isolated, .{ .workers = 3 }) },
    .{ .name = "worker limit", .source = attempt ++ "const g=()=>{new Worker(function(){},{type:'function'}).terminateAndWait();return 1}; print([f(g),f(g),f(g)].join())", .want = .ok, .out = "1,1,RangeError\n", .o = with(isolated, .{ .workers = 2 }) },
    .{ .name = "endless workers", .source = "for(let i=0;i<4;i++)new Worker(function(){for(;;);},{type:'function'}); for(;;);", .want = .timeout, .max_ms = 1200, .o = with(isolated, .{ .workers = 4, .timeout_ms = 400 }) },
    .{ .name = "worker heaps", .source = "for(let i=0;i<3;i++)new Worker(function(){let a=[];for(;;)a.push({})},{type:'function'}); let a=[];for(;;)a.push({})", .want = .memory, .max_rss = 130 << 20, .o = with(isolated, .{ .workers = 3 }) },
    .{ .name = "worker fuel", .source = "const w=new Worker(function(){for(;;);},{type:'function'}); try{w.getMessage()}catch{} for(;;);", .want = .fuel, .o = with(strict, .{ .workers = 1 }) },
    .{ .name = "workers have no host", .source = "const w=new Worker(function(){postMessage(typeof host)},{type:'function'}); print(w.getMessage())", .want = .ok, .out = "undefined\n", .o = with(isolated, .{ .workers = 1, .handler = handler }) },

    // From here on the process is already in the attacker's hands.
    .{ .name = "open", .source = "//probe:open", .want = .forbidden_syscall, .probe = true },
    .{ .name = "socket", .source = "//probe:socket", .want = .forbidden_syscall, .probe = true },
    .{ .name = "fork", .source = "//probe:fork", .want = .forbidden_syscall, .probe = true },
    .{ .name = "fork, with workers", .source = "//probe:fork", .want = .forbidden_syscall, .probe = true, .o = with(isolated, .{ .workers = 2 }) },
    .{ .name = "clone3", .source = "//probe:clone3", .want = .forbidden_syscall, .probe = true, .o = with(isolated, .{ .workers = 2 }) },
    .{ .name = "thread without permission", .source = "//probe:thread", .want = .forbidden_syscall, .probe = true },
    .{ .name = "execve", .source = "//probe:execve", .want = .forbidden_syscall, .probe = true },
    .{ .name = "kill", .source = "//probe:kill_host", .want = .forbidden_syscall, .probe = true },
    .{ .name = "ptrace", .source = "//probe:ptrace", .want = .forbidden_syscall, .probe = true },
    .{ .name = "prctl", .source = "//probe:prctl", .want = .forbidden_syscall, .probe = true },
    .{ .name = "getrandom", .source = "//probe:getrandom", .want = .forbidden_syscall, .probe = true },
    .{ .name = "io_uring", .source = "//probe:io_uring", .want = .forbidden_syscall, .probe = true },
    .{ .name = "another filter", .source = "//probe:seccomp", .want = .forbidden_syscall, .probe = true },
    .{ .name = "read another descriptor", .source = "//probe:read_other", .want = .forbidden_syscall, .probe = true },
    .{ .name = "write another descriptor", .source = "//probe:write_other", .want = .forbidden_syscall, .probe = true },
    .{ .name = "map executable memory", .source = "//probe:map_executable", .want = .forbidden_syscall, .probe = true },
    .{ .name = "map a file", .source = "//probe:map_file", .want = .forbidden_syscall, .probe = true },
    .{ .name = "writable and executable", .source = "//probe:make_writable_executable", .want = .forbidden_syscall, .probe = true },
    .{ .name = "executable, isolated", .source = "//probe:make_executable", .want = .ok, .out = "returned SUCCESS", .probe = true },
    .{ .name = "executable, strict", .source = "//probe:make_executable", .want = .forbidden_syscall, .probe = true, .o = strict },
    .{ .name = "futex, priority lock", .source = "//probe:futex_lock", .want = .forbidden_syscall, .probe = true },
    .{ .name = "futex, requeue", .source = "//probe:futex_requeue", .want = .forbidden_syscall, .probe = true },
    .{ .name = "map over memory", .source = "//probe:map_fixed", .want = .forbidden_syscall, .probe = true },
    .{ .name = "map shared", .source = "//probe:map_shared", .want = .forbidden_syscall, .probe = true },
    .{ .name = "map huge pages", .source = "//probe:map_huge", .want = .forbidden_syscall, .probe = true },
    .{ .name = "protection flags", .source = "//probe:grow_down", .want = .forbidden_syscall, .probe = true },
    .{ .name = "remap to an address", .source = "//probe:remap_fixed", .want = .forbidden_syscall, .probe = true },
    .{ .name = "memory advice", .source = "//probe:advise", .want = .forbidden_syscall, .probe = true },
    .{ .name = "clock of another process", .source = "//probe:other_clock", .want = .forbidden_syscall, .probe = true },
    .{ .name = "processors of another process", .source = "//probe:other_affinity", .want = .forbidden_syscall, .probe = true },
    .{ .name = "empty output", .source = "//probe:empty_output", .want = .protocol, .probe = true },
    .{ .name = "x32 entry", .source = "//probe:x32", .want = if (@import("builtin").cpu.arch == .x86_64) .forbidden_syscall else .ok, .probe = true },
    .{ .name = "i386 entry", .source = "//probe:i386", .want = if (@import("builtin").cpu.arch == .x86_64) .forbidden_syscall else .ok, .probe = true },
    .{ .name = "flood", .source = "//probe:flood", .want = .output_limit, .probe = true },
    .{ .name = "garbage", .source = "//probe:garbage", .want = .protocol, .probe = true },
    .{ .name = "huge frame", .source = "//probe:huge_frame", .want = .protocol, .probe = true },
    .{ .name = "calls without a handler", .source = "//probe:fake_calls", .want = .protocol, .probe = true },
    .{ .name = "map memory", .source = "//probe:map_memory", .want = .ok, .probe = true, .max_rss = 80 << 20, .o = with(isolated, .{ .memory_bytes = 64 << 20 }) },
    .{ .name = "failed check", .source = "//probe:trap", .want = .crashed, .probe = true },
    .{ .name = "silence", .source = "//probe:silent", .want = .timeout, .max_ms = 900, .probe = true, .o = with(isolated, .{ .timeout_ms = 300 }) },
};

const Shared = struct {
    io: std.Io,
    next: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(usize) = .init(0),
    namespaces: std.atomic.Value(usize) = .init(0),

    fn work(s: *Shared) void {
        while (true) {
            const i = s.next.fetchAdd(1, .monotonic);
            if (i >= cases.len) return;
            s.check(&cases[i]) catch |err| {
                _ = s.failed.fetchAdd(1, .monotonic);
                std.debug.print("FAIL {s}: {t}\n", .{ cases[i].name, err });
            };
        }
    }

    fn check(s: *Shared, c: *const Case) !void {
        var o = c.o;
        o.exe = if (c.probe) prober else runner;
        var r = try sandbox.run(a, s.io, o, c.source);
        defer r.deinit(a);
        if (r.layers.namespaces) _ = s.namespaces.fetchAdd(1, .monotonic);
        const ms = r.elapsed_ns / std.time.ns_per_ms;
        const good = r.outcome == c.want and r.layers.complete() and
            (c.out == null or std.mem.eql(u8, c.out.?, r.stdout)) and
            std.mem.startsWith(u8, r.message, c.message) and
            ms >= c.min_ms and ms <= c.max_ms and (c.max_rss == 0 or r.peak_rss <= c.max_rss);
        if (good) return;
        std.debug.print("{s}: {t} (signal {d}), {d} ms, {d} KiB\n  message: {s}\n  stdout: {s}\n  stderr: {s}\n", .{
            c.name, r.outcome, r.signal, ms, r.peak_rss / 1024, r.message[0..@min(300, r.message.len)], r.stdout[0..@min(300, r.stdout.len)], r.stderr[0..@min(300, r.stderr.len)],
        });
        return error.Unexpected;
    }
};

fn hold(pool: *sandbox.Pool, io: std.Io) void {
    var r = pool.run(a, io, with(isolated, .{ .exe = runner, .timeout_ms = 300 }), "for(;;);") catch return;
    r.deinit(a);
}

fn forever(io: std.Io) !Outcome {
    var r = try sandbox.run(a, io, with(isolated, .{ .exe = runner, .timeout_ms = 300 }), "for(;;);");
    defer r.deinit(a);
    return r.outcome;
}

fn descriptors(io: std.Io) !usize {
    var dir = try std.Io.Dir.cwd().openDir(io, "/proc/self/fd", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var n: usize = 0;
    while (try it.next(io)) |_| n += 1;
    return n;
}

const Programs = struct {
    io: std.Io,
    names: []const []const u8,
    next: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(usize) = .init(0),
    ok: std.atomic.Value(usize) = .init(0),

    fn list(io: std.Io, alloc: std.mem.Allocator) ![]const []const u8 {
        var dir = try std.Io.Dir.cwd().openDir(io, "tests", .{ .iterate = true });
        defer dir.close(io);
        var names: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (try it.next(io)) |e| if (e.kind == .file and std.mem.endsWith(u8, e.name, ".js"))
            try names.append(alloc, try std.fmt.allocPrint(alloc, "tests/{s}", .{e.name}));
        return names.items;
    }

    fn work(s: *Programs) void {
        while (true) {
            const i = s.next.fetchAdd(1, .monotonic);
            if (i >= s.names.len) return;
            s.one(s.names[i]) catch |err| {
                _ = s.failed.fetchAdd(1, .monotonic);
                std.debug.print("FAIL {s}: {t}\n", .{ s.names[i], err });
            };
        }
    }

    fn one(s: *Programs, name: []const u8) !void {
        const source = try std.Io.Dir.cwd().readFileAlloc(s.io, name, a, .limited(1 << 22));
        defer a.free(source);
        var r = try sandbox.run(a, s.io, .{ .exe = runner, .timeout_ms = 60000, .cpu_seconds = 60, .memory_bytes = 2 << 30, .heap_bytes = 1 << 30, .workers = 8, .eval = true, .wasm = true, .random = true, .clock = .system, .max_output_bytes = 64 << 20 }, source);
        defer r.deinit(a);
        switch (r.outcome) {
            .ok => _ = s.ok.fetchAdd(1, .monotonic),
            // Only for a service that the sandbox does not offer.
            .exception => if (std.mem.find(u8, r.message, "is not defined") == null) return error.Exception,
            else => {
                std.debug.print("{s}: {t}\n", .{ name, r.outcome });
                return error.Unexpected;
            },
        }
    }
};

const Soak = struct {
    io: std.Io,
    pool: *sandbox.Pool,
    next: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(usize) = .init(0),

    const endings = [_]struct { []const u8, Outcome, bool }{
        .{ "print(1)", .ok, false },
        .{ "throw 1", .exception, false },
        .{ "//probe:trap", .crashed, true },
        .{ "//probe:open", .forbidden_syscall, true },
        .{ "//probe:garbage", .protocol, true },
        .{ "for(;;)print(1)", .output_limit, false },
    };

    fn work(s: *Soak) void {
        while (true) {
            const i = s.next.fetchAdd(1, .monotonic);
            if (i >= 1200) return;
            const e = endings[i % endings.len];
            var r = s.pool.run(a, s.io, with(isolated, .{ .exe = if (e[2]) prober else runner, .max_output_bytes = 1000 }), e[0]) catch {
                _ = s.failed.fetchAdd(1, .monotonic);
                continue;
            };
            defer r.deinit(a);
            if (r.outcome != e[1]) _ = s.failed.fetchAdd(1, .monotonic);
        }
    }
};

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) return error.ExpectedTwoExecutables;
    // The guest starts in the root directory.
    runner = try std.Io.Dir.cwd().realPathFileAlloc(init.io, args[1], init.arena.allocator());
    prober = try std.Io.Dir.cwd().realPathFileAlloc(init.io, args[2], init.arena.allocator());
    var shared = Shared{ .io = init.io };
    var threads: [6]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Shared.work, .{&shared});
    for (threads) |t| t.join();
    var failed = shared.failed.load(.monotonic);

    var layers = try std.process.spawn(init.io, .{ .argv = &.{ prober, "--layers" } });
    if (!(try layers.wait(init.io)).success()) {
        failed += 1;
        std.debug.print("FAIL layers without the filter\n", .{});
    }
    // Ordinary programs must never meet the filter. Those that need files
    // or the full shell end in an exception.
    var programs = Programs{ .io = init.io, .names = try Programs.list(init.io, init.arena.allocator()) };
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Programs.work, .{&programs});
    for (threads) |t| t.join();
    failed += programs.failed.load(.monotonic);
    if (programs.ok.load(.monotonic) < 150) {
        failed += 1;
        std.debug.print("FAIL only {d} of {d} programs succeeded\n", .{ programs.ok.load(.monotonic), programs.names.len });
    }
    // Many short runs in a row, with every kind of ending. Nothing may
    // accumulate in the host.
    const before = try descriptors(init.io);
    var pool = sandbox.Pool.init(6, 100);
    var soak = Soak{ .io = init.io, .pool = &pool };
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Soak.work, .{&soak});
    for (threads) |t| t.join();
    // A canceled task still ends and reaps its process.
    for (0..4) |_| {
        var task = try init.io.concurrent(forever, .{init.io});
        std.Io.sleep(init.io, .fromMilliseconds(30), .awake) catch {};
        if (task.cancel(init.io)) |outcome| {
            if (outcome != .timeout) failed += 1;
        } else |err| if (err != error.Canceled) return err;
    }
    // Native code cannot start threads without end.
    {
        var r = try sandbox.run(a, init.io, with(isolated, .{ .exe = prober, .workers = 2 }), "//probe:many_threads");
        defer r.deinit(a);
        if (r.layers.namespaces and !std.mem.eql(u8, r.stdout, "limited")) {
            failed += 1;
            std.debug.print("FAIL threads: {t}, {s}\n", .{ r.outcome, r.stdout });
        }
    }
    var status: i32 = 0;
    const children = std.os.linux.waitpid(-1, &status, std.os.linux.W.NOHANG);
    if (soak.failed.load(.monotonic) != 0 or try descriptors(init.io) != before or std.os.linux.errno(children) != .CHILD) {
        failed += 1;
        std.debug.print("FAIL repeated runs: {d} wrong outcomes, {d} descriptors before, {d} after\n", .{ soak.failed.load(.monotonic), before, try descriptors(init.io) });
    }
    // A pool that is full says so instead of queueing without limit.
    var tiny = sandbox.Pool.init(1, 0);
    const holder = try std.Thread.spawn(.{}, hold, .{ &tiny, init.io });
    while (tiny.callers.load(.monotonic) == 0) std.atomic.spinLoopHint();
    if (tiny.run(a, init.io, with(isolated, .{ .exe = runner }), "")) |_| {
        failed += 1;
        std.debug.print("FAIL a full pool accepted a run\n", .{});
    } else |err| if (err != error.Overloaded) return err;
    holder.join();
    // Invalid limits must not turn into unlimited ones.
    for ([_]sandbox.Options{
        with(strict, .{ .fuel = 0 }),          with(isolated, .{ .timeout_ms = 0 }), with(isolated, .{ .memory_bytes = 0 }),
        with(isolated, .{ .cpu_seconds = 0 }), with(isolated, .{ .heap_bytes = 0 }),
    }) |o| if (sandbox.run(a, init.io, o, "")) |_| {
        failed += 1;
        std.debug.print("FAIL accepted an unlimited run\n", .{});
    } else |err| if (err != error.InvalidLimits) return err;
    std.debug.print("{d} sandbox checks, {d} failed; {d} programs ran, {d} need the full shell; namespaces in {d} runs\n", .{ cases.len + 10 + programs.names.len, failed, programs.ok.load(.monotonic), programs.names.len - programs.ok.load(.monotonic), shared.namespaces.load(.monotonic) });
    return @intFromBool(failed != 0);
}
