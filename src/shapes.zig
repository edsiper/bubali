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
// Ordinary records grow into a separate vector at the eighth field.
// Short arrays and the bounded literal batch still use four columns.
pub const record_capacity = 7;
pub const inline_count = 4;
pub const pair_count = 2;
pub const max_fields = 128;
// Keep one-off computed names from filling the permanent layout table.
pub const computed_limit = 19;
const indexed_at = 24;
const max_shapes = 64 * 1024;
pub const variant_start = (1 << 17) + 8;
const max_variants = 16384;

// Fixed-name caches reserve the largest 24-bit shape ID for empty slots.
// Keep the three disjoint allocation ranges and field indices encodable.
comptime {
    std.debug.assert(out_of_line + 1 + max_shapes * 2 <= variant_start);
    std.debug.assert(variant_start + max_variants * 2 <= Family.start);
    std.debug.assert(Family.start + Family.limit * 8 <= std.math.maxInt(u24));
    std.debug.assert(max_fields <= 256);
}

// An even, nonzero ID identifies ordinary fields stored in the receiver.
// IDs stay unique when a full receiver moves its slots to a backing array.
pub fn inlineSlots(id: u32) bool {
    return id != dictionary and id & 1 == 0;
}

// Store only the child pointer in the transition table. The last name
// and the parent's original ID give the same key on a lookup or a rehash.
const Key = struct { parent: u32, name: Name };
const Lookup = struct {
    pub fn hash(_: Lookup, key: Key) u64 {
        return std.hash.Wyhash.hash(key.parent, key.name);
    }
    pub fn eql(_: Lookup, key: Key, stored: *Layout) bool {
        return key.parent == stored.parent_id and std.mem.eql(u8, key.name, stored.names[stored.names.len - 1]);
    }
};
const Context = struct {
    fn key(child: *Layout) Key {
        return .{ .parent = child.parent_id, .name = child.names[child.names.len - 1] };
    }
    pub fn hash(_: Context, child: *Layout) u64 {
        return Lookup.hash(.{}, key(child));
    }
    pub fn eql(_: Context, lhs: *Layout, rhs: *Layout) bool {
        return Lookup.eql(.{}, key(lhs), rhs);
    }
};

