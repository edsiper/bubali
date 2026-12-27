//! Ordinary data properties share an immutable ordered list of keys. Each
//! transition adds one field. A small cache on the layout makes constructing
//! a sequence of objects with the same fields independent of the hash table.
//! Shapes hold bytes, never pointers into the JavaScript heap or source text.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Name = []const u8;
const V = @import("value.zig").Value;
pub const dictionary: u32 = 0;
pub const array: u32 = 1;
pub const initial: u32 = 2;
pub const out_of_line: u32 = 3;
pub const inline_count = 4;
pub const max_fields = 128;
const indexed_at = 24;
const max_shapes = 64 * 1024;
const variant_start = (1 << 17) + 8;
const max_variants = 16384;

// An even, nonzero ID identifies ordinary fields stored in the receiver.
// All IDs stay unique when a fifth field moves the slots to a backing array.
pub fn inlineSlots(id: u32) bool {
    return id != dictionary and id & 1 == 0;
}

const Key = struct { parent: u32, name: Name };
const Context = struct {
    pub fn hash(_: Context, key: Key) u64 {
        return std.hash.Wyhash.hash(key.parent, key.name);
    }
    pub fn eql(_: Context, lhs: Key, rhs: Key) bool {
        return lhs.parent == rhs.parent and std.mem.eql(u8, lhs.name, rhs.name);
    }
};

