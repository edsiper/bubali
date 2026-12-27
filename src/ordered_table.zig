//! The entry vector is the public iteration order. A positional table
//! represents a run of consecutive integer keys, including negative ones.
//! Once a key needs hashing, the auxiliary index holds a cached hash and a
//! one-based entry number. Moving an index slot never moves a live entry.
const std = @import("std");
const mem = @import("heap.zig");
const V = @import("value.zig").Value;
const Table = @This();
const Slot = struct { hash: u32 = 0, entry: u32 = 0 };

slots: ?[*]Slot = null,
capacity: u32 = 0,
size: u32 = 0,
origin: i32 = 0,
observed: u32 = std.math.maxInt(u32),

pub const empty: Table = .{};

pub fn count(t: *const Table) usize {
    return t.size;
}

pub fn pin(t: *Table, epoch: u64) void {
    t.observed = @truncate(epoch);
}
pub fn canMove(t: *const Table, epoch: u64) bool {
    return t.observed != @as(u32, @truncate(epoch));
}
pub fn positional(t: *const Table, items: []const V) bool {
    return t.slots == null and t.size == items.len / 2;
}

pub fn deinit(t: *Table, a: std.mem.Allocator) void {
    if (t.slots) |slots| a.free(slots[0..t.capacity]);
}

pub fn clear(t: *Table, a: std.mem.Allocator) void {
    t.deinit(a);
    t.* = .{ .observed = t.observed };
}

fn hash(key: V) u32 {
    if (key.isString()) {
        const s = key.ptr(@import("value.zig").String);
        if (s.header.revision != 0) return s.header.revision;
        const h: u32 = @truncate(std.hash.Wyhash.hash(0, s.data));
        // Heap strings and substring views are immutable. Program and
        // static literals can live in read-only storage, so leave them
        // alone. A zero hash simply misses on the next lookup.
        if (s.header.kind == .string or s.header.kind == .substring) s.header.revision = h;
        return h;
    }
    if (key.tag() == .bigint) {
        const big = key.ptr(mem.BigInt).value.toConst();
        return @truncate(std.hash.Wyhash.hash(@intFromBool(big.positive), std.mem.sliceAsBytes(big.limbs)));
    }
    const k = if (key.isNumber() and key.asNum() == 0) V.zero else if (key.isNumber() and std.math.isNan(key.asNum())) V.nan else key;
    return @truncate(std.hash.Wyhash.hash(0, std.mem.asBytes(&k.bits)));
}

/// Return the matching slot or the first empty slot in this probe chain.
fn lookup(t: *const Table, items: []const V, key: V, h: u32) u32 {
    const mask = t.capacity - 1;
    const slots = t.slots.?;
    var i = h & mask;
    while (slots[i].entry != 0) : (i = (i + 1) & mask) {
        if (slots[i].hash != h) continue;
        const other = items[@as(usize, slots[i].entry - 1) * 2];
        if (other.is(key) or @import("operations.zig").sameValueZero(other, key)) break;
    }
    return i;
}

/// A live direct entry can always be found from its original position,
/// even after another entry has been deleted. Validate the actual key to
/// distinguish a hole and prevent rounded non-integers from matching.
fn position(t: *const Table, items: []const V, key: V) ?usize {
    if (!key.isNumber()) return null;
    const n = key.asNum() - @as(f64, @floatFromInt(t.origin));
    if (!(n >= 0 and n < @as(f64, @floatFromInt(items.len / 2)))) return null;
    const i = 2 * @as(usize, @intFromFloat(n));
    return if (items[i].isNumber() and items[i].asNum() == key.asNum()) i else null;
}

pub fn get(t: *const Table, items: []const V, key: V) ?usize {
    if (t.slots == null) return t.position(items, key);
    const entry = t.slots.?[t.lookup(items, key, hash(key))].entry;
    return if (entry == 0) null else @as(usize, entry - 1) * 2;
}

fn insert(slots: []Slot, s: Slot) void {
    const mask = slots.len - 1;
    var i = s.hash & mask;
    while (slots[i].entry != 0) i = (i + 1) & mask;
    slots[i] = s;
}

fn indexEntries(slots: []Slot, items: []const V) void {
    @memset(slots, .{});
    var i: usize = 0;
    while (i < items.len) : (i += 2) {
        if (!items[i].is(V.empty)) insert(slots, .{ .hash = hash(items[i]), .entry = @intCast(1 + i / 2) });
    }
}

/// Keep at least one quarter of the index empty. The old index remains
/// valid on allocation failure. Resizing reuses every stored hash.
fn reserve(t: *Table, heap: *mem.Heap, items: []const V, needed: usize) !void {
    var cap = t.capacity;
    if (needed <= cap - cap / 4) return;
    cap = @max(8, cap);
    while (needed > cap - cap / 4) {
        if (cap >= 1 << 31) return error.OutOfMemory;
        cap *= 2;
    }
    const slots = try heap.payloadAllocator().alloc(Slot, cap);
    if (t.slots) |old| {
        @memset(slots, .{});
        for (old[0..t.capacity]) |s| if (s.entry != 0) {
            insert(slots, s);
        };
        heap.payloadAllocator().free(old[0..t.capacity]);
    } else indexEntries(slots, items);
    heap.external_since_gc +|= @as(usize, cap - t.capacity) * @sizeOf(Slot);
    t.slots = slots.ptr;
    t.capacity = cap;
}

fn originOf(key: V) i32 {
    if (!key.isNumber()) return 0;
    const n = key.asNum();
    if (!(n >= std.math.minInt(i32) and n <= std.math.maxInt(i32) and n == @trunc(n))) return 0;
    return @intFromFloat(n);
}

