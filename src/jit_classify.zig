//! Adapt Unicode input to the fixed-stride native RegExp matcher. Bit 0
//! marks a line terminator. Each other bit is a predicate compiled from
//! a character test and its locally scoped flags. Group offsets always
//! refer back to the unchanged CESU-8 subject.
const std = @import("std");
const re = @import("pattern.zig");
const text = @import("text.zig");
const String = @import("value.zig").String;
const Allocator = std.mem.Allocator;
const Rule = struct { predicate: re.Test, flags: re.Flags };
const Entry = struct { cp: u32 = 0xffffffff, mask: u64 = 0 };

pub const Alphabet = struct {
    rules: [63]Rule = undefined,
    count: u8 = 0,
    references: bool = false,
    folded: bool = false,
    full: bool = false,
    cache: [384]Entry = @splat(.{}),

    pub fn bit(a: *Alphabet, t: re.Test, flags: re.Flags) error{TooLarge}!u6 {
        if (t.strings().len != 0) return error.TooLarge;
        for (a.rules[0..a.count], 1..) |rule, i| {
            if (std.meta.eql(rule.flags, flags) and std.meta.eql(rule.predicate, t)) return @intCast(i);
        }
        if (a.count == a.rules.len or (a.references and a.count >= 21)) return error.TooLarge;
        a.rules[a.count] = .{ .predicate = t, .flags = flags };
        a.count += 1;
        return @intCast(a.count);
    }

    pub fn reference(a: *Alphabet, flags: re.Flags) error{TooLarge}!void {
        if (a.count > 21) return error.TooLarge;
        a.references = true;
        a.full = flags.full();
        a.folded = a.folded or flags.ignore;
    }

    fn classify(a: *Alphabet, cp: u21) u64 {
        const slot: usize = if (cp < 128) cp else 128 + ((@as(u32, cp) *% 0x9e3779b1) >> 24);
        const cached = &a.cache[slot];
        if (cached.cp == cp) return cached.mask;
        var mask: u64 = @intFromBool(text.isLine(cp));
        // Exact comparisons may use the whole word, since every other
        // bit is a function of the original character. Case-insensitive
        // comparisons isolate its folded spelling in the top 21 bits.
        if (a.references) mask |= @as(u64, cp) << 22;
        if (a.folded) mask |= @as(u64, @import("unicode.zig").simpleFold(cp, a.full)) << 43;
        for (a.rules[0..a.count], 1..) |rule, i| if (rule.predicate.matches(cp, rule.flags)) {
            mask |= @as(u64, 1) << @as(u6, @intCast(i));
        };
        cached.* = .{ .cp = cp, .mask = mask };
        return mask;
    }
};

pub const Subject = struct {
    // Shared scratch for one pattern and subject. Both identities are
    // weak. GC clears the string, and recompilation changes the serial
    // even when a program is replaced at the same address by compile().
    serial: u64 = 0,
    pattern: u64 = 0,
    string: ?*const String = null,
    masks: std.ArrayList(u64) = .empty,
    offsets: std.ArrayList(u32) = .empty,

    pub fn deinit(s: *Subject, a: Allocator) void {
        s.masks.deinit(a);
        s.offsets.deinit(a);
    }

    pub fn prepare(s: *Subject, a: Allocator, alphabet: *Alphabet, id: u64, input: *const String, full: bool) !void {
        if (s.string == input and s.pattern == id) return;
        // Bound scratch space and the cost of evaluating predicates
        // that the general matcher could bypass on an early match.
        if (input.length > 1024 * 1024 or input.length * alphabet.count > 8 * 1024 * 1024) return error.TooLarge;
        s.string = null;
        s.masks.clearRetainingCapacity();
        s.offsets.clearRetainingCapacity();
        try s.masks.ensureTotalCapacity(a, input.length);
        try s.offsets.ensureTotalCapacity(a, input.length + 1);
        var i: usize = 0;
        while (i < input.data.len) {
            s.offsets.appendAssumeCapacity(@intCast(i));
            const cp = if (full) text.codePoint(input.data, &i) else text.read(input.data, &i);
            s.masks.appendAssumeCapacity(alphabet.classify(cp));
        }
        s.offsets.appendAssumeCapacity(@intCast(i));
        s.pattern = id;
        s.string = input;
    }

    /// In u/v mode an index between the two surrogates starts at the
    /// preceding code point boundary. In legacy mode each has a slot.
    pub fn position(s: *const Subject, byte: usize) usize {
        var lo: usize = 0;
        var hi = s.offsets.items.len;
        while (lo + 1 < hi) {
            const mid = (lo + hi) / 2;
            if (s.offsets.items[mid] <= byte) lo = mid else hi = mid;
        }
        return lo;
    }
};