pub const Layout = struct {
    table: *Table,
    names: []const Name,
    id: u32,
    parent_id: u32 = 0,
    // Only the tip of a chain may extend its allocation. Prefixes stay
    // immutable, including when another object takes a different branch.
    spare: u8 = 0,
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
    index: ?[*]u8 = null,
    // Arrays reserve their inline storage for elements, so even the first
    // named property gets its own buffer.
    external: bool = false,
    // Part of the transition history. A third field must grow a
    // two-slot literal even when its first keys match a wider record.
    inline_capacity: u8 = inline_count,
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
    fn insert(entries: [*]u8, mask: usize, name: Name, slot: usize) void {
        var pos = hash(name) & mask;
        while (entries[pos] != 0) pos = (pos + 1) & mask;
        entries[pos] = @intCast(slot + 1);
    }
    fn buildIndex(self: *Layout, a: Allocator) !void {
        if (self.names.len < indexed_at) return;
        const entries = try a.alloc(u8, indexCapacity(self.names.len));
        @memset(entries, 0);
        const mask = entries.len - 1;
        for (self.names, 0..) |key, i| insert(entries.ptr, mask, key, i);
        self.index = entries.ptr;
    }

    // Adjacent layouts can be different prefixes of the same buffer.
    pub fn sameNames(self: *const Layout, other: *const Layout) bool {
        return self.names.ptr == other.names.ptr and self.names.len == other.names.len;
    }

    pub fn find(self: *const Layout, name: Name) ?usize {
        if (self.index) |entries| {
            const mask = indexCapacity(self.names.len) - 1;
            var pos = hash(name) & mask;
            while (entries[pos] != 0) : (pos = (pos + 1) & mask) {
                const slot = entries[pos] - 1;
                // A descendant inserted this entry into a previously
                // empty bucket. No key in our prefix can lie beyond it.
                if (slot >= self.names.len) return null;
                if (std.mem.eql(u8, name, self.names[slot])) return slot;
            }
            return null;
        }
        for (self.names, 0..) |key, i| if (@import("text.zig").eq(name, key)) return i;
        return null;
    }

    pub fn capacity(self: *const Layout) usize {
        const n = self.names.len;
        if (n == 0 and self.external) return 0;
        return if (n <= self.inline_capacity) self.inline_capacity else std.math.ceilPowerOfTwoAssert(usize, n);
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
        variant.spare = self.spare;
        self.spare = 0;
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
        std.debug.assert(fields.len <= record_capacity and fields.len == self.names.len);
        for (fields, 0..) |value, i| {
            std.debug.assert(numbers & (@as(u8, 1) << @intCast(i)) == 0 or value.isNumber());
        }
        if (self.acceptsInline(fields.len, numbers)) return self;
        return self.observeRecord(fields);
    }

    /// A constructor can use the current layout directly if every
    /// field either accepts any value or is a proven double store.
    pub inline fn acceptsInline(self: *const Layout, count: usize, numbers: u8) bool {
        std.debug.assert(count <= record_capacity and count == self.names.len);
        const mask = (@as(u32, 1) << @intCast(count)) - 1;
        return self.wider == null and (self.generic | (self.doubles & numbers)) & mask == mask;
    }

    pub inline fn acceptsValues(self: *const Layout, fields: []const V, numbers: u8) bool {
        std.debug.assert(fields.len <= record_capacity and fields.len == self.names.len);
        if (self.wider != null) return false;
        const mask = (@as(u32, 1) << @intCast(fields.len)) - 1;
        const pending = mask & ~(self.generic | (self.doubles & numbers));
        if (pending == 0) return true;
        // Constructors often initialize a single field to zero. A
        // positive zero fits both integer and double slots. Compare
        // bits so that negative zero still goes through profiling.
        if (!std.math.isPowerOfTwo(pending)) return false;
        return fields[@ctz(pending)].bits == V.num(0).bits;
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

    /// Shortcut for a field that fits in its parent's inline storage.
    /// Inherit the same generic mask as append before checking for a
    /// new double or moving to a newer layout.
    pub inline fn appendInline(self: *Layout, parent: *Layout, value: V) *Layout {
        std.debug.assert(parent.names.len < parent.inline_capacity and parent.names.len < 32);
        if (!self.table.inspect_fields and self.wider == null and !self.external) {
            self.generic |= parent.generic;
            const known = self.generic | self.doubles;
            if (parent.doubles & ~known == 0) {
                if (Family.profiled(self.id)) return self;
                const bit = @as(u32, 1) << @intCast(parent.names.len);
                if (!value.isNumber()) {
                    self.generic |= bit;
                    return self;
                }
                if (known & bit != 0 or value.isSmallInteger()) return self;
            }
        }
        return self.append(parent, value);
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

    fn transitionKey(self: *const Layout, name: Name) Key {
        return .{ .parent = if (self.origin == 0) self.id else self.origin, .name = name };
    }

    /// A stream of unrelated JSON keys can otherwise consume every
    /// permanent transition. Existing paths stay usable at any occupancy.
    /// After the initial allowance, promote a new edge on a repeat and
    /// leave the second half of the table available for other objects.
    pub fn admitJson(self: *const Layout, name: Name) bool {
        const table = self.table;
        const used = table.transitions.count();
        if (used < 512 or table.inspect_fields) return true;
        if (self.names.len >= max_fields or name.len > 128) return false;
        const key = self.transitionKey(name);
        if (table.transitions.getKeyAdapted(key, Lookup{}) != null) return true;
        return used < max_shapes / 2 and table.repeatedJsonKey(key);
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
        const key = self.transitionKey(name);
        const child = table.transitions.getKeyAdapted(key, Lookup{}) orelse table.transition(self, key) catch return null;
        self.recent = child;
        return child;
    }
};

// Specialize the first field of small constructor results independently
// of all other constructors that happen to use the same property name.
// These layouts share property metadata and the same tagged GC slots.
pub const Family = struct {
    pub const Kind = enum(u2) { integer, number, other, mixed };
    pub const start: u32 = 1 << 18;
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
    // Adjacent records at one depth can alternate between two key orders.
    // Layouts live in this table. No keys or parsed values need GC roots.
    json_recent: [32]JsonLayouts = @splat(.{}),
    json_misses: ?*JsonMisses = null,
    transitions: std.HashMapUnmanaged(*Layout, void, Context, 80) = .empty,

    // Keep only fingerprints. A collision can affect admission, but a
    // lookup still checks the parent ID and every byte of the key.
    const JsonMisses = [256]u64;

    fn repeatedJsonKey(table: *Table, key: Key) bool {
        const misses = table.json_misses orelse blk: {
            const entries = table.arena.allocator().create(JsonMisses) catch return false;
            @memset(entries, 0);
            table.json_misses = entries;
            break :blk entries;
        };
        const hash = Lookup.hash(.{}, key);
        const slot = &misses[hash & (misses.len - 1)];
        const seen = slot.* == hash;
        slot.* = hash;
        return seen;
    }

    pub const JsonLayouts = struct {
        pub const limit = 16;
        recent: ?*Layout = null,
        previous: ?*Layout = null,

        pub fn remember(hints: *JsonLayouts, next: ?*Layout) void {
            const layout = next orelse return;
            if (layout == hints.recent or !layout.simple_json or layout.names.len == 0 or layout.names.len > limit) return;
            hints.previous = hints.recent;
            hints.recent = layout;
        }
    };

    pub fn init(a: Allocator) !*Table {
        const table = try a.create(Table);
        table.* = .{ .arena = .init(a), .root = .{ .table = table, .names = &.{}, .id = initial, .inline_capacity = record_capacity }, .array_root = .{ .table = table, .names = &.{}, .id = array, .external = true }, .external_root = .{ .table = table, .names = &.{}, .id = out_of_line, .external = true } };
        return table;
    }
    pub fn deinit(table: *Table, a: Allocator) void {
        table.transitions.deinit(table.arena.child_allocator);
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
        copy.spare = 0;
        copy.id = @as(u32, @intCast(variant_start + table.variants.items.len * 2)) | (parent.id & 1);
        copy.origin = if (parent.origin == 0) parent.id else parent.origin;
        copy.wider = null;
        table.variants.appendAssumeCapacity(copy);
        return copy;
    }

    /// Fixed-width literals and parsed JSON start with a known field
    /// count. Computed properties grow from the ordinary record root.
    /// Give two-slot literals their own transition history. Developer
    /// mode tracks every width separately with ordinary record storage.
    pub fn literalRoot(table: *Table, count: usize) *Layout {
        if (count == 0 or count == inline_count or count > max_fields) return &table.root;
        if (!table.inspect_fields and count != pair_count) return &table.root;
        const entry = &table.literal_roots[count - 1];
        if (entry.*) |root| return root;
        const root = table.newVersion(&table.root) orelse return &table.root;
        root.origin = 0;
        root.recent = null;
        if (!table.inspect_fields) root.inline_capacity = pair_count;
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
            variant.spare = 0;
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
        const n = parent.names.len + 1;
        const extend = parent.spare != 0;
        const capacity = if (extend) parent.names.len + parent.spare else std.math.ceilPowerOfTwoAssert(usize, n);
        // The arena allocated the entire buffer as mutable names. Only
        // the unused suffix may be written through the read-only view.
        const names = if (extend) @constCast(parent.names.ptr)[0..n] else (try a.alloc(Name, capacity))[0..n];
        if (!extend) @memcpy(names[0..parent.names.len], parent.names);
        names[parent.names.len] = owned;
        const child = try a.create(Layout);
        const separate = parent.external or names.len > parent.inline_capacity;
        const id = out_of_line + 1 + table.transitions.count() * 2 + @as(u32, @intFromBool(separate));
        child.* = .{ .table = table, .names = names, .id = id, .external = parent.external, .inline_capacity = parent.inline_capacity, .simple_json = parent.simple_json and Layout.simpleKey(key.name) };
        child.parent_id = key.parent;
        child.spare = @intCast(capacity - n);
        const share_index = extend and parent.index != null;
        if (!share_index) try child.buildIndex(a);
        // A resize can free the previous hash table immediately. Commit
        // the shared index only after the last fallible operation.
        try table.transitions.putNoClobber(table.arena.child_allocator, child, {});
        if (share_index) {
            std.debug.assert(Layout.indexCapacity(parent.names.len) == Layout.indexCapacity(n));
            child.index = parent.index;
            Layout.insert(child.index.?, Layout.indexCapacity(n) - 1, owned, n - 1);
        }
        parent.spare = 0;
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
    for ([_]Name{ "two", "three", "four", "five", "six", "seven", "eight", "nine" }) |name| {
        const child = parent.next(name).?;
        const selected = child.append(parent, V.undef);
        if (parent.names.len == parent.capacity()) {
            try std.testing.expect(child.fixedAppend(parent) == null);
        } else {
            try std.testing.expect(child.fixedAppend(parent) == selected);
        }
        parent = selected;
    }
}

test "indexed prefixes stay immutable across numeric versions, forks and rehashes" {
    const table = try Table.init(std.testing.allocator);
    defer table.deinit(std.testing.allocator);
    var chain: [max_fields + 1]*Layout = undefined;
    chain[0] = &table.root;
    for (0..max_fields) |i| chain[i + 1] = chain[i].next(&.{@intCast(i)}).?;

    for (chain, 0..) |layout, n| {
        for (0..max_fields) |i| {
            const want: ?usize = if (i < n) i else null;
            try std.testing.expectEqual(want, layout.find(&.{@intCast(i)}));
        }
        if (n == max_fields) break;
        const fork = layout.next("fork").?;
        try std.testing.expectEqual(n, fork.find("fork").?);
        try std.testing.expect(fork.find(&.{@intCast(n)}) == null);
        try std.testing.expect(layout.find("fork") == null);
        try std.testing.expect(layout.next(&.{@intCast(n)}).? == chain[n + 1]);
    }

    const prefix = chain[indexed_at].next("fork").?;
    const wider = prefix.observe(0, V.num(0.5));
    try std.testing.expect(wider != prefix);
    const first = wider.next("one").?;
    const second = prefix.next("two").?;
    try std.testing.expect(first.names.ptr == prefix.names.ptr and first.index == prefix.index);
    try std.testing.expect(wider.sameNames(prefix) and !first.sameNames(prefix));
    try std.testing.expect(prefix.next("one").? == first);
    try std.testing.expect(wider.next("two").? == second);
    try std.testing.expect(prefix.find("one") == null and wider.find("two") == null);
    try std.testing.expect(first.find("two") == null and second.find("one") == null);
}

test "failed transition leaves a shared index reusable" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const a = failing.allocator();
    const table = try Table.init(a);
    defer table.deinit(a);
    var layout = &table.root;
    // Stop just before the transition table must grow, with room
    // for the next name in the shared buffer.
    while (layout.index == null or layout.spare == 0 or
        table.transitions.count() < table.transitions.capacity() * 80 / 100)
    {
        layout = layout.next(&.{@intCast(layout.names.len)}).?;
    }
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try std.testing.expect(layout.next("failed") == null);
    try std.testing.expect(failing.has_induced_failure);
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    const child = layout.next("retry").?;
    try std.testing.expect(child.index == layout.index);
    try std.testing.expect(layout.find("failed") == null and child.find("failed") == null);
    try std.testing.expect(layout.find("retry") == null);
    try std.testing.expectEqual(layout.names.len, child.find("retry").?);
}
