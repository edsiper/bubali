const std = @import("std");
const testing = std.testing;
const rt = @import("vm.zig");
const VM = rt.Engine;
const a = testing.allocator;

test "snapshot restores an idle realm" {
    var vm = try VM.init(a, .{});
    defer vm.deinit();
    _ = try vm.eval("let x=2; function inc() {return ++x;} inc()", "init.js");
    const image = try vm.saveSnapshot(a);
    defer a.free(image);
    _ = try vm.eval("x=100", "change.js");
    try vm.restoreSnapshot(image);
    try testing.expectEqual(4, (try vm.eval("inc()", "after.js")).asNum());
}

const V = @import("value.zig").Value;
const bc = @import("bytecode.zig");
const mem = @import("heap.zig");

test "snapshot writes nested array fields as ordinary data properties" {
    var vm = try VM.init(a, .{});
    defer vm.deinit();
    const value = try vm.eval(
        \\function make(n){return {id:n, data:[5,4,3,,1,0]}}
        \\let first=make(0), second=make(1), third=make(2);
        \\third
    , "nested.js");
    try testing.expect(mem.Object.from(value).deferredArray());
    const image = try vm.saveSnapshot(a);
    defer a.free(image);
    try testing.expect(!mem.Object.from(value).deferredArray());
    try vm.restoreSnapshot(image);
    try expectJs(&vm, "true,5,4,5,false,true",
        \\const field = Object.getOwnPropertyDescriptor(second, "data");
        \\field.value[0]=4;
        \\[field.value===second.data, first.data[0], second.data[0], third.data[0],
        \\ 3 in third.data,field.writable && field.enumerable && field.configurable].join()
    );
}

test "snapshot resumes a suspended sibling of an array initializer" {
    var vm = try roundTrip(
        \\function* make(i){return {data:[1,2,3,4,5], v:yield i}}
        \\const warm=make(1);warm.next();warm.next(3);
        \\const paused=make(2);paused.next();
    );
    defer vm.deinit();
    try expectJs(&vm, "8,1,2,3,4,5",
        \\const o=paused.next(8).value;
        \\[o.v,o.data].join()
    );
}

test "snapshot restores bound arguments and a name with pending prefixes" {
    var vm = try VM.init(a, .{});
    defer vm.deinit();
    const f = try vm.eval(
        \\function total(a,b,c){return this.n+a.n+b.n+c}
        \\const f=total.bind({n:4},{n:7}).bind(null,{n:11});
        \\Object.defineProperty(total,"name",{value:"edited"});
        \\f
    , "init.js");
    try testing.expectEqual(@as(u31, 2), mem.Object.from(f).props.get("name").?.metadata.bound_prefixes);
    const image = try vm.saveSnapshot(a);
    defer a.free(image);
    try vm.restoreSnapshot(image);
    try vm.collect();
    const result = try vm.eval(
        \\const g=f.bind(null,13);
        \\[f.length,f(3),f.name,g.length,g(),g.name,total.name].join()
    , "restored.js");
    try testing.expectEqualStrings("1,25,bound bound total,0,35,bound bound bound total,edited", result.bytes());
}

test "snapshot preserves an ordinary function before its first prototype read" {
    var vm = try VM.init(a, .{});
    defer vm.deinit();
    const f = try vm.eval("function F(x) { this.x = x } F", "init.js");
    try testing.expect(mem.Object.from(f).props.get("prototype").?.value.is(V.empty));
    const image = try vm.saveSnapshot(a);
    defer a.free(image);
    try testing.expect((try vm.get(try vm.get(f, "prototype"), "constructor")).is(f));
    try vm.restoreSnapshot(image);
    const result = try vm.eval(
        \\const p = Object.getOwnPropertyDescriptor(F, 'prototype');
        \\const o = new F(42);
        \\p.value === F.prototype && p.value.constructor === F &&
        \\p.writable && !p.configurable && !p.enumerable &&
        \\Object.getPrototypeOf(o) === p.value && o.x === 42
    , "restored.js");
    try testing.expect(result.is(V.yes));
}

fn checkpoint(source: []const u8, options: rt.Options) ![]u8 {
    var vm = try VM.init(a, options);
    defer vm.deinit();
    _ = try vm.eval(source, "before.js");
    return vm.saveSnapshot(a);
}

fn roundTrip(source: []const u8) !VM {
    const image = try checkpoint(source, .{});
    defer a.free(image);
    return VM.fromSnapshot(a, .{}, image);
}

