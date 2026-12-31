const std = @import("std");
const testing = std.testing;
const rt = @import("vm.zig");
const V = @import("value.zig").Value;
const mem = @import("heap.zig");
const buffers = @import("buffers.zig");
const limit = 2 * 1024 * 1024;

test "a failed trace leaves both generations and program roots ready for retry" {
    for ([_]bool{ false, true }) |minor| {
        var failing = testing.FailingAllocator.init(testing.allocator, .{});
        var vm = try rt.Engine.init(failing.allocator(), .{ .gc_interval = 100000 });
        defer vm.deinit();
        _ = try vm.eval("const owner = {}; function read() { return owner.items; }", "owner.js");
        try vm.collect();
        _ = try vm.eval(
            \\owner.items = [];
            \\for (let i = 0; i < 48; i++) owner.items.push({child: {n: i}});
            \\void 0
        , "children.js");
        // Fail a growth after the trace has already visited some objects.
        vm.heap.gray.clearAndFree(vm.heap.a);
        try vm.heap.gray.ensureTotalCapacityPrecise(vm.heap.a, 4);
        failing.resize_fail_index = failing.resize_index;
        failing.fail_index = failing.alloc_index;
        if (minor) {
            try testing.expect(vm.heap.canCollectYoung());
            vm.heap.threshold = vm.heap.live;
            try testing.expectError(error.OutOfMemory, vm.safepoint());
        } else {
            try testing.expectError(error.OutOfMemory, vm.collect());
        }
        failing.fail_index = std.math.maxInt(usize);
        failing.resize_fail_index = std.math.maxInt(usize);
        try testing.expect(failing.has_induced_failure);
        try testing.expect(vm.heap.gray.items.len == 0 and vm.heap.code_gray == null);
        for (vm.heap.members[0..vm.heap.live]) |h| try testing.expect(!h.marked);
        for (vm.programs.items) |program| {
            try testing.expect(!program.owner.?.marked and program.owner.?.gray_next == null);
        }
        // A nursery collection must see the old owner's children even if
        // the previous attempt discarded or compacted its remembered set.
        try vm.requestCollection(true);
        try vm.collect();
        const result = try vm.eval("read().length === 48 && read().every((v,i) => v.child.n === i)", "check.js");
        try testing.expect(result.is(V.yes));
    }
}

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