pub fn put(t: *Table, heap: *mem.Heap, obj: *mem.Object, key: V, value: V) !void {
    const items = obj.items.items;
    const end = items.len / 2;
    if (t.slots == null) {
        if (end == 0) t.origin = originOf(key);
        if (key.is(V.int(@as(i64, t.origin) + @as(i64, @intCast(end))))) {
            if (end >= std.math.maxInt(u32)) return error.OutOfMemory;
            try obj.ensureItems(heap, items.len + 2);
            obj.items.appendSliceAssumeCapacity(&.{ key, value });
            t.size += 1;
            return;
        }
        if (t.position(items, key)) |i| {
            items[i + 1] = value;
            return;
        }
    }
    const h = hash(key);
    var slot: u32 = undefined;
    if (t.slots) |slots| {
        slot = t.lookup(items, key, h);
        if (slots[slot].entry != 0) {
            items[@as(usize, slots[slot].entry) * 2 - 1] = value;
            return;
        }
    }
    if (end >= std.math.maxInt(u32)) return error.OutOfMemory;
    if (t.size >= t.capacity - t.capacity / 4) {
        try t.reserve(heap, items, @as(usize, t.size) + 1);
        slot = t.lookup(items, key, h);
    }
    try obj.ensureItems(heap, items.len + 2);
    obj.items.appendSliceAssumeCapacity(&.{ key, value });
    t.slots.?[slot] = .{ .entry = @intCast(end + 1), .hash = h };
    t.size += 1;
}

/// Publish the prefix already checked by a native loop. The keys belong
/// to a different, read-only dense array. Storage for the worst case (all
/// keys new) was reserved before the loop. Preserve positional maps while
/// the keys permit it. Once indexed, reserve space for one insertion pass.
pub fn putBatch(t: *Table, heap: *mem.Heap, obj: *mem.Object, keys: []const V, values: ?[]const V) !void {
    const normalize = @import("collections.zig").normalized;
    std.debug.assert(values == null or values.?.len == keys.len);
    std.debug.assert(obj.items.capacity >= obj.items.items.len + 2 * keys.len);
    if (obj.items.items.len >= 128 and obj.items.items.len / 4 >= t.size) try t.compact(heap, obj);
    var i: usize = 0;
    while (i < keys.len and t.slots == null) : (i += 1) {
        const k = normalize(keys[i]);
        std.debug.assert(!k.is(V.empty));
        try t.put(heap, obj, k, if (values) |items| items[i] else k);
    }
    if (i == keys.len) return;
    try t.reserve(heap, obj.items.items, @as(usize, t.size) + keys.len - i);
    const slots = t.slots.?;
    while (i < keys.len) : (i += 1) {
        const k = normalize(keys[i]);
        std.debug.assert(!k.is(V.empty));
        const h = hash(k);
        const slot = &slots[t.lookup(obj.items.items, k, h)];
        const value = if (values) |items| items[i] else k;
        if (slot.entry != 0) {
            obj.items.items[@as(usize, slot.entry) * 2 - 1] = value;
            continue;
        }
        slot.* = .{ .entry = @intCast(obj.items.items.len / 2 + 1), .hash = h };
        obj.items.appendSliceAssumeCapacity(&.{ k, value });
        t.size += 1;
    }
}

/// Fill a gap in the probe chain by moving each later slot whose probe
/// sequence passes through it. This does not allocate, including during
/// weak entry pruning by the garbage collector.
pub fn remove(t: *Table, items: []V, key: V) bool {
    const i = if (t.slots) |slots| blk: {
        const mask = t.capacity - 1;
        var hole = t.lookup(items, key, hash(key));
        const entry = slots[hole].entry;
        if (entry == 0) return false;
        var scan = (hole + 1) & mask;
        while (slots[scan].entry != 0) : (scan = (scan + 1) & mask) {
            const home = slots[scan].hash & mask;
            if (((hole -% home) & mask) < ((scan -% home) & mask)) {
                slots[hole] = slots[scan];
                hole = scan;
            }
        }
        slots[hole] = .{};
        break :blk @as(usize, entry - 1) * 2;
    } else t.position(items, key) orelse return false;
    t.size -= 1;
    items[i] = V.empty;
    items[i + 1] = V.empty;
    return true;
}

/// Rebuild the ordered vector only when no cursor relies on its indices.
pub fn compact(t: *Table, heap: *mem.Heap, obj: *mem.Object) !void {
    if (!t.canMove(heap.collections)) return;
    if (t.size == 0) {
        t.clear(heap.payloadAllocator());
        obj.items.clearRetainingCapacity();
        return;
    }
    const items = obj.items.items;
    // Allocate before moving any entry. Closing gaps can destroy the
    // positional relationship even for a previously unindexed table.
    if (t.slots == null) try t.reserve(heap, items, t.size);
    var dest: usize = 0;
    var i: usize = 0;
    var contiguous = true;
    while (i < items.len) : (i += 2) {
        const key = items[i];
        if (key.is(V.empty)) continue;
        if (dest == 0) t.origin = originOf(key);
        if (!key.is(V.int(@as(i64, t.origin) + @as(i64, @intCast(dest / 2))))) contiguous = false;
        items[dest] = key;
        items[dest + 1] = items[i + 1];
        dest += 2;
    }
    std.debug.assert(@as(usize, t.size) * 2 == dest);
    obj.items.shrinkRetainingCapacity(dest);
    if (contiguous) {
        t.deinit(heap.payloadAllocator());
        t.slots = null;
        t.capacity = 0;
    } else indexEntries(t.slots.?[0..t.capacity], items[0..dest]);
}