fn expectJs(vm: *VM, expected: []const u8, source: []const u8) !void {
    const result = vm.eval(source, "after.js") catch |err| {
        if (err == error.Exception) {
            const message = try vm.valueText(a, vm.exception);
            defer a.free(message);
            std.debug.print("JS exception: {s}\n", .{message});
        }
        return err;
    };
    try testing.expect(result.isString());
    try testing.expectEqualStrings(expected, result.bytes());
}

test "snapshot preserves cycles, lexical cells, descriptors and modified intrinsics after teardown" {
    var vm = try roundTrip(
        \\const key = Symbol.for("shared"), other = Symbol("other");
        \\let hits = 0;
        \\const a = {x: 6}, b = {parent: a};
        \\a.b = b; a.self = a; a[key] = b; a[other] = 11;
        \\Object.defineProperty(b,'read',{get(){hits++; return this.parent.x}});
        \\function make(n){return [()=>++n, ()=>n];}
        \\const pair = make(12); pair[0]();
        \\const old = Array.prototype.map;
        \\delete Array.prototype.map; Array.prototype.extra = b;
        \\const fixed = Object.freeze([1,,3]);
        \\const obj = Object.create(a); obj.name = 'child';
        \\globalThis.alias = a; b;
    );
    defer vm.deinit();
    try vm.collect();
    try testing.expect(vm.last_result.is(try vm.get(try vm.get(vm.globalObject(), "alias"), "b")));
    try expectJs(&vm, "0,6,1,true,true,true,11,14,14,true,true,true,true,4,child,6",
        \\[hits,b.read,hits,alias===a.self,a.b.parent===a,key===Symbol.for("shared")&&a[key]===b,
        \\ a[other],pair[0](),pair[1](),[].extra===b,!('map' in []),!(1 in fixed),
        \\ Object.isFrozen(fixed),old.call([2],x=>x*2)[0],obj.name,obj.x].join()
    );
    try testing.expectError(error.Exception, vm.eval("key = 1", "const.js"));
}