test "record, private list and array allocations trace their own slots and refund the budget" {
    const Object = mem.Object;
    var vm = try rt.Engine.init(testing.allocator, .{ .max_heap_bytes = limit });
    defer vm.deinit();
    try vm.collect();
    const start = vm.liveHeapBytes().?;
    const record = try vm.heap.plainRecord(vm.proto(.object));
    const ordinary = try vm.heap.plain(vm.proto(.object), .ordinary);
    const private = Object.from(ordinary);
    const small = try vm.array(&.{ record, V.zero, V.nil, V.undef });
    const big = try vm.array(&.{ ordinary, V.zero, V.nil, V.undef, V.yes });
    const list = Object.from(small);
    const external = Object.from(big);
    try testing.expectEqual(.record, Object.from(record).header.storage);
    try testing.expectEqual(.small_array, list.header.storage);
    try testing.expectEqual(.large_array, external.header.storage);
    try testing.expectEqual(0, Object.from(record).itemSlice().len);
    try testing.expectEqual(@sizeOf(Object) + @sizeOf(std.ArrayList(V)), external.allocationSize());
    try testing.expect(Object.from(record).allocationSize() < private.allocationSize());
    try testing.expectEqual(@intFromPtr(list) + Object.items_offset, @intFromPtr(list.itemList()));
    try testing.expectEqual(@intFromPtr(private) + Object.internal_items_offset, @intFromPtr(private.itemList()));
    const slots = Object.from(record).allocationSize() + private.allocationSize() + list.allocationSize() + external.allocationSize();
    try testing.expectEqual(start + slots + 5 * @sizeOf(V), vm.liveHeapBytes().?);
    try vm.retain(big);
    try private.itemList().append(vm.heap.payloadAllocator(), small);
    try vm.collect();
    try testing.expect(list.itemSlice().ptr == list.localSlots());
    try testing.expect(list.itemSlice()[0].is(record));
    try list.append(&vm.heap, big);
    try testing.expectEqual(.dynamic, list.elementStorage());
    try testing.expectEqual(.small_array, list.header.storage);
    try testing.expect(list.itemSlice().ptr != list.localSlots());
    try vm.collect();
    for ([_]V{ record, ordinary, small, big }) |v| try testing.expect(vm.heap.verifyObject(v));
    try testing.expect(list.itemSlice()[4].is(big));
    vm.release(big);
    try vm.collect();
    try testing.expectEqual(start, vm.liveHeapBytes().?);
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

test "young references in a large old array are tracked until promotion or an owner scan" {
    var vm = try rt.Engine.init(testing.allocator, .{ .gc_interval = 200000 });
    defer vm.deinit();
    const value = try vm.eval("const list = new Array(10000).fill(0); list", "vector.js");
    const array = mem.Object.from(value);
    const set = vm.realm.remembered;
    try vm.collect();
    try testing.expect(array.flags.clean);
    _ = try vm.eval(
        \\list[88] = 5;
        \\list[91] = {};
        \\list[91] = {a: {}};
        \\list[91].a.back = list[91];
        \\void 0
    , "index.js");
    try testing.expect(array.flags.clean);
    try testing.expectEqual(1, set.indices.items.len);
    try vm.requestCollection(true);
    try testing.expectEqual(1, set.indices.items.len);
    try vm.requestCollection(true);
    try testing.expectEqual(V.yes, try vm.eval("list[91].a.back === list[91]", "aged.js"));
    _ = try vm.eval("list[92] = {id: 953}; list.reverse(); void 0", "reverse.js");
    try testing.expect(!array.flags.clean);
    try vm.requestCollection(true);
    try testing.expectEqual(0, set.indices.items.len);
    try testing.expectEqual(953, (try vm.eval("list[9907].id", "moved.js")).asNum());
    try vm.collect();

    // Force both recording attempts to fail. The allocation-free scan
    // must retain the newly installed reference.
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    set.deinit();
    set.* = .{ .allocator = failing.allocator() };
    defer set.allocator = testing.allocator;
    _ = try vm.eval("list[11] = {id: 749}; void 0", "overflow.js");
    try testing.expect(failing.has_induced_failure and set.overflow and !array.flags.clean);
    set.allocator = testing.allocator;
    try vm.requestCollection(true);
    try testing.expect(!set.overflow);
    try testing.expectEqual(749, (try vm.eval("list[11].id", "retained.js")).asNum());
}

test "adjacent remembered indices share a range across growth and promotion" {
    var vm = try rt.Engine.init(testing.allocator, .{ .gc_interval = 200000 });
    defer vm.deinit();
    const list = mem.Object.from(try vm.eval("const data = new Array(8192).fill(0); data", "initial.js"));
    const capacity = list.itemList().capacity;
    try vm.collect();
    _ = try vm.eval(
        \\for (let i = 8192; i < 16384; i++) data[i] = {n:i};
        \\for (let i = 8191; i > 4095; i--) data[i] = {n:i};
        \\void 0
    , "range.js");
    try testing.expect(list.flags.clean and list.itemList().capacity > capacity);
    const ranges = vm.realm.remembered.indices.items;
    try testing.expectEqual(1, ranges.len);
    try testing.expectEqual(4096, ranges[0].first);
    try testing.expectEqual(16384, ranges[0].end);
    try vm.requestCollection(true);
    try vm.requestCollection(true);
    try testing.expectEqual(V.yes, try vm.eval(
        \\let ok = true;
        \\for (let i = 4096; i < 16384; i++) if (data[i].n !== i) ok = false;
        \\ok
    , "check.js"));
}

test "dense vector growth respects a known length and stays geometric for small increments" {
    var vm = try rt.Engine.init(testing.allocator, .{});
    defer vm.deinit();
    const list = mem.Object.from(try vm.eval(
        \\const data = new Array(128);
        \\for (let i = 0; i < data.length; i++) data[i] = i;
        \\data
    , "presized.js"));
    try testing.expectEqual(128, list.itemList().capacity);
    var growths: usize = 0;
    for (129..8193) |n| {
        list.data.array.length = @intCast(n);
        const before = list.itemList().capacity;
        try list.ensureItems(&vm.heap, n);
        if (list.itemList().capacity != before) growths += 1;
    }
    try testing.expect(growths < 32);
}

test "host releases remove one matching root in arbitrary order" {
    var vm = try rt.Engine.init(testing.allocator, .{});
    defer vm.deinit();
    const base = vm.retained.items.len;
    const value = try vm.eval("({x: 17})", "roots.js");
    try vm.retain(value);
    try vm.retain(value);
    try vm.retain(V.num(-0.0));
    vm.release(V.num(0.0));
    vm.release(value);
    _ = try vm.eval("0", "drop.js");
    try vm.collect();
    try testing.expectEqual(base + 2, vm.retained.items.len);
    try testing.expectEqual(V.int(17), try vm.get(value, "x"));
    vm.release(value);
    vm.release(V.num(-0.0));
    try testing.expectEqual(base, vm.retained.items.len);

    // Alternate ascending, permuted and descending releases. A stale
    // position from the last batch may now be outside the live slice.
    for ([_]usize{ 128, 8, 256 }) |len| {
        for (0..len) |j| try vm.retain(V.int(j));
        for (0..len) |j| {
            const index = switch (len) {
                128 => j,
                8 => len - 1 - j,
                else => (j * 37) % len,
            };
            vm.release(V.int(index));
            vm.release(V.int(index));
            try testing.expectEqual(base + len - j - 1, vm.retained.items.len);
        }
    }
}

test "bound arguments retain the native list offset across storage classes" {
    var vm = try rt.Engine.init(testing.allocator, .{});
    defer vm.deinit();
    const bound = try vm.eval("((x,y)=>x+y).bind(null, 10)", "bound-layout.js");
    const obj = mem.Object.from(bound);
    try testing.expect(obj.data == .bound);
    try testing.expectEqual(@intFromPtr(obj) + mem.Object.items_offset, @intFromPtr(obj.itemList()));
    try testing.expectEqual(10, obj.itemSlice()[0].asNum());
}

test "a two-field record grows at the third field and refunds its external slots" {
    const shapes = @import("shapes.zig");
    const Object = mem.Object;
    var vm = try rt.Engine.init(testing.allocator, .{ .max_heap_bytes = limit });
    defer vm.deinit();
    const proto = vm.proto(.object);
    var site = @import("bytecode.zig").Literal{ .names = &.{ "left", "right" }, .sparse_indices = false };
    // Train the shared transitions before measuring individual objects.
    // The shape arena belongs to the VM and survives collection.
    const training = try vm.heap.createRecord(proto, &site, &.{ V.yes, V.no }, .literal, 0);
    for ([_][]const u8{ "child", "four", "five" }) |key| try Object.from(training).put(vm.a, key, .{ .value = V.nil });
    try vm.collect();
    const start = vm.liveHeapBytes().?;
    const first = try vm.heap.plainRecord(proto);
    const second = try vm.heap.createRecord(proto, &site, &.{ first, V.no }, .literal, 0);
    const pair = Object.from(second);
    try testing.expectEqual(.pair, pair.header.storage);
    try testing.expectEqual(@sizeOf(Object), pair.allocationSize());
    try testing.expectEqual(2, pair.inlineSlots().len);
    try testing.expectEqual(shapes.record_capacity, Object.from(first).inlineSlots().len);
    try testing.expectEqual(@intFromPtr(pair) + Object.payloadOffset(.ordinary), @intFromPtr(pair.props.storage.slots));
    try testing.expectEqual(Object.from(first).allocationSize(), pair.allocationSize() + (shapes.record_capacity - shapes.pair_count) * @sizeOf(V));
    try testing.expectEqual(start + pair.allocationSize() + Object.from(first).allocationSize(), vm.liveHeapBytes().?);
    try vm.retain(second);
    try vm.collect();

    const child = try vm.heap.plainRecord(proto);
    const before = vm.liveHeapBytes().?;
    try pair.put(vm.a, "child", .{ .value = child });
    try testing.expect(!shapes.inlineSlots(pair.shape));
    try testing.expectEqual(before + 4 * @sizeOf(V), vm.liveHeapBytes().?);
    try pair.put(vm.a, "four", .{ .value = V.int(4) });
    try testing.expectEqual(before + 4 * @sizeOf(V), vm.liveHeapBytes().?);
    try pair.put(vm.a, "five", .{ .value = V.int(5) });
    try testing.expectEqual(before + 8 * @sizeOf(V), vm.liveHeapBytes().?);
    try vm.collect();
    for ([_]V{ first, second, child }) |v| try testing.expect(vm.heap.verifyObject(v));
    try testing.expect(pair.props.at(0).value.is(first));
    try testing.expect(pair.props.at(2).value.is(child));
    try testing.expect(pair.props.at(4).value.is(V.int(5)));
    try pair.remove(vm.a, "four");
    try testing.expect(pair.props.get("four") == null);
    try testing.expectEqual(.pair, pair.header.storage);
    try testing.expect(vm.heap.verifyObject(second));
    vm.release(second);
    try vm.collect();
    try testing.expectEqual(start, vm.liveHeapBytes().?);
}

test "a failed third field leaves both in-object values and the old shape intact" {
    var vm = try rt.Engine.init(testing.allocator, .{});
    defer vm.deinit();
    const proto = vm.proto(.object);
    var site = @import("bytecode.zig").Literal{ .names = &.{ "a", "b" }, .sparse_indices = false };
    _ = try vm.heap.createRecord(proto, &site, &.{ V.zero, V.nil }, .literal, 0);
    const value = try vm.heap.createRecord(proto, &site, &.{ V.yes, V.no }, .literal, 0);
    const pair = mem.Object.from(value);
    const layout = pair.props.layout.?;
    const child = layout.next("c").?;
    try testing.expect(child.fixedAppend(layout) == null);
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(error.OutOfMemory, pair.transition(failing.allocator(), child, V.nil));
    try testing.expectEqual(layout, pair.props.layout.?);
    try testing.expect(pair.props.storage.slots == pair.inlineSlots().ptr);
    try testing.expect(pair.props.at(0).value.is(V.yes) and pair.props.at(1).value.is(V.no));
    try testing.expect(vm.heap.verifyObject(value));
    try pair.transition(vm.a, child, V.nil);
    try testing.expect(pair.props.at(2).value.is(V.nil));
    try testing.expect(vm.heap.verifyObject(value));
}

test "array length, element storage and captured slots retain the native offsets" {
    const Object = mem.Object;
    var vm = try rt.Engine.init(testing.allocator, .{});
    defer vm.deinit();
    const array = Object.from(try vm.array(&.{ V.no, V.yes }));
    try testing.expectEqual(@intFromPtr(array) + Object.lengthOffset(), @intFromPtr(&array.data.array.length));
    try testing.expectEqual(@intFromPtr(array) + Object.elementsOffset(), @intFromPtr(&array.data.array.elements));
    const fn_value = try vm.eval("(x => () => x)(42)", "captures.js");
    const fn_obj = Object.from(fn_value);
    try testing.expectEqual(@intFromPtr(fn_obj) + Object.capturesOffset(), @intFromPtr(&fn_obj.data.function.context.captures));
    try testing.expectEqual(1, fn_obj.data.function.context.captures.len);
}

test "cleared property feedback keeps stable storage until the last program reference dies" {
    const bc = @import("bytecode.zig");
    for ([_]bc.Mode{ .baseline, .optimized }) |tier| {
        if (!bc.supported) return error.SkipZigTest;
        var vm = try rt.Engine.init(testing.allocator, .{
            .max_heap_bytes = limit,
            .jit = tier,
            .dialect = .{ .native_syntax = true, .d8 = true },
        });
        defer vm.deinit();
        const read = try vm.eval("(function(s){return s.toString})", "primitive.js");
        try vm.retain(read);
        for (0..5) |_| {
            const method = try vm.call(read, V.undef, &.{V.int(5)});
            try testing.expect(method.isObject());
        }
        const code = mem.Object.from(read).functionCode().?;
        const site = for (code.insts) |ins| {
            if (ins.op == .get) break ins.cache().?;
        } else return error.MissingProperty;
        try testing.expectEqual(bc.PrimitiveCache.Type.number, site.readPrimitive().kind);
        const address = site.details.?;
        const charged = vm.stats.program_bytes;
        try testing.expect(charged != 0);
        code.tiering.clear_feedback = true;
        code.tiering.retire_image = true;
        @import("intrinsics.zig").retire(&vm, code);
        try testing.expect(site.details == address);
        try testing.expectEqual(0, site.readPrimitive().revision);
        try testing.expectEqual(0, site.readPrimitive().address);
        try testing.expectEqual(bc.PrimitiveCache.Type.unseen, site.readPrimitive().kind);
        try vm.collect();
        const next = try vm.call(read, V.undef, &.{V.yes});
        try testing.expect(next.isObject());
        try testing.expect(site.details == address);
        try testing.expectEqual(bc.PrimitiveCache.Type.boolean, site.readPrimitive().kind);
        try testing.expectEqual(charged, vm.stats.program_bytes);
        vm.release(read);
        // Host calls preserve the most recent script result as a root.
        _ = try vm.eval("void 0", "clear-result.js");
        try vm.collect();
        try testing.expectEqual(0, vm.stats.program_bytes);
    }
}