pub const Layout = struct {
    table: *Table,
    names: []const Name,
    id: u32,
    // Numeric versions keep identical keys, slot offsets and allocation
    // size. A failed feedback allocation can always use the old version.
    origin: u32 = 0,
    wider: ?*Layout = null,
    doubles: u32 = 0,
    generic: u32 = 0,
    // A store widens the diagnostic for all objects on this exact
    // layout. Numeric successors copy the history at the fork.
    changed: [2]u64 = .{ 0, 0 },
    recent: ?*Layout = null,
    // Wide records still have compact slots and insertion order. A
    // one-byte index avoids linear scans on cache misses and in helpers.
    index: ?[*]const u8 = null,
    // Arrays reserve their inline storage for elements, so even the first
    // named property gets its own buffer.
    external: bool = false,
    // A compact JSON object may compare or copy these key bytes
    // directly. All other keys go through normal parsing and quoting.
    simple_json: bool = true,

    fn simpleKey(key: Name) bool {
        if ((key.len != 0 and std.ascii.isDigit(key[0])) or std.mem.eql(u8, key, "toJSON")) return false;
        for (key) |c| if (c < 32 or c == '"' or c == '\\' or c == 0xed) return false;
        return true;
    }

    fn indexCapacity(count: usize) usize {
        return 2 * std.math.ceilPowerOfTwoAssert(usize, count);
    }
    fn hash(name: Name) usize {
        return @truncate(std.hash.Wyhash.hash(0, name));
    }
    fn buildIndex(self: *Layout, a: Allocator) !void {
        if (self.names.len < indexed_at) return;
        const entries = try a.alloc(u8, indexCapacity(self.names.len));
        @memset(entries, 0);
        const mask = entries.len - 1;
        for (self.names, 0..) |key, i| {
            var pos = hash(key) & mask;
            while (entries[pos] != 0) pos = (pos + 1) & mask;
            entries[pos] = @intCast(i + 1);
        }
        self.index = entries.ptr;
    }
    pub fn find(self: *const Layout, name: Name) ?usize {
        if (self.index) |entries| {
            const mask = indexCapacity(self.names.len) - 1;
            var pos = hash(name) & mask;
            while (entries[pos] != 0) : (pos = (pos + 1) & mask) {
                const slot = entries[pos] - 1;
                if (std.mem.eql(u8, name, self.names[slot])) return slot;
            }
            return null;
        }
        for (self.names, 0..) |key, i| if (std.mem.eql(u8, name, key)) return i;
        return null;
    }

    pub fn capacity(self: *const Layout) usize {
        const n = self.names.len;
        if (n == 0 and self.external) return 0;
        return if (n <= inline_count) inline_count else std.math.ceilPowerOfTwoAssert(usize, n);
    }

    /// Each new version adds at least one bit, so a stale literal site
    /// follows at most 32 links. A lookup never needs to copy its fields.
    pub fn current(self: *Layout) *Layout {
        var layout = self;
        while (layout.wider) |next_layout| layout = next_layout;
        return layout;
    }

    fn widen(self: *Layout, numbers: u32) *Layout {
        if (numbers & ~(self.doubles | self.generic) == 0) return self;
        const variant = self.table.newVersion(self) orelse return self;
        variant.doubles |= numbers & ~self.generic;
        self.wider = variant;
        return variant;
    }

    pub fn markStore(self: *Layout, index: usize) void {
        if (self.table.inspect_fields and index < max_fields)
            self.changed[index / 64] |= @as(u64, 1) << @intCast(index % 64);
    }

    pub fn wasStored(self: *const Layout, index: usize) bool {
        return index >= max_fields or self.changed[index / 64] & (@as(u64, 1) << @intCast(index % 64)) != 0;
    }

    /// Feedback predicts which writes benefit from a number guard. Every
    /// field still holds a fully tagged Value including on a stale shape.
    pub fn observe(self: *Layout, index: usize, value: V) *Layout {
        if (self.external or Family.profiled(self.id) or index >= 32) return self;
        const layout = self.current();
        const bit = @as(u32, 1) << @intCast(index);
        if (!value.isNumber()) {
            layout.generic |= bit;
            return layout;
        }
        if ((layout.doubles | layout.generic) & bit != 0 or value.isSmallInteger()) return layout;
        return layout.widen(bit);
    }

    /// A generic field accepts every tagged value. A double field can
    /// skip observation only when SSA proves its input is a number.
    /// A newer layout or a possible change still takes the full path.
    pub inline fn observeInline(self: *Layout, fields: []const V, numbers: u8) *Layout {
        std.debug.assert(fields.len <= inline_count and fields.len == self.names.len);
        for (fields, 0..) |value, i| {
            std.debug.assert(numbers & (@as(u8, 1) << @intCast(i)) == 0 or value.isNumber());
        }
        const mask = (@as(u32, 1) << @intCast(fields.len)) - 1;
        if (self.wider == null and (self.generic | (self.doubles & numbers)) & mask == mask) return self;
        return self.observeRecord(fields);
    }

    pub fn observeRecord(self: *Layout, fields: []const V) *Layout {
        if (self.external or Family.profiled(self.id)) return self;
        const layout = self.current();
        var numbers: u32 = 0;
        var other: u32 = 0;
        for (fields[0..@min(fields.len, 32)], 0..) |v, index| {
            const bit = @as(u32, 1) << @intCast(index);
            if (!v.isNumber()) {
                other |= bit;
            } else if ((layout.doubles | layout.generic) & bit == 0 and !v.isSmallInteger()) numbers |= bit;
        }
        layout.generic |= other;
        return layout.widen(numbers);
    }

    /// Each generic bit is permanent. If all visible fields accept any
    /// tagged value, neither the parent's numeric history nor the new
    /// value can widen this layout again. Field inspection also records
    /// individual writes and must use append even on a generic layout.
    pub fn fixedAppend(self: *Layout, parent: *Layout) ?*Layout {
        if (parent.names.len >= parent.capacity() or parent.external or self.external or self.table.inspect_fields) return null;
        const target = self.current();
        if (target.names.len != parent.names.len + 1 or target.names.len >= 32) return null;
        const mask = (@as(u32, 1) << @intCast(target.names.len)) - 1;
        return if (target.generic & mask == mask) target else null;
    }

    pub fn append(self: *Layout, parent: *Layout, value: V) *Layout {
        if (self.external) return self;
        const layout = self.current();
        layout.generic |= parent.generic;
        if (self.table.inspect_fields) {
            layout.changed[0] |= parent.changed[0];
            layout.changed[1] |= parent.changed[1];
        }
        return layout.widen(parent.doubles).observe(parent.names.len, value);
    }

    pub fn next(self: *Layout, name: Name) ?*Layout {
        // Once another field is added the ordinary layout can be shared
        // with objects from any constructor that followed this key order.
        if (Family.profiled(self.id)) return self.table.family(self.id).base.next(name);
        if (self.recent) |child| {
            if (std.mem.eql(u8, name, child.names[self.names.len])) return child;
        }
        if (self.names.len >= max_fields or name.len > 128) return null;
        const table = self.table;
        const key = Key{ .parent = if (self.origin == 0) self.id else self.origin, .name = name };
        const child = table.transitions.get(key) orelse table.transition(self, key) catch return null;
        self.recent = child;
        return child;
    }
};