test "snapshot preserves classes, dynamic code and template site identity" {
    var vm = try roundTrip(
        \\class Base { x=6; value(){ return this.x; } }
        \\class Child extends Base { #y = 13; value(){return this.#y + super.value()} }
        \\let c = new Child(), f = c.value.bind(c);
        \\let id = s=>s; function site() { return id`abc`; }
        \\const first = site();
        \\let g = Function("x","return x*5");
        \\const h = (function(n){return eval("()=>++n")})(2);
        \\let k = (0,eval)("x=>x+3");
    );
    defer vm.deinit();
    try expectJs(&vm, "19,19,19,true,20,3,4,7",
        \\[f(),c.value(),new Child().value(),first===site(),g(4),h(),h(),k(4)].join()
    );
    const again = try vm.saveSnapshot(a);
    defer a.free(again);
    try vm.restoreSnapshot(again);
    try expectJs(&vm, "5,19,true", "[h(),f(),site()===first].join()");
}

test "snapshot preserves Map and Set iteration order, weak keys and proxy traps" {
    var vm = try roundTrip(
        \\const key={}, m=new Map([[1,'a'],[2,'b'],[key,'c'],[NaN, 'd']]);
        \\const it=m.values(); it.next(); m.delete(1); m.delete(2); m.set("z", "e");
        \\const s=new Set([1,2,3]); const si=s.values(); si.next(); s.delete(2);
        \\const w=new WeakMap([[key, m]]), ws=new WeakSet([key]);
        \\let p=Proxy.revocable(key, {get(t,n){return "got:"+n}});
        \\const ref = new WeakRef(key);
    );
    defer vm.deinit();
    try expectJs(&vm, "c,d,e,c,true,true,true,3,got:name,true",
        \\const v = p.proxy.name; p.revoke(); let revoked=false; try {p.proxy.name} catch {revoked=true}
        \\[it.next().value,it.next().value,it.next().value,m.get(key),w.get(key)===m,ws.has(key),
        \\ ref.deref()===key, si.next().value,v,revoked].join()
    );
}

test "snapshot preserves buffer aliases, views, RegExp state, BigInt and UTF-16 strings" {
    var vm = try roundTrip(
        \\let buffer=new ArrayBuffer(12,{maxByteLength:32}), words=new Uint16Array(buffer), bytes=new Uint8Array(buffer);
        \\let view=new DataView(buffer,2,4); view.setUint16(0,4660);
        \\let re=/(foo)/g; re.exec('foo foo');
        \\let big=-(1n << 420n)+11n, small=0n;
        \\const d=new Date(12345), t="🍊\ud800";
    );
    defer vm.deinit();
    try expectJs(&vm, "foo,3,4,true,18,52,10,11,0,12345,3,55296",
        \\buffer.resize(20);
        \\[RegExp.$1,re.lastIndex,re.exec("foo foo").index,words.buffer===view.buffer,bytes[2],bytes[3],
        \\ words.length,big+(1n<<420n),small,d.getTime(),t.length,t.charCodeAt(2)].join()
    );
}

test "snapshot saves suspended generator frames at start, yield and completion" {
    var vm = try roundTrip(
        \\let count=0;
        \\function* gen(n){ let x=++count; const next=yield n+x; yield ()=>++x+next; return x; }
        \\let started=gen(5), paused=gen(10), done=gen(1);
        \\let first=paused.next().value; done.return();
    );
    defer vm.deinit();
    try expectJs(&vm, "1,11,7,9,2,true,true",
        \\let add=paused.next(7).value;
        \\[count,first,started.next().value,add(),paused.next().value,paused.next().done,done.next().done].join()
    );
}

test "snapshot restores independent for-in cursors and their original holders" {
    var vm = try roundTrip(
        \\function* keys(o) { for (const k in o) yield k; }
        \\const first={a:1,b:2,c:3}, second={a:4,b:5,c:6};
        \\const i=keys(first), j=keys(second), n=keys({__proto__:null,a:7,b:8,c:9});
        \\i.next(); j.next(); j.next(); n.next();
        \\Object.setPrototypeOf(first, null);
    );
    defer vm.deinit();
    try vm.collect();
    try expectJs(&vm, "b,c,,b,c",
        \\delete first.b; delete second.c;
        \\Object.defineProperty(Object.prototype,"b",{value:10,configurable:true,enumerable:true});
        \\[i.next().value,i.next().value,j.next().value,n.next().value,n.next().value].join()
    );
}

test "snapshot restores a pending await, promise aggregate and resolver exactly once" {
    var vm = try roundTrip(
        \\let resolve, events=[];
        \\let p = new Promise(ok=>{resolve=ok});
        \\async function task(x){events.push("start"); let v=await p; events.push(v+x); return x*v;}
        \\const q=task(5); Promise.all([q,p,9]).then(x=>events.push(x.join("-")));
    );
    defer vm.deinit();
    try expectJs(&vm, "start", "events.join()");
    _ = try vm.eval("resolve(8);resolve(99)", "resume.js");
    try expectJs(&vm, "start,13,40-8-9", "events.join()");
}

test "snapshot resumes queued immediate awaits and intrinsic reactions in order" {
    if (!bc.supported) return error.SkipZigTest;
    const options = rt.Options{ .threshold = 2 };
    var vm = try VM.init(a, options);
    defer vm.deinit();
    const schedule = try vm.eval(
        \\const events=[];
        \\async function resume(x) { events.push((await x).id); }
        \\for (let i=0;i<80;++i) resume({id:i});
        \\function schedule() {
        \\  events.length=0;
        \\  resume({id:"first"});
        \\  Promise.resolve(3).then(x => { events.push(x); return {then:yes => yes(x+1)}; })
        \\    .then(x => events.push(x));
        \\  queueMicrotask(() => events.push("last"));
        \\}
        \\schedule
    , "queue.js");
    _ = try vm.call(schedule, V.undef, &.{});
    try testing.expectEqual(3, vm.jobs.len);
    try testing.expect(vm.jobs.front().?.action == .resume_task);
    const image = try vm.saveSnapshot(a);
    defer a.free(image);
    var loaded = try VM.fromSnapshot(a, options, image);
    defer loaded.deinit();
    try loaded.collect();
    try loaded.drainJobs();
    try loaded.drainJobs();
    try expectJs(&loaded, "first,3,last,4", "events.join()");
}

test "snapshot preserves the microtask queue, fuel and retained values without replay" {
    var vm = try VM.init(a, .{ .fuel = 500, .track_rejections = true });
    defer vm.deinit();
    const schedule = try vm.eval(
        \\let events=[];
        \\Promise.reject("pending");
        \\function schedule(){events.push("start"); Promise.resolve("a").then(v=>events.push(v)); Promise.resolve("b").then(v=>events.push(v))}
        \\schedule;
    , "tasks.js");
    _ = try vm.call(schedule, V.undef, &.{});
    try vm.retain(try vm.str("only retained by the host"));
    try testing.expectEqual(2, vm.jobs.len);
    const remaining = vm.fuel;
    try testing.expect(remaining < 500);
    const image = try vm.saveSnapshot(a);
    defer a.free(image);
    var copy = try VM.fromSnapshot(a, .{ .track_rejections = true }, image);
    defer copy.deinit();
    try testing.expectEqual(500, copy.options.fuel);
    try testing.expectEqual(remaining, copy.fuel);
    try testing.expectEqual(2, copy.jobs.len);
    try testing.expectEqualStrings("only retained by the host", copy.retained.items[0].bytes());
    try testing.expectEqualStrings("pending", copy.takeUnhandledRejection().?.bytes());
    try copy.drainJobs();
    try testing.expect(copy.fuel < remaining);
    try testing.expectEqual(0, copy.jobs.len);
    try expectJs(&copy, "start,a,b", "events.join()");
    var tighter = try VM.fromSnapshot(a, .{ .fuel = 1, .track_rejections = true }, image);
    defer tighter.deinit();
    try testing.expectEqual(0, tighter.fuel);
    try testing.expectError(error.ExecutionLimit, tighter.drainJobs());
    try testing.expectEqual(2, tighter.jobs.len);
}

test "an interrupted microtask drain keeps its wrapped FIFO across collection and snapshots" {
    var vm = try VM.init(a, .{});
    defer vm.deinit();
    const schedule = try vm.eval(
        \\let events = [];
        \\function schedule(i) {
        \\  queueMicrotask(() => {
        \\    events.push(i);
        \\    if (i === 0) throw "stop";
        \\  });
        \\}
        \\schedule
    , "schedule.js");
    _ = try vm.call(schedule, V.undef, &.{V.zero});
    _ = try vm.call(schedule, V.undef, &.{V.int(1)});
    const capacity = vm.jobs.buffer.len;
    for (2..capacity) |i| _ = try vm.call(schedule, V.undef, &.{V.int(i)});
    try testing.expectError(error.Exception, vm.drainJobs());
    try testing.expectEqualStrings("stop", @import("promises.zig").takeException(&vm).bytes());
    try testing.expect(!vm.active_job and !vm.draining_jobs);
    try testing.expectEqual(capacity - 1, vm.jobs.len);
    _ = try vm.call(schedule, V.undef, &.{V.int(capacity)});
    try testing.expect(vm.jobs.head > 0 and vm.jobs.len == capacity);
    try vm.collect();
    const image = try vm.saveSnapshot(a);
    defer a.free(image);
    var copy = try VM.fromSnapshot(a, .{}, image);
    defer copy.deinit();
    for ([_]*VM{ &vm, &copy }) |engine| {
        try engine.drainJobs();
        try testing.expectEqual(0, engine.jobs.len);
        try testing.expectEqual(@as(f64, @floatFromInt(capacity + 1)), (try engine.eval(
            "events.every((n,i) => n === i) && events.length",
            "check.js",
        )).asNum());
    }
}

test "snapshot preserves module cells, namespaces and pending top level await" {
    var vm = try VM.init(a, .{});
    defer vm.deinit();
    _ = try vm.compileModule("export let x=3; export function step(){++x}", "memory/a.mjs");
    _ = try vm.evalModule("import * as m from './a.mjs'; globalThis.m=m; m.step()", "memory/b.mjs");
    const code = try vm.compileModule("globalThis.done = await new Promise(r=>globalThis.resume=r);", "memory/pending.mjs");
    try vm.linkModule(code);
    const image = try vm.saveSnapshot(a);
    defer a.free(image);
    try vm.restoreSnapshot(image);
    const ns = try vm.evalModule("import {x,step} from './a.mjs'; step(); export const result = m.x + x;", "memory/c.mjs");
    try testing.expectEqual(10, (try vm.get(ns, "result")).asNum());
    _ = try vm.evalModule("globalThis.done = await new Promise(r=>globalThis.resume=r);", "memory/pending.mjs");
    const pending = try vm.saveSnapshot(a);
    defer a.free(pending);
    try vm.restoreSnapshot(pending);
    _ = try vm.eval("resume(12)", "resume.js");
    try expectJs(&vm, "12,5", "[done,m.x].join()");
}

test "snapshot drops machine code, retrains from validated bytecode in the selected tier" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try VM.init(a, .{ .jit = .optimized, .threshold = 2 });
    defer vm.deinit();
    _ = try vm.eval("function add(x){return x+1} let n=0;for(let i=0;i<100;i++)n=add(n);", "hot.js");
    try testing.expect(vm.stats.optimized_compilations != 0);
    const image = try vm.saveSnapshot(a);
    defer a.free(image);
    for ([_]bc.Mode{ .off, .baseline, .auto, .optimized }) |mode| {
        var copy = try VM.fromSnapshot(a, .{ .jit = mode, .threshold = 2 }, image);
        defer copy.deinit();
        try testing.expectEqual(0, copy.stats.baseline_compilations);
        try testing.expectEqual(0, copy.stats.optimized_compilations);
        const fun = try copy.get(copy.globalObject(), "add");
        const code = mem.Object.from(fun).data.function.code;
        try testing.expect(code.baseline == null and code.optimized == null);
        try testing.expectEqual(0, code.heat);
        try expectJs(&copy, "200", "for(let i=0;i<100;i++)n=add(n); String(n)");
        if (mode == .off) try testing.expectEqual(0, copy.stats.native_entries) else try testing.expect(copy.stats.native_entries > 0);
        if (mode == .optimized) try testing.expect(code.optimized != null);
    }
}

