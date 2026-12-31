//! Adjacent reads such as consume(point.x, point.y) can check the
//! receiver's layout once. A copy like this.saved = this.current can
//! use both offsets on the same object. Only direct own data slots
//! qualify. Accessors and proxies take the ordinary path at each PC.
const bc = @import("bytecode.zig");
const shapes = @import("shapes.zig");
const Index = bc.Index;
const Group = @This();

code: *const bc.Code,
offsets: []u32,
first: Index,
last: Index,
count: u8 = 1,
copies: u8 = 0,

pub fn entry(code: *const bc.Code, ins: bc.Inst) ?bc.PropertyEntry {
    if (ins.op != .get) return null;
    return slotEntry(code, ins);
}

fn slotEntry(code: *const bc.Code, ins: bc.Inst) ?bc.PropertyEntry {
    if (ins.e == 0 or ins.d != bc.none or ins.indexed != .dense) return null;
    const c = ins.cache() orelse return null;
    const slot = c.entries[0];
    if (slot.shape <= shapes.array or c.entries[1].shape != 0 or
        c.paths != null or c.readPrototype().revision != 0 or c.readPrimitive().kind != .unseen) return null;
    const key = code.constants[ins.e - 1];
    if (!key.isString() or slot.key != key.bits) return null;
    return slot;
}

pub fn analyze(code: *const bc.Code, offsets: []u32, joins: []const bool, pc: Index, allow_copies: bool) ?Group {
    const seq = code.insts;
    if (pc < 2 or pc + 3 >= seq.len or joins[pc] or joins[pc - 1]) return null;
    const base = seq[pc - 2];
    const marker = seq[pc - 1];
    const first = seq[pc];
    if (base.op != .read_local or base.a != first.b or code.isBoxed(base.b) or
        marker.op != .constant or marker.c != 1 or marker.a != first.c or first.a == base.b) return null;
    const guard = entry(code, first) orelse return null;
    var group = Group{ .code = code, .offsets = offsets, .first = pc, .last = pc };
    while (group.count < 8 and group.last + 1 < seq.len) {
        var i = group.last + 1;
        const previous = seq[group.last];
        if (allow_copies and previous.op == .get and seq[i].op == .set) {
            // Both operands must still belong to the exact receiver we
            // just checked. The destination must be a trained, existing
            // writable data slot, never an addition or an accessor.
            const put = seq[i];
            if (joins[i] or put.a != previous.b or put.c != previous.a or put.a == put.c) break;
            const dst = slotEntry(code, put) orelse break;
            if (dst.shape != guard.shape) break;
            group.last = i;
            group.count += 1;
            group.copies += 1;
            continue;
        }
        if (i + 2 >= seq.len) break;
        if (previous.op == .set and i + 4 < seq.len) {
            // A following assignment can prepare another key on the
            // same binding before reading its right hand side.
            const left = seq[i];
            const marker2 = seq[i + 1];
            if (left.op == .read_local and left.b == base.b and marker2.op == .constant and marker2.c == 1 and seq[i + 2].op == .read_local)
                i += 2;
        }
        // The argument packer may move the result over the temporary
        // holding the receiver. It must leave the binding itself intact.
        if (seq[i].op == .move) {
            if (previous.op != .get or seq[i].b != previous.a or seq[i].a == base.b or i + 3 >= seq.len) break;
            i += 1;
        }
        const read = seq[i];
        const key = seq[i + 1];
        const get = seq[i + 2];
        if (read.op != .read_local or read.b != base.b or get.b != read.a or get.a == base.b or
            key.op != .constant or key.c != 1 or key.a != get.c) break;
        const slot = entry(code, get) orelse break;
        if (slot.shape != guard.shape) break;
        for (joins[group.last + 1 .. i + 3]) |join| {
            if (join) break;
        } else {
            group.last = i + 2;
            group.count += 1;
            continue;
        }
        break;
    }
    return if (group.count > 1) group else null;
}

pub fn hot(group: *const Group, as: anytype, known: []bool) !void {
    for (group.code.insts[group.first + 1 .. group.last + 1]) |ins| {
        switch (ins.op) {
            // The last get left the tagged result in the return register.
            .move => try as.store(ins.a),
            .read_local => try as.move(ins.a, ins.b),
            .constant => continue,
            .get => {
                const cache = ins.cache().?;
                cache.compiled_shapes = 1;
                cache.compiled_paths = 0;
                try as.readSibling(cache.entries[0], ins.a);
            },
            .set => {
                const cache = ins.cache().?;
                cache.compiled_shapes = 1;
                cache.compiled_paths = 0;
                // This value is already referenced by the same object.
                // Copying it cannot introduce an old-to-young edge.
                try as.copySibling(cache.entries[0]);
            },
            else => unreachable,
        }
        known[ins.a] = false;
    }
}

/// After a miss the first getter may have replaced the receiver or
/// changed later descriptors. Re-read the binding at the original PC.
/// A resumed activation must also be able to start inside the group.
pub fn cold(group: *const Group, as: anytype) !void {
    for (group.code.insts[group.first + 1 .. group.last + 1], group.first + 1..) |ins, i| {
        group.offsets[i] = as.position();
        switch (ins.op) {
            .move => try as.move(ins.a, ins.b),
            .constant => {},
            .read_local, .get, .set => try as.slow(ins.op, @intCast(i)),
            else => unreachable,
        }
    }
}