// Specialize the first field of small constructor results independently
// of all other constructors that happen to use the same property name.
// These layouts share property metadata and the same tagged GC slots.
pub const Family = struct {
    pub const Kind = enum(u2) { integer, number, other, mixed };
    const start: u32 = 1 << 18;
    pub const limit = 8192;
    base: *Layout,
    current: *Layout,
    variants: [4]Layout,
    compiled: bool = false,

    pub inline fn profiled(id: u32) bool {
        return id >= start;
    }

    pub inline fn kind(id: u32) Kind {
        return @fromBackingInt(@intCast(@as(u2, @truncate(id >> 1))));
    }

    pub inline fn numeric(id: u32) bool {
        return profiled(id) and (kind(id) == .integer or kind(id) == .number);
    }
};

pub const Table = struct {
    arena: std.heap.ArenaAllocator,
    families: std.ArrayList(*Family) = .empty,
    variants: std.ArrayList(*Layout) = .empty,
    root: Layout,
    inspect_fields: bool = false,
    literal_roots: [max_fields]?*Layout = @splat(null),
    array_root: Layout,
    external_root: Layout,
    match_result: [2]?*Layout = .{ null, null },
    json_recent: [32]?*Layout = @splat(null),
    transitions: std.HashMapUnmanaged(Key, *Layout, Context, 80) = .empty,

    pub fn init(a: Allocator) !*Table {
        const table = try a.create(Table);
        table.* = .{ .arena = .init(a), .root = .{ .table = table, .names = &.{}, .id = initial }, .array_root = .{ .table = table, .names = &.{}, .id = array, .external = true }, .external_root = .{ .table = table, .names = &.{}, .id = out_of_line, .external = true } };
        return table;
    }
    pub fn deinit(table: *Table, a: Allocator) void {
        table.arena.deinit();
        a.destroy(table);
    }

    /// Reserve a shape range disjoint from both transition IDs and
    /// constructor families. Preserve the low storage bit on every fork.
    fn newVersion(table: *Table, parent: *Layout) ?*Layout {
        if (table.variants.items.len >= max_variants) return null;
        const a = table.arena.allocator();
        table.variants.ensureUnusedCapacity(a, 1) catch return null;
        const copy = a.create(Layout) catch return null;
        copy.* = parent.*;
        copy.id = @as(u32, @intCast(variant_start + table.variants.items.len * 2)) | (parent.id & 1);
        copy.origin = if (parent.origin == 0) parent.id else parent.origin;
        copy.wider = null;
        table.variants.appendAssumeCapacity(copy);
        return copy;
    }

    /// Fixed-width literals and parsed JSON start with a known field
    /// count. Computed properties grow from the ordinary four-slot root.
    /// Keep their transition histories independent in developer mode.
    pub fn literalRoot(table: *Table, count: usize) *Layout {
        if (!table.inspect_fields or count == 0 or count == inline_count or count > max_fields) return &table.root;
        const entry = &table.literal_roots[count - 1];
        if (entry.*) |root| return root;
        const root = table.newVersion(&table.root) orelse return &table.root;
        root.origin = 0;
        root.recent = null;
        entry.* = root;
        return root;
    }

    /// Sealed descriptors need an independent history per constructor.
    pub fn sealed(table: *Table, parent: *Layout) ?*Layout {
        const copy = table.newVersion(parent) orelse return null;
        copy.doubles = 0;
        copy.generic = 0;
        return copy;
    }

    pub fn numericStore(table: *const Table, id: u32, offset: u32) bool {
        if (Family.profiled(id)) return offset == 0 and Family.numeric(id);
        if (id < variant_start or offset >= 32 * @sizeOf(V)) return false;
        const index = (id - variant_start) / 2;
        if (index >= table.variants.items.len) return false;
        const layout = table.variants.items[index];
        return (layout.doubles & ~layout.generic) & (@as(u32, 1) << @intCast(offset / @sizeOf(V))) != 0;
    }

    pub fn family(table: *Table, id: u32) *Family {
        return table.families.items[(id - Family.start) >> 3];
    }

    pub fn newFamily(table: *Table, base: *Layout, first: Family.Kind) ?*Family {
        if (table.families.items.len >= Family.limit) return null;
        const a = table.arena.allocator();
        table.families.ensureUnusedCapacity(a, 1) catch return null;
        const profile = a.create(Family) catch return null;
        const id = Family.start + @as(u32, @intCast(table.families.items.len)) * 8;
        profile.* = .{ .base = base, .current = &profile.variants[@backingInt(first)], .variants = undefined };
        for (&profile.variants, 0..) |*variant, i| {
            variant.* = base.*;
            variant.id = id + @as(u32, @intCast(2 * i));
            variant.recent = null;
            variant.wider = null;
        }
        table.families.appendAssumeCapacity(profile);
        return profile;
    }

    fn transition(table: *Table, parent: *Layout, key: Key) !*Layout {
        if (table.transitions.count() >= max_shapes) return error.TooManyShapes;
        const a = table.arena.allocator();
        const owned = try a.dupe(u8, key.name);
        const names = try a.alloc(Name, parent.names.len + 1);
        @memcpy(names[0..parent.names.len], parent.names);
        names[parent.names.len] = owned;
        const child = try a.create(Layout);
        const separate = parent.external or names.len > inline_count;
        const id = out_of_line + 1 + table.transitions.count() * 2 + @as(u32, @intFromBool(separate));
        child.* = .{ .table = table, .names = names, .id = id, .external = parent.external, .simple_json = parent.simple_json and Layout.simpleKey(key.name) };
        try child.buildIndex(a);
        // The lookup uses the key sequence's origin. A numeric version can
        // have a different ID, but shares every outgoing key transition.
        try table.transitions.putNoClobber(a, .{ .parent = key.parent, .name = owned }, child);
        return child;
    }
};

test "fixed additions require fully generic fields and spare capacity" {
    const table = try Table.init(std.testing.allocator);
    defer table.deinit(std.testing.allocator);
    const first = table.root.next("one").?;
    const numeric = first.append(&table.root, V.num(0.5));
    try std.testing.expect(first.fixedAppend(&table.root) == null);
    const generic = first.append(&table.root, V.yes);
    try std.testing.expect(generic == numeric);
    try std.testing.expect(first.fixedAppend(&table.root) == generic);
    try std.testing.expect(first.append(&table.root, V.num(-0.0)) == generic);
    table.inspect_fields = true;
    try std.testing.expect(first.fixedAppend(&table.root) == null);
    table.inspect_fields = false;
    var parent = generic;
    for ([_]Name{ "two", "three", "four", "five", "six" }) |name| {
        const child = parent.next(name).?;
        const selected = child.append(parent, V.undef);
        if (parent.names.len == inline_count) {
            try std.testing.expect(child.fixedAppend(parent) == null);
        } else {
            try std.testing.expect(child.fixedAppend(parent) == selected);
        }
        parent = selected;
    }
}