test "snapshot enforces memory policy and an unsuccessful replacement leaves old values usable" {
    const image = try checkpoint("let bytes=new Uint8Array(1024*1024);bytes[0]=9", .{ .max_heap_bytes = 3 * 1024 * 1024 });
    defer a.free(image);
    var vm = try VM.init(a, .{ .max_heap_bytes = 900000 });
    defer vm.deinit();
    _ = try vm.eval("let preserved=18;", "old.js");
    const initial = vm.liveHeapBytes();
    const global = vm.globalObject();
    try testing.expectError(error.MemoryLimit, vm.restoreSnapshot(image));
    try testing.expect(global.is(vm.globalObject()));
    try testing.expectEqual(initial, vm.liveHeapBytes());
    try expectJs(&vm, "18", "String(preserved)");
    var copy = try VM.fromSnapshot(a, .{}, image);
    defer copy.deinit();
    try testing.expectEqual(3 * 1024 * 1024, copy.options.max_heap_bytes);
    try expectJs(&copy, "9", "String(bytes[0])");
    try testing.expectError(error.MemoryLimit, copy.eval("new ArrayBuffer(2*1024*1024)", "large.js"));
}

fn busy(vm: *VM, _: V, _: []const V) rt.Error!V {
    if (vm.saveSnapshot(vm.a)) |data| {
        defer vm.a.free(data);
        return V.no;
    } else |err| if (err != error.SnapshotBusy) return V.no;
    vm.restoreSnapshot("bad image") catch |err| return V.boolean(err == error.SnapshotBusy);
    return V.no;
}