test "fixed-name cache collisions compare full IDs and allocation failure leaves feedback usable" {
    const std = @import("std");
    const a = std.testing.allocator;
    var site: bc.PropertyCache = .{};
    var trained: [bc.PropertyCache.ways]bc.PropertyEntry = undefined;
    site.entries = &trained;
    for (&trained, 0..) |*slot, i| {
        slot.* = .{ .shape = @intCast(4 + i * 2), .offset = @intCast(i * @sizeOf(bc.Value)) };
    }
    var fail = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expect(site.fixedTable(fail.allocator()) == null);
    try std.testing.expect(site.key.fixed == null);
    const table = site.fixedTable(a).?;
    defer table.destroy(a);
    for (site.entries, 0..) |slot, i| try std.testing.expectEqual(i, table.get(slot.shape).?);
    const other = 4 + bc.ShapeTable.initial * 2;
    table.put(other, shapes.max_fields - 1, a);
    try std.testing.expect(table.get(4) == null);
    try std.testing.expectEqual(@as(usize, shapes.max_fields - 1), table.get(other).?);
    try std.testing.expect(table.get(shapes.dictionary) == null);
    try std.testing.expect(table.get(shapes.array) == null);
    for (1..bc.ShapeTable.collision_limit) |i| table.put(if (i & 1 == 1) 4 else other, 2, a);
    try std.testing.expectEqual(bc.ShapeTable.limit - 1, table.mask);
    table.put(other, 3, a);
    try std.testing.expectEqual(@as(usize, 2), table.get(4).?);
    try std.testing.expectEqual(@as(usize, 3), table.get(other).?);
    try std.testing.expectEqual(@as(usize, 1), table.get(6).?);
    trained[0].shape = shapes.array;
    try std.testing.expect(site.fixedTable(a) == null);
}

test "a failed shape table resize keeps the last fill and stops requesting storage" {
    const std = @import("std");
    var table: bc.ShapeTable = undefined;
    table.init();
    var fail = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const other = 4 + bc.ShapeTable.initial * 2;
    table.put(4, 2, null);
    for (0..bc.ShapeTable.collision_limit) |i| table.put(if (i & 1 == 0) other else 4, 3, fail.allocator());
    try std.testing.expect(fail.has_induced_failure);
    try std.testing.expectEqual(@as(usize, 3), table.get(4).?);
    table.put(other, 1, std.testing.allocator);
    try std.testing.expectEqual(bc.ShapeTable.initial - 1, table.mask);
    try std.testing.expectEqual(@as(usize, 1), table.get(other).?);
}

test "fixed-name reads refill after transitions and observe the live value across collections" {
    if (!bc.supported) return error.SkipZigTest;
    const std = @import("std");
    var vm = try @import("vm.zig").Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const read = try vm.eval(
        \\function read(item) { return item.value; }
        \\const records = [];
        \\for (let i = 0; i < 64; i++) {
        \\    const item = {["id" + i]: i};
        \\    for (let j = 0; j < i % 7; j++) item["k" + j] = -j;
        \\    item.value = i;
        \\    records.push(item);
        \\}
        \\for (let i = 0; i < 5000; i++) {
        \\    if (read(records[i % 64]) !== i % 64) throw Error(i);
        \\}
        \\read
    , "fixed-fields.js");
    const code = @import("heap.zig").Object.from(read).functionCode().?;
    for (code.insts) |ins| {
        if (ins.op == .get and ins.e != 0 and ins.cache().?.key.fixed != null) break;
    } else return error.TestUnexpectedResult;
    try vm.collect();
    const changed = try vm.eval(
        \\const x = records[8], y = records[9], z = records[10];
        \\x.value = "changed";
        \\y.next = "transition";
        \\Object.defineProperty(z, "value", {get() { return 700; }});
        \\[read(x), read(y), read(z), read(records[3])].join()
    , "fixed-fields-change.js");
    try std.testing.expectEqualStrings("changed,9,700,3", changed.bytes());
}

test "same-receiver copies retain object identity and resume after getters and before setters" {
    if (!bc.supported) return error.SkipZigTest;
    const std = @import("std");
    var vm = try @import("vm.zig").Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let events=[],payload={value:4};
        \\function save(){this.b=this.a;this.c=this.b;this.d=this.c;this.e=this.d;return this.e}
        \\function short(){this.b=this.a;this.c=this.b;return this.c}
        \\let wide={a:payload,b:0,c:1,d:2,e:3},sm={a:payload,b:0,c:1};
        \\for(let k=0;k<500;k++){save.call(wide);short.call(sm)}
        \\events.push(wide.e===payload,sm.c===payload);
        \\payload={value:41};wide.a=sm.a=payload;
        \\save.call(wide);short.call(sm);
        \\events.push(wide.e===payload,sm.c===payload);
        \\let gets=0;
        \\Object.defineProperty(wide,"a",{get(){events.push(++gets);return 91}});
        \\Object.defineProperty(wide,"c",{set(x){events.push(x);throw "late"}});
        \\try{save.call(wide)}catch(e){events.push(e,wide.b,wide.e.value)}
        \\const proxy=new Proxy(sm,{get(o,k){events.push("g"+k);return o[k]},set(o,k,x){events.push("s"+k);o[k]=x;return true}});
        \\events.push(short.call(proxy)===payload);
        \\events.join()
    , "same-receiver-copies.js");
    try std.testing.expectEqualStrings("true,true,true,true,1,91,late,91,41,ga,sb,gb,sc,gc,true", result.bytes());
    try std.testing.expect(vm.stats.grouped_reads >= 4);
}
