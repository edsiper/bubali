//! NaN-boxed JavaScript values. The negative quiet NaN range above 0xfff8
//! holds references and singletons. All externally supplied NaNs are
//! canonicalized, so no NaN can ever be mistaken for a reference.
const std = @import("std");
const text = @import("text.zig");

pub const Tag = enum(u16) {
    number = 0,
    primitive = 0xfff9,
    string,
    // Keep the other tags stable. The highest tag lets native code
    // test for an object and extract its address in one subtraction.
    symbol = 0xfffc,
    bigint,
    cell,
    object = 0xffff,
};

pub const Value = extern struct {
    bits: u64,

    pub const pointer_mask: u64 = 0x0000ffffffffffff;
    pub const boundary: u64 = 0xfff9000000000000;
    pub const no = Value{ .bits = boundary };
    pub const yes = Value{ .bits = boundary + 1 };
    pub const undef = Value{ .bits = boundary + 2 };
    pub const nil = Value{ .bits = boundary + 3 };
    // Never exposed to scripts. Used for missing elements and the TDZ.
    pub const empty = Value{ .bits = boundary + 4 };
    pub const zero = Value{ .bits = 0 };
    pub const nan = Value{ .bits = 0x7ff8000000000000 };

    pub fn num(n: f64) Value {
        return if (std.math.isNan(n)) nan else .{ .bits = @bitCast(n) };
    }
    pub fn int(n: anytype) Value {
        return num(@floatFromInt(n));
    }
    pub fn boolean(b: bool) Value {
        return if (b) yes else no;
    }
    pub fn ref(comptime kind: Tag, p: anytype) Value {
        const addr = @intFromPtr(p);
        std.debug.assert(addr <= pointer_mask);
        return .{ .bits = (@as(u64, @backingInt(kind)) << 48) | addr };
    }
    pub fn ptr(v: Value, comptime T: type) *T {
        return @ptrFromInt(@as(usize, @truncate(v.bits & pointer_mask)));
    }
    pub fn tag(v: Value) Tag {
        return if (v.isNumber()) .number else @fromBackingInt(@as(u16, @truncate(v.bits >> 48)));
    }
    pub fn is(v: Value, other: Value) bool {
        return v.bits == other.bits;
    }
    pub fn isNumber(v: Value) bool {
        return v.bits < boundary;
    }
    /// An exact signed 31-bit integer which does not lose the sign of zero.
    pub fn isSmallInteger(v: Value) bool {
        if (!v.isNumber() or v.bits == num(-0.0).bits) return false;
        const n = v.asNum();
        return n >= -1073741824 and n <= 1073741823 and @trunc(n) == n;
    }
    pub fn isObject(v: Value) bool {
        return v.tag() == .object;
    }
    pub fn isString(v: Value) bool {
        return v.tag() == .string;
    }
    pub fn isBool(v: Value) bool {
        return (v.bits & ~@as(u64, 1)) == boundary;
    }
    pub fn nullish(v: Value) bool {
        return (v.bits & ~@as(u64, 1)) == undef.bits;
    }
    pub fn asNum(v: Value) f64 {
        std.debug.assert(v.isNumber());
        return @bitCast(v.bits);
    }
    pub fn bytes(v: Value) []const u8 {
        std.debug.assert(v.isString() or v.tag() == .symbol);
        return v.ptr(String).data;
    }

    pub fn literal(a: std.mem.Allocator, data: []const u8) !Value {
        const s = try a.create(String);
        s.* = .{ .header = .{ .kind = .literal }, .data = data };
        try s.index(a);
        return ref(.string, s);
    }
};