test "snapshot refuses active calls, host callbacks, extra realms and external waits" {
    var vm = try VM.init(a, .{});
    defer vm.deinit();
    const clean = try vm.saveSnapshot(a);
    defer a.free(clean);
    try vm.put(vm.globalObject(), "busy", try vm.hostFunction("busy", 0, busy));
    try testing.expect((try vm.eval("busy()", "busy.js")).is(V.yes));
    try testing.expectError(error.UnsupportedSnapshotState, vm.saveSnapshot(a));
    try vm.restoreSnapshot(clean);
    _ = try vm.eval("let a = new Int32Array(new SharedArrayBuffer(4)); Atomics.waitAsync(a,0,0);", "wait.js");
    try testing.expectEqual(1, vm.waiters.items.len);
    try testing.expectError(error.SnapshotBusy, vm.saveSnapshot(a));
    try testing.expectError(error.SnapshotBusy, vm.restoreSnapshot(clean));
    try testing.expectEqual(1, (try vm.eval("Atomics.notify(a,0)", "notify.js")).asNum());
    try testing.expectEqual(0, vm.waiters.items.len);
    try testing.expectError(error.UnsupportedSnapshotState, vm.saveSnapshot(a));
    try vm.restoreSnapshot(clean);
    _ = try vm.createRealm();
    try testing.expectError(error.UnsupportedSnapshotState, vm.saveSnapshot(a));
}

test "snapshot rebinds matching shell methods and rejects pending host timers" {
    const Shell = @import("shell.zig").Shell;
    for ([_]bool{ false, true }) |d8| {
        const options = rt.Options{ .dialect = .{ .d8 = d8 } };
        var vm = try VM.init(a, options);
        defer vm.deinit();
        var shell = Shell{ .started = .zero, .expose_gc = true };
        defer shell.deinit(&vm);
        try shell.install(&vm);
        _ = try vm.eval("Realm.shared={value:9};let timer=setTimeout(()=>{},10000);", "shell.js");
        try testing.expectError(error.SnapshotBusy, shell.saveSnapshot(&vm, a));
        _ = try vm.eval("clearTimeout(timer); const getVersion=version;", "shell.js");
        const image = try shell.saveSnapshot(&vm, a);
        defer a.free(image);
        var fresh = Shell{ .started = .zero };
        try testing.expectError(error.SnapshotIncompatible, fresh.loadSnapshot(a, options, image));
        try testing.expectError(error.SnapshotIncompatible, VM.fromSnapshot(a, options, image));
        fresh.expose_gc = true;
        var copy = try fresh.loadSnapshot(a, options, image);
        defer copy.deinit();
        defer fresh.deinit(&copy);
        try expectJs(&copy, "9,true,0", "gc();[Realm.shared.value, getVersion()===version(),Realm.current()].join()");
        _ = try copy.eval("setTimeout(() => Realm.shared.value++, 0)", "after-load.js");
        try copy.collect();
        try fresh.runEvents(&copy);
        try expectJs(&copy, "10", "String(Realm.shared.value)");
    }
}

