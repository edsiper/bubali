const std = @import("std");
const testing = std.testing;
const rt = @import("vm.zig");
const V = @import("value.zig").Value;
const mem = @import("heap.zig");
const buffers = @import("buffers.zig");
const limit = 2 * 1024 * 1024;

test "heap budget is optional and includes realm installation" {
    var unlimited = try rt.Engine.init(testing.allocator, .{});
    defer unlimited.deinit();
    try testing.expectEqual(null, unlimited.liveHeapBytes());
    try testing.expectError(error.MemoryLimit, rt.Engine.init(testing.allocator, .{ .max_heap_bytes = 1 }));
    try testing.expectError(error.MemoryLimit, rt.Engine.init(testing.allocator, .{ .max_heap_bytes = 128 * 1024 }));
    var vm = try rt.Engine.init(testing.allocator, .{ .max_heap_bytes = limit, .fuel = 22 });
    defer vm.deinit();
    try vm.collect();
    const start = vm.liveHeapBytes().?;
    try testing.expect(start > 0 and start < limit);
    const value = try vm.arrayWithCapacity(&.{}, 1000);
    try vm.retain(value);
    const bytes = mem.Object.from(value).allocationSize() + 1000 * @sizeOf(V);
    try testing.expectEqual(start + bytes, vm.liveHeapBytes().?);
    try vm.requestCollection(true);
    try testing.expectEqual(start + bytes, vm.liveHeapBytes().?);
    vm.release(value);
    try vm.collect();
    try testing.expect(vm.liveHeapBytes().? <= start);
    try testing.expectEqual(22, vm.fuel);
}

test "heap budget refunds slots, bytes and shared string storage on sweep" {
    var vm = try rt.Engine.init(testing.allocator, .{ .max_heap_bytes = limit });
    defer vm.deinit();
    try vm.collect();
    const start = vm.liveHeapBytes().?;
    const tail: [90]u8 = @splat('x');
    const head = try vm.str(&tail);
    const prefix = try vm.heap.concatenate(head, &tail, &tail);
    const next = try vm.heap.concatenate(prefix, prefix.bytes(), "zz");
    try vm.retain(next);
    const live = vm.liveHeapBytes().?;
    try vm.requestCollection(true);
    try testing.expectEqual(live - tail.len - 2 * @sizeOf(@import("value.zig").String), vm.liveHeapBytes().?);
    try testing.expectEqualStrings(&tail ++ &tail ++ "zz", next.bytes());
    vm.release(next);
    try vm.collect();
    try testing.expectEqual(start, vm.liveHeapBytes().?);
    for (0..4) |_| {
        const before = vm.liveHeapBytes().?;
        const big = try buffers.alloc(&vm, 1024 * 1024, null, false);
        try vm.retain(big);
        try testing.expectError(error.MemoryLimit, vm.eval("new Uint8Array(1024*1024)", "budget.js"));
        try testing.expect(vm.liveHeapBytes().? <= limit);
        try testing.expectEqual(1024 * 1024, mem.Object.from(big).data.buffer.length());
        vm.release(big);
        try vm.collect();
        try testing.expectEqual(before, vm.liveHeapBytes().?);
    }
}

test "heap budget preflights growth and refunds shrink, detach and shared aliases" {
    var vm = try rt.Engine.init(testing.allocator, .{ .max_heap_bytes = limit, .jit = .off });
    defer vm.deinit();
    const buf = try buffers.alloc(&vm, 4096, 32 * 1024 * 1024, false);
    try vm.retain(buf);
    const resize = try vm.get(buf, "resize");
    const before = vm.liveHeapBytes().?;
    mem.Object.from(buf).data.buffer.bytes[0] = 123;
    try testing.expectError(error.MemoryLimit, vm.call(resize, buf, &.{V.int(32 * 1024 * 1024)}));
    try testing.expectEqual(before, vm.liveHeapBytes().?);
    try testing.expectEqual(123, mem.Object.from(buf).data.buffer.bytes[0]);
    _ = try vm.call(resize, buf, &.{V.int(8192)});
    try testing.expectEqual(before + 4096, vm.liveHeapBytes().?);
    _ = try vm.call(resize, buf, &.{V.int(1024)});
    try testing.expectEqual(before - 3072, vm.liveHeapBytes().?);
    try vm.detachArrayBuffer(buf);
    try testing.expectEqual(before - 4096, vm.liveHeapBytes().?);
    try vm.detachArrayBuffer(buf);
    vm.release(buf);
    const shared = try buffers.alloc(&vm, 1024, 1024 * 1024, true);
    const block = try vm.shareBuffer(shared);
    defer block.release();
    const alias = try vm.importSharedBuffer(block);
    try vm.retain(alias);
    try vm.collect();
    const held = vm.liveHeapBytes().?;
    vm.release(alias);
    try vm.collect();
    try testing.expect(vm.liveHeapBytes().? + 1024 * 1024 < held);
}