pub const Header = struct {
    /// Guards property storage on objects. On heap strings the same word
    /// caches the content hash for collections and search. On cells it is nonzero
    /// after promotion, until the next store.
    revision: u32 align(8) = 0,
    marked: bool = false,
    old: bool = false,
    kind: enum { literal, string, symbol, bigint, object, cell, substring },
    storage: Storage = .normal,

    // A string's native identity guard reads this byte as a boolean.
    // Only literals interned by their compiler have a nonzero tag.
    // On objects the tag identifies the allocation for its entire life,
    // even after property edits or growth into an external element buffer.
    pub const Storage = enum(u8) { normal = 0, interned = 1, record, pair, large_array, small_array, function, record_keys };
};
/// A weak, per-engine UTF-16 view of a frequently read block. Clear both
/// keys before sweeping any strings or program literals. A single isolated
/// access only records a hint. A repeated access decodes a block and one
/// lookahead unit for codePointAt at the block boundary.
pub const CharacterWindow = struct {
    pub const count = 256;
    key: ?*const String = null,
    start: usize = 0,
    hint: ?*const String = null,
    hint_start: usize = 0,
    units: [count + 1]u16 = undefined,

    pub fn clear(w: *CharacterWindow) void {
        w.key = null;
        w.hint = null;
    }
    pub fn read(w: *CharacterWindow, s: *const String, index: usize, point: bool) ?u21 {
        std.debug.assert(index < s.length);
        const base = index & ~@as(usize, count - 1);
        if (w.key != s or w.start != base) {
            if (w.hint != s or w.hint_start != base) {
                w.hint = s;
                w.hint_start = base;
                return null;
            }
            w.key = null;
            w.hint = null;
            var j = s.offset(base);
            const n = @min(s.length - base, w.units.len);
            for (w.units[0..n]) |*dest| {
                if (j >= s.data.len) return null;
                const cp = text.read(s.data, &j);
                if (cp > 0xffff) return null;
                dest.* = @intCast(cp);
            }
            if (n < w.units.len) w.units[n] = 0;
            w.start = base;
            w.key = s;
        }
        const at = index - base;
        const first: u21 = w.units[at];
        if (point and first >= 0xd800 and first <= 0xdbff) {
            const next = w.units[at + 1];
            if (next >= 0xdc00 and next <= 0xdfff) return 0x10000 + ((first - 0xd800) << 10) + (next - 0xdc00);
        }
        return first;
    }
};

/// A proved counted loop can use a contiguous read-only image for the
/// duration of a native region. A code point view is still indexed by
/// UTF-16 units, so the trailing half of a pair remains independently
/// accessible. Cap retained storage per slot and fall back on overflow.
pub const CharacterRegion = struct {
    key: ?*const String = null,
    point: bool = false,
    data: std.ArrayList(u32) = .empty,
    pub fn view(r: *CharacterRegion, a: std.mem.Allocator, s: *const String, point: bool) ?usize {
        if (r.key == s and r.point == point) return @intFromPtr(r.data.items.ptr);
        if (s.length > 512 * 1024 or s.length == 0) return null;
        r.key = null;
        r.data.ensureTotalCapacityPrecise(a, s.length) catch return null;
        r.data.items.len = s.length;
        var j: usize = 0;
        for (r.data.items, 0..) |*slot, i| {
            if (j >= s.data.len) return null;
            const unit = text.read(s.data, &j);
            slot.* = unit;
            if (point and i != 0 and unit >= 0xdc00 and unit <= 0xdfff) {
                const prev = &r.data.items[i - 1];
                if (prev.* >= 0xd800 and prev.* <= 0xdbff) prev.* = 0x10000 + ((prev.* - 0xd800) << 10) + (unit - 0xdc00);
            }
        }
        if (j != s.data.len) return null;
        r.key = s;
        r.point = point;
        return @intFromPtr(r.data.items.ptr);
    }
};

/// Consecutive concatenations can share an append-only byte buffer. A live
/// prefix always retains its original extent. Appending to an older prefix
/// forks the backing storage so previous results remain immutable.
pub const AppendBuffer = struct {
    data: []u8,
    checkpoints: []u32 = &.{},
    used: usize = 0,
    refs: usize = 1,

    pub fn release(buffer: *AppendBuffer, a: std.mem.Allocator) void {
        buffer.refs -= 1;
        if (buffer.refs != 0) return;
        a.free(buffer.data);
        a.free(buffer.checkpoints);
        a.destroy(buffer);
    }
};