const format = @import("snapshot/format.zig");
const key: format.Key = @splat(0x95);

fn authenticate(image: []u8) void {
    const mac = std.crypto.auth.hmac.sha2.HmacSha256;
    const end = image.len - mac.mac_length;
    mac.create(image[end..][0..mac.mac_length], image[0..end], &key);
}

test "version two snapshots can resume alongside newly compiled programs" {
    const options = rt.Options{ .snapshot_key = key };
    var vm = try VM.init(a, options);
    defer vm.deinit();
    const filename = "older-generator.js";
    const source =
        \\function* older(x, y) {
        \\  const a=x+y, b=y*2;
        \\  switch (a) {
        \\    case 3: return a + (yield b) + arguments[0];
        \\    default: return 0;
        \\  }
        \\}
        \\function unused(a,b) { "use strict"; return arguments[0]+b; }
        \\const g=older(1,2); g.next().value;
    ;
    var arena = std.heap.ArenaAllocator.init(vm.heap.programAllocator());
    defer arena.deinit();
    const code = try @import("compiler.zig").compileScript(vm.syntax.allocator(), arena.allocator(), source, filename, &vm.diagnostic, false, options.dialect, false, .v2);
    try vm.adopt(&arena, code, null);
    try testing.expectEqual(4, (try vm.run(code)).asNum());
    const bytes = try vm.saveSnapshot(a);
    defer a.free(bytes);

    // Version 2 omitted the byte before the length-prefixed filename.
    // A false layout declaration must fail verification even with a valid MAC.
    const pos = std.mem.find(u8, bytes, filename).? - 5;
    try testing.expectEqual(@backingInt(bc.Code.Layout.v2), bytes[pos]);
    bytes[pos] = @backingInt(bc.Code.Layout.v3);
    authenticate(bytes);
    try testing.expectError(error.InvalidSnapshot, vm.restoreSnapshot(bytes));
    std.mem.copyForwards(u8, bytes[pos .. bytes.len - 1], bytes[pos + 1 ..]);
    const image = bytes[0 .. bytes.len - 1];
    std.mem.writeInt(u16, image[8..10], 2, .little);
    const size = std.mem.readInt(u32, image[12..16], .little);
    std.mem.writeInt(u32, image[12..16], size - 1, .little);
    authenticate(image);
    try vm.restoreSnapshot(image);
    _ = try vm.eval("function newer(x,y){'use strict';return arguments[1]*x;}", "newer.js");
    const both = try vm.saveSnapshot(a);
    defer a.free(both);
    try testing.expectEqual(3, std.mem.readInt(u16, both[8..10], .little));
    try vm.restoreSnapshot(both);
    try expectJs(&vm, "15,7,30", "[g.next(11).value,unused(2,5),newer(5,6)].join()");
}

test "snapshot rejects corrupt, truncated, incompatible and unauthenticated images atomically" {
    var vm = try VM.init(a, .{ .snapshot_key = key });
    defer vm.deinit();
    _ = try vm.eval("let x=27; function read(){return x;}", "safe.js");
    const global = vm.globalObject();
    const image = try vm.saveSnapshot(a);
    defer a.free(image);
    try testing.expect(std.mem.find(u8, image, &key) == null);
    try testing.expect(std.mem.find(u8, image, std.mem.asBytes(&global.bits)) == null);
    try testing.expectError(error.InvalidSnapshot, VM.fromSnapshot(a, .{ .snapshot_key = @splat(0x17) }, image));
    try testing.expectError(error.SnapshotIncompatible, VM.fromSnapshot(a, .{ .snapshot_key = key, .dialect = .{ .native_syntax = true } }, image));
    for ([_]usize{ 0, 1, 7, 8, 15, 16, 31, 32, 48, image.len / 2, image.len - 1 }) |n| {
        try testing.expectError(error.InvalidSnapshot, vm.restoreSnapshot(image[0..n]));
    }
    for ([_]usize{ 0, 8, 10, 12, 16, image.len / 2, image.len - 1 }) |i| {
        image[i] ^= 0x10;
        try testing.expectError(if (i == 8) error.UnsupportedSnapshotVersion else error.InvalidSnapshot, vm.restoreSnapshot(image));
        image[i] ^= 0x10;
    }
    try testing.expect(global.is(vm.globalObject()));
    try expectJs(&vm, "27", "String(read())");
}

