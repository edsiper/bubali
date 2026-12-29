//! Dynamic RegExp objects can share immutable pattern graphs and native
//! images. The receiver keeps its own lastIndex, prototype and legacy state.
//! Owners are local to an engine. Neither key nor value refers to JS data.
const text = @import("text.zig");
const std = @import("std");
const Dialect = @import("lexer.zig").Dialect;
const Program = @import("pattern.zig").Program;
const Name = []const u8;

// Each live RegExp holds one reference and a populated cache slot holds
// one more. An eviction only drops the slot's reference. The owner lives
// in its own arena, allocated after the graph is complete.
pub const Owner = struct {
    program: *const Program,
    arena: std.heap.ArenaAllocator,
    dialect: Dialect,
    references: usize = 1,

    pub fn release(owner: *Owner) void {
        owner.references -= 1;
        if (owner.references != 0) return;
        owner.program.cache.deinit();
        const arena = owner.arena;
        arena.deinit();
    }
};

pub const Cache = struct {
    slots: [32]?*Owner = @splat(null),

    // Two entries let alternating patterns with the same hash index
    // stay resident. The most recently used entry comes first.
    fn bucket(self: *Cache, source: Name, flags: Name) *[2]?*Owner {
        const hash = std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, flags), source);
        const start = hash % (self.slots.len / 2) * 2;
        return self.slots[start..][0..2];
    }

    pub fn lookup(self: *Cache, source: Name, flags: Name, dialect: Dialect) ?*Owner {
        if (source.len > 1024 or flags.len > 16) return null;
        const entries = self.bucket(source, flags);
        for (entries, 0..) |entry, i| {
            const owner = entry orelse continue;
            const program = owner.program;
            if (!std.meta.eql(dialect, owner.dialect) or !text.eq(source, program.source) or
                !text.eq(flags, program.options)) continue;
            if (i != 0) std.mem.swap(?*Owner, &entries[0], &entries[1]);
            owner.references += 1;
            return owner;
        }
        return null;
    }

    pub fn insert(self: *Cache, owner: *Owner) void {
        const program = owner.program;
        if (program.source.len > 1024 or program.options.len > 16 or owner.arena.queryCapacity() > 128 * 1024) return;
        const entries = self.bucket(program.source, program.options);
        owner.references += 1;
        // A full collection can leave either slot vacant.
        if (entries[0]) |first| {
            if (entries[1]) |prior| prior.release();
            entries[1] = first;
        }
        entries[0] = owner;
    }

    // Full collections drop entries which no live receiver still owns.
    pub fn dropIdle(self: *Cache) void {
        for (&self.slots) |*entry| if (entry.*) |owner| {
            if (owner.references > 1) continue;
            entry.* = null;
            owner.release();
        };
    }

    pub fn deinit(self: *Cache) void {
        for (self.slots) |entry| if (entry) |owner| owner.release();
        self.* = .{};
    }
};