test "heap budget handles allocation pressure, exhaustion and reuse across tiers" {
    for ([_]@import("bytecode.zig").Mode{ .off, .baseline, .optimized, .auto }) |mode| {
        if (!@import("bytecode.zig").supported and (mode == .baseline or mode == .optimized)) continue;
        var vm = try rt.Engine.init(testing.allocator, .{ .max_heap_bytes = limit, .jit = mode });
        defer vm.deinit();
        const v = try vm.eval("for(let i=0;i<512;i++) new Uint8Array(8192); 42", "churn.js");
        try testing.expectEqual(V.int(42), v);
        try testing.expect(vm.heap.collections > 0);
        try testing.expectError(error.MemoryLimit, vm.eval(
            \\let kept = [], anchor = { answer: 42 };
            \\try { for (let i=0; i<50000; i++) kept.push({x: i, y: i*2}) }
            \\catch(e) { throw "limit should not be a JS exception" }
        , "retained.js"));
        try testing.expect(vm.liveHeapBytes().? <= limit);
        try vm.collect();
        try testing.expectEqual(V.int(42), try vm.eval("kept=null; anchor.answer", "reuse.js"));
        try vm.collect();
        try testing.expectError(error.MemoryLimit, vm.eval("new ArrayBuffer(67108864)", "mapped.js"));
        try vm.collect();
        try testing.expectEqual(V.int(7), try vm.eval("3+4", "again.js"));
    }
}

test "heap budget counts dictionaries, collections, frames, bytecode and released capacities" {
    var vm = try rt.Engine.init(testing.allocator, .{ .max_heap_bytes = limit, .dialect = .{ .native_syntax = true } });
    defer vm.deinit();
    _ = try vm.eval(
        \\let saved = (function*(){ let n = 99n; yield 1; return n; })();
        \\saved.next();
        \\let map = new Map, object = {};
        \\for (let i=0; i<300; i++) { let k='k'+i; object[k]=i; map.set(k, i); }
        \\let re = new RegExp("k+"), bytes = new WebAssembly.Memory({initial: 1, maximum: 100});
        \\bytes.grow(1); Promise.resolve(42).then(x => map.set("last",x));
    , "owners.js");
    try vm.collect();
    const held = vm.liveHeapBytes().?;
    try testing.expectError(error.MemoryLimit, vm.eval("bytes.grow(60)", "growth.js"));
    const answer = try vm.eval(
        \\let result = saved.next().value + BigInt(map.get("last") + object.k0);
        \\map.clear(); saved=object=map=bytes=re=null; result.toString()
    , "clear.js");
    try testing.expectEqualStrings("141", answer.bytes());
    try vm.collect();
    try testing.expect(held > vm.liveHeapBytes().? + 128 * 1024);
    try testing.expectError(error.MemoryLimit, vm.eval("let failBig = 1n << 15000000n", "big.js"));
}

test "heap budget refunds cached RegExp match layouts and iterator storage" {
    var vm = try rt.Engine.init(testing.allocator, .{ .max_heap_bytes = limit, .jit = .off });
    defer vm.deinit();
    const code = try vm.compile(
        \\for (let i=0;i<40;i++) {
        \\  /(foo)/dg.exec('foo'); /foo/g.exec('foo');
        \\  let it=[1,2,3].values(); it.next();
        \\}
    , "matches.js");
    defer vm.releaseCode(code);
    _ = try vm.run(code);
    try vm.collect();
    const warm = vm.liveHeapBytes().?;
    for (0..3) |_| {
        _ = try vm.run(code);
        try vm.collect();
        try testing.expectEqual(warm, vm.liveHeapBytes().?);
    }
}

test "heap budget rejects shared imports and failed realm installation without leaking partial roots" {
    var vm = try rt.Engine.init(testing.allocator, .{ .max_heap_bytes = 750000 });
    defer vm.deinit();
    var other = try rt.Engine.init(testing.allocator, .{});
    defer other.deinit();
    const shared = try other.shareBuffer(try buffers.alloc(&other, 900000, null, true));
    defer shared.release();
    const before = vm.liveHeapBytes().?;
    try testing.expectError(error.MemoryLimit, vm.importSharedBuffer(shared));
    try testing.expectEqual(before, vm.liveHeapBytes().?);
    try testing.expectError(error.MemoryLimit, vm.createRealm());
    try testing.expectEqual(vm.realms, vm.realm);
    try vm.collect();
    try testing.expectEqual(V.int(42), try vm.eval("41+1", "recovery.js"));
}

test "heap budget rejects oversized strings before building temporary results" {
    var vm = try rt.Engine.init(testing.allocator, .{ .max_heap_bytes = limit, .jit = .off });
    defer vm.deinit();
    for ([_][]const u8{
        "'x'.repeat(8000000)",
        "'a'.padStart(8000000)",
        "'a'.padEnd(1000000,'日')",
    }) |source| {
        try testing.expectError(error.MemoryLimit, vm.eval(source, "large.js"));
        try testing.expect(vm.scratch.queryCapacity() < limit);
        try vm.collect();
    }
    const result = try vm.eval("'a'.padEnd(4,'日b') + 'x'.repeat(2)", "after.js");
    try testing.expectEqualStrings("a日b日xx", result.bytes());
}

test "a full heap leaves room to compile and run the script that empties it" {
    for ([_][]const u8{
        "for(;;)kept.push(()=>1)",
        "function f(){kept.push({a:1})}for(;;)f()",
        "for(;;)kept.push([1])",
        "for(;;)kept=[kept]",
    }) |body| for (0..4) |i| {
        const max = 1800 * 1024 + i * 37 * 1024;
        var vm = try rt.Engine.init(testing.allocator, .{ .max_heap_bytes = max, .jit = .off });
        defer vm.deinit();
        _ = try vm.eval("var kept=[],anchor={answer:42}", "setup.js");
        try testing.expectError(error.MemoryLimit, vm.eval(body, "fill.js"));
        try testing.expect(vm.liveHeapBytes().? <= max);
        try vm.collect();
        try testing.expectEqual(V.int(42), try vm.eval("kept=null; anchor.answer", "reuse.js"));
    };
}