test "snapshot validates code, references and record lengths independently of the MAC" {
    var vm = try VM.init(a, .{ .snapshot_key = key });
    defer vm.deinit();
    const source = "function uniqueSentinel(x) { return x + 19283; }";
    _ = try vm.eval(source, "code.js");
    vm.last_result = V.num(0x1.123456789abcdp-300);
    const image = try vm.saveSnapshot(a);
    defer a.free(image);
    const edited = try a.dupe(u8, image);
    defer a.free(edited);
    const start = std.mem.find(u8, image, source).?;
    // Same valid grammar and length, different arithmetic instruction.
    edited[start + std.mem.findScalar(u8, source, '+').?] = '-';
    authenticate(edited);
    try testing.expectError(error.InvalidSnapshot, vm.restoreSnapshot(edited));
    @memcpy(edited, image);
    std.mem.writeInt(u32, edited[start - 4 ..][0..4], std.math.maxInt(u32), .little);
    authenticate(edited);
    try testing.expectError(error.InvalidSnapshot, vm.restoreSnapshot(edited));
    var bits: [8]u8 = undefined;
    std.mem.writeInt(u64, &bits, vm.last_result.bits, .little);
    const result = std.mem.find(u8, image, &bits).?;
    for ([_]u64{ 0xfffb000000000000, 0xfffbffffffffffff, 0xffff000000000001, 0x7ff812341234abcd }) |invalid| {
        @memcpy(edited, image);
        std.mem.writeInt(u64, edited[result..][0..8], invalid, .little);
        authenticate(edited);
        try testing.expectError(error.InvalidSnapshot, vm.restoreSnapshot(edited));
    }
    try expectJs(&vm, "19284", "String(uniqueSentinel(1))");
}

test "snapshot restores a deep heap without recursion and survives a generational collection" {
    var vm = try roundTrip(
        \\let head=null;
        \\for(let i=0;i<16000;i++)head={i,next:head};
    );
    defer vm.deinit();
    try vm.requestCollection(true);
    _ = try vm.eval("head.next.next={i:9};", "barrier.js");
    try vm.requestCollection(true);
    try vm.collect();
    try expectJs(&vm, "15999,15998,9", "[head.i,head.next.i,head.next.next.i].join()");
}