/// An immutable CESU-8 string. ASCII offsets are direct. Long non-ASCII
/// strings keep a sparse index so successive UTF-16 lookups stay linear.
pub const String = struct {
    const stride = 32;
    pub const inline_capacity = 24;
    header: Header,
    data: []const u8,
    storage: union {
        small: [inline_capacity]u8,
        // Views always refer directly to a flat string. No chain of
        // intermediate slices or duplicate UTF-16 checkpoint tables.
        view: struct { root: *const String, start: usize, byte: usize },
        large: struct {
            source: extern union {
                owner: ?*@import("bytecode.zig").Program,
                buffer: ?*AppendBuffer,
            } = .{ .buffer = null },
            checkpoints: []const u32 = &.{},
        },
    } = .{ .large = .{} },
    length: usize = 0,

    pub fn hash(s: *String) u32 {
        if (s.header.revision != 0) return s.header.revision;
        const h: u32 = @truncate(std.hash.Wyhash.hash(0, s.data));
        // Heap strings and substring views are immutable. Program and
        // static literals can live in read-only storage, so leave them
        // alone. A zero hash simply misses on the next lookup.
        if (s.header.kind == .string or s.header.kind == .substring) s.header.revision = h;
        return h;
    }

    // Literal bytes are owned by their program. On a heap string that
    // needs no index, the same 24 bytes can hold the entire value.
    pub fn ownerOffset() u32 {
        var s: String = .{ .header = .{ .kind = .literal }, .data = "" };
        return @intCast(@intFromPtr(&s.storage.large.source.owner) - @intFromPtr(&s));
    }

    pub fn isInline(s: *const String) bool {
        return s.header.kind != .literal and s.data.len <= inline_capacity;
    }
    pub fn allocate(s: *String, a: std.mem.Allocator, n: usize, comptime symbol: bool) ![]u8 {
        s.* = .{ .header = .{ .kind = if (symbol) .symbol else .string }, .data = undefined };
        const bytes = if (n <= inline_capacity) blk: {
            s.storage = .{ .small = undefined };
            break :blk s.storage.small[0..n];
        } else try a.alloc(u8, n);
        s.data = bytes;
        return bytes;
    }
    pub fn deinit(s: *String, a: std.mem.Allocator) void {
        std.debug.assert(s.header.kind != .literal);
        if (s.isInline() or s.header.kind == .substring) return;
        if (s.storage.large.source.buffer) |buffer| buffer.release(a) else {
            a.free(s.storage.large.checkpoints);
            a.free(s.data);
        }
    }

    pub fn index(s: *String, a: std.mem.Allocator) !void {
        try s.indexLength(a, null);
    }
    pub fn indexLength(s: *String, a: std.mem.Allocator, length: ?usize) !void {
        s.length = length orelse text.len(s.data);
        if (s.length == s.data.len or s.length < 128 or s.data.len > std.math.maxInt(u32)) return;
        const table = try a.alloc(u32, (s.length + stride - 1) / stride);
        var units: usize = 0;
        for (s.data, 0..) |byte, i| {
            if (byte & 0xc0 == 0x80) continue;
            if (units % stride == 0) table[units / stride] = @intCast(i);
            units += 1;
        }
        s.storage.large.checkpoints = table;
    }
    pub fn append(s: *String, a: std.mem.Allocator, prefix: *const String, suffix: []const u8, length: ?usize) !usize {
        const n = prefix.data.len + suffix.len;
        var allocated: usize = 0;
        const buffer: *AppendBuffer = blk: {
            if (prefix.header.kind == .string and !prefix.isInline()) if (prefix.storage.large.source.buffer) |current| {
                if (current.used == prefix.data.len and n <= current.data.len) {
                    current.refs += 1;
                    break :blk current;
                }
            };
            const fresh = try a.create(AppendBuffer);
            errdefer a.destroy(fresh);
            const cap = std.math.ceilPowerOfTwoAssert(usize, n);
            fresh.* = .{ .data = try a.alloc(u8, cap) };
            allocated = cap;
            @memcpy(fresh.data[0..prefix.data.len], prefix.data);
            break :blk fresh;
        };
        errdefer buffer.release(a);
        const units = length orelse (prefix.length + text.len(suffix));
        s.* = .{ .header = .{ .kind = .string }, .storage = .{ .large = .{ .source = .{ .buffer = buffer } } }, .data = prefix.data, .length = prefix.length };
        return allocated + try s.appendBytes(a, buffer, suffix, units);
    }

    /// Only a private accumulator may replace its own header's contents.
    /// Existing prefixes can share the bytes before the append position.
    pub inline fn extend(s: *String, a: std.mem.Allocator, suffix: []const u8, units: usize) !usize {
        if (!s.isInline()) if (s.storage.large.source.buffer) |buffer| {
            if (buffer.used == s.data.len and s.data.len + suffix.len <= buffer.data.len)
                return s.appendBytes(a, buffer, suffix, units);
        };
        var next: String = undefined;
        const allocated = try next.append(a, s, suffix, units);
        next.header = s.header;
        s.deinit(a);
        s.* = next;
        return allocated;
    }

    // Reserve the index before modifying the prefix. On allocation failure
    // the existing header, byte range and checkpoint table remain usable.
    inline fn appendBytes(s: *String, a: std.mem.Allocator, buffer: *AppendBuffer, suffix: []const u8, units: usize) !usize {
        const before = s.data.len;
        const n = before + suffix.len;
        const reuse = buffer.checkpoints.len != 0;
        var allocated: usize = 0;
        if (units >= 128 and units != n and !reuse) {
            buffer.checkpoints = try a.alloc(u32, (buffer.data.len + stride - 1) / stride);
            allocated = buffer.checkpoints.len * @sizeOf(u32);
        }
        @memcpy(buffer.data[before..n], suffix);
        s.data = buffer.data[0..n];
        if (units >= 128 and units != n) {
            var i = if (reuse) s.length else 0;
            const begin = if (reuse) before else 0;
            for (s.data[begin..], begin..) |c, byte| {
                if (c & 0xc0 == 0x80) continue;
                if (i % stride == 0) buffer.checkpoints[i / stride] = @intCast(byte);
                i += 1;
            }
            s.storage.large.checkpoints = buffer.checkpoints[0 .. (units + stride - 1) / stride];
        }
        s.length = units;
        buffer.used = n;
        return allocated;
    }

    pub fn offset(s: *const String, units: usize) usize {
        if (units >= s.length) return s.data.len;
        if (s.length == s.data.len) return units;
        if (s.header.kind == .substring) {
            const v = s.storage.view;
            return v.root.offset(v.start + units) - v.byte;
        }
        if (s.length < 128 or s.storage.large.checkpoints.len == 0) return text.offset(s.data, units);
        const start = s.storage.large.checkpoints[units / stride];
        return start + text.offset(s.data[start..], units % stride);
    }
    pub fn slice(s: *const String, start: usize, end: usize) []const u8 {
        if (start >= end) return "";
        return s.data[s.offset(start)..s.offset(end)];
    }
    pub fn unitsBefore(s: *const String, bytes: usize) usize {
        if (s.length == s.data.len) return bytes;
        if (s.header.kind == .substring) {
            const v = s.storage.view;
            return v.root.unitsBefore(v.byte + bytes) - v.start;
        }
        if (s.length < 128 or s.storage.large.checkpoints.len == 0) return text.len(s.data[0..bytes]);
        var left: usize = 0;
        var right = s.storage.large.checkpoints.len;
        while (left + 1 < right) {
            const mid = (left + right) / 2;
            if (s.storage.large.checkpoints[mid] <= bytes) left = mid else right = mid;
        }
        return left * stride + text.len(s.data[s.storage.large.checkpoints[left]..bytes]);
    }
};
/// A captured binding. The header revision is one while the cell is old and
/// cannot refer to the nursery. Every store first calls Heap.rememberCell, or
/// emits the same check inline, to return the cell to the scan list.
pub const Cell = struct {
    header: Header,
    value: Value,
    old_next: ?*Cell = null,

    pub const clean_offset = @offsetOf(Cell, "header") + @offsetOf(Header, "revision");
};

test "negative NaN payloads cannot alias heap values" {
    // Exercise each reserved tag with both low and high payload bits.
    for (0xfff9..0x10000) |tag| {
        const bits = @as(u64, tag) << 48;
        try std.testing.expect(Value.num(@bitCast(bits | 0x10)).is(Value.nan));
        try std.testing.expect(Value.num(@bitCast(bits | Value.pointer_mask)).is(Value.nan));
    }
    try std.testing.expect(Value.num(-text.inf).isNumber());
    try std.testing.expect(Value.nil.nullish() and Value.undef.nullish());
    try std.testing.expect(!Value.no.nullish());
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(Value));
}