test "snapshot partial loads release all allocations and keep allocator failures distinct" {
    const options = rt.Options{ .max_heap_bytes = 2 * 1024 * 1024 };
    const image = try checkpoint(
        \\let key=Symbol.for("key"), s = "abc".repeat(200);
        \\const m = new Map([[key, [s,1n<<800n]], [9, new Uint16Array(8192)]]);
        \\const it = (function* (a,b){ const re=/a[bc]/g; yield re.exec(s); return b; })(m,key);
        \\it.next(); let go; new Promise(r=>go=r).then(x=>m.set(x,s));
    , options);
    defer a.free(image);
    // In-place resize or remap can save a later allocation depending on
    // the address returned by the backing allocator. Force the allocation
    // path in both runs so even the last failure index is exercised.
    var counter: testing.FailingAllocator = .init(a, .{ .resize_fail_index = 0 });
    var copy = try VM.fromSnapshot(counter.allocator(), options, image);
    copy.deinit();
    const total = counter.alloc_index;
    for ([_]usize{ 0, 1, 4, total / 3, total / 2, total - 250, total - 100, total - 42, total - 10, total - 3, total - 1 }) |i| {
        var failing: testing.FailingAllocator = .init(a, .{ .fail_index = i, .resize_fail_index = 0 });
        if (VM.fromSnapshot(failing.allocator(), options, image)) |result| {
            // Optional caches can fall back to a slower representation.
            var loaded = result;
            loaded.deinit();
        } else |err| try testing.expectEqual(error.OutOfMemory, err);
        try testing.expect(failing.has_induced_failure);
        try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "snapshot shares long substring roots and reloads under the saved heap limit" {
    const options = rt.Options{ .max_heap_bytes = 850000, .jit = .off };
    const image = try checkpoint(
        \\const text = "abcdefg".repeat(15000);
        \\const views=[]; for(let i=0;i<48;i++)views.push(text.slice(i+1));
        \\const get = i => views[i];
    , options);
    defer a.free(image);
    try testing.expect(image.len < 500000);
    var copy = try VM.fromSnapshot(a, .{}, image);
    defer copy.deinit();
    try testing.expectEqual(options.max_heap_bytes, copy.options.max_heap_bytes);
    try expectJs(&copy, "104999,104952,g", "[get(0).length,get(47).length,get(47)[0]].join()");
}

test "snapshot rebuilds locale tables, iterator cursors and Temporal records" {
    var vm = try roundTrip(
        \\const fmt = new Intl.NumberFormat("en-US"), number=fmt.format;
        \\const collator = new Intl.Collator("de",{numeric:true}), compare=collator.compare;
        \\const date = new Intl.DateTimeFormat("en-US",{timeZone:"UTC",year:"numeric"});
        \\const segments = new Intl.Segmenter("en").segment("abc")[Symbol.iterator]();
        \\segments.next();
        \\const instant = Temporal.Instant.fromEpochMilliseconds(3000);
        \\const duration = Temporal.Duration.from({minutes:15});
    );
    defer vm.deinit();
    try expectJs(&vm, "1,200,true,true,1970,b,3000,15",
        \\[number(1200),number===fmt.format,compare("2","10")<0,date.format(0),
        \\ segments.next().value.segment,instant.epochMilliseconds,duration.minutes].join()
    );
}

test "snapshot can reload near the steady live size of the shell" {
    const Shell = @import("shell.zig").Shell;
    var vm = try VM.init(a, .{ .max_heap_bytes = 1024 * 1024 });
    defer vm.deinit();
    var shell = Shell{ .started = .zero };
    defer shell.deinit(&vm);
    try shell.install(&vm);
    _ = try vm.eval("let answer=42;", "tight.js");
    const image = try shell.saveSnapshot(&vm, a);
    defer a.free(image);
    var other = Shell{ .started = .zero };
    const cap = vm.liveHeapBytes().? + 8192;
    var copy = try other.loadSnapshot(a, .{ .max_heap_bytes = cap }, image);
    defer copy.deinit();
    defer other.deinit(&copy);
    try testing.expect(copy.liveHeapBytes().? <= cap);
    try expectJs(&copy, "42", "String(answer)");
}

test "snapshot keeps structured error frames without invoking a lazy formatter" {
    var vm = try roundTrip(
        \\let formats=0;
        \\Error.prepareStackTrace=(e,frames)=>{formats++;return frames};
        \\function capture(){ return Error("snapshot") }
        \\let saved=capture().stack[0], lazy=capture();
    );
    defer vm.deinit();
    try expectJs(&vm, "1,capture,before.js,capture,2", "[formats,saved.getFunctionName(),saved.getFileName(),lazy.stack[0].getFunctionName(),formats].join()");
}

test "snapshot shares immutable concatenation prefixes and slices of older prefixes" {
    const image = try checkpoint(
        \\let s="ab".repeat(8500), prefixes=[];
        \\for (let i=0;i<160;i++) {s+="ö"; prefixes.push(s)}
        \\let old=prefixes[15].slice(1,-3);
        \\s += "UNREACHABLE_APPEND_TAIL"; s = "";
    , .{ .max_heap_bytes = 800000, .jit = .off });
    defer a.free(image);
    try testing.expect(image.len < 500000);
    var copy = try VM.fromSnapshot(a, .{}, image);
    defer copy.deinit();
    try expectJs(&copy, "17001,17160,17012,b,ö,öx",
        \\[prefixes[0].length,prefixes[159].length,old.length,old[0],old.at(-1),(prefixes[7]+"x").slice(-2)].join()
    );
}

test "snapshot resumes queued async generator requests and async disposal once" {
    var vm = try roundTrip(
        \\let go, gate = new Promise(ok=>go=ok), events=[];
        \\async function* gen() {
        \\  try { yield 1; yield await gate; return 3 }
        \\  finally { events.push("closed") }
        \\}
        \\let it=gen();
        \\for(let i=0;i<3;i++)it.next().then(x=>events.push(x.value));
        \\let dispose, closing = new Promise(ok=>dispose=ok);
        \\async function run(){
        \\  await using r = { async [Symbol.asyncDispose]() {
        \\    events.push("disposing"); await closing; events.push("disposed");
        \\  }};
        \\}
        \\run();
    );
    defer vm.deinit();
    try expectJs(&vm, "disposing,1", "events.join()");
    _ = try vm.eval("go(2);go(9)", "next.js");
    try expectJs(&vm, "disposing,1,2,closed,3", "events.join()");
    const image = try vm.saveSnapshot(a);
    defer a.free(image);
    try vm.restoreSnapshot(image);
    _ = try vm.eval("dispose(); dispose()", "finish.js");
    try expectJs(&vm, "disposing,1,2,closed,3,disposed", "events.join()");
}
